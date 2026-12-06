import Foundation
import IOKit
import IOKit.hid

// ─── Transport error ──────────────────────────────────────────────────

enum DeviceError: Error, CustomStringConvertible {
    case notPresent
    case notPermitted              // macOS Input Monitoring likely blocked
    case ioReturn(kern_return_t)
    case notSupported
    case failure
    case noResponse

    var description: String {
        switch self {
        case .notPresent:      return "mouse not present (dongle unplugged)"
        case .notPermitted:    return "IOKit access denied — grant Input Monitoring in System Settings"
        case .ioReturn(let k): return "IOKit error 0x\(String(UInt32(bitPattern: k), radix: 16))"
        case .notSupported:    return "command not supported by device"
        case .failure:         return "device reported failure"
        case .noResponse:      return "mouse asleep or unreachable"
        }
    }
}


/// What the panel footer shows. `description` stays English for the log.
extension DeviceError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .notPresent:      return String(localized: "mouse not present (dongle unplugged)")
        case .notPermitted:    return String(localized: "IOKit access denied — grant Input Monitoring in System Settings")
        case .ioReturn:        return description
        case .notSupported:    return String(localized: "command not supported by device")
        case .failure:         return String(localized: "device reported failure")
        case .noResponse:      return String(localized: "mouse asleep or unreachable")
        }
    }
}

// ─── Retry profile ────────────────────────────────────────────────────
//
// Mirrors Razer Synapse 4's rzDevice25 transport for this mouse, read out of
// its device module and confirmed by its own log for PID 0x00B9:
//
//   sleepTimeBetweenOut   25 ms   between SetReport retries
//   sleepTimeBetweenOutIn 25 ms   after SetReport, before the first GetReport
//   sleepTimeBetweenIn    25 ms   between GetReport polls
//   maxRetryOut           20      SetReport attempts
//   maxRetryIn            10      GetReport polls per SetReport
//
// Per GetReport, Synapse checks transaction id, class and id first (any
// mismatch → re-send), then the status byte:
//   0x01 busy      → poll again (the command is still running)
//   0x02 success   → done
//   0x00 / 0x03 / 0x04 (new / failed / timeout) → re-send the command
//   0x05 not supported, other → give up, no re-send
// Status 0x04 is what the dongle answers while the mouse itself is asleep or
// out of range, so a sleeping mouse costs maxRetryOut × one round trip.
struct RetryProfile {
    let maxRetryOut: Int
    let maxRetryIn: Int
    let sleepOutMs: Int
    let sleepOutInMs: Int
    let sleepInMs: Int

    /// Synapse's values for this mouse.
    static let full  = RetryProfile(maxRetryOut: 20, maxRetryIn: 10, sleepOutMs: 25, sleepOutInMs: 25, sleepInMs: 25)
    /// Background probe — same cadence, fewer re-sends, so a sleeping mouse
    /// is detected quickly without hammering the radio.
    static let short = RetryProfile(maxRetryOut: 6,  maxRetryIn: 10, sleepOutMs: 25, sleepOutInMs: 25, sleepInMs: 25)
}

// ─── HID transport ────────────────────────────────────────────────────
//
// Open-per-transaction: the HID device is open only for one command's
// SetReport/GetReport exchange. Everything runs on a private serial queue,
// the equivalent of Synapse's per-device `navigator.locks` mutex: the mouse
// can't handle interleaved feature-report exchanges.

/// Thread-safe one-shot cancellation flag, so Task cancellation reaches the
/// synchronous retry loop.
private final class CancelToken: @unchecked Sendable {
    private var flag = false
    private let lock = NSLock()
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func trip() { lock.lock(); flag = true; lock.unlock() }
}

// All state on Device is either `let`-immutable (manager, queue, openStatus)
// or accessed only from inside `queue.async`, which serialises everything.
// Marking `@unchecked Sendable` lets us capture Device in the transact
// continuation without the compiler complaining, without introducing an
// actor wrapper that would require awaiting queue hops.
final class Device: @unchecked Sendable {
    private let manager: IOHIDManager
    private let queue = DispatchQueue(label: "bskv3xhs.device")
    /// Result of `IOHIDManagerOpen` at init. When the manager fails to open
    /// (usually kIOReturnNotPermitted on modern macOS without Input
    /// Monitoring), `IOHIDManagerCopyDevices` silently returns empty and
    /// every transact looks like "no device present" to callers — making a
    /// permission problem indistinguishable from a truly unplugged dongle.
    /// We capture the code so we can surface the right error instead.
    private let openStatus: IOReturn

    init() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // Interface 0's Mouse collection is where the 90-byte vendor
        // feature report lives — the HID report descriptor for the
        // Basilisk V3 X HyperSpeed dongle declares the vendor Feature
        // (Usage Page 0xFF00, 90 bytes, no explicit Report ID) only on
        // the Mouse collection. Keyboard/Consumer collections have no
        // Feature reports at all, so opening them and issuing
        // SetReport/GetReport returns success with an all-zero buffer.
        let match: [String: Int] = [
            kIOHIDVendorIDKey:         Int(Razer.vendorID),
            kIOHIDProductIDKey:        Int(Razer.productID),
            kIOHIDPrimaryUsagePageKey: Int(kHIDPage_GenericDesktop),
            kIOHIDPrimaryUsageKey:     Int(kHIDUsage_GD_Mouse),
        ]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        // Schedule the manager on the main run loop BEFORE opening. Without
        // this, `IOHIDManagerCopyDevices` returns stale IOHIDDevice refs
        // after any USB re-enumeration — every SetReport / GetReport then
        // fails with 0x10000003 (MACH_SEND_INVALID_DEST) because the
        // kernel ports on those old refs are already torn down. Symptom
        // was "unplug + replug the dongle stops the app dead until a full
        // app relaunch." Sibling managers in Hotplug and InputActivity
        // already schedule, and both survive replug fine.
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        // Input Monitoring TCC is a separate permission from Accessibility.
        // Bundle-ID changes (like the Basilisk → BSK V3 X HS rename) don't
        // carry it over. IOHIDManagerOpen quietly returns success even
        // when TCC is denied — subsequent SetReport / GetReport calls
        // then silently return success with an untouched (all-zero)
        // buffer. Explicit check + request surfaces the ask up front.
        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        switch access {
        case kIOHIDAccessTypeGranted:
            Log.info("Input Monitoring access: granted")
        case kIOHIDAccessTypeDenied:
            Log.warn("Input Monitoring access: DENIED — vendor commands will silently fail. Ask the user to grant it in System Settings.")
        case kIOHIDAccessTypeUnknown:
            Log.info("Input Monitoring access: not determined — prompting")
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        default:
            Log.info("Input Monitoring access: unrecognised state \(access.rawValue)")
        }
        openStatus = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        let hex = String(UInt32(bitPattern: openStatus), radix: 16)
        if openStatus != kIOReturnSuccess {
            Log.warn("Device IOHIDManagerOpen failed: 0x\(hex) — grant Input Monitoring if the app can't see the dongle")
        } else {
            Log.info("Device IOHIDManagerOpen success (rc=0x\(hex))")
        }
    }


    func transact(_ report: [UInt8], profile: RetryProfile) async throws -> Razer.Parsed {
        let token = CancelToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async {
                    do    { cont.resume(returning: try self.syncTransact(report, profile: profile, cancel: token)) }
                    catch { cont.resume(throwing: error) }
                }
            }
        } onCancel: {
            // Runs on whatever task cancelled us. The sync loop reads this
            // flag between retries so a cancelled Task actually stops
            // hitting the mouse, instead of finishing its full 5 s ceiling.
            token.trip()
        }
    }

    // ─── Private ─────────────────────────────────────────────────────

    /// Rolling transaction id, 0x00...0x1F (Synapse's `_getTransactionId`).
    /// Synapse stamps a fresh id on every command it builds; retries of the
    /// same command keep their id. Only touched on `queue`.
    private var nextTID: UInt8 = 0

    /// The vendor feature report lives on the dongle interface whose HID
    /// descriptor declares a 90-byte feature report (Synapse opens interface
    /// 0 with report id 0). Pick it by that property instead of probing.
    private func vendorEndpoint(_ devs: Set<IOHIDDevice>) -> IOHIDDevice? {
        let withFeature = devs.filter {
            (IOHIDDeviceGetProperty($0, kIOHIDMaxFeatureReportSizeKey as CFString) as? Int).map { $0 >= Razer.reportLen } ?? false
        }
        return withFeature.first ?? devs.first
    }

    private func syncTransact(_ request: [UInt8], profile: RetryProfile, cancel: CancelToken) throws -> Razer.Parsed {
        if openStatus == kIOReturnNotPermitted { throw DeviceError.notPermitted }
        guard let devs = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>,
              let dev = vendorEndpoint(devs)
        else { throw DeviceError.notPresent }

        let report = Razer.stamp(request, tid: nextTID)
        nextTID = (nextTID &+ 1) & Razer.transactionIDMask

        let openRC = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openRC == kIOReturnSuccess else {
            throw openRC == kIOReturnNotPermitted ? DeviceError.notPermitted : DeviceError.ioReturn(openRC)
        }
        defer { IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone)) }
        return try exchange(dev, report: report, profile: profile, cancel: cancel)
    }

    private enum Poll { case done(Razer.Parsed), resend, giveUp(DeviceError) }

    private func exchange(_ dev: IOHIDDevice, report: [UInt8], profile: RetryProfile,
                          cancel: CancelToken) throws -> Razer.Parsed {
        let cls = report[6], cmd = report[7]
        var counts: [String: Int] = [:]
        for out in 0..<profile.maxRetryOut {
            if cancel.cancelled { throw CancellationError() }
            if out > 0 { usleep(useconds_t(profile.sleepOutMs * 1000)) }
            let sendRC = report.withUnsafeBufferPointer {
                IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, 0, $0.baseAddress!, report.count)
            }
            guard sendRC == kIOReturnSuccess else {
                if sendRC == kIOReturnNotPermitted { throw DeviceError.notPermitted }
                // Port torn down (replug) or wedged endpoint: the caller's
                // next transact re-copies devices.
                throw DeviceError.noResponse
            }
            usleep(useconds_t(profile.sleepOutInMs * 1000))
            switch try poll(dev, report: report, profile: profile, cancel: cancel, counts: &counts) {
            case .done(let p): return p
            case .giveUp(let e): throw e
            case .resend: continue
            }
        }
        let summary = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        Log.debug(.hid, "transact gave up cls=0x\(String(cls, radix: 16)) id=0x\(String(cmd, radix: 16)) after \(profile.maxRetryOut) sends: \(summary)")
        throw DeviceError.noResponse
    }

    private func poll(_ dev: IOHIDDevice, report: [UInt8], profile: RetryProfile, cancel: CancelToken,
                      counts: inout [String: Int]) throws -> Poll {
        for i in 0..<profile.maxRetryIn {
            if cancel.cancelled { throw CancellationError() }
            if i > 0 { usleep(useconds_t(profile.sleepInMs * 1000)) }
            // Buffer must be exactly reportLen: macOS's HID DEXT returns
            // success with an untouched buffer for any other size.
            var buf = [UInt8](repeating: 0, count: Razer.reportLen)
            var len = buf.count
            let rc = buf.withUnsafeMutableBufferPointer {
                IOHIDDeviceGetReport(dev, kIOHIDReportTypeFeature, 0, $0.baseAddress!, &len)
            }
            guard rc == kIOReturnSuccess else {
                if rc == kIOReturnNotPermitted { throw DeviceError.notPermitted }
                throw DeviceError.noResponse
            }
            guard len >= Razer.reportLen, let r = Razer.parse(Array(buf.prefix(len))) else {
                counts["short", default: 0] += 1; return .resend
            }
            // Stale or foreign reply: Synapse re-sends immediately.
            guard r.tid == report[1], r.cls == report[6], r.id == report[7] else {
                counts["mismatch", default: 0] += 1; return .resend
            }
            switch Razer.ResponseStatus(rawValue: r.status) {
            case .busy: counts["busy", default: 0] += 1; continue
            case .success:
                guard r.crcOK else { counts["crc", default: 0] += 1; return .resend }
                return .done(r)
            case .new:          counts["new", default: 0] += 1; return .resend
            case .failure:      counts["failed", default: 0] += 1; return .resend
            case .timeout:      counts["timeout", default: 0] += 1; return .resend
            case .notSupported: return .giveUp(.notSupported)
            case nil:           return .giveUp(.failure)
            }
        }
        // Still busy after maxRetryIn polls — Synapse re-sends.
        return .resend
    }
}
