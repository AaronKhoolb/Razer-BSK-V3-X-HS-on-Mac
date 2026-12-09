import Foundation
@preconcurrency import CoreBluetooth

// ─── Razer vendor protocol over Bluetooth LE ─────────────────────────
// Synapse 4 drives this mouse over Bluetooth with its "rzDevice30" class
// (PROTOCOL30), not with HID feature reports. Commands go to a Razer GATT
// service; every value below was read out of Synapse 4.0.896
// (chunks/rzDevice30.*.js) and checked against the mouse:
//
//   service 52401523-…  write 52401524-… (write with response)
//                       notify 52401525-… (replies)
//
// Request: 8-byte header, then the data in a separate write, cut into
// 20-byte pieces. A header and data sent in one write is only answered
// with status 3 and never applied.
//   [tid 1…31, len lo, len mid, len hi, class, id, profile, region]
// Reply: 20-byte notifications. The first is a header
//   [tid, len lo, len mid, len hi, ·, ·, ·, status]
// with status 3 while the mouse is still working, then 2 (done) or 5 (not
// supported). When len > 0 the data follows in the next notifications.
//
// Profile byte: 1 is the stored profile (also applied live), 0 is the live
// state only, which is what the dongle protocol calls RAM. DPI commands
// only answer on profile 1.

enum RazerBLEFrame {
    static let service = CBUUID(string: "52401523-F97C-7F90-0E7F-6C6F4E36DB1C")
    static let write   = CBUUID(string: "52401524-F97C-7F90-0E7F-6C6F4E36DB1C")
    static let notify  = CBUUID(string: "52401525-F97C-7F90-0E7F-6C6F4E36DB1C")

    /// Data bytes per write. 20 = the default ATT MTU minus its header,
    /// which is what the mouse was tested with.
    static let chunk = 20
    /// Synapse's region id for the scroll-wheel LED (Scroll_Wheel_LED).
    static let scrollWheel: UInt8 = 1

    static func header(tid: UInt8, cls: UInt8, id: UInt8,
                       profile: UInt8, region: UInt8, dataCount: Int) -> [UInt8] {
        [tid,
         UInt8(dataCount & 0xFF), UInt8((dataCount >> 8) & 0xFF), UInt8((dataCount >> 16) & 0xFF),
         cls, id, profile, region]
    }

    struct ReplyHeader: Equatable {
        let tid: UInt8
        let length: Int
        let status: UInt8
    }

    static func parseHeader(_ b: [UInt8]) -> ReplyHeader? {
        guard b.count >= 8 else { return nil }
        return ReplyHeader(tid: b[0],
                           length: Int(b[1]) | (Int(b[2]) << 8) | (Int(b[3]) << 16),
                           status: b[7])
    }

    static func profileByte(_ storage: Razer.Storage) -> UInt8 {
        storage == .ram ? 0 : 1
    }

    /// Set Chroma Effect (0x10/0x03) data: [effect, direction, rate,
    /// colour count, r, g, b]. Effect ids are Synapse's (Off 0, Static 1,
    /// Breathing 2, Spectrum 3, Wave 4, Reactive 5); the mouse lists
    /// 0 1 2 3 5 8 as supported and accepts wave too.
    static func effectData(_ e: LightingEffect) -> [UInt8] {
        switch e {
        case .off:              return [0, 0, 0, 0]
        case .static(let c):    return [1, 0, 0, 1, c.r, c.g, c.b]
        case .breath(let c):    return [2, 0, 0, 1, c.r, c.g, c.b]
        case .spectrum:         return [3, 0, 0, 0]
        case .wave(let dir):
            let d: Razer.WaveDirection = (dir == .leftToRight) ? .leftToRight : .rightToLeft
            return [4, d.rawValue, 0x28, 0]
        case .reactive(let c, let speed):
            return [5, 0, UInt8(max(1, min(4, speed))), 1, c.r, c.g, c.b]
        }
    }

    /// Inverse of `effectData`, for the Get Chroma Effect (0x10/0x83)
    /// reply. nil for effects the app doesn't model.
    static func parseEffect(_ d: [UInt8]) -> LightingEffect? {
        guard d.count >= 4 else { return nil }
        let rgb = d.count >= 7 ? RGB(r: d[4], g: d[5], b: d[6]) : nil
        switch d[0] {
        case 0: return .off
        case 1: return rgb.map { .static($0) }
        case 2: return rgb.map { .breath($0) }
        case 3: return .spectrum
        case 4: return .wave(direction: d[1] == Razer.WaveDirection.leftToRight.rawValue ? .leftToRight : .rightToLeft)
        case 5: return rgb.map { .reactive($0, speed: Int(max(1, min(4, d[2])))) }
        default: return nil
        }
    }

    /// 0-255 → the nearest 0-100 % that `brightnessByte` maps back to it.
    static func brightnessPercent(byte: UInt8) -> Int {
        (0...100).first { brightnessByte(percent: $0) >= byte } ?? 100
    }

    /// 0-100 % → the wire's 0-255, as Synapse does (floor(p / 100 * 255)).
    static func brightnessByte(percent: Int) -> UInt8 {
        UInt8(max(0, min(100, percent)) * 255 / 100)
    }

    /// Set DPI Stages (0x0B/0x04) data: [active, count] then per stage
    /// [id, x lo, x hi, y lo, y hi, 0, 0]. Little-endian, unlike the
    /// dongle protocol. Ids are 1-based, as the mouse reports them.
    static func dpiStagesData(active: Int, stages: [(x: Int, y: Int)]) -> [UInt8] {
        precondition(!stages.isEmpty && stages.count <= 5)
        var d: [UInt8] = [UInt8(max(1, min(stages.count, active))), UInt8(stages.count)]
        for (i, s) in stages.enumerated() {
            let x = UInt16(max(100, min(45000, s.x))), y = UInt16(max(100, min(45000, s.y)))
            d += [UInt8(i + 1),
                  UInt8(x & 0xFF), UInt8(x >> 8),
                  UInt8(y & 0xFF), UInt8(y >> 8), 0, 0]
        }
        return d
    }

    /// Reply data of Get DPI Stages (0x0B/0x84), same layout as the write.
    static func parseDPIStages(_ d: [UInt8]) -> DPIStagesRead? {
        guard d.count >= 2 else { return nil }
        let count = min(5, Int(d[1]))
        // Each stage is 7 bytes (id, x, y, 2 padding), but the mouse drops
        // the last stage's final padding byte: 5 stages arrive as 36 bytes,
        // not 37. Only id + x + y (5 bytes) are needed per stage.
        guard count > 0, d.count >= 2 + (count - 1) * 7 + 5 else { return nil }
        var out: [(index: Int, x: Int, y: Int)] = []
        for i in 0..<count {
            let o = 2 + i * 7
            out.append((Int(d[o]),
                        Int(d[o + 1]) | (Int(d[o + 2]) << 8),
                        Int(d[o + 3]) | (Int(d[o + 4]) << 8)))
        }
        return DPIStagesRead(active: Int(d[0]), stages: out)
    }
}

/// The vendor commands the app sends over both transports. `Service`
/// (dongle, HID feature reports) and `RazerBLE` (Bluetooth, GATT) each
/// implement them, so DeviceController writes lighting and DPI the same
/// way whichever link the mouse is on.
protocol VendorChannel: AnyObject {
    func writeEffect(_ effect: LightingEffect, storage: Razer.Storage) async throws
    func writeBrightness(percent: Int, storage: Razer.Storage) async throws
    func readDPIStages() async throws -> DPIStagesRead
    func writeDPIStages(active: Int, stages: [(x: Int, y: Int)]) async throws
}

extension Service: VendorChannel {
    func writeEffect(_ effect: LightingEffect, storage: Razer.Storage) async throws {
        try await setLightingEffect(effect, storage: storage, profile: .short)
    }
    func writeBrightness(percent: Int, storage: Razer.Storage) async throws {
        try await setBrightnessPercent(percent, storage: storage, profile: .short)
    }
    func readDPIStages() async throws -> DPIStagesRead {
        try await dpiStages(profile: .short)
    }
    func writeDPIStages(active: Int, stages: [(x: Int, y: Int)]) async throws {
        try await setDPIStages(active: active, stages: stages, profile: .short)
    }
}

// ─── Transport ────────────────────────────────────────────────────────
// Rides on the GATT connection GATTBattery already keeps while the mouse
// is on Bluetooth: GATTBattery discovers the Razer service, hands the two
// characteristics over with `attach`, and forwards every notification on
// 52401525 to `receive`. One command is in flight at a time; replies are
// matched by transaction id, and after a timeout the channel waits a
// moment before the next command so a late answer can't be read as the
// next reply's data.

@MainActor
final class RazerBLE: VendorChannel {
    /// Fired when the characteristics are ready, and with false when the
    /// link goes away. DeviceController uses it to push the active profile.
    var onReadyChange: ((Bool) -> Void)?
    private(set) var isReady = false

    private weak var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?

    private var tid: UInt8 = 0
    private var tail: Task<Void, Never>?

    /// The command waiting for its reply.
    private struct Pending {
        let tid: UInt8
        var length: Int?            // set once the "done" header arrived
        var data: [UInt8] = []
        let cont: CheckedContinuation<[UInt8], Error>
    }
    private var pending: Pending?

    /// Long enough for the mouse to wake from a radio nap; replies normally
    /// land in 30–90 ms.
    private let replyTimeout: TimeInterval = 1.5
    private let attempts = 2
    private let drainDelay: UInt64 = 300_000_000

    func attach(_ p: CBPeripheral, write: CBCharacteristic) {
        peripheral = p
        writeChar = write
        guard !isReady else { return }
        isReady = true
        Log.info(.gatt, "vendor channel ready (Razer service 52401523)")
        onReadyChange?(true)
    }

    /// A write to 52401524 was rejected (ATT error). Without this the
    /// command would only fail after the reply timeout.
    func writeFailed(_ error: Error) {
        Log.warn(.gatt, "vendor write failed: \(error.localizedDescription)")
        fail(DeviceError.failure)
    }

    func detach() {
        peripheral = nil
        writeChar = nil
        fail(DeviceError.notPresent)
        guard isReady else { return }
        isReady = false
        Log.info(.gatt, "vendor channel closed")
        onReadyChange?(false)
    }

    /// One notification from 52401525.
    func receive(_ bytes: [UInt8]) {
        guard var p = pending else { return }
        if let need = p.length {
            p.data += bytes.prefix(need - p.data.count)
            pending = p
            if p.data.count >= need { finish(.success(p.data)) }
            return
        }
        guard let h = RazerBLEFrame.parseHeader(bytes), h.tid == p.tid else { return }
        switch Razer.ResponseStatus(rawValue: h.status) {
        case .success:
            if h.length == 0 { finish(.success([])); return }
            p.length = h.length
            pending = p
        case .notSupported:
            finish(.failure(DeviceError.notSupported))
        case .new, .busy, .failure, .timeout, .none:
            // Over BLE status 3 (`.failure` in the HID enum) means "working
            // on it" and comes first for every command; the final status
            // follows. Anything else: wait for the timeout and retry.
            break
        }
    }

    // MARK: VendorChannel

    func writeEffect(_ effect: LightingEffect, storage: Razer.Storage) async throws {
        _ = try await send(cls: 0x10, id: 0x03, profile: RazerBLEFrame.profileByte(storage),
                           region: RazerBLEFrame.scrollWheel, data: RazerBLEFrame.effectData(effect))
    }

    func writeBrightness(percent: Int, storage: Razer.Storage) async throws {
        _ = try await send(cls: 0x10, id: 0x05, profile: RazerBLEFrame.profileByte(storage),
                           region: RazerBLEFrame.scrollWheel,
                           data: [RazerBLEFrame.brightnessByte(percent: percent)])
    }

    func readDPIStages() async throws -> DPIStagesRead {
        let d = try await send(cls: 0x0B, id: 0x84, profile: 1, region: 0, data: [])
        guard let r = RazerBLEFrame.parseDPIStages(d) else { throw DeviceError.failure }
        return r
    }

    func writeDPIStages(active: Int, stages: [(x: Int, y: Int)]) async throws {
        _ = try await send(cls: 0x0B, id: 0x04, profile: 1, region: 0,
                           data: RazerBLEFrame.dpiStagesData(active: active, stages: stages))
    }

    /// Stored lighting effect and brightness (0x10/0x83, 0x10/0x85).
    func readLighting() async throws -> (effect: LightingEffect, brightness: Int) {
        let e = try await send(cls: 0x10, id: 0x83, profile: 1, region: RazerBLEFrame.scrollWheel, data: [])
        let b = try await send(cls: 0x10, id: 0x85, profile: 1, region: RazerBLEFrame.scrollWheel, data: [])
        guard let effect = RazerBLEFrame.parseEffect(e), let byte = b.first else { throw DeviceError.failure }
        return (effect, RazerBLEFrame.brightnessPercent(byte: byte))
    }

    /// Serial number (01/83), e.g. "PM2616H30403795".
    func readSerial() async throws -> String {
        let d = try await send(cls: 0x01, id: 0x83, profile: 0, region: 0, data: [])
        let s = String(decoding: d.prefix { $0 != 0 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw DeviceError.failure }
        return s
    }

    // MARK: Sending

    /// Queue a command behind any in flight and return the reply data.
    func send(cls: UInt8, id: UInt8, profile: UInt8, region: UInt8, data: [UInt8]) async throws -> [UInt8] {
        let prev = tail
        let job = Task { @MainActor [weak self] () throws -> [UInt8] in
            await prev?.value
            guard let self else { throw DeviceError.notPresent }
            return try await self.perform(cls: cls, id: id, profile: profile, region: region, data: data)
        }
        tail = Task { _ = try? await job.value }
        // The job is unstructured, so pass the caller's cancellation on:
        // a cancelled auto-apply must not keep the radio busy.
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }

    private func perform(cls: UInt8, id: UInt8, profile: UInt8, region: UInt8, data: [UInt8]) async throws -> [UInt8] {
        var lastError: Error = DeviceError.noResponse
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            if attempt > 0 {
                // Let a late reply to the timed-out attempt arrive while
                // nothing is pending, so it is dropped.
                try await Task.sleep(nanoseconds: drainDelay)
            }
            guard let p = peripheral, p.state == .connected, let w = writeChar else {
                throw DeviceError.notPresent
            }
            tid = tid % 31 + 1
            let t = tid
            let header = RazerBLEFrame.header(tid: t, cls: cls, id: id, profile: profile,
                                              region: region, dataCount: data.count)
            do {
                return try await withTaskCancellationHandler {
                  try await withCheckedThrowingContinuation { cont in
                    pending = Pending(tid: t, cont: cont)
                    p.writeValue(Data(header), for: w, type: .withResponse)
                    var off = 0
                    while off < data.count {
                        let end = min(off + RazerBLEFrame.chunk, data.count)
                        p.writeValue(Data(data[off..<end]), for: w, type: .withResponse)
                        off = end
                    }
                    let timeout = replyTimeout
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        guard let self, self.pending?.tid == t else { return }
                        self.finish(.failure(DeviceError.noResponse))
                    }
                  }
                } onCancel: {
                    Task { @MainActor [weak self] in
                        guard let self, self.pending?.tid == t else { return }
                        self.finish(.failure(CancellationError()))
                    }
                }
            } catch DeviceError.noResponse {
                lastError = DeviceError.noResponse
                Log.debug(.gatt, "vendor 0x\(String(cls, radix: 16))/0x\(String(id, radix: 16)) no reply (attempt \(attempt + 1))")
                continue
            }
        }
        // Same drain before the next queued command.
        try? await Task.sleep(nanoseconds: drainDelay)
        throw lastError
    }

    private func finish(_ r: Result<[UInt8], Error>) {
        guard let p = pending else { return }
        pending = nil
        p.cont.resume(with: r)
    }

    private func fail(_ e: Error) { finish(.failure(e)) }
}
