import Foundation
@preconcurrency import CoreBluetooth

/// The app's Bluetooth LE connection to the mouse. It reads battery via
/// the standard GATT Battery Service (0x180F / characteristic 0x2A19),
/// firmware and serial from the Device Information Service, and hands the
/// Razer vendor service (52401523) to `RazerBLE` for lighting and DPI.
///
/// Battery: the standard Battery Service This is Apple's own path for
/// rendering the Bluetooth battery pill in System Settings for HID
/// accessories — it works on any Mac where the BT stack advertises the
/// service, regardless of whether macOS's HID driver bothered to
/// republish the value into IORegistry.
///
/// The four IORegistry / IOPowerSources strategies in `BluetoothBattery`
/// depend on Apple's HID driver copying the GATT value into the OS-level
/// power-source subsystem. On some macOS builds that copy never happens,
/// or gets stripped by newer driver revisions — the mouse pairs, works
/// fine as a HID device, but battery-level look-ups return nothing.
///
/// This class opens the mouse directly through CoreBluetooth, discovers
/// the services above, subscribes to Battery Level and the Razer notify
/// characteristic, and calls `onBattery` on the main actor whenever a
/// fresh value lands. Requires `NSBluetoothAlwaysUsageDescription` in Info.plist — macOS
/// prompts for Bluetooth permission on first use.
@MainActor
final class GATTBattery: NSObject {
    /// Fired with 0-100 whenever the peripheral pushes a fresh reading.
    var onBattery: ((Int) -> Void)?
    /// Fired with the Firmware Revision String from the standard Device
    /// Information Service. Populated once per successful discovery —
    /// value is stable across sessions so no need to re-read.
    var onFirmware: ((String) -> Void)?
    /// Fired with the Serial Number String from the DIS. Same one-shot
    /// semantics as `onFirmware`.
    var onSerial: ((String) -> Void)?

    private let batteryService = CBUUID(string: "180F")
    private let batteryLevel   = CBUUID(string: "2A19")
    /// Device Information Service — standard BLE service that exposes
    /// firmware version, serial number, manufacturer etc as read-only
    /// characteristics. Over the dongle the vendor protocol supplies
    /// them; over BT this and `RazerBLE.readSerial` do.
    private let deviceInfoService = CBUUID(string: "180A")
    private let firmwareRevision  = CBUUID(string: "2A26")
    private let serialNumber      = CBUUID(string: "2A25")

    private var manager: CBCentralManager!
    private var peripheral: CBPeripheral?

    /// Razer vendor channel on the same connection. Set by DeviceController;
    /// gets the Razer service's characteristics and its notifications.
    var vendor: RazerBLE?

    /// Reconnect attempt count for exponential backoff on didDisconnect.
    /// Reset on any successful discovery or on radio poweredOn transition.
    fileprivate var reconnectAttempts: Int = 0
    /// The most recent in-flight reconnect Task. Cancelled before each new
    /// disconnect fires so a burst of disconnect events doesn't queue up
    /// several sleeping Tasks that all wake and call `manager.connect(...)`
    /// at once — the backoff formula is only meaningful if there's a single
    /// pending attempt at a time. Also cancelled on successful `didConnect`.
    fileprivate var reconnectTask: Task<Void, Never>? = nil

    /// When the current BLE connection came up, and whether a battery
    /// reading has been delivered on it yet. The mouse's first 2A19 value
    /// after connecting is always a placeholder 100; the real level follows
    /// 0.7–2 s later (seen in every connect in the logs). Showing the
    /// placeholder made the menu bar read 100% → 86% on every connect.
    fileprivate var connectedAt: Date? = nil
    fileprivate var deliveredSinceConnect = false
    fileprivate var heldPlaceholder: Task<Void, Never>? = nil
    private static let placeholderWindow: TimeInterval = 3

    override init() {
        super.init()
        // queue: nil → delegate callbacks arrive on main. We still stamp
        // each callback body with @MainActor so the compiler tracks it.
        manager = CBCentralManager(delegate: self, queue: nil)
    }

    /// Drop the connection and stop all reconnect / scan activity. Called
    /// when the mouse leaves Bluetooth, so the BLE radio isn't woken every
    /// 30 s while the mouse is on the dongle or switched off.
    func stop() {
        reconnectTask?.cancel(); reconnectTask = nil
        reconnectAttempts = 0
        heldPlaceholder?.cancel(); heldPlaceholder = nil
        if isScanning { manager.stopScan(); isScanning = false }
        scanGeneration &+= 1
        stopped = true
        if let p = peripheral { manager.cancelPeripheralConnection(p) }
        peripheral = nil
        vendor?.detach()
    }
    /// True while the mouse is not on Bluetooth: set by `stop()`, cleared by
    /// the next `refresh()`. Starts true so launching on the dongle doesn't
    /// scan; DeviceController calls `refresh()` when Bluetooth is in use.
    fileprivate var stopped = true

    /// Kick off a refresh. Fast path first (`retrieveConnectedPeripherals`)
    /// so we don't hit the radio when the mouse's Battery Service is
    /// already live; if that misses we fall through to an active scan.
    /// A HID-over-BLE device won't always show up as GATT-connected even
    /// though it's paired at the HID profile level, so the scan path
    /// tends to be the one that actually delivers on this mouse.
    func refresh() {
        // Cleared before the state guard: a refresh at launch over Bluetooth
        // arrives before poweredOn, and that callback must then follow up.
        stopped = false
        let s = manager.state
        Log.info(.gatt, "refresh: state=\(stateName(s))")
        guard s == .poweredOn else { return }
        // If we already have a live peripheral with the characteristic
        // subscribed, do nothing — notifications will push new values.
        if let p = peripheral, p.state == .connected {
            // Connected but the Razer channel never came up (discovery or
            // subscription failed): try that part again.
            if let v = vendor, !v.isReady {
                Log.info(.gatt, "refresh: connected without vendor channel — rediscovering")
                p.discoverServices([RazerBLEFrame.service])
            }
            return
        }
        connectBasilisk()
        if peripheral == nil { startScan() }
    }

    /// Explicit re-read of the battery-level characteristic on the
    /// connected peripheral. Subscribe stays live across radio sleep, but
    /// some firmwares stop pushing after a nap — an explicit read
    /// guarantees UI freshness. Called from the DeviceController pump so
    /// all periodic reads live in one place. No-op when no peripheral is
    /// connected (the pump also triggers `refresh()` in that case).
    func rereadBatteryLevel() {
        guard manager.state == .poweredOn,
              let p = peripheral, p.state == .connected,
              let services = p.services else { return }
        for svc in services where svc.uuid == batteryService {
            for c in (svc.characteristics ?? []) where c.uuid == batteryLevel {
                p.readValue(for: c)
            }
        }
    }

    /// Actively scan for any advertiser broadcasting the Battery Service
    /// or a name matching this mouse. `scanForPeripherals(withServices:)`
    /// with `nil` catches devices that don't advertise the service in
    /// their scan response — we filter by name in `didDiscover`. Stopped
    /// after `scanDuration` seconds to keep the radio quiet.
    private func startScan() {
        guard !isScanning else { return }
        isScanning = true
        // nil service list = scan-everything; the mouse might not include
        // the Battery Service UUID in its BLE advertisement even though
        // the service is exposed post-connect. Filtering by name in the
        // callback is safer than pre-filtering by service UUID here.
        manager.scanForPeripherals(withServices: nil, options: nil)
        Log.info(.gatt, "started scan (name-filter, no service pre-filter)")
        scanGeneration &+= 1
        let generation = scanGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.scanDuration * 1_000_000_000))
            // A later scan owns `isScanning` now; let its own timer end it.
            guard let self, self.isScanning, self.scanGeneration == generation else { return }
            self.manager.stopScan()
            self.isScanning = false
            Log.info(.gatt, "scan window expired")
        }
    }

    private var isScanning = false
    private var scanGeneration = 0
    private static let scanDuration: TimeInterval = 12

    private func stateName(_ s: CBManagerState) -> String {
        switch s {
        case .unknown:      return "unknown"
        case .resetting:    return "resetting"
        case .unsupported:  return "unsupported"
        case .unauthorized: return "unauthorized (Info.plist / TCC?)"
        case .poweredOff:   return "poweredOff"
        case .poweredOn:    return "poweredOn"
        @unknown default:   return "?"
        }
    }

    // MARK: - Discovery

    private func connectBasilisk() {
        // Ask macOS for connected peripherals. Try three service UUIDs
        // in order — a HOGP mouse might not advertise Battery Service in
        // its scan-response even though it exposes the service post-
        // connect, and macOS's retrieveConnectedPeripherals only returns
        // peripherals whose advertisement matched one of the UUIDs.
        //   0x180F — Battery Service (what we ultimately want)
        //   0x1812 — Human Interface Device (mouse's primary profile)
        //   0x1800 — Generic Access (advertised by nearly all BLE devices)
        let probeServices: [CBUUID] = [
            batteryService,
            CBUUID(string: "1812"),
            CBUUID(string: "1800"),
        ]
        var found: CBPeripheral? = nil
        for svc in probeServices {
            let candidates = manager.retrieveConnectedPeripherals(withServices: [svc])
            // Trace-level: dumps every service probe's candidate list.
            // Useful when the mouse isn't being found on a specific Mac,
            // noise otherwise. Debug-only.
            Log.debug(.gatt, "retrieveConnectedPeripherals(\(svc.uuidString)) returned \(candidates.count) candidate(s)")
            for p in candidates {
                Log.debug(.gatt, "  · name=\"\(p.name ?? "?")\" id=\(p.identifier.uuidString) state=\(peripheralStateName(p.state))")
            }
            if let m = candidates.first(where: { p in
                Razer.matchesProductName(p.name ?? "")
            }) {
                found = m
                break
            }
        }
        guard let p = found else {
            Log.debug(.gatt, "no connected candidate matched — falling back to scan")
            return
        }
        Log.info(.gatt, "matched \"\(p.name ?? "?")\" state=\(peripheralStateName(p.state))")
        peripheral = p
        p.delegate = self
        if p.state == .connected {
            p.discoverServices([batteryService, deviceInfoService, RazerBLEFrame.service])
        } else {
            manager.connect(p, options: nil)
        }
    }

    private func peripheralStateName(_ s: CBPeripheralState) -> String {
        switch s {
        case .disconnected:  return "disconnected"
        case .connecting:    return "connecting"
        case .connected:     return "connected"
        case .disconnecting: return "disconnecting"
        @unknown default:    return "?"
        }
    }

}

extension GATTBattery: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor [weak self] in
            guard let self else { return }
            // BT stack state changes are frequent noise (unauthorized →
            // resetting → poweredOn is common at launch). Debug-only.
            Log.debug(.gatt, "centralManagerDidUpdateState: \(self.stateName(state))")
            if state == .poweredOn {
                self.reconnectAttempts = 0
                // Only when the mouse is on Bluetooth; on the dongle the
                // radio stays quiet until DeviceController asks.
                if !self.stopped { self.refresh() }
            } else {
                // Radio went away (airplane mode, powered off, resetting…).
                // Stop the scan and drop the peripheral so the next
                // poweredOn transition can re-discover cleanly; otherwise
                // `isScanning` stays true and `refresh()` skips forever.
                if self.isScanning { self.manager.stopScan(); self.isScanning = false }
                self.peripheral = nil
                self.vendor?.detach()
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any],
                                    rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        Task { @MainActor [weak self] in
            guard let self, !self.stopped else { return }
            guard Razer.matchesProductName(name) else { return }
            Log.info(.gatt, "scan discovered \"\(name)\" rssi=\(RSSI)")
            self.manager.stopScan()
            self.isScanning = false
            self.peripheral = peripheral
            peripheral.delegate = self
            self.manager.connect(peripheral, options: nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let name = peripheral.name ?? "?"
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.stopped { self.manager.cancelPeripheralConnection(peripheral); return }
            Log.info(.gatt, "didConnect: \(name)")
            self.reconnectAttempts = 0
            self.connectedAt = Date()
            self.deliveredSinceConnect = false
            self.heldPlaceholder?.cancel()
            self.heldPlaceholder = nil
            // A pending reconnect Task from an earlier disconnect is now
            // moot — the peripheral is connected. Cancel it so its
            // scheduled `manager.connect(...)` doesn't fire on top of a
            // live connection.
            self.reconnectTask?.cancel()
            self.reconnectTask = nil
            // Kick discovery for battery AND device info in one call — the
            // scan path did battery only, and DIS (firmware/serial) would
            // then never populate over BT without a follow-up refresh.
            peripheral.discoverServices([self.batteryService, self.deviceInfoService, RazerBLEFrame.service])
            // The 120 s safety-net re-read is driven by the
            // DeviceController pump — see `rereadBatteryLevel()`.
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        let name = peripheral.name ?? "?"
        let errMsg = error.map { "\($0)" }
        Task { @MainActor [weak self] in
            guard let self else { return }
            Log.info(.gatt, "didDisconnect: \(name)\(errMsg.map { " — \($0)" } ?? "")")
            self.vendor?.detach()
            if self.stopped { return }
            // BT stack sometimes drops the peripheral during radio nap.
            // Reconnect with exponential backoff so an out-of-range or
            // unpaired mouse doesn't produce infinite reconnect churn on
            // the BT radio (each failed attempt wakes it briefly).
            // Attempts reset to zero on a successful poweredOn/refresh.
            //
            // Cancel any prior in-flight reconnect Task first — several
            // rapid disconnects would otherwise each spawn their own
            // sleeping Task and all wake to call `manager.connect(...)`
            // simultaneously, undermining the backoff.
            self.reconnectTask?.cancel()
            let attempt = self.reconnectAttempts
            self.reconnectAttempts = min(attempt + 1, 6)
            let delayNs: UInt64 = UInt64(min(30_000, 500 * (1 << min(6, attempt)))) * 1_000_000
            self.reconnectTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delayNs)
                if Task.isCancelled { return }
                guard let self, self.manager.state == .poweredOn else { return }
                self.manager.connect(peripheral, options: nil)
            }
        }
    }
}

extension GATTBattery: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let svcUUIDs = (peripheral.services ?? []).map { $0.uuid.uuidString }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Discovery detail — useful when the mouse doesn't expose
            // the expected 180F service on a specific Mac, noise
            // otherwise. Debug-only.
            Log.debug(.gatt, "didDiscoverServices: \(svcUUIDs)")
            for s in (peripheral.services ?? []) {
                if s.uuid == self.batteryService {
                    peripheral.discoverCharacteristics([self.batteryLevel], for: s)
                } else if s.uuid == RazerBLEFrame.service {
                    peripheral.discoverCharacteristics(
                        [RazerBLEFrame.write, RazerBLEFrame.notify], for: s)
                } else if s.uuid == self.deviceInfoService {
                    // Firmware + serial live under the standard Device
                    // Information Service on well-behaved BLE devices.
                    // Nothing forces the mouse to expose them, but if it
                    // does we surface them on the Device pane.
                    peripheral.discoverCharacteristics(
                        [self.firmwareRevision, self.serialNumber], for: s)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        let charUUIDs = (service.characteristics ?? []).map { $0.uuid.uuidString }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Same reasoning as didDiscoverServices — trace-level.
            Log.debug(.gatt, "didDiscoverCharacteristicsFor \(service.uuid.uuidString): \(charUUIDs)")
            for c in (service.characteristics ?? []) {
                if c.uuid == self.batteryLevel {
                    peripheral.readValue(for: c)
                    peripheral.setNotifyValue(true, for: c)
                } else if c.uuid == RazerBLEFrame.notify {
                    // Subscribed first; the channel opens once the
                    // subscription is confirmed (didUpdateNotificationState).
                    peripheral.setNotifyValue(true, for: c)
                } else if c.uuid == self.firmwareRevision
                       || c.uuid == self.serialNumber {
                    // One-shot read; these strings don't change at runtime.
                    peripheral.readValue(for: c)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard characteristic.uuid == RazerBLEFrame.notify else { return }
        let on = characteristic.isNotifying
        let errMsg = error.map { "\($0)" }
        let write = characteristic.service?.characteristics?.first { $0.uuid == RazerBLEFrame.write }
        Task { @MainActor [weak self] in
            guard let self, !self.stopped else { return }
            guard on, let write else {
                Log.warn(.gatt, "Razer notify subscription off: \(errMsg ?? (on ? "write characteristic missing" : "unsubscribed"))")
                // Without notifications every command would time out.
                self.vendor?.detach()
                return
            }
            self.vendor?.attach(peripheral, write: write)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard characteristic.uuid == RazerBLEFrame.write, let error else { return }
        Task { @MainActor [weak self] in
            self?.vendor?.writeFailed(error)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        // Extract on nonisolated context (Data is Sendable) then hop.
        let value: Data? = characteristic.value
        let uuid = characteristic.uuid
        Task { @MainActor [weak self] in
            guard let self, let data = value, !data.isEmpty else { return }
            if uuid == RazerBLEFrame.notify {
                self.vendor?.receive([UInt8](data))
                return
            }
            if uuid == self.batteryLevel {
                let pct = Int(data[0])
                // Raw pre-smoothing reading. The smoothed value lands
                // via DeviceController's `battery: X → Y` info line so
                // the raw one is trace-level noise otherwise.
                Log.debug(.gatt, "didUpdateValueFor \(uuid.uuidString): raw=\(pct)")
                guard pct >= 0, pct <= 100 else { return }
                self.deliverBattery(pct)
            } else if uuid == self.firmwareRevision {
                if let s = String(data: data, encoding: .utf8) {
                    Log.info(.gatt, "firmware revision: \"\(s)\"")
                    self.onFirmware?(s.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            } else if uuid == self.serialNumber {
                if let s = String(data: data, encoding: .utf8) {
                    Log.info(.gatt, "serial number: \"\(s)\"")
                    self.onSerial?(s.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        }
    }
}

extension GATTBattery {
    /// Forwards a battery reading, holding back the placeholder 100 the
    /// mouse sends right after connecting. If no other value arrives
    /// within `placeholderWindow`, the 100 is taken as real (fresh battery).
    fileprivate func deliverBattery(_ pct: Int) {
        let fresh = connectedAt.map { Date().timeIntervalSince($0) < Self.placeholderWindow } ?? false
        if pct == 100, fresh, !deliveredSinceConnect {
            Log.debug(.gatt, "battery: holding post-connect 100% until a second reading")
            heldPlaceholder?.cancel()
            heldPlaceholder = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.placeholderWindow * 1_000_000_000))
                guard let self, !Task.isCancelled, !self.deliveredSinceConnect else { return }
                self.deliveredSinceConnect = true
                self.onBattery?(100)
            }
            return
        }
        heldPlaceholder?.cancel()
        heldPlaceholder = nil
        deliveredSinceConnect = true
        onBattery?(pct)
    }
}
