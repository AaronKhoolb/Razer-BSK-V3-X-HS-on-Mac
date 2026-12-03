import AppKit
import ApplicationServices
import IOKit.hid
import Security
import Combine

/// Live state of the two TCC permissions the app depends on, plus the
/// recovery path for the case System Settings can't fix on its own.
///
/// TCC records a grant together with the code-signing requirement of the
/// binary that received it. When a new build has a different signature
/// (every ad-hoc build does, and so does a switch between signing
/// identities), the old record no longer matches: System Settings still
/// shows the switch as on, toggling it changes nothing, and the app is
/// reported as denied. Accessibility in that state also never re-prompts.
/// The only fix is to delete the app's records (`tccutil reset`, which a
/// normal user may run for their own apps) and request again, which is what
/// `fixInputMonitoring()` / `fixAccessibility()` do.
@MainActor
final class Permissions: ObservableObject {
    static let shared = Permissions()

    @Published private(set) var inputMonitoring: IOHIDAccessType = kIOHIDAccessTypeUnknown

    var inputMonitoringGranted: Bool { inputMonitoring == kIOHIDAccessTypeGranted }

    /// Input Monitoring state when the process started. The HID managers in
    /// Device / Hotplug / InputActivity are opened once at launch, and an
    /// open made without access stays useless after the grant, so a grant
    /// that arrives later is applied by relaunching.
    private let grantedAtLaunch: Bool
    private let trustedAtLaunch = AXIsProcessTrusted()
    private var timer: Timer?
    private var trustWatch: AnyCancellable?

    /// Set before a relaunch that follows a `tccutil reset`: the next process
    /// asks for both permissions. A request only shows a prompt from a
    /// process that hasn't already been told "denied" — macOS caches the
    /// answer per process, so asking again in the same process after the
    /// reset silently returns false and never adds the app to the list.
    private static let requestOnLaunchKey = "bskv3xhs.requestPermissionsOnLaunch"

    private init() {
        grantedAtLaunch = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        if UserDefaults.standard.bool(forKey: Self.requestOnLaunchKey) {
            UserDefaults.standard.removeObject(forKey: Self.requestOnLaunchKey)
            requestBoth()
        } else if repairAfterSignatureChange() {
            return   // relaunching
        }
        refresh()
        if !grantedAtLaunch || !trustedAtLaunch { startWatchdog() }
        // Granting Accessibility also gives the app Input Monitoring access,
        // but only to processes started after the grant. When Input
        // Monitoring was missing at launch, relaunch as soon as Accessibility
        // is granted so the mouse connects without the user restarting.
        trustWatch = ButtonMap.shared.$accessibilityTrusted
            .removeDuplicates()
            .dropFirst()
            .filter { $0 }
            .sink { [weak self] _ in
                guard let self, !self.grantedAtLaunch else { return }
                self.relaunch(reason: "Accessibility granted")
            }
    }

    /// Turning a permission switch on in System Settings kills the app
    /// outright (no quit event, no "Quit & Reopen" for a menu-bar app), and
    /// nothing starts it again. While a permission is missing, a small
    /// watchdog shell waits for this process to end and reopens the app,
    /// unless it ended through a normal quit (`markCleanExit`) or died within
    /// 10 s of starting (so a crash at launch can't loop).
    ///
    /// The watchdog runs as its own launchd job (`launchctl submit`). A
    /// child process doesn't work: macOS ends the app's whole job, children
    /// included.
    private func startWatchdog() {
        let label = "local.bskv3xhs.watchdog"
        let script = """
            start=$(date +%s)
            while kill -0 "$1" 2>/dev/null; do sleep 0.5; done
            if [ -e "$3" ]; then rm -f "$3"
            elif [ $(( $(date +%s) - start )) -ge 10 ]; then sleep 1; /usr/bin/open "$2"
            fi
            /bin/launchctl remove "$4"
            """
        // Replace a watchdog left over from an earlier run.
        run("/bin/launchctl", ["remove", label])
        let ok = run("/bin/launchctl", ["submit", "-l", label, "--", "/bin/sh", "-c", script, "sh",
                                        String(ProcessInfo.processInfo.processIdentifier),
                                        Bundle.main.bundlePath, Self.cleanExitMarker.path, label])
        if ok {
            Log.info("permissions: watchdog started (reopens the app if macOS quits it after a grant)")
        } else {
            Log.warn("permissions: watchdog failed to start")
        }
    }

    @discardableResult
    private func run(_ tool: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit() } catch { return false }
        return p.terminationStatus == 0
    }

    private static var cleanExitMarker: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("bskv3xhs-clean-exit-\(ProcessInfo.processInfo.processIdentifier)")
    }

    /// Called from applicationWillTerminate. macOS's "Quit & Reopen" after a
    /// grant arrives as an ordinary quit, so a quit that follows a grant made
    /// during this run is left for the watchdog to reopen. Any other quit is
    /// final.
    static func markCleanExit() {
        guard !shared.grantedSinceLaunch else {
            Log.info("permissions: quitting after a permission grant — watchdog will reopen the app")
            return
        }
        FileManager.default.createFile(atPath: cleanExitMarker.path, contents: nil)
    }

    var grantedSinceLaunch: Bool {
        (!grantedAtLaunch && IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)
            || (!trustedAtLaunch && AXIsProcessTrusted())
    }

    private func requestBoth() {
        let im = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let ax = AXIsProcessTrustedWithOptions(opts)
        Log.info("permissions: requested after reset (inputMonitoring=\(im) accessibility=\(ax))")
    }

    private static let signatureKey = "bskv3xhs.lastSignature"

    /// First launch of a build with a different signature than last time
    /// (an update from an ad-hoc release, a switch of signing cert): any
    /// permission that is now missing is most likely a stale record, so
    /// clear it and ask again, without waiting for the user to notice.
    /// Runs once per signature; a later deliberate "deny" is left alone.
    /// Returns true when it reset something and is relaunching.
    private func repairAfterSignatureChange() -> Bool {
        let sig = Self.currentSignature()
        let d = UserDefaults.standard
        let last = d.string(forKey: Self.signatureKey)
        d.set(sig, forKey: Self.signatureKey)
        // No stored value = first launch of a build with this code (also the
        // upgrade from 0.5.0 and older, which never stored one).
        guard last != sig else { return false }
        Log.info("permissions: signature changed since last launch (\(last ?? "none") → \(sig))")
        let ax = AXIsProcessTrusted()
        guard !grantedAtLaunch || !ax else { return false }
        if !grantedAtLaunch { resetRecord(service: "ListenEvent") }
        if !ax { resetRecord(service: "Accessibility") }
        UserDefaults.standard.set(true, forKey: Self.requestOnLaunchKey)
        relaunch(reason: "cleared stale permission records")
        return true
    }

    private static func currentSignature() -> String {
        AppRelaunch.designatedRequirement() ?? "unknown"
    }

    func refresh() {
        inputMonitoring = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        if inputMonitoringGranted {
            timer?.invalidate(); timer = nil
            if !grantedAtLaunch { relaunch(reason: "Input Monitoring granted") }
        } else if timer == nil {
            // Poll only while access is missing; one TCC query every 2 s.
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    /// This process already holds a cached "denied", so a request from it
    /// can't prompt. Clear the record and ask from a fresh process instead.
    func fixInputMonitoring() {
        resetRecord(service: "ListenEvent")
        UserDefaults.standard.set(true, forKey: Self.requestOnLaunchKey)
        relaunch(reason: "Grant Input Monitoring clicked")
    }

    func fixAccessibility() {
        resetRecord(service: "Accessibility")
        ButtonMap.shared.requestTrust()
        openSettings(anchor: "Privacy_Accessibility")
    }

    // MARK: - Private

    /// Delete this app's own TCC record for `service`. Safe to call whenever
    /// the permission is missing: there is no working grant to lose.
    private func resetRecord(service: String) {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", service, bundleID]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            Log.info("permissions: tccutil reset \(service) \(bundleID) → \(p.terminationStatus)")
        } catch {
            Log.warn("permissions: tccutil reset \(service) failed: \(error)")
        }
    }

    private func openSettings(anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func relaunch(reason: String) {
        Log.info("permissions: \(reason) — relaunching so the HID managers reopen with access")
        AppRelaunch.relaunch { Log.warn("permissions: relaunch failed: \(String(describing: $0))") }
    }
}

enum AppRelaunch {
    /// Designated requirement of the running app: bundle id + certificate
    /// for a cert-signed build, a cdhash for an ad-hoc one.
    nonisolated static func designatedRequirement() -> String? {
        var me: SecCode?, st: SecStaticCode?, dr: SecRequirement?, text: CFString?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &st) == errSecSuccess, let st,
              SecCodeCopyDesignatedRequirement(st, [], &dr) == errSecSuccess, let dr,
              SecRequirementCopyString(dr, [], &text) == errSecSuccess, let s = text as String?
        else { return nil }
        return s
    }

    /// Start a fresh instance of this bundle, then quit this one. Uses
    /// LaunchServices rather than a helper child process: children of an
    /// app are killed with it when it quits, so a "wait, then reopen" shell
    /// never got to reopen anything.
    @MainActor
    static func relaunch(completion: ((Error?) -> Void)? = nil) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.activates = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, error in
            DispatchQueue.main.async {
                if let error {
                    completion?(error)
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }
}
