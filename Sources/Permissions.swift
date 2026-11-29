import AppKit
import ApplicationServices
import IOKit.hid
import Security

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
    private var timer: Timer?

    private init() {
        grantedAtLaunch = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        repairAfterSignatureChange()
        refresh()
    }

    private static let signatureKey = "bskv3xhs.lastSignature"

    /// First launch of a build with a different signature than last time
    /// (an update from an ad-hoc release, a switch of signing cert): any
    /// permission that is now missing is most likely a stale record, so
    /// clear it and ask again, without waiting for the user to notice.
    /// Runs once per signature; a later deliberate "deny" is left alone.
    private func repairAfterSignatureChange() {
        let sig = Self.currentSignature()
        let d = UserDefaults.standard
        let last = d.string(forKey: Self.signatureKey)
        d.set(sig, forKey: Self.signatureKey)
        // No stored value = first launch of a build with this code (also the
        // upgrade from 0.5.0 and older, which never stored one).
        guard last != sig else { return }
        Log.info("permissions: signature changed since last launch (\(last ?? "none") → \(sig))")
        if !grantedAtLaunch {
            resetRecord(service: "ListenEvent")
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
        if !AXIsProcessTrusted() {
            resetRecord(service: "Accessibility")
            let opts = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
    }

    /// Designated requirement of the running app: bundle id + certificate
    /// for a cert-signed build, a cdhash for an ad-hoc one.
    private static func currentSignature() -> String {
        var me: SecCode?, st: SecStaticCode?, dr: SecRequirement?, text: CFString?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &st) == errSecSuccess, let st,
              SecCodeCopyDesignatedRequirement(st, [], &dr) == errSecSuccess, let dr,
              SecRequirementCopyString(dr, [], &text) == errSecSuccess, let s = text as String?
        else { return "unknown" }
        return s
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

    func fixInputMonitoring() {
        resetRecord(service: "ListenEvent")
        let asked = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        Log.info("permissions: Input Monitoring re-requested (granted=\(asked))")
        openSettings(anchor: "Privacy_ListenEvent")
        refresh()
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
