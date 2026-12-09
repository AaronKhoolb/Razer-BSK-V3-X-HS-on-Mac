import Foundation
import Combine
import AppKit

// ─── DeviceController ────────────────────────────────────────────────
// The orchestrator. Owns transport + monitors + published status. All
// side-effectful HID work goes through here so the UI layer stays passive.

@MainActor
final class DeviceController: ObservableObject {
    let status = Status()

    private let device: Device
    private let service: Service
    private let hotplug: Hotplug
    private let input: InputActivity
    /// CoreBluetooth GATT Battery Service reader — Strategy 0, before the
    /// IORegistry/IOPowerSources fallbacks. macOS's HID stack doesn't
    /// always copy the mouse's GATT battery value into IORegistry, and
    /// on this specific Mac none of the four registry paths work.
    /// Reading GATT directly is what Apple's System Settings itself does.
    private let gattBattery: GATTBattery
    /// Razer vendor protocol over Bluetooth (Synapse's rzDevice30). Rides
    /// on GATTBattery's connection; lighting and DPI go through it on BT.
    private let ble: RazerBLE
    /// Watches focused-app changes so we can auto-switch profiles when
    /// the user opens one that's bound to a specific profile.
    private let appSwitchWatcher: AppSwitchWatcher

    private var awakeDecayTask: Task<Void, Never>?
    private var probeInFlight = false
    /// Latch so a stream of skipped probes only prints one line, not one
    /// per input event during a long in-flight probe. Cleared when the
    /// next probe actually runs.
    private var probeSkipLogged = false
    private var lastActivity: Date = .distantPast
    private var lastBatteryReadAt: Date = .distantPast
    private let batteryTTL: TimeInterval = 45
    /// When the most recent probe threw. Used to space opportunistic probes
    /// so a stream of input events during an unreachable window doesn't
    /// stack retries (each of which fails after several hundred ms).
    private var lastProbeFailedAt: Date = .distantPast
    private let probeFailureCooldown: TimeInterval = 10
    /// Same idea as `lastProbeFailedAt`, but for `reconcileActiveStage`.
    /// A mouse in "half-sleep" (HID input still arrives, but the Razer
    /// vendor endpoint has gone quiet) makes every dpiStagesRead time
    /// out after 20 × ~120 ms of noResponse. Without a cooldown, the
    /// input-activity and pump paths would keep firing reconciles every
    /// 0.7 s / 1.5 s and burning ~2–3 s of HID traffic each time. Once
    /// a reconcile fails we back off for `reconcileFailureCooldown`
    /// before letting either path retry; a genuinely-awake mouse
    /// bounces out of this within one probe cycle because InputActivity
    /// re-arms status.awake and the next successful battery probe
    /// resets the timestamp.
    private var lastReconcileFailedAt: Date = .distantPast
    private let reconcileFailureCooldown: TimeInterval = 30
    /// If the user's input arrived within this window, we treat the mouse
    /// as definitively awake even if a background probe times out. Feature-
    /// report exchange competes with the mouse's active HID input traffic
    /// on the same radio, so short-profile probes commonly time out during
    /// bursts of movement — flipping `awake=false` there is what makes the
    /// tray icon flicker between states while the user is actually using
    /// the mouse.
    private let recentInputGrace: TimeInterval = 6
    /// Cadence for reconciling the active DPI stage against hardware — picks
    /// up firmware-driven changes made by the physical DPI cycle button on
    /// the mouse itself, which we have no other way to observe.
    private var lastStageReadAt: Date = .distantPast
    /// Faster ceiling used only when input activity taps `markAlive()`.
    /// The reconcile timer alone gates on `stageReconcileTTL` (1.5 s) and
    /// requires the panel to be visible; during gaming with the panel
    /// closed the physical DPI-cycle button would otherwise take up to
    /// pumpBackgroundInterval (5 s) to surface, which kills the "instant
    /// HUD" feel. Piggybacking on input events keeps polling at zero
    /// while the mouse is idle and drops to ~0.7 s while it's in use.
    private let activityStageReconcileTTL: TimeInterval = 0.7
    /// One-in-flight guard for `reconcileActiveStage`. Foreground fast-poll
    /// (1.5 s) and input-activity taps can both queue reconciles, and the
    /// Device queue serializes them — so without this flag, a mouse that's
    /// slow to answer builds a growing backlog of stale reads that all
    /// arrive back at once and repeatedly hammer the mouse.
    private var reconcileInFlight = false

    /// The current debounced-auto-apply task. Kept on the controller (not the
    /// view) so it can be cancelled from device-lifecycle callbacks — e.g.
    /// we cancel it the moment the dongle goes away, so we don't try to
    /// finish writing to a mouse that's no longer there.
    ///
    /// Always start it through `runAutoApply`, which clears the slot when the
    /// task finishes. `syncFromHardware` and the probe's binding sync read
    /// `autoApplyTask == nil` as "no user edit pending"; a finished task left
    /// in the slot used to block both for the rest of the session.
    private(set) var autoApplyTask: Task<Void, Never>? = nil
    private var autoApplyGeneration = 0
    private var started = false

    /// Drop every queued vendor write: the debounced apply and both
    /// lighting tasks. Used on profile switch, transport loss and sleep.
    private func cancelPendingWrites() {
        autoApplyTask?.cancel();     autoApplyTask = nil
        lightingRAMTask?.cancel();   lightingRAMTask = nil
        lightingFlashTask?.cancel(); lightingFlashTask = nil
        // `pendingApply` is kept: after a noResponse it is the only copy of
        // an edit the footer already called "Saved" (disk still has the old
        // values), so sleep or a transport round trip must not drop it. The
        // wake retry checks its profile ID itself.
    }

    /// Where lighting and DPI writes go: the dongle's HID protocol, or the
    /// Bluetooth GATT channel once it is up. nil = no way to reach the mouse.
    private var vendor: VendorChannel? {
        switch status.connection {
        case .dongle:    return service
        case .bluetooth: return ble.isReady ? ble : nil
        case .none:      return nil
        }
    }

    /// Replace the pending apply with `body`. The slot empties itself when
    /// `body` returns, unless a newer apply has taken it over by then.
    func runAutoApply(_ body: @escaping @MainActor () async -> Void) {
        autoApplyTask?.cancel()
        autoApplyGeneration &+= 1
        let generation = autoApplyGeneration
        autoApplyTask = Task { [weak self] in
            await body()
            guard let self, self.autoApplyGeneration == generation else { return }
            self.autoApplyTask = nil
        }
    }

    /// Interactive lighting task — writes to `.ram` on the mouse so the LED
    /// updates instantly without touching onboard flash. Rebuilt on every
    /// mid-drag change; cancelled on hotplug or when the flash-commit path
    /// takes over.
    var lightingRAMTask: Task<Void, Never>? = nil

    /// Delayed onboard-flash commit for the current lighting state. Fires
    /// ~500 ms after the last mid-drag edit. Cancelled and re-armed on every
    /// mid-drag change so a long slow drag results in exactly one flash
    /// write per drag session.
    var lightingFlashTask: Task<Void, Never>? = nil

    /// Last lighting state actually shipped to `.ram`. Used to dedupe
    /// no-op RAM writes during a rapid ColorPicker drag — sending the same
    /// effect frame twice restarts the mouse's effect timer.
    private var lastRAMLighting: LightingSettings? = nil

    /// True while `apply()` is actively running (between HID writes). Guards
    /// background reconcile paths from stomping on state we're about to
    /// overwrite anyway — e.g. `reconcileActiveStage` reading the mouse's
    /// pre-apply DPI stage and writing it back to disk while apply is still
    /// committing new stages.
    private var applyInFlight = false

    /// Untracked hotplug-probe Task. Stored so `.none` / `.bluetooth`
    /// transitions can cancel it — otherwise a rapid dongle→away→back cycle
    /// (Parallels / VMware claiming the device) leaves probes running
    /// against a state the controller has already cleaned up.
    private var hotplugProbeTask: Task<Void, Never>? = nil

    // ─── Unified periodic pump ───────────────────────────────────────
    // One Task does all periodic work: the dongle keep-alive, the BT
    // battery re-read, the DPI-stage reconcile while the settings panel
    // is visible, and the explicit GATT battery re-read.
    //
    // Cadence flips with panel visibility (see `pumpInterval`): fast
    // while the user is watching the panel and a vendor channel is up,
    // background otherwise. Per-work-item TTLs
    // (`dongleKeepaliveTTL`, `btBatteryPollTTL`, `stageReconcileTTL`,
    // `gattRereadTTL`) decide what actually runs inside a given tick —
    // most ticks are no-ops, matching what the old separate timers did
    // in aggregate.
    //
    // Calling `startPump()` re-cancels any in-flight sleep, so cadence
    // changes (panel toggle, hotplug, wake-from-sleep) take effect on
    // the very next tick instead of waiting out a stale interval.
    private var pumpTask: Task<Void, Never>? = nil
    private var lastDonglePollAt: Date = .distantPast
    private var lastBTBatteryPollAt: Date = .distantPast
    /// Last time we asked GATT to re-read the battery-level characteristic
    /// on an already-connected peripheral. Separate from `lastBTBatteryPollAt`
    /// because IORegistry polling (30 s) and GATT explicit re-read (120 s)
    /// are complementary — one goes through Apple's cached HID stack, the
    /// other kicks the mouse directly. GATT push handles most updates on
    /// its own; the 120 s tick is only a safety net for firmwares that
    /// stop pushing after a radio nap.
    private var lastGATTReadAt: Date = .distantPast
    private let pumpForegroundInterval: TimeInterval = 1.5
    /// 5 s (was 15 s) so disconnect / sleep transitions surface faster
    /// in the tray UI. Reads as ~3× more radio wakes while the mouse
    /// is idle-awake, which is a small AA hit but well under 10% of
    /// battery lifetime by design. A truly asleep or unplugged mouse
    /// doesn't respond at all, so the poll is a no-op there.
    private let pumpBackgroundInterval: TimeInterval = 5
    private let dongleKeepaliveTTL: TimeInterval = 5
    private let stageReconcileTTL: TimeInterval = 1.5
    private let btBatteryPollTTL: TimeInterval = 30
    private let gattRereadTTL: TimeInterval = 120

    /// Foreground/background split — see `pumpInterval`. The pump uses
    /// this to decide cadence; PanelController tells us via
    /// `setPanelVisible`.
    private var panelVisible = false

    /// Last state we successfully pushed to the mouse. `apply()` skips any
    /// field that matches this snapshot so an unrelated slider tweak doesn't
    /// re-write DPI stages, poll rate, and idle time on every debounced fire.
    /// Cleared on hotplug so a reconnected mouse gets a fresh full apply.
    private var lastApplied: AppSettings? = nil

    /// Combine subscriptions owned by the controller — currently the
    /// SettingsStore activeID watcher that drives profile switches.
    private var cancellables = Set<AnyCancellable>()

    /// How long after the last input event we treat the mouse as "asleep"
    /// in the UI. Matched to the mouse's own onboard idle-sleep setting
    /// (plus a small buffer for the transition) so the tray icon dimming
    /// coincides with the mouse's actual radio power-down.
    ///
    /// Was a flat 8 s when pollTimer probed every 3 s (probes kept
    /// `lastActivity` fresh and this window never expired in practice).
    /// After the energy pass killed the polling, the tray started dimming
    /// after 8 s of no motion even though the mouse's own idle timer is
    /// several minutes — this reads the user's chosen idle-minutes
    /// setting so we stay in sync with what the hardware is doing.
    private var awakeTimeout: TimeInterval {
        let minutes = max(1, status.settings.idleMinutes)
        return TimeInterval(minutes * 60 + 30)
    }

    init() {
        device  = Device()
        service = Service(device: device)
        hotplug = Hotplug()
        input   = InputActivity()
        gattBattery = GATTBattery()
        ble = RazerBLE()
        gattBattery.vendor = ble
        appSwitchWatcher = AppSwitchWatcher(
            excludeBundleID: Bundle.main.bundleIdentifier
        )
    }

    // MARK: - Public

    /// Wires the monitors and observers once; the notification observers
    /// below are never removed, so a second call would register duplicates.
    func start() {
        guard !started else { return }
        started = true
        wireHotplug()
        wireInput()
        wireSleepWake()
        wireLightsOff()
        startPump()
        // GATT feeds smoothed battery over Bluetooth only. On the dongle
        // the vendor-protocol read is authoritative, and GATT is stopped
        // whenever the connection leaves Bluetooth.
        ble.onReadyChange = { [weak self] ready in
            guard let self, ready, self.status.connection == .bluetooth else { return }
            // RAM state (switch-off, low-battery dim) may have reset with
            // the link; re-evaluate it from scratch.
            self.lastRAMLighting = nil
            self.lightsHeldOff = false
            self.lastDimmedBrightness = nil
            Task { await self.readBluetoothSerial() }
            if self.btNeedsFullPush {
                // Same rule as the dongle: the Mac's profile wins. But read
                // what the mouse already holds first, so waking from sleep
                // (seen as a disconnect + reconnect) only writes what differs
                // instead of rewriting lighting and DPI to flash every time.
                self.btNeedsFullPush = false
                Task { await self.seedLastAppliedFromMouse()
                       self.applyActiveProfile(reason: "bluetooth vendor channel ready") }
            } else {
                // A reattach after a radio nap: onboard values are still
                // ours, so only re-check the stage and the LED state.
                Task { await self.reconcileActiveStage() }
                self.updateLightsOff()
                if let pct = self.status.battery { self.seedLowBatteryWatcher(pct: pct) }
            }
        }
        gattBattery.onBattery = { [weak self] pct in
            guard let self, self.status.connection == .bluetooth else { return }
            self.setSmoothedBattery(pct)
        }
        // Firmware / serial from GATT's Device Information Service, when
        // the mouse exposes them. Bluetooth only; the dongle's vendor
        // reads own these fields there.
        gattBattery.onFirmware = { [weak self] fw in
            guard let self else { return }
            guard self.status.connection == .bluetooth else { return }
            if self.status.firmware == nil { self.status.firmware = fw }
        }
        gattBattery.onSerial = { [weak self] sn in
            guard let self else { return }
            guard self.status.connection == .bluetooth else { return }
            if self.status.serial == nil { self.status.serial = sn }
        }
        // Push persisted button map to CGEventTap on launch. Runs over any
        // transport (BT included) — the tap is OS-level, not HID-level.
        let current = SettingsStore.shared.current
        // Buttons + scroll in one call so the event tap is built once rather
        // than torn down and rebuilt between the two. Scroll is transport-
        // agnostic like the button map — its input comes from the same OS
        // event tap ButtonMap owns.
        ButtonMap.shared.applyProfile(buttons: current.buttons, scroll: current.scroll)
        // Wire sensitivity-cycle actions so buttons mapped to
        // "Cycle DPI stage" can reach the mouse via us.
        ButtonMap.shared.onSensitivity = { [weak self] action in
            guard let self else { return }
            Task { @MainActor [weak self] in await self?.cycleStage(action) }
        }
        status.connection = hotplug.kind
        status.present = hotplug.present
        // Kick off transport-appropriate one-shot reads on launch. wireHotplug
        // handles later transitions — this handles the initial state, since
        // the hotplug callback doesn't fire for an already-connected device.
        // The pump (started above) then takes over for the recurring reads.
        switch status.connection {
        case .dongle:
            Task { [weak self] in
                guard let self else { return }
                await self.probe(profile: .short)
                // Push disk state to mouse RAM once probe confirms the mouse
                // is awake. If the previous session left RAM in a non-default
                // state (e.g., a low-battery LED dim that never got cleared
                // before quit), apply() with `lastApplied == nil` treats
                // every field as dirty and re-ships it fresh. When the mouse
                // is asleep the applyActiveProfile HID writes would just
                // noResponse-timeout — defer via `needsInitialApply` so
                // markAlive() can retry on the next wake.
                if self.status.awake {
                    self.applyActiveProfile(reason: "initial launch")
                } else {
                    Log.info("initial launch: mouse asleep — deferring apply until wake")
                    self.needsInitialApply = true
                }
            }
        case .bluetooth:
            // The Razer GATT channel's first ready event pushes the profile.
            btNeedsFullPush = true
            pollBluetoothBattery()
            lastBTBatteryPollAt = Date()
            gattBattery.refresh()
        case .none:      break
        }

        // Profile switching. Store stays a pure data layer — the controller
        // owns the side-effects (HID push, button-map, scroll-transformer,
        // low-battery latch reset). Filtered to activeID transitions so a
        // slider edit inside a profile (which also publishes `$file`)
        // doesn't get treated as a switch. `dropFirst` skips the initial
        // value at subscription time so launch doesn't fire a spurious
        // apply on top of the sync-from-hardware path.
        SettingsStore.shared.$file
            .map(\.activeID)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applyActiveProfile(reason: "profile switch")
                }
            }
            .store(in: &cancellables)

        // Auto-switch: when the frontmost app changes, look up whether any
        // profile lists that bundle ID in its `triggerBundleIDs`. If yes,
        // activate that profile. If not, fall back to the user's chosen
        // default profile (if any). No default → no change.
        appSwitchWatcher.onFocusChange = { [weak self] identity in
            Task { @MainActor [weak self] in
                self?.handleFocusedApp(identity)
            }
        }
        appSwitchWatcher.start()

        // Turning auto-switch back on applies the rule for whatever app is
        // in front right now.
        SettingsStore.shared.$file
            .map(\.autoSwitch)
            .removeDuplicates()
            .dropFirst()
            .filter { $0 }
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.appSwitchWatcher.reportCurrent() }
            }
            .store(in: &cancellables)
    }

    /// Auto-switch driver. Called from `AppSwitchWatcher` on every focused-
    /// app change. Chooses the target profile:
    ///
    ///   • If some profile's `triggerBundleIDs` contains the focused app's
    ///     bundle ID, that profile wins. Multiple matches → the first one
    ///     in `file.profiles` (list order is stable and user-visible).
    ///   • Otherwise, fall back to `file.defaultID` if set. This is what
    ///     "打开时切换，关掉时切回去" reduces to: when focus leaves the
    ///     triggering app for any app that has no rule, we revert.
    ///   • If no default is set and no rule matched, keep the current
    ///     profile. Users who don't use auto-switch shouldn't see their
    ///     profile changed by focus events.
    ///
    /// Returning early when the target equals the currently-active profile
    /// keeps a tight ⌘⇥ loop between mapped and unmapped apps from firing
    /// pointless `setActive` writes.
    private func handleFocusedApp(_ identity: FocusedAppIdentity) {
        let file = SettingsStore.shared.file
        // Manual mode: only the user changes the profile.
        guard file.autoSwitch else { return }
        // Trigger list entries can be:
        //   • a plain bundle identifier          — matches when the
        //     focused app's `bundleIdentifier` equals the entry
        //   • `exe:<executable-name>`            — matches when the
        //     focused app's `executableURL.lastPathComponent` equals
        //     the entry after the prefix. Used for apps that never
        //     register a bundle ID (Java-based Minecraft opened by a
        //     launcher, Electron dev builds, Steam-launched games).
        let exeKey = identity.executableName.map { "exe:\($0)" }
        let matched: UUID? = {
            for profile in file.profiles {
                for trig in profile.triggerBundleIDs {
                    if let bid = identity.bundleID, trig == bid { return profile.id }
                    if let key = exeKey, trig == key { return profile.id }
                }
            }
            return nil
        }()
        let target = matched ?? file.defaultID
        guard let target, target != file.activeID else { return }
        let focusedLabel = identity.bundleID ?? exeKey ?? "nil"
        Log.info("auto-switch: focused=\(focusedLabel) → profile \(target.uuidString.prefix(8))")
        SettingsStore.shared.setActive(target)
        // Surface the switch as a HUD so the user knows a profile change
        // just happened silently. Only fires on auto-switch (this code
        // path); manual sidebar clicks skip the HUD to avoid double
        // feedback since the sidebar itself already highlights the
        // selected profile. Minimal: just the profile name — no reason
        // subtitle, which reads too "AI-designed" per the user.
        //
        // Gate on the mouse actually being reachable. When the dongle is
        // plugged in but the mouse is powered off, `status.awake` is
        // false — flashing a "switched to Minecraft" HUD on top of a
        // dead mouse is a lie: the button map physically can't respond
        // yet, and the user reads it as "the app is doing things I
        // didn't ask for". The activeID still moves so that when the
        // mouse comes back on, applyActiveProfile's queued apply pushes
        // the right profile — we just skip the visible confirmation
        // until the mouse can actually honour it.
        guard status.awake && status.present else { return }
        if let profile = SettingsStore.shared.file.profiles.first(where: { $0.id == target }) {
            SystemHUD.shared.showProfileSwitch(name: profile.name)
        }
    }

    /// Re-align the mouse + software layers with the currently-active profile.
    ///
    /// Called on two triggers:
    ///  • Profile switch (SettingsStore.activeID change) — user picked a
    ///    different profile from the sidebar or tray menu.
    ///  • Hotplug into `.dongle`, or the Bluetooth vendor channel coming up —
    ///    a profile switch made while the mouse was unreachable couldn't
    ///    push anything. This is the make-up call. Bluetooth only carries
    ///    lighting and DPI; poll rate, idle and low power wait for the dongle.
    ///
    /// Software-side fields (buttons/scroll/status.settings/low-battery
    /// watcher) apply synchronously — they have no failure path and belong
    /// to the new profile immediately regardless of transport. Vendor writes
    /// go through the same debounced `autoApplyTask` slot the panel uses so
    /// a user tweak arriving right after (or during) a switch cleanly
    /// supersedes rather than races.
    private func applyActiveProfile(reason: String) {
        let new = SettingsStore.shared.current
        Log.info("applyActiveProfile: \(reason) → aligning software + hardware")

        // Cancel in-flight tasks tied to the previous profile — their target
        // settings are stale the moment activeID flipped.
        cancelPendingWrites()

        // OS-level features (event tap) — cheap, always safe, transport-agnostic.
        // One call → one tap rebuild.
        ButtonMap.shared.applyProfile(buttons: new.buttons, scroll: new.scroll)

        // status.settings drives idle-timeout, cycle-stage bounds, and the
        // low-battery watcher — flip it right away so those behaviors don't
        // lag the switch even if the HID push below is deferred by BT / a
        // sleeping mouse.
        status.settings = new

        // Low-battery latches are keyed to the previous profile's
        // threshold. On profile switch we prime them silently against
        // the CURRENT reading so a static-low battery doesn't re-fire
        // the HUD every time the user swaps profiles — the reading
        // didn't move, only the threshold under it did. Dim path is
        // still emitted (LED brightness has to match the new profile's
        // setting) so `applyLowBatteryDim` may fire.
        //
        // Case where battery is unknown (fresh launch, disconnected):
        // just reset. The next probe will land via `setSmoothedBattery`
        // which will pick up the seed via `needsLowBatterySeed`.
        lastDimmedBrightness = nil
        if let pct = status.battery {
            seedLowBatteryWatcher(pct: pct)
        } else {
            lowBatteryWatcher.resetLatches()
            needsLowBatterySeed = true
        }

        // HID push. `apply()` is delta-based against `lastApplied` — when
        // hardware already matches the new profile (typical after a switch
        // between two profiles that happen to share DPI, or after a hotplug
        // where the mouse's onboard state was already the target), no HID
        // writes actually fire. Over BT, `apply()` writes lighting and DPI
        // through the GATT channel and commits the rest software-side.
        runAutoApply { [weak self] in
            guard let self else { return }
            do {
                try await self.apply(new)
            } catch is CancellationError {
                // Superseded by a newer switch or panel edit — the successor
                // task will do the push. Nothing to report.
            } catch {
                Log.warn("applyActiveProfile push failed: \(error)")
            }
        }
    }

    /// Serial over the Razer GATT channel (01/83). The DIS read in
    /// GATTBattery fills it too when the mouse exposes 2A25.
    private func readBluetoothSerial() async {
        guard status.connection == .bluetooth, ble.isReady else { return }
        if let sn = try? await ble.readSerial(), status.connection == .bluetooth {
            status.serial = sn
        }
    }

    /// Over Bluetooth: set `lastApplied` to what the mouse holds for the
    /// fields the BT channel carries, so the next apply's delta skips writes
    /// that would change nothing. Fields it can't read stay as "unknown"
    /// (nil `lastApplied` → full push), which is the safe default.
    private func seedLastAppliedFromMouse() async {
        guard status.connection == .bluetooth, ble.isReady else { return }
        lastApplied = nil
        let light: (effect: LightingEffect, brightness: Int)
        let stages: DPIStagesRead
        do {
            light = try await ble.readLighting()
            stages = try await ble.readDPIStages()
        } catch {
            Log.info("bluetooth: couldn't read mouse state (\(error)) — full push")
            return
        }
        guard !stages.stages.isEmpty, status.connection == .bluetooth else { return }
        var seed = SettingsStore.shared.current
        seed.lighting.effect = light.effect
        seed.lighting.brightness = light.brightness
        var dpi = seed.dpi
        dpi.stages = stages.stages.map { DPIStageValue(x: $0.x, y: $0.y) }
        dpi.activeStage = max(1, min(dpi.stages.count, stages.active))
        seed.dpi = dpi
        // Dongle-only fields are never written over BT, so match them to the
        // target to keep them out of the delta.
        lastApplied = seed
        let cur = SettingsStore.shared.current
        Log.info("bluetooth: mouse holds effect=\(light.effect == cur.lighting.effect ? "same" : "different") brightness=\(light.brightness)% (want \(cur.lighting.brightness)%) dpi=\(seed.dpi == cur.dpi ? "same" : "different")")
    }

    /// Refresh over Bluetooth: take the mouse's DPI stages into the active
    /// profile, like syncFromHardware does on the dongle.
    private func importStagesFromMouse() async {
        guard let ch = vendor, !applyInFlight, autoApplyTask == nil else { return }
        let intendedProfileID = SettingsStore.shared.file.activeID
        guard let hw = try? await ch.readDPIStages(), !hw.stages.isEmpty,
              SettingsStore.shared.file.activeID == intendedProfileID,
              !applyInFlight, autoApplyTask == nil else { return }
        lastStageReadAt = Date()
        var dpi = status.settings.dpi
        dpi.stages = hw.stages.map { DPIStageValue(x: $0.x, y: $0.y) }
        dpi.activeStage = max(1, min(dpi.stages.count, hw.active))
        guard dpi != status.settings.dpi else { return }
        Log.info("refresh (BT): imported \(dpi.stages.count) DPI stages, active=\(dpi.activeStage)")
        SettingsStore.shared.updateActive { $0.dpi = dpi }
        status.settings.dpi = dpi
        lastApplied?.dpi = dpi
    }

    private func cycleStage(_ action: SensitivityAction) async {
        let s = status.settings
        let n = s.dpi.stages.count
        guard n > 0 else { return }
        let cur = min(max(1, s.dpi.activeStage), n)
        let next: Int
        switch action {
        case .nextStage:            next = cur == n ? 1 : cur + 1
        case .previousStage:        next = cur == 1 ? n : cur - 1
        case .specificStage(let i): next = min(max(1, i), n)
        case .clutch:               return   // firmware-only
        }
        try? await setActiveStage(next)
    }

    /// User-initiated refresh. First read uses the full profile so a
    /// deeply-asleep mouse gets time to wake; if it fails, we bail out
    /// immediately (a mouse that couldn't wake in 5 s isn't going to
    /// answer any of the follow-up reads either, and grinding through
    /// 6 × 5 s of retries makes the button feel broken). Once the first
    /// read confirms the mouse is alive, subsequent reads use `.short`
    /// so the whole sequence completes in about a second, not 30.
    ///
    /// Deliberately bypasses the `probeInFlight` guard and the
    /// `syncedFromMouse` latch — the point of Refresh is to force a
    /// visible re-read regardless of what background probes have done.
    func refresh() async {
        // Bluetooth: battery from the IORegistry / GATT, serial and DPI
        // stages over the Razer GATT channel when it is up.
        if status.connection == .bluetooth {
            if let pct = BluetoothBattery.read() {
                // Same smoothing window as the dongle path — AA voltage
                // recovery is a property of the cell, not the transport.
                setSmoothedBattery(pct)
                status.error = nil
            }
            gattBattery.rereadBatteryLevel()
            if ble.isReady {
                await readBluetoothSerial()
                await importStagesFromMouse()
            } else {
                gattBattery.refresh()
            }
            return
        }
        guard status.connection == .dongle else { return }
        do {
            // First read: use .full so a sleeping mouse has time to wake.
            // If this fails, treat the mouse as unreachable and bail —
            // don't spend 30 s on serial+battery+DPI+poll+idle when we
            // already know it's not answering.
            status.firmware = try await service.firmware(profile: .full).string
            // Confirmed alive — everything below uses .short.
            if status.serial == nil {
                status.serial = try? await service.serial(profile: .short)
            }
            let pct = try await service.batteryPercent(profile: .short)
            setSmoothedBattery(pct)
            lastBatteryReadAt = Date()
            status.error = nil
            markAlive()
        } catch let e as DeviceError {
            handleProbeError(e, profile: .full)
            // Bail — no point continuing to syncFromHardware if the mouse
            // is unreachable; that would just stack another ~15 s of
            // retries onto an already-frustrating no-op.
            return
        } catch {
            status.error = String(describing: error)
            Log.error("refresh error: \(error)")
            return
        }
        await syncFromHardware(profile: .short)
        lastStageReadAt = Date()
    }

    /// Called by `PanelController` on show/hide. Flips the pump between the
    /// foreground fast cadence (panel visible + vendor channel → 1.5 s so
    /// physical DPI-cycle button presses reflect live) and the background
    /// baseline (panel closed → 5 s keep-alive only). Idempotent —
    /// repeated calls with the same value are no-ops.
    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        Log.info("panel visibility: \(visible ? "visible (foreground fast-poll)" : "hidden (background)")")
        startPump()
    }

    /// DPI stage / poll rate change from the menu bar popover. Shares the
    /// panel's debounce slot so a popover click and a panel edit can't race.
    func applyFromMenuBar(_ next: AppSettings) {
        runAutoApply { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return }
            do { try await self.apply(next) }
            catch is CancellationError {}
            catch { Log.info("menu bar apply failed: \(error)") }
        }
    }

    /// Fast-path lighting write. Skips the full profile pipeline so tweaking
    /// color / effect / brightness lands on the mouse without also re-writing
    /// DPI, poll rate, and idle time (which can restart the LED's effect
    /// timer and make spectrum/wave visibly stutter).
    ///
    /// - Parameter commitToFlash: When `true` (default) writes go to onboard
    ///   flash so the state survives sleep / re-plug. When `false` writes
    ///   go to RAM only — the LED updates immediately but no onboard-memory
    ///   cell is touched. Use `false` for interactive drags (ColorPicker
    ///   thumb frames, brightness slider) to protect flash wear budget;
    ///   the caller schedules a single trailing `commitToFlash: true` call
    ///   after the user has settled on a value.
    func applyLighting(_ lighting: LightingSettings, commitToFlash: Bool = true) async throws {
        // Capture the write-target profile so a mid-flight switch can't
        // steer this payload into a different profile's disk record.
        let intendedProfileID = SettingsStore.shared.file.activeID
        // No channel to the mouse (offline, or Bluetooth before the Razer
        // GATT service is up): commit to disk only on the final flash
        // commit — mid-drag RAM ticks stay ephemeral so a paused-mid-drag
        // user doesn't end up with a random-intermediate color persisted
        // to disk. The LED picks up the settled state on the next push.
        guard let ch = vendor else {
            if commitToFlash,
               SettingsStore.shared.file.activeID == intendedProfileID {
                SettingsStore.shared.updateActive { $0.lighting = lighting }
                status.settings.lighting = lighting
            }
            return
        }

        if commitToFlash {
            // Only push what changed since the last flash commit. Sending
            // an identical effect frame restarts the mouse's effect timer,
            // so spectrum/wave stutter every time you drag the brightness
            // slider. Also folds RAM state back into flash: if a prior RAM
            // write already put this exact effect on the LED, the flash
            // write is still required (state must survive replug) but we
            // don't need to double-write brightness if it hasn't moved.
            let prev = lastApplied?.lighting
            if prev?.effect != lighting.effect {
                try await ch.writeEffect(lighting.effect, storage: .onboard)
                lastApplied?.lighting.effect = lighting.effect
            }
            if prev?.brightness != lighting.brightness {
                try await ch.writeBrightness(percent: lighting.brightness, storage: .onboard)
                lastApplied?.lighting.brightness = lighting.brightness
                lightsHeldOff = false
            }
            // RAM state is now consistent with flash — clear the cache so
            // any subsequent interactive drag can dedupe against a clean
            // baseline.
            lastRAMLighting = lighting
            // Publish to disk + status only on the flash commit — the
            // apply() invariant is that disk mirrors what's actually
            // persisted on the mouse. Guard against a profile switch
            // landing between our HID awaits and this disk write.
            if SettingsStore.shared.file.activeID == intendedProfileID {
                SettingsStore.shared.updateActive { $0.lighting = lighting }
                status.settings.lighting = lighting
            } else {
                Log.info("applyLighting: activeID moved mid-flight — skipping lighting disk write to protect other profile")
            }
        } else {
            // Interactive path — write to RAM only. Delta-check against the
            // last RAM state so a rapid ColorPicker drag that lands twice
            // on the same intermediate color doesn't hit the radio twice.
            let prev = lastRAMLighting ?? lastApplied?.lighting
            if prev?.effect != lighting.effect {
                try await ch.writeEffect(lighting.effect, storage: .ram)
            }
            if prev?.brightness != lighting.brightness {
                try await ch.writeBrightness(percent: lighting.brightness, storage: .ram)
                lightsHeldOff = false
            }
            lastRAMLighting = lighting
        }
        markAlive()
    }

    /// Instantly switch the active DPI stage on the mouse. Used when the user
    /// clicks a stage badge in the UI — no Apply required. Same disk-follows-
    /// hardware discipline as `apply()`: optimistic UI update, HID first,
    /// commit to disk only when the mouse confirms. If the write fails we
    /// roll the UI back to what actually landed.
    func setActiveStage(_ index: Int) async throws {
        let previous = status.settings
        guard previous.dpi.stages.indices.contains(index - 1) else { return }
        // Refuse when nothing reaches the mouse (offline, or Bluetooth before
        // its vendor channel is up) rather than rolling the UI back after a
        // failed write.
        guard let ch = vendor else { throw DeviceError.notPresent }
        let previousActive = previous.dpi.activeStage
        let intendedProfileID = SettingsStore.shared.file.activeID
        // Optimistic UI so the badge highlights instantly. Targeted write —
        // full-replace would clobber any concurrent lighting edit landing
        // via applyLighting's fast path.
        status.settings.dpi.activeStage = index
        do {
            try await ch.writeDPIStages(active: index, stages: previous.dpi.stages.map { ($0.x, $0.y) })
        } catch {
            // Hardware never changed — roll the UI back so the badge doesn't
            // lie about what the mouse is doing.
            status.settings.dpi.activeStage = previousActive
            throw error
        }
        // Profile guard: only persist to the profile this click was meant
        // for. A mid-flight profile switch would otherwise stamp the new
        // active profile's stage with a value the user didn't pick there.
        if SettingsStore.shared.file.activeID == intendedProfileID {
            SettingsStore.shared.updateActive { $0.dpi.activeStage = index }
        } else {
            Log.info("setActiveStage: activeID moved mid-flight — skipping disk write")
        }
        lastApplied?.dpi.activeStage = index
        // Push the reconcile TTL forward so the opportunistic hardware read
        // doesn't immediately re-check something we just wrote.
        lastStageReadAt = Date()
        markAlive()
    }

    /// Apply settings to onboard memory. Writes are delta-based — each field
    /// is pushed only if it differs from what we last committed to the mouse.
    /// Matches Synapse's live-apply behavior: tweaking one setting should
    /// only touch that one HID register, not re-write the full profile.
    ///
    /// Disk persistence follows the mouse, not the UI: SettingsStore only
    /// takes on a field's new value after that field's HID write succeeded.
    /// This prevents the old bug where a failed write (mouse asleep, retry
    /// exhausted) left disk claiming values the hardware never received —
    /// on the next re-plug syncFromHardware would then "correct" disk back
    /// to the mouse's real state, silently discarding the user's edit.
    func apply(_ settings: AppSettings) async throws {
        // No optimistic top-set of status.settings: publishing the debounced
        // snapshot mid-drag lets .onReceive in MainView reset draft under
        // the user's finger and the slider snaps backward. status.settings
        // only advances on the success path with the actually-committed
        // value; on error it stays at whatever was last known-good.
        applyInFlight = true
        defer { applyInFlight = false }
        // Capture the profile ID this apply is intended for. If the user
        // switches profiles while our HID awaits are in flight, we must
        // NOT let mergeNonLighting/updateActive write the pending payload
        // into whichever profile is active by the time the writes finish
        // — that would silently spill one profile's edits into another.
        // Every disk-persistence call below checks against this snapshot.
        let intendedProfileID = SettingsStore.shared.file.activeID
        // Software-side features first — no HID to fail, safe to commit
        // immediately. They also work over Bluetooth (the tap is OS-level).
        // One call → one tap rebuild.
        ButtonMap.shared.applyProfile(buttons: settings.buttons, scroll: settings.scroll)

        // No vendor channel (offline, or Bluetooth before the GATT service
        // is up): commit the software-side fields to disk and stop — we
        // shouldn't stage partial "committed" state as if writes had
        // landed. Lighting is committed via applyLighting's own path, so we
        // skip it here to avoid clobbering a concurrent lighting edit.
        guard let ch = vendor else {
            applyWithoutVendor(settings, intendedProfileID: intendedProfileID)
            return
        }
        // Over Bluetooth only lighting and DPI have a command; poll rate,
        // idle, low power and bindings are dongle-only (Synapse doesn't
        // offer them over Bluetooth either).
        let onDongle = status.connection == .dongle

        let prev = lastApplied
        let delta = ApplyDelta(from: prev, to: settings)
        Log.info("apply (\(onDongle ? "dongle" : "BT")) Δ dpi=\(delta.dpi) poll=\(delta.poll) idle=\(delta.idle) light=\(delta.light) bright=\(delta.bright) lowPower=\(delta.lowPower)")

        // Start committed from `lastApplied` — our record of what's actually
        // on the mouse right now — not from disk. Disk can lag behind
        // hardware after a prior partial-failure that didn't get written.
        // Falling back to disk is only correct for the first apply after
        // syncFromHardware seeded it. Non-HID fields (buttons, scroll,
        // hotspot / callout overrides) merge in unconditionally — they have
        // no failure path to survive.
        var committed = lastApplied ?? SettingsStore.shared.current
        committed.buttons = settings.buttons
        committed.scroll = settings.scroll
        committed.hotspotOverrides = settings.hotspotOverrides
        committed.calloutOverrides = settings.calloutOverrides
        // lowBattery is app-side only — no HID write to succeed or fail —
        // so treat it like buttons/scroll. Missing it here made every apply
        // over the dongle path silently revert the user's threshold slider
        // to whatever lastApplied carried.
        committed.lowBattery = settings.lowBattery
        if onDongle {
            if delta.lowPower { committed.lowBattery.lowPowerPercent = prev?.lowBattery.lowPowerPercent ?? settings.lowBattery.lowPowerPercent }
        } else {
            // Dongle-only fields are taken as committed: enterDongle clears
            // lastApplied, so the next dongle session still writes them.
            committed.pollRateHz = settings.pollRateHz
            committed.idleMinutes = settings.idleMinutes
        }

        do {
            try await writeChangedFields(settings, delta, via: ch, dongle: onDongle, into: &committed)
            commitApplied(committed, delta, intendedProfileID: intendedProfileID)
            status.error = nil
            markAlive()
        } catch is CancellationError {
            // Cancelled by a newer draft: the next scheduleAutoApply is
            // already queued with the fresh intent — don't flash a
            // "CancellationError()" in the footer while the user is
            // actively dragging. Still push partial progress into
            // lastApplied so the next apply's delta is correct.
            mergeLastApplied(from: committed,
                             lightChanged: delta.light, brightChanged: delta.bright)
            throw CancellationError()
        } catch DeviceError.noResponse {
            // HID feature-report round-trip timed out on every retry —
            // usually because the user was actively moving the mouse
            // during the write (input HID reports saturated the endpoint
            // and pushed our feature reports out) rather than a genuine
            // sleep. Silently stash the payload; the next `markAlive`
            // (i.e. the next mouse event) retries the apply — no scary
            // error toast, no user intervention needed.
            //
            // Tag with `intendedProfileID` so the wake retry can drop the
            // payload if activeID has moved on to another profile in the
            // meantime — otherwise this profile's settings would land on
            // the currently-active profile's disk row via mergeNonLighting.
            mergeLastApplied(from: committed,
                             lightChanged: delta.light, brightChanged: delta.bright)
            pendingApply = (id: intendedProfileID, settings: settings)
            pendingApplyAt = Date()
            Log.info("apply deferred: no reply; will retry")
            // Return normally so the debounced scheduleAutoApply caller
            // shows "Saved" — the deferred retry will bring hardware
            // in line without the user noticing.
            return
        } catch {
            // Do NOT overwrite `status.settings` or disk here. `lastApplied`
            // still tracks whatever partially reached the mouse so a retry
            // computes the correct delta; the successful partial fields on
            // hardware get re-persisted to disk on the next successful
            // apply (or on relaunch when syncFromHardware re-reads them).
            mergeLastApplied(from: committed,
                             lightChanged: delta.light, brightChanged: delta.bright)
            status.error = String(describing: error)
            Log.error("apply failed at partial commit: \(error)")
            throw error
        }
        if !onDongle { keepFirmwareOwnedBindings(settings.buttons) }
        // Only re-probe when something actually shipped — otherwise the
        // battery-percent readout ticks needlessly and can wake the mouse.
        if onDongle, delta.any {
            await probe(profile: .short)
        }
    }

    /// Which HID-backed fields differ between what the mouse holds and the
    /// target. A nil `prev` (fresh connection) marks every field changed.
    private struct ApplyDelta {
        let dpi, poll, idle, light, bright, lowPower: Bool
        init(from prev: AppSettings?, to s: AppSettings) {
            dpi = prev?.dpi != s.dpi
            poll = prev?.pollRateHz != s.pollRateHz
            idle = prev?.idleMinutes != s.idleMinutes
            light = prev?.lighting.effect != s.lighting.effect
            bright = prev?.lighting.brightness != s.lighting.brightness
            lowPower = prev?.lowBattery.lowPowerPercent != s.lowBattery.lowPowerPercent
        }
        var any: Bool { dpi || poll || idle || light || bright || lowPower }
    }

    /// apply() with no vendor channel (offline, or Bluetooth before the
    /// Razer GATT service is up): commit the software-side fields and stop.
    /// Lighting is committed by applyLighting's own path, so it's left
    /// alone here.
    private func applyWithoutVendor(_ settings: AppSettings, intendedProfileID: UUID) {
        guard SettingsStore.shared.file.activeID == intendedProfileID else {
            Log.info("apply (no channel): activeID moved mid-flight — skipping disk write to protect other profile")
            return
        }
        mergeNonLighting(from: settings)
        status.error = nil
        keepFirmwareOwnedBindings(settings.buttons)
    }

    /// Bindings can only be written over the dongle. Keep firmware
    /// ownership only where the mouse already holds the planned binding;
    /// the rest goes through the event tap until the next dongle
    /// connection syncs them.
    private func keepFirmwareOwnedBindings(_ buttons: ButtonMappings) {
        if firmwareBindingsRead {
            let onMouse = FirmwareBindings.normalPlan(buttons)
                .filter { firmwareBindingsOnMouse[SlotKey(button: $0.button, layer: .normal)] == $0.binding }
            let owned = onMouse.filter(\.firmwareOwned).map(\.button)
            ButtonMap.shared.setFirmwareOwned(Set(owned), triggers: hostTriggers(onMouse))
        }
    }

    /// The vendor write sequence of apply(). Each field that reached the
    /// mouse is copied into `committed` as it lands, so a throw part-way
    /// leaves `committed` describing exactly what the mouse now holds.
    /// `dongle` false (Bluetooth) stops after lighting and DPI.
    private func writeChangedFields(_ settings: AppSettings, _ delta: ApplyDelta,
                                    via ch: VendorChannel, dongle: Bool,
                                    into committed: inout AppSettings) async throws {
        // Lighting first — LED effect timer restarts on each write, so
        // any restart happens before we serialize DPI/poll/idle.
        // Interactive lighting changes normally bypass this path entirely
        // via MainView.scheduleLightingApply → applyLighting.
        if delta.light {
            try await ch.writeEffect(settings.lighting.effect, storage: .onboard)
            committed.lighting.effect = settings.lighting.effect
        }
        if delta.bright {
            try await ch.writeBrightness(percent: settings.lighting.brightness, storage: .onboard)
            committed.lighting.brightness = settings.lighting.brightness
            lightsHeldOff = false
        }
        // The HID endpoint needs a breather between writes; GATT queues them.
        if dongle, delta.light || delta.bright { try await Task.sleep(nanoseconds: 200_000_000) }
        if delta.dpi {
            try await ch.writeDPIStages(active: settings.dpi.activeStage,
                                        stages: settings.dpi.stages.map { ($0.x, $0.y) })
            committed.dpi = settings.dpi
            // Push the reconcile TTL forward so an input-driven stage
            // read that queues behind us can't return the pre-write
            // stages and get written back to disk (dropping the user's
            // edit). The applyInFlight guard also covers this — belt
            // and suspenders.
            lastStageReadAt = Date()
            if dongle { try await Task.sleep(nanoseconds: 200_000_000) }
        }
        guard dongle else { return }
        if delta.poll {
            try await service.setPollRate(settings.pollRateHz)
            committed.pollRateHz = settings.pollRateHz
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        try await syncFirmwareBindings(settings.buttons, profile: .short)
        if delta.lowPower {
            try await service.setLowPowerPercent(settings.lowBattery.lowPowerPercent)
            committed.lowBattery.lowPowerPercent = settings.lowBattery.lowPowerPercent
        }
        if delta.idle {
            try await service.setIdleMinutes(settings.idleMinutes)
            committed.idleMinutes = settings.idleMinutes
            // Verify — some Razer firmwares silently drop idle writes.
            if let readBack = try? await service.idleMinutes() {
                status.idleActual = readBack
            }
        }
    }

    /// Success half of apply(): persist what reached the mouse.
    private func commitApplied(_ committed: AppSettings, _ delta: ApplyDelta, intendedProfileID: UUID) {
        // A newer apply reached the mouse; a payload parked by an earlier
        // timed-out apply is now stale and must not replay on next wake.
        pendingApply = nil
        // Targeted commit: only write the fields THIS apply is
        // responsible for. Lighting fields are written by applyLighting
        // via its own fast path — if the user made a lighting edit
        // during our HID-write suspension window, the fast path may
        // have already committed the fresh value. A full `$0 = committed`
        // would then clobber that fresh value with our (stale)
        // captured snapshot. Same reasoning for `status.settings`
        // and `lastApplied`.
        //
        // Profile guard: if the active profile changed while our HID
        // awaits were in flight, this payload belongs to a profile
        // that is no longer the write target. Persist `lastApplied`
        // (internal state, tracks what actually reached the mouse)
        // but skip the disk / status writes — those would land in the
        // wrong profile. The next apply against the now-active
        // profile will run and correct the mouse from there.
        let currentActive = SettingsStore.shared.file.activeID
        if currentActive == intendedProfileID {
            mergeNonLighting(from: committed)
            if delta.light {
                SettingsStore.shared.updateActive { $0.lighting.effect = committed.lighting.effect }
                status.settings.lighting.effect = committed.lighting.effect
            }
            if delta.bright {
                SettingsStore.shared.updateActive { $0.lighting.brightness = committed.lighting.brightness }
                status.settings.lighting.brightness = committed.lighting.brightness
            }
        } else {
            Log.info("apply: activeID moved mid-flight (\(intendedProfileID) → \(currentActive)); skipping disk write, mouse now on new profile via applyActiveProfile")
        }
        mergeLastApplied(from: committed,
                         lightChanged: delta.light, brightChanged: delta.bright)
    }

    /// Merge every non-lighting field from `src` into disk + status.
    /// Used by `apply()` on success — keeping the field list in one place
    /// so a future new field doesn't get lost between two call sites.
    /// Lighting is written separately when the calling apply actually
    /// touched it; otherwise applyLighting's fast-path value on disk /
    /// status stays intact.
    private func mergeNonLighting(from src: AppSettings) {
        SettingsStore.shared.updateActive { Self.copyNonLighting(from: src, into: &$0) }
        Self.copyNonLighting(from: src, into: &status.settings)
    }

    /// The one list of every field except lighting. A new AppSettings field
    /// goes here, and disk, status and lastApplied all pick it up.
    private static func copyNonLighting(from src: AppSettings, into s: inout AppSettings) {
        s.dpi = src.dpi
        s.pollRateHz = src.pollRateHz
        s.idleMinutes = src.idleMinutes
        s.buttons = src.buttons
        s.scroll = src.scroll
        s.hotspotOverrides = src.hotspotOverrides
        s.calloutOverrides = src.calloutOverrides
        s.lowBattery = src.lowBattery
    }

    /// Same targeted-merge discipline for `lastApplied`. On both the
    /// success and error paths we want `lastApplied` to reflect whatever
    /// this apply managed to ship, WITHOUT clobbering lighting fields
    /// that a concurrent `applyLighting` fast-path may have updated on
    /// `lastApplied` during our HID-write suspension window.
    private func mergeLastApplied(from src: AppSettings,
                                  lightChanged: Bool, brightChanged: Bool) {
        guard var la = lastApplied else {
            // First-time seed: nothing to preserve, take the whole snapshot.
            lastApplied = src
            return
        }
        Self.copyNonLighting(from: src, into: &la)
        lastApplied = la
        if lightChanged { lastApplied?.lighting.effect = src.lighting.effect }
        if brightChanged { lastApplied?.lighting.brightness = src.lighting.brightness }
    }

    // MARK: - Wiring

    private func wireHotplug() {
        hotplug.onChange = { [weak self] kind in
            guard let self else { return }
            Log.info("hotplug → \(kind.rawValue)")
            let previousKind = self.status.connection
            self.status.connection = kind
            self.status.present = (kind != .none)
            // A transport change can mean a different physical link (or a
            // mouse that was just used on another host). Re-verify the
            // device-mode latch on the next probe.
            if kind != previousKind {
                // GATT only serves Bluetooth. Left running, it reconnects
                // every 30 s while the mouse is on the dongle or off.
                if previousKind == .bluetooth { self.gattBattery.stop() }
                self.checkedDeviceMode = false
                // Another host (Synapse on Windows) may have rewritten the
                // on-board bindings while we were away; re-read them on the
                // next dongle session. Kept while on Bluetooth so
                // applyWithoutDongle can still tell which buttons the
                // firmware owns.
                if kind == .dongle { self.firmwareBindingsRead = false }
            }
            // Surface every transport change as a HUD — but for the
            // "connected" states (dongle / bluetooth) the transport
            // enumerating doesn't guarantee the mouse is actually
            // behind it. Razer's dongle firmware in particular keeps
            // its HID interface up even when the mouse is powered off,
            // so a bare hotplug event over `.dongle` regularly means
            // "dongle is plugged in and *may* have a mouse behind it
            // eventually" — not "your mouse is connected". Firing a
            // "Connected" HUD from that path lies to the user when the
            // mouse is off. Defer the HUD; the next markAlive() wake
            // edge (real input activity or a successful probe) fires
            // it once we've heard from the actual mouse.
            //
            // `.none` is different: transport truly disappearing is
            // authoritative, so the "Disconnected" HUD fires right away.
            if previousKind != kind {
                switch kind {
                case .none:
                    SystemHUD.shared.showConnectionChange(kind: kind)
                    self.pendingConnectionHUDKind = nil
                case .dongle, .bluetooth:
                    self.pendingConnectionHUDKind = kind
                }
            }
            switch kind {
            case .dongle:    self.enterDongle()
            case .bluetooth: self.enterBluetooth()
            case .none:      self.enterNone()
            }
        }
    }

    // Per-transport halves of the hotplug handler.

    private func enterDongle() {
        status.error = nil
        // Entering .dongle after a period of absence — cached
        // awake/battery from the previous transport (or previous
        // session before the mouse was toggled off) is untrustworthy.
        // Clear until the probe below confirms fresh state, so the
        // tray shows "Idle" instead of a stale "awake + last known
        // 87%" while the mouse might actually be powered off.
        status.awake = false
        status.battery = nil
        batterySmoother.reset()
        // The first battery read after this transition should
        // seed the low-battery watcher silently (see
        // `seedLowBatteryWatcher`). Otherwise a mouse that
        // drained during a period we weren't observing would
        // fire a spurious "you just dropped below threshold"
        // HUD on reconnect.
        needsLowBatterySeed = true
        // Disk is authoritative once we've done the initial import.
        // Do NOT clear `syncedFromMouse` — that would let the next
        // probe silently overwrite the Mac profile with whatever the
        // mouse currently holds (which may be what Windows Synapse
        // last wrote, or a factory-reset default).
        // Clear `lastApplied` so the next user edit pushes every
        // field fresh, ensuring the mouse ends up matching disk even
        // if it drifted while unplugged. The user can also hit
        // Refresh explicitly to import hardware state on purpose.
        lastApplied = nil
        // Onboard RAM state resets when the mouse loses power to the
        // dongle radio, so a lastRAMLighting anchor from the previous
        // dongle session is stale. Drop it so the next mid-drag RAM
        // write actually reaches the wire instead of dedupe-skipping.
        lastRAMLighting = nil
        // Same for the switch-off-lighting latch: a reconnected
        // mouse has its LED back on, so re-evaluate from scratch.
        lightsHeldOff = false
        // Cancel any prior hotplug-probe Task before spawning a new
        // one — rapid dongle-cycling (VMware/Parallels claiming and
        // releasing the device) would otherwise queue multiple
        // sleeping Tasks and each would probe against whatever
        // state the controller has moved to by the time they wake.
        hotplugProbeTask?.cancel()
        hotplugProbeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            if Task.isCancelled { return }
            await self?.probe(profile: .short)
            if Task.isCancelled { return }
            // Make-up push for anything that couldn't reach the mouse
            // while we were on BT / offline (poll rate, idle, low power,
            // bindings over BT; everything while offline). apply() is delta-based against
            // lastApplied (cleared above), so first-plug scenarios where
            // syncFromHardware just imported hw into the active profile
            // become an all-zero-diff noop.
            self?.applyActiveProfile(reason: "hotplug → dongle")
        }
        // Pump cadence depends on connection + panelVisible — the
        // .dongle switch may promote us from background (5 s) to
        // foreground (1.5 s) if the panel is open.
        startPump()
    }

    private func enterBluetooth() {
        // Firmware / serial are re-read over GATT (Device Information
        // Service, and the Razer channel's 01/83 for the serial); clear the
        // dongle session's values until they arrive. Battery comes from
        // the GATT Battery Service and the IORegistry.
        status.firmware = nil
        status.serial = nil
        status.error = nil
        cancelPendingWrites()
        // Same resets as enterDongle. The full profile push waits for the
        // Razer GATT channel (`ble.onReadyChange`).
        lastApplied = nil
        lastRAMLighting = nil
        lightsHeldOff = false
        btNeedsFullPush = true
        // Already attached (no detach in between): push right away.
        if ble.isReady {
            btNeedsFullPush = false
            Task { await seedLastAppliedFromMouse()
                   applyActiveProfile(reason: "enter bluetooth") }
        }
        hotplugProbeTask?.cancel()
        hotplugProbeTask = nil
        // Don't reset battery smoothing — the same window still
        // makes sense over BT (AA voltage recovery is a property
        // of the cell, not the transport).
        // Same silent-seed rationale as the .dongle branch: the
        // first BT battery read after (re)pair could be lower
        // than what we last saw, but the drop didn't happen
        // just now.
        needsLowBatterySeed = true
        // Immediate first read: pump handles the recurring 30 s
        // cadence, but the user shouldn't have to wait a full
        // interval to see the pill light up on hotplug.
        pollBluetoothBattery()
        lastBTBatteryPollAt = Date()
        // Kick GATT to (re)discover the peripheral — subscription
        // survives most session transitions but a paired-off/on
        // toggle can drop it, so a refresh on every BT entry is
        // the belt-and-suspenders play.
        gattBattery.refresh()
        // BT → 5 s background pump. Also cancels any leftover
        // sleep from the previous transport.
        startPump()
    }

    private func enterNone() {
        status.awake = false
        status.battery = nil
        status.firmware = nil
        status.serial = nil
        status.error = "Mouse disconnected"
        // Cancel any pending debounced write — the mouse is gone.
        cancelPendingWrites()
        hotplugProbeTask?.cancel()
        hotplugProbeTask = nil
        awakeDecayTask?.cancel()
        awakeDecayTask = nil
        // Reset battery smoothing window AND the anchor so a
        // replaced battery reads fresh instead of being clamped to
        // the previous minimum + upward-step cap.
        batterySmoother.reset()
        // We've lost the reading — clear watcher latches so a
        // reconnect starts from a clean slate. The next reading
        // will be seeded via `needsLowBatterySeed` (set on the
        // .dongle / .bluetooth branches above).
        lowBatteryWatcher.resetLatches()
        lastDimmedBrightness = nil
        needsLowBatterySeed = true
        // Mouse is unreachable — cached RAM anchor is meaningless.
        lastRAMLighting = nil
        // Pump keeps running (it self-idles when connection == .none)
        // but a restart flushes any in-flight sleep so it takes the
        // background cadence immediately.
        startPump()
    }

    private func wireInput() {
        input.onActivity = { [weak self] in
            guard let self else { return }
            let waking = self.markAlive()
            switch self.status.connection {
            case .dongle:
                // Wake transition (asleep → awake) — mouse's radio has just
                // come back. Fire a `.full` probe so the retry ceiling
                // covers the wake-up window; a `.short` probe times out
                // during transition and the caller then wrongly flips
                // `awake=false`, which drove the "tray icon flickers on
                // wake and battery never updates" bug.
                if waking {
                    Task { await self.probe(profile: .full) }
                    return
                }
                let now = Date()
                // Steady-state background refresh — only when battery is
                // stale AND we're not still recovering from a recent probe
                // failure (avoid stacking retries onto a busy HID stack
                // while the user is actively using the mouse).
                if now.timeIntervalSince(self.lastBatteryReadAt) > self.batteryTTL
                   && now.timeIntervalSince(self.lastProbeFailedAt) > self.probeFailureCooldown {
                    Task { await self.probe(profile: .short) }
                }
                // Hardware-initiated DPI changes (the physical DPI button)
                // are picked up by markAlive() above.
            case .bluetooth:
                // BT: a fresh IORegistry battery read on wake reflects the current AA level much faster than
                // waiting for the 30 s periodic loop.
                if waking {
                    self.pollBluetoothBattery()
                    // Also re-attempt GATT discovery — the initial
                    // hotplug-time refresh might have missed the
                    // peripheral if it was still asleep at that moment.
                    self.gattBattery.refresh()
                }
            case .none:
                break
            }
        }
    }

    // ─── Switch off lighting (Synapse: display off / idle) ──────────
    //
    // Host-side in Synapse too ("Razer Synapse must be running"). The LED
    // is turned off with a RAM brightness write and restored the same way,
    // so the stored brightness never changes.

    private var displayAsleep = false
    /// Whether the LED is currently held off by this feature. Every other
    /// brightness write (lighting edits, apply(), reconnect) turns the LED
    /// back on, so those paths reset this to false; the next timer tick
    /// switches it off again if it should still be off.
    private var lightsHeldOff = false
    private var lightsOffTimer: Timer?

    private func wireLightsOff() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.displayAsleep = true; self?.updateLightsOff() }
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.displayAsleep = false; self?.updateLightsOff() }
        }
        // The idle check needs a timer, but only while "off when idle" is on
        // and the mouse is connected; otherwise the app stays fully asleep.
        lightsOffWatch = status.$settings.map(\.lighting.offWhenIdle)
            .combineLatest(status.$connection)
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] idleOn, conn in
                self?.setLightsOffTimer(running: idleOn && conn != .none)
            }
    }
    private var lightsOffWatch: AnyCancellable?

    private func setLightsOffTimer(running: Bool) {
        if running == (lightsOffTimer != nil) { return }
        lightsOffTimer?.invalidate()
        lightsOffTimer = nil
        guard running else { updateLightsOff(); return }
        // Cheap: one CoreGraphics query every 2 s.
        lightsOffTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateLightsOff() }
        }
    }

    /// Test hook: `defaults write local.bskv3xhs BSKForceLightsOff -string display`
    /// (or `idle`) acts as if the display is asleep / the user is idle, so the
    /// feature can be checked without turning the screen off. Delete the key
    /// (`defaults delete local.bskv3xhs BSKForceLightsOff`) to stop.
    private var lightsShouldBeOff: Bool {
        let forced = UserDefaults.standard.string(forKey: "BSKForceLightsOff")
        var idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                           eventType: CGEventType(rawValue: ~0)!)
        if forced == "idle" { idle = .greatestFiniteMagnitude }
        return Self.lightsShouldBeOff(status.settings.lighting,
                                      displayAsleep: displayAsleep || forced == "display",
                                      idleSeconds: idle)
    }

    nonisolated static func lightsShouldBeOff(_ l: LightingSettings, displayAsleep: Bool, idleSeconds: Double) -> Bool {
        if l.offWhenDisplayOff && displayAsleep { return true }
        if l.offWhenIdle && idleSeconds >= Double(l.idleOffMinutes * 60) { return true }
        return false
    }

    private var lightsOffBusy = false
    private func updateLightsOff() {
        let want = lightsShouldBeOff
        guard want != lightsHeldOff, !lightsOffBusy, let ch = vendor else {
            if vendor == nil { lightsHeldOff = false }
            return
        }
        lightsOffBusy = true
        Task {
            defer { self.lightsOffBusy = false }
            // An asleep mouse has its LED off already; nothing to write.
            if self.status.connection == .dongle, await self.service.mouseLinked() == false { return }
            let target = want ? 0 : (self.lastDimmedBrightness ?? self.status.settings.lighting.brightness)
            do {
                try await ch.writeBrightness(percent: target, storage: .ram)
                self.lightsHeldOff = want
                Log.info("switch-off lighting: LED \(want ? "off" : "restored to \(target)%") (display asleep=\(self.displayAsleep))")
            } catch {
                Log.debug(.hid, "switch-off lighting write failed: \(error)")
            }
        }
    }

    /// Wake / sleep hook. When the Mac sleeps, the mouse's radio may
    /// nap or the user may physically turn it off — either way, any
    /// cached `awake=true` / battery reading is untrustworthy on wake.
    /// On wake we flip awake=false + clear the battery pill so the tray
    /// tells the truth ("Idle") until the next probe / GATT reading
    /// actually confirms the mouse is answering. Also drops obsolete
    /// in-flight tasks so we don't hammer the mouse the instant we wake.
    private func wireSleepWake() {
        // Notification queue is `.main`, so these blocks run on the main
        // thread — but Swift concurrency can't infer that from an
        // OperationQueue reference, so we hop through a MainActor Task
        // explicitly to satisfy isolation.
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification,
                       object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                Log.info("workspace willSleep — cancelling in-flight tasks")
                self.cancelPendingWrites()
                // Pump would otherwise sit inside its sleep the whole time
                // the Mac naps and then fire immediately on wake against
                // stale state — didWake restarts it explicitly.
                self.stopPump()
            }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification,
                       object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                Log.info("workspace didWake — invalidating cached awake/battery, re-probing")
                // Synapse re-applies its device mode on every system resume;
                // do the same (read first, write only if wrong).
                self.checkedDeviceMode = false
                // Cached truth is stale — mouse could have been powered
                // off during sleep, dongle radio state is unknown. Clear
                // until fresh data lands.
                self.status.awake = false
                self.status.battery = nil
                self.batterySmoother.clearSamplesPreservingAnchor()
                self.lastActivity = .distantPast
                self.lastBatteryReadAt = .distantPast
                switch self.status.connection {
                case .dongle:    Task { await self.probe(profile: .short) }
                case .bluetooth:
                    self.pollBluetoothBattery()
                    self.lastBTBatteryPollAt = Date()
                    self.gattBattery.refresh()
                case .none:      break
                }
                // Pump was stopped on willSleep — restart with the
                // post-wake cadence for the current transport / panel state.
                self.startPump()
            }
        }
    }

    /// Read the mouse's current active DPI stage and, if it differs from
    /// what we have in `status.settings`, reconcile. Called opportunistically
    /// from input-activity — silent on error since this is a convenience
    /// path, not a critical read.
    private func reconcileActiveStage() async {
        guard let ch = vendor, !applyInFlight, !reconcileInFlight else { return }
        reconcileInFlight = true
        // Advance the timestamp up-front so the foreground/input paths gate
        // on when we STARTED, not when we finished — a slow mouse would
        // otherwise let a queue-of-one form during the 500 ms+ read.
        lastStageReadAt = Date()
        defer { reconcileInFlight = false }
        // Snapshot the intended stage BEFORE we suspend. Between our read
        // enqueuing and returning, the user may have clicked a stage badge
        // — that write goes on the same Device queue behind us, so our
        // read returns the pre-click hardware value. If we then wrote it
        // back to disk we'd undo the user's click within a fraction of a
        // second. Only apply the reconcile if `activeStage` is unchanged
        // since the snapshot; otherwise the user (or apply()) is the
        // source of truth and reconcile is stale by definition.
        let intendedActive = status.settings.dpi.activeStage
        // Also snapshot the active profile so a mid-flight profile switch
        // can't steer this reconcile write into the wrong profile.
        let intendedProfileID = SettingsStore.shared.file.activeID
        do {
            let hw = try await ch.readDPIStages()
            lastStageReadAt = Date()
            guard !hw.stages.isEmpty else { return }
            guard status.settings.dpi.activeStage == intendedActive else {
                Log.info("reconcile: skipping stale read (user changed stage while awaiting)")
                return
            }
            guard SettingsStore.shared.file.activeID == intendedProfileID else {
                Log.info("reconcile: skipping — activeID moved mid-flight (\(intendedProfileID) → \(SettingsStore.shared.file.activeID))")
                return
            }
            // Clamp against the stage list we're about to index into, not
            // just the lower bound. `hw.active` is whatever byte the mouse
            // handed back (0–255); a stale-cached response or a mouse whose
            // onboard profile has more stages than this profile does would
            // otherwise put an out-of-range `activeStage` on disk. The HUD
            // below is guarded by `indices.contains`, so the bad value used
            // to land silently and only get corrected on the next launch
            // (AppSettings' decoder re-clamps). Matches the clamp
            // `syncFromHardware` already applies to the same field.
            let stageCount = status.settings.dpi.stages.count
            guard stageCount > 0 else { return }
            let active = max(1, min(stageCount, hw.active))
            // Successful read — clear any stale failure timestamp so the
            // next reconcile isn't held up by an old backoff window.
            lastReconcileFailedAt = .distantPast
            if intendedActive != active {
                Log.info("mouse-initiated DPI cycle → stage \(active)")
                // Targeted writes, NOT a full-snapshot replace. Assigning a
                // whole pre-await `AppSettings` copy to disk / status would
                // clobber anything `applyLighting`'s fast path committed while
                // we were suspended on the HID read — the same hazard
                // `apply()` and `mergeNonLighting` document at length. This
                // reconcile owns exactly one field, so it writes exactly one.
                SettingsStore.shared.updateActive { $0.dpi.activeStage = active }
                status.settings.dpi.activeStage = active
                // Also advance `lastApplied.dpi.activeStage` — otherwise the
                // debounced draft-apply chain that fires from status.settings
                // publishing computes `dpiChanged = true` and re-writes the
                // stages block to the mouse, one wasted HID round-trip per
                // physical DPI-cycle press. Matches how setActiveStage()
                // updates lastApplied for the UI-click path.
                lastApplied?.dpi.activeStage = active
                // Only surface the HUD here — user-initiated stage changes
                // (badge click in the UI, profile switch) already have their
                // own visible feedback, so we don't double-announce.
                let stages = status.settings.dpi.stages
                let idx = active - 1
                if stages.indices.contains(idx) {
                    SystemHUD.shared.showDPIStage(stage: active,
                                                  total: stages.count,
                                                  dpi: stages[idx])
                }
            }
        } catch {
            // Stamp the failure so both entry points (pump + input-activity)
            // back off for `reconcileFailureCooldown`. Without this a
            // half-asleep mouse (HID input still arriving, vendor endpoint
            // silent) fills the log with `transact noResponse cls=0x4
            // id=0x86` every ~0.7 s during input. Regular probes still
            // surface real errors — this path stays silent as before.
            lastReconcileFailedAt = Date()
        }
    }

    // ─── Unified periodic pump ───────────────────────────────────────
    //
    // Cadence is picked from `pumpInterval`: 1.5 s while the panel is open
    // and a vendor channel (dongle or Bluetooth GATT) is up, 5 s otherwise.
    // Each tick dispatches on connection + per-work-item TTL, so most
    // ticks are no-ops: a foreground tick reconciles the DPI stage every
    // 1.5 s but sends the dongle keep-alive only every `dongleKeepaliveTTL`.

    /// Chosen cadence for the current state. Fast only while the panel is
    /// open and a vendor channel (dongle or Bluetooth GATT) can reconcile
    /// the DPI stage; background otherwise.
    private var pumpInterval: TimeInterval {
        (panelVisible && vendor != nil)
            ? pumpForegroundInterval
            : pumpBackgroundInterval
    }

    private func startPump() {
        pumpTask?.cancel()
        pumpTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.pumpTick()
                let ns = UInt64(self.pumpInterval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
        }
    }

    private func stopPump() {
        pumpTask?.cancel()
        pumpTask = nil
    }

    /// One pump tick. Cheap and mostly no-op — the TTL guards inside each
    /// branch match what the old separate timers enforced.
    private func pumpTick() {
        let now = Date()
        // Fast-cadence path: reconcile the active DPI stage while the panel
        // is open, so the physical DPI-cycle button on the mouse reflects in
        // the stage badges within a beat. Either vendor channel.
        // reconcileActiveStage stamps `lastStageReadAt` at the *start* of the
        // read so a slow answer doesn't queue a second read on top.
        if panelVisible && vendor != nil && !applyInFlight && !reconcileInFlight
           && now.timeIntervalSince(lastStageReadAt) >= stageReconcileTTL
           && now.timeIntervalSince(lastReconcileFailedAt) >= reconcileFailureCooldown {
            Task { await self.reconcileActiveStage() }
        }
        switch status.connection {
        case .dongle:
            // Background keep-alive probe. Skips while the mouse is being
            // actively used (IOHID input keeps state fresh) and once we
            // already know the mouse is asleep (probing would just wake the
            // radio for no gain — IOHID wakes us on the user's next input).
            // Catches switch-off / out-of-range, both silent from IOHID's
            // side; without this the UI would stay stale until the idle
            // decay fires.
            if status.awake
               && now.timeIntervalSince(lastActivity) >= dongleKeepaliveTTL
               && now.timeIntervalSince(lastDonglePollAt) >= dongleKeepaliveTTL {
                lastDonglePollAt = now
                Task { await self.probe(profile: .short) }
            }
        case .bluetooth:
            // macOS updates the parsed HID battery property asynchronously
            // (typically every couple of minutes), so we sample at
            // `btBatteryPollTTL` to stay reasonably fresh without waking
            // the radio. GATT push takes over when it can — poking GATT
            // here is only for cases where a paired-off/on toggle dropped
            // the subscription.
            // A deferred apply has no wake edge to retry on over Bluetooth
            // (see `pendingApplyAt`), so retry it here.
            if let pending = pendingApply, ble.isReady,
               now.timeIntervalSince(pendingApplyAt) >= btPendingRetryDelay,
               autoApplyTask == nil, !applyInFlight {
                pendingApply = nil
                if pending.id == SettingsStore.shared.file.activeID {
                    Log.info("bluetooth — retrying deferred apply")
                    runAutoApply { [weak self] in
                        do { try await self?.apply(pending.settings) }
                        catch { /* apply() logs / re-defers on its own */ }
                    }
                }
            }
            if now.timeIntervalSince(lastBTBatteryPollAt) >= btBatteryPollTTL {
                lastBTBatteryPollAt = now
                pollBluetoothBattery()
                if status.battery == nil { gattBattery.refresh() }
            }
            // GATT safety-net re-read (was a standalone 120 s Timer in
            // GATTBattery; folded here so all periodic tasks live in one
            // place). No-op if no peripheral is connected — the previous
            // branch handles reconnection.
            if now.timeIntervalSince(lastGATTReadAt) >= gattRereadTTL {
                lastGATTReadAt = now
                gattBattery.rereadBatteryLevel()
            }
        case .none:
            break                              // pump idles at the background cadence
        }
    }

    /// Fires once, `awakeTimeout` seconds after the most recent markAlive().
    /// Cancelled and re-armed on every markAlive() so a continuously-active
    /// mouse never trips the sleep transition. Replaces the old 1s repeating
    /// timer so the main thread can idle out under App Nap.
    ///
    /// If the idle-timer setting changes between arm and fire (e.g. user
    /// bumps idleMinutes from 3 to 10), the sleep-check uses the *new*
    /// awakeTimeout — a check that would previously exit without
    /// rescheduling and leave the tray stuck "Connected" until the next
    /// input event. The reschedule branch below covers that.
    private func armAwakeDecay() {
        awakeDecayTask?.cancel()
        let timeoutNs = UInt64(awakeTimeout * 1_000_000_000)
        awakeDecayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard let self, !Task.isCancelled else { return }
            // Runs for both dongle and Bluetooth — InputActivity fires on
            // both transports, so both drive awake/asleep semantics.
            guard self.status.present, self.status.awake else { return }
            if Date().timeIntervalSince(self.lastActivity) >= self.awakeTimeout {
                self.status.awake = false
            } else {
                // Not yet at the (possibly newly-longer) timeout — reschedule
                // ourselves. Cheap and self-healing.
                self.armAwakeDecay()
            }
        }
    }

    // MARK: - Probe

    /// Returns `true` when this call flipped `awake` from false → true (the
    /// mouse just woke). Callers use that to schedule a full-profile probe
    /// once per wake so battery / DPI actually get read before the mouse
    /// slips back into radio sleep. Steady-state activity returns `false`.
    @discardableResult
    private func markAlive() -> Bool {
        lastActivity = Date()
        let waking = !status.awake
        if waking { status.awake = true }
        armAwakeDecay()
        // Wake-edge HUD: mouse just came back from either an idle-timer
        // sleep or a physical power-off. From the app's POV both look
        // like "asleep → awake" — user asked for a visible confirmation
        // in either case. Uses the current connection kind so the label
        // matches what the tray already shows ("Connected" / "Bluetooth").
        //
        // Also consumes any deferred hotplug HUD parked by wireHotplug:
        // a bare dongle-plug over an off mouse isn't "connected" until
        // we've heard the mouse itself. Firing here (on real activity)
        // is the honest signal.
        if waking && status.present {
            SystemHUD.shared.showConnectionChange(kind: status.connection)
            pendingConnectionHUDKind = nil
        } else if let pending = pendingConnectionHUDKind, pending == status.connection {
            // Non-wake activity while a deferred HUD is queued still
            // proves the mouse is present — fire once, then clear so
            // steady-state input doesn't re-flash.
            SystemHUD.shared.showConnectionChange(kind: pending)
            pendingConnectionHUDKind = nil
        }
        // Consume a deferred initial-apply request now that the mouse is
        // reachable. Only fires on the wake transition so a steady stream
        // of input events during gaming doesn't repeatedly try to apply.
        if waking && needsInitialApply && status.connection == .dongle {
            needsInitialApply = false
            Log.info("wake after initial launch — retrying deferred apply")
            applyActiveProfile(reason: "wake after initial launch")
        }
        // Retry a user-initiated apply that got HID-contention-deferred.
        // Runs on the wake transition too — steady input activity keeps
        // the mouse "awake" from our POV, so waiting for a wake edge
        // ensures we retry with a fresh HID window instead of piling
        // retries onto the same saturated endpoint.
        //
        // Drop the payload silently if the user (or auto-switch) has
        // since moved to a different profile — the pending payload
        // belongs to the OLD profile, and running apply() with it would
        // both push the old profile's DPI/idle to the mouse AND write
        // its buttons/scroll into the currently-active profile's disk
        // row via mergeNonLighting. The now-active profile's own apply
        // has already fired via `applyActiveProfile("profile switch")`
        // (and, if it also deferred, it will have overwritten
        // `pendingApply` with its own tagged payload).
        if waking, let pending = pendingApply, vendor != nil {
            pendingApply = nil
            let liveID = SettingsStore.shared.file.activeID
            if autoApplyTask != nil || applyInFlight {
                // A newer full snapshot is already queued or writing; its
                // commitApplied supersedes the parked one.
                Log.info("wake — deferred apply superseded by a queued apply")
            } else if pending.id == liveID {
                Log.info("wake — retrying deferred user apply")
                // Through the auto-apply slot so a user edit landing after
                // this supersedes the retry instead of racing it.
                runAutoApply { [weak self] in
                    do { try await self?.apply(pending.settings) }
                    catch { /* apply() logs / re-defers on its own */ }
                }
            } else {
                Log.info("wake — dropping deferred apply for stale profile \(pending.id.uuidString.prefix(8)) (active=\(liveID.uuidString.prefix(8)))")
            }
        }
        // Kick a stage reconcile off input activity so the physical DPI
        // cycle button surfaces in the HUD within one poll interval,
        // regardless of whether the app panel is open. Guarded by the
        // same `reconcileInFlight` + advanced `lastStageReadAt` pair as
        // the pump path, so worst case is 1 read per activityStageReconcileTTL.
        let reconcileTTL = status.connection == .bluetooth
            ? btActivityStageReconcileTTL : activityStageReconcileTTL
        if vendor != nil
           && !applyInFlight && !reconcileInFlight
           && Date().timeIntervalSince(lastStageReadAt) >= reconcileTTL
           && Date().timeIntervalSince(lastReconcileFailedAt) >= reconcileFailureCooldown {
            Task { await self.reconcileActiveStage() }
        }
        return waking
    }

    /// Whether we've already synced settings.json from the mouse this session.
    /// After the first successful sync, the user's edits in the UI become the
    /// source of truth (until Apply writes them back and we re-sync).
    private var syncedFromMouse = false

    /// Whether we've already checked (and if needed repaired) the mouse's
    /// device-mode latch this connection. Reset on transport change so a
    /// dongle→BT→dongle round-trip re-verifies.
    private var checkedDeviceMode = false

    // ─── On-board button bindings ──────────────────────────────────
    /// What we know each remappable button is bound to in the mouse's
    /// on-board profile. Filled by reading the mouse once per connection,
    /// then kept in step with every write so later syncs only send diffs.
    private struct SlotKey: Hashable { let button: MouseButton; let layer: Razer.ButtonLayer }
    private var firmwareBindingsOnMouse: [SlotKey: Razer.FnBinding] = [:]
    private var firmwareBindingsRead = false

    /// Host-side key triggers for the planned bindings that have one.
    private func hostTriggers(_ plan: [FirmwareBindings.Entry]) -> [MouseButton: KeyTrigger] {
        Dictionary(uniqueKeysWithValues: plan.compactMap { e in e.hostTrigger.map { (e.button, $0) } })
    }

    /// Push the button map into the mouse (Synapse's approach): actions the
    /// firmware can perform are written as on-board bindings, everything
    /// else is reset to the factory code and left to the event tap.
    /// Diff-based, so an unchanged map costs no HID traffic after the first
    /// read-back.
    private func syncFirmwareBindings(_ m: ButtonMappings, profile: RetryProfile) async throws {
        let plan = FirmwareBindings.plan(m)
        do {
            if !firmwareBindingsRead {
                for e in plan {
                    if let cur = try await service.buttonBinding(e.id, layer: e.layer, profile: profile) {
                        firmwareBindingsOnMouse[SlotKey(button: e.button, layer: e.layer)] = cur
                    }
                }
                firmwareBindingsRead = true
            }
            var wrote = 0
            for e in plan where firmwareBindingsOnMouse[SlotKey(button: e.button, layer: e.layer)] != e.binding {
                try await service.setButtonBinding(e.id, layer: e.layer, e.binding, profile: profile)
                firmwareBindingsOnMouse[SlotKey(button: e.button, layer: e.layer)] = e.binding
                wrote += 1
            }
            let owned = Set(plan.filter { $0.layer == .normal && $0.firmwareOwned }.map(\.button))
            if wrote > 0 {
                Log.info(.hid, "button bindings: wrote \(wrote) to mouse; firmware-owned=\(owned.map(\.rawValue).sorted())")
            }
            ButtonMap.shared.setFirmwareOwned(owned, triggers: hostTriggers(plan))
        } catch {
            // Partial state on the mouse is unknown now — re-read next time
            // and let the event tap handle everything meanwhile.
            firmwareBindingsRead = false
            firmwareBindingsOnMouse.removeAll()
            ButtonMap.shared.setFirmwareOwned(nil)
            throw error
        }
    }

    /// Make sure the mouse is in normal/hardware mode.
    ///
    /// Synapse flips the mouse into *driver mode* (0x03) when it takes
    /// ownership, and the latch is stored on the device — so a mouse last
    /// used with Synapse on Windows shows up here still in driver mode. In
    /// that state the mouse stops emitting standard HID reports for the side
    /// buttons and ships their state over the vendor interface instead,
    /// waiting for a driver that isn't running. macOS therefore generates no
    /// event at all, so our CGEventTap has nothing to intercept: buttons 4
    /// and 5 are silently dead while left/right/wheel keep working (those
    /// ride the boot-protocol path). Re-pairing and rebooting don't help,
    /// because the latch isn't on the host.
    ///
    /// Reading is free; we only write when the mode is actually wrong, and
    /// the write is the same one OpenRazer issues on every device init.
    private func ensureNormalDeviceMode(profile: RetryProfile) async {
        guard !checkedDeviceMode else { return }
        let raw: UInt8
        do {
            raw = try await service.deviceModeRaw(profile: profile)
        } catch {
            // Don't latch on failure — retry on the next probe. A sleeping
            // mouse shouldn't permanently skip the check.
            Log.debug(.hid, "device mode: read failed (\(error)) — will retry next probe")
            return
        }
        checkedDeviceMode = true
        guard let mode = Razer.DeviceMode(rawValue: raw) else {
            Log.warn("device mode: unrecognized value 0x\(String(raw, radix: 16)) — leaving alone")
            return
        }
        guard mode != .normal else {
            Log.info(.hid, "device mode: \(mode.label) — side buttons will emit standard HID")
            return
        }
        // driver / factory-test → repair.
        Log.warn("device mode: mouse is in \(mode.label) mode (0x\(String(raw, radix: 16))) — buttons 4/5 emit no macOS event in this state. Resetting to normal.")
        do {
            try await service.setDeviceMode(.normal, profile: profile)
            let after = try await service.deviceModeRaw(profile: profile)
            if after == Razer.DeviceMode.normal.rawValue {
                // Routine, not an error: Synapse puts the mouse in driver
                // mode whenever it runs and only restores normal mode on a
                // clean quit, so a mouse coming back from Windows is
                // expected to need this. Same check-then-set Synapse does
                // on every connect and resume. No HUD.
                Log.info(.hid, "device mode: reset to normal — buttons 4/5 should work now")
                // A host that left driver mode on also owned the on-board
                // bindings; re-read them before trusting our cache.
                firmwareBindingsRead = false
            } else {
                Log.warn("device mode: reset did not stick (still 0x\(String(after, radix: 16)))")
                checkedDeviceMode = false
            }
        } catch {
            Log.warn("device mode: reset failed (\(error))")
            checkedDeviceMode = false
        }
    }
    /// Set true when we want to push disk state onto the mouse but the
    /// device is asleep or otherwise unreachable at the moment. `markAlive`
    /// consumes this on the next wake so any deferred applyActiveProfile
    /// gets a chance to run once HID transactions can actually complete.
    private var needsInitialApply = false
    /// Payload of a user-initiated apply that couldn't complete because
    /// the mouse's HID endpoint was saturated (input reports pushed our
    /// feature reports out). `markAlive` retries with this on the next
    /// wake so the user doesn't have to nudge the app manually.
    ///
    /// Tagged with the profile UUID the payload was captured under so a
    /// wake retry that lands after the user (or auto-switch) moved to a
    /// different profile doesn't silently commit the old profile's
    /// buttons/scroll/dpi into whatever profile is active now. That was
    /// the "macOS profile got overwritten by Minecraft's settings
    /// overnight" bug — Minecraft's deferred apply retried while macOS
    /// was live and `mergeNonLighting` wrote Minecraft's values into
    /// macOS on disk.
    private var pendingApply: (id: UUID, settings: AppSettings)? = nil
    /// When `pendingApply` was parked. Over Bluetooth the battery poll keeps
    /// `awake` true, so there is no wake edge to retry on; the pump retries
    /// once this is `btPendingRetryDelay` old instead.
    private var pendingApplyAt: Date = .distantPast
    private let btPendingRetryDelay: TimeInterval = 10
    /// Bluetooth DPI-button reconcile ceiling from input activity. GATT
    /// shares the radio with the mouse's own input reports, so this is
    /// slower than the dongle's `activityStageReconcileTTL`.
    private let btActivityStageReconcileTTL: TimeInterval = 3
    /// Set on entering Bluetooth; the vendor channel's first ready event
    /// after that does the full push. Later reattaches (radio naps) only
    /// re-read state instead of rewriting the profile to flash.
    private var btNeedsFullPush = false
    /// Connection HUD deferred from wireHotplug. Set when the transport
    /// starts enumerating (dongle plug-in, BT pairing) but we haven't
    /// verified the mouse is actually behind it yet. `markAlive`
    /// consumes this on the first real mouse signal so the "Connected"
    /// HUD only fires once we know the mouse itself is there — a bare
    /// dongle-with-off-mouse is not "connected" from the user's POV.
    private var pendingConnectionHUDKind: ConnectionKind? = nil

    // MARK: - Bluetooth battery

    private func pollBluetoothBattery() {
        guard status.connection == .bluetooth else { return }
        // While the BT device stays enumerated by macOS, the pairing is
        // active and the OS believes the mouse is reachable. Treat every
        // poll tick as a wake signal regardless of whether we successfully
        // pulled a battery number — otherwise the tray drifts to the
        // sleep icon whenever the battery property is momentarily missing
        // (right after pair, quiet browsing sessions with no clicks, etc)
        // even though the mouse itself is fine. Hotplug's `.none`
        // transition is what actually flips awake off when the mouse
        // truly disconnects.
        markAlive()
        if let pct = BluetoothBattery.read() {
            setSmoothedBattery(pct)
        }
    }

    private func probe(profile requestedProfile: RetryProfile) async {
        guard status.connection == .dongle, !probeInFlight else {
            // Suppress the log during a stream of skips — a busy period
            // (input activity + slow HID answer) can otherwise print
            // "probe: skip" many times a second and drown the log. Only
            // log the first skip in a burst.
            if !probeSkipLogged {
                probeSkipLogged = true
                Log.info("probe: skip (conn=\(status.connection.rawValue) inFlight=\(probeInFlight))")
            }
            return
        }
        probeSkipLogged = false
        probeInFlight = true
        defer { probeInFlight = false }
        // Cold-start override: when nothing has been read from the mouse
        // yet (fresh launch, fresh dongle-plug) the mouse's radio is
        // often napping. Short profile (6 × 120 ms = 720 ms) doesn't
        // outlast a nap, so battery reads silently timed out every
        // launch. Escalate to .full (~5 s ceiling) on the very first
        // read so we ride out the nap and populate the UI.
        let profile: RetryProfile = (status.firmware == nil) ? .full : requestedProfile
        // Will this probe actually touch the radio? Each read below is behind
        // its own guard, so a probe that arrives while everything is still
        // fresh does no HID work at all — it just emits begin/done. At the
        // 5 s `dongleKeepaliveTTL` against a 45 s `batteryTTL`, roughly two
        // thirds of all probes are exactly that: in one 31-minute sample, 115
        // probes produced only 40 battery reads, and the begin/done pairs were
        // 12% of the whole log. That crowds out genuinely useful history
        // inside the 1 MB rotation budget, so a no-op probe logs at `.debug`
        // and stays out of the file unless someone is actually debugging.
        let willReadBattery = status.battery == nil
            || Date().timeIntervalSince(lastBatteryReadAt) > batteryTTL
        let doesWork = status.firmware == nil || status.serial == nil
            || willReadBattery || !checkedDeviceMode || !syncedFromMouse
        if doesWork {
            Log.info("probe: begin (profile=\(profile.maxRetryOut) attempts, requested=\(requestedProfile.maxRetryOut))")
        } else {
            Log.debug(.hid, "probe: begin (no-op — nothing stale)")
        }
        // Ask the receiver first, as Synapse does. When it says the mouse
        // is not linked (asleep, off, or on Bluetooth) skip the mouse reads
        // instead of retrying them until they time out.
        if doesWork, await service.mouseLinked() == false {
            Log.info("probe: receiver reports mouse not linked — skipping reads")
            if Date().timeIntervalSince(lastActivity) >= recentInputGrace { status.awake = false }
            return
        }
        do {
            if status.firmware == nil {
                let fw = try await service.firmware(profile: profile).string
                status.firmware = fw
                Log.info("probe: firmware=\(fw)")
            }
            if status.serial == nil {
                status.serial = try? await service.serial(profile: profile)
                Log.info("probe: serial=\(status.serial ?? "?")")
            }
            if Date().timeIntervalSince(lastBatteryReadAt) > batteryTTL || status.battery == nil {
                let pct = try await service.batteryPercent(profile: profile)
                Log.info("probe: batteryPercent raw=\(pct)")
                setSmoothedBattery(pct)
                lastBatteryReadAt = Date()
            }
            // Verify the device-mode latch before anything else reads state.
            // A mouse still in Synapse's driver mode has dead side buttons
            // until this resets it, and the user has no way to discover that
            // on their own.
            await ensureNormalDeviceMode(profile: profile)
            // First successful probe: pull the mouse's actual onboard state
            // into the UI so users see their real settings, not our defaults.
            // Fresh install only: pull the mouse's on-board state so the
            // first profile starts from the user's real settings. With a
            // saved profile the Mac wins and applyActiveProfile pushes it;
            // Refresh still imports from the mouse on request.
            if !syncedFromMouse {
                if SettingsStore.shared.loadedFromDisk {
                    syncedFromMouse = true
                } else {
                    syncedFromMouse = await syncFromHardware(profile: profile)
                }
            }
            if !firmwareBindingsRead, autoApplyTask == nil, !applyInFlight {
                do {
                    try await syncFirmwareBindings(SettingsStore.shared.current.buttons, profile: profile)
                } catch {
                    Log.warn("probe: button binding sync failed (\(error)) — event tap handles buttons for now")
                }
            }
            status.error = nil
            // Cooldown resets on any successful probe — the mouse is
            // reachable, so we don't need to space out follow-up requests.
            lastProbeFailedAt = .distantPast
            markAlive()
            // Same info/debug split as `begin` above — keep the pair together
            // so the log never shows a lone half of a probe.
            if doesWork {
                Log.info("probe: done (battery=\(status.battery.map { "\($0)%" } ?? "nil"))")
            } else {
                Log.debug(.hid, "probe: done (no-op)")
            }
        } catch let e as DeviceError {
            handleProbeError(e, profile: profile)
        } catch {
            status.error = String(describing: error)
            lastProbeFailedAt = Date()
            Log.error("probe error: \(error)")
        }
    }

    /// Read hardware state (DPI stages, poll rate, idle time) and overwrite
    /// the persisted settings so the UI reflects what's on the mouse rather
    /// than whatever the JSON defaults were.
    ///
    /// **Never runs while a user edit is pending or in-flight** — otherwise
    /// the hardware reads (which take a couple hundred ms) return values
    /// that predate the user's edit, and we silently revert the edit right
    /// after the apply lands. The old code did exactly that: user drags
    /// slider → apply(new) queues → first probe finishes → syncFromHardware
    /// reads OLD value from mouse → writes OLD back to disk. Phantom
    /// snap-back on first launch after cold plug.
    /// Returns true when the hardware values were committed.
    @discardableResult
    private func syncFromHardware(profile: RetryProfile) async -> Bool {
        // Any pending or in-flight user edit blocks the sync — pick it up
        // on the next probe once the user has settled.
        guard autoApplyTask == nil, !applyInFlight else {
            Log.info("syncFromHardware: skipping — user edit in flight")
            return false
        }
        // Snapshot the active profile so a mid-flight profile switch can't
        // steer the imported hardware state into the wrong profile. When
        // the user switches profiles, applyActiveProfile immediately pushes
        // the new profile to the mouse — importing what the mouse held
        // moments ago (the old profile) into the new profile would then
        // overwrite the new one with the old.
        let intendedProfileID = SettingsStore.shared.file.activeID
        do {
            let hwStages = try await service.dpiStages(profile: profile)
            let hwPoll   = try await service.pollRate(profile: profile)
            let hwIdle   = try? await service.idleMinutes(profile: profile)
            let hwLowPower = try? await service.lowPowerPercent(profile: profile)

            // Second guard *after* the reads: the user may have started
            // editing while we were awaiting hardware. Committing now
            // would still land right on top of that edit.
            guard autoApplyTask == nil, !applyInFlight else {
                Log.info("syncFromHardware: skipping commit — user began editing during read")
                return false
            }
            guard SettingsStore.shared.file.activeID == intendedProfileID else {
                Log.info("syncFromHardware: skipping commit — activeID moved during read")
                return false
            }

            // Only overlay the specific fields we actually read, using an
            // atomic updateActive block. Everything else on disk survives
            // untouched — if any other field was mutated during the read
            // window (e.g. profile switch), we don't clobber it.
            let previousIdle = SettingsStore.shared.current.idleMinutes
            var newIdle = previousIdle
            SettingsStore.shared.updateActive { s in
                if !hwStages.stages.isEmpty {
                    s.dpi = DPIConfig(
                        activeStage: max(1, min(hwStages.stages.count, hwStages.active)),
                        stages: hwStages.stages.map { DPIStageValue(x: $0.x, y: $0.y) }
                    )
                }
                s.pollRateHz = hwPoll
                if let idle = hwIdle {
                    s.idleMinutes = idle
                    newIdle = idle
                }
                if let lp = hwLowPower { s.lowBattery.lowPowerPercent = max(5, min(100, lp)) }
            }
            if let idle = hwIdle { status.idleActual = idle }
            status.settings = SettingsStore.shared.current
            // `awakeTimeout` is derived from `idleMinutes`. If it just
            // changed and we already have a decay task in flight, re-arm
            // it so it uses the new window — otherwise a task scheduled
            // against the old (smaller) timeout can fire, decide it's
            // still within the new (larger) window, and exit without
            // rescheduling, leaving the tray stuck in "Connected" state
            // until the next input event.
            if newIdle != previousIdle && status.awake {
                armAwakeDecay()
            }
            let s = status.settings
            Log.info("synced settings from mouse: active=\(s.dpi.activeStage) count=\(s.dpi.stages.count) poll=\(s.pollRateHz)Hz idle=\(s.idleMinutes)m")
            return true
        } catch {
            Log.warn("syncFromHardware failed: \(error)")
            return false
        }
    }

    /// Battery smoothing lives in its own struct so the AA-voltage /
    /// swap-jump / upward-step-cap logic can be exercised in unit
    /// tests without spinning up the whole HID stack. See
    /// `BatterySmoother` for the rule set.
    private var batterySmoother = BatterySmoother()

    // ─── Low-battery ─────────────────────────────────────────────────
    //
    // Pure state-machine logic (latches, hysteresis, dim threshold cap,
    // AA-swap rebase) lives in `LowBatteryWatcher` — see
    // Sources/Monitors/LowBatteryWatcher.swift. This class owns the
    // watcher instance and translates emitted events into HID writes /
    // HUD calls, plus the RAM-dedup cache for the dim write.

    private var lowBatteryWatcher = LowBatteryWatcher()

    /// Cached last brightness written to the mouse RAM while dimming.
    /// Skips a redundant HID write when the watcher re-emits `applyDim`
    /// with the same target — matters because pollBluetoothBattery
    /// + probe drive the watcher every 30-45 s. Cleared on the
    /// `restoreBrightness` event so the next dim engagement always
    /// writes fresh.
    private var lastDimmedBrightness: Int? = nil

    /// True when the next `setSmoothedBattery` call should prime the
    /// watcher silently instead of running it as a live update. Set
    /// on transport connect (dongle / bluetooth) — the mouse may
    /// have drained during a period we weren't observing, and the
    /// first fresh reading shouldn't fire a HUD as if the drop just
    /// happened. Also set on profile switch when the battery is
    /// unknown, so the next successful read primes against the new
    /// profile's threshold.
    private var needsLowBatterySeed: Bool = true

    /// Batched smooth + threshold check. Every caller that would have
    /// written `status.battery = batterySmoother.smooth(pct)` routes through here
    /// so the alert / auto-dim behaviour rides on one code path.
    private func setSmoothedBattery(_ raw: Int) {
        let display = batterySmoother.smooth(raw)
        if status.battery != display {
            Log.info("battery: \(status.battery.map { "\($0)%" } ?? "nil") → \(display)% (raw=\(raw)%)")
            status.battery = display
        }
        // First reading of a new session (fresh launch, hotplug, or a
        // profile switch that arrived before we had a battery number):
        // prime the watcher instead of running a normal update. This
        // is what prevents a spurious "you crossed the threshold" HUD
        // from firing on every reconnect / app-focus profile switch
        // when the battery was ALREADY low — the drop happened while
        // we weren't watching, not just now.
        if needsLowBatterySeed {
            needsLowBatterySeed = false
            seedLowBatteryWatcher(pct: display)
        } else {
            checkLowBatteryEvent(display)
        }
    }

    /// Build a fresh `LowBatteryWatcher.Config` from the current
    /// active-profile settings. Extracted so the seed path and the
    /// live-update path build config the same way.
    private func lowBatteryConfig() -> LowBatteryWatcher.Config {
        LowBatteryWatcher.Config(
            alertEnabled: status.settings.lowBattery.alertEnabled,
            dimEnabled: status.settings.lowBattery.dimLEDEnabled,
            threshold: status.settings.lowBattery.threshold,
            currentBrightness: status.settings.lighting.brightness
        )
    }

    /// Silently prime the watcher's latches to match `pct` under the
    /// active profile's config. Alert HUD is suppressed; LED dim is
    /// still executed if the reading warrants it (hardware state
    /// tracks the profile immediately, only the notification is held).
    private func seedLowBatteryWatcher(pct: Int) {
        let cfg = lowBatteryConfig()
        Log.info("low-battery seed @ \(pct)% (threshold=\(cfg.threshold), dim=\(cfg.dimEnabled))")
        for event in lowBatteryWatcher.resetAndSeed(pct: pct, config: cfg) {
            switch event {
            case .applyDim(let target):
                Log.info("low-battery LED dim engaged (seed) → target=\(target)% (RAM)")
                Task { await self.applyLowBatteryDim(target: target) }
            case .restoreBrightness:
                // Seeding into a profile that doesn't want the dim while the
                // LED is currently held dim. Must be honoured, not dropped:
                // the dim write is RAM-scoped and doesn't move `lastApplied`,
                // so `apply()` computes `brightChanged == false` whenever the
                // two profiles share a brightness value and would leave the
                // LED half-dark indefinitely.
                Log.info("low-battery LED dim not wanted by seeded profile — restoring brightness")
                lastDimmedBrightness = nil
                Task { await self.restoreLightingAfterLowBattery() }
            case .showHUD:
                // resetAndSeed deliberately never fires the alert HUD — the
                // reading didn't drop, the threshold under it moved.
                break
            }
        }
    }

    private func checkLowBatteryEvent(_ pct: Int) {
        let cfg = lowBatteryConfig()
        for event in lowBatteryWatcher.update(pct: pct, config: cfg) {
            switch event {
            case .showHUD(let p):
                Log.info("low-battery HUD at \(p)% (threshold=\(cfg.threshold))")
                SystemHUD.shared.showBatteryPercent(p)
            case .applyDim(let target):
                Log.info("low-battery LED dim engaged → target=\(target)% (RAM)")
                Task { await self.applyLowBatteryDim(target: target) }
            case .restoreBrightness:
                Log.info("low-battery LED dim cleared — restoring brightness")
                lastDimmedBrightness = nil
                Task { await self.restoreLightingAfterLowBattery() }
            }
        }
    }

    /// Cut brightness in half via a RAM write — no flash, safe on repeat.
    /// `target` is computed by the watcher at decision time so mid-Task
    /// brightness changes don't get folded into the dim math.
    private func applyLowBatteryDim(target: Int) async {
        guard let ch = vendor else { return }
        if lastDimmedBrightness == target { return }
        // LED is held off; remember the dim level for when it comes back.
        if lightsHeldOff { lastDimmedBrightness = target; return }
        do {
            try await ch.writeBrightness(percent: target, storage: .ram)
            lastDimmedBrightness = target
            Log.info("low-battery: dimmed LED to \(target)% (RAM)")
        } catch {
            Log.warn("low-battery: dim write failed: \(error)")
        }
    }

    /// Restore LED to the user's committed brightness. RAM write so we
    /// don't spam flash — the value already lives on the mouse's onboard
    /// state; this just repaints the RAM copy.
    private func restoreLightingAfterLowBattery() async {
        guard let ch = vendor, !lightsHeldOff else { return }
        let target = status.settings.lighting.brightness
        do {
            try await ch.writeBrightness(percent: target, storage: .ram)
            Log.info("low-battery cleared: restored LED to \(target)% (RAM)")
        } catch {
            Log.warn("low-battery: restore write failed: \(error)")
        }
    }

    private func handleProbeError(_ e: DeviceError, profile: RetryProfile) {
        lastProbeFailedAt = Date()
        // Fresh input activity is authoritative — the mouse is definitely
        // alive if events are landing right now. Feature-report timeouts
        // during that window are radio contention, not a sleep signal.
        let recentInput = Date().timeIntervalSince(lastActivity) < recentInputGrace
        switch e {
        case .noResponse:
            // Short-profile probe with no recent input → mouse is asleep;
            // reflect immediately so the tray shows Idle without waiting
            // for the decay timer. With recent input we hold the awake
            // signal; this is the fix for the "tray icon flickers on
            // wake and battery never updates" bug.
            if !recentInput { status.awake = false }
            // Only surface no-response errors from user-initiated full
            // profiles — background short probes hitting the noResponse
            // ceiling are normal. Never overwrite a *real* pre-existing
            // error (permission revoke, I/O fault): only clear the field
            // when what's there looks like a stale sleep hint.
            if profile.maxRetryOut > RetryProfile.short.maxRetryOut && !recentInput {
                status.error = String(describing: e)
            } else if let existing = status.error,
                      existing.contains("asleep") || existing.contains("unreachable") {
                status.error = nil
            }
            // Log even though it's expected during radio nap — silence
            // here was what made "battery reads went dark" invisible
            // in prior debugging rounds.
            Log.info("probe: noResponse (recentInput=\(recentInput) attempts=\(profile.maxRetryOut) awake=\(status.awake))")
        case .notPermitted:
            status.error = String(describing: e)
            Log.warn("probe: \(e)")
        default:
            status.error = String(describing: e)
            if !recentInput { status.awake = false }
            Log.warn("probe: \(e)")
        }
    }
}
