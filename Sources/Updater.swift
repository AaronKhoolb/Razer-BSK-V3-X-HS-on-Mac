import AppKit
import Security

/// Checks GitHub Releases for a newer version and installs it in place.
///
/// Install = download the release's `.app.zip`, unpack it, check that its
/// signature is valid and comes from the same signer as the running app,
/// swap the bundle, relaunch. Keeping the signer the same is what lets macOS
/// keep the Accessibility / Input Monitoring grants across the update.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    struct Release: Equatable {
        let version: String
        let pageURL: URL
        let zipURL: URL
    }

    enum State: Equatable {
        case idle, checking, upToDate, available(Release), installing, failed(String)
    }

    @Published private(set) var state: State = .idle

    static let autoCheckKey = "bskv3xhs.autoCheckUpdates"
    var autoCheck: Bool {
        get { UserDefaults.standard.object(forKey: Self.autoCheckKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.autoCheckKey); objectWillChange.send() }
    }

    var available: Release? {
        if case .available(let r) = state { return r }
        return nil
    }

    nonisolated static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static let latestAPI = URL(string: "https://api.github.com/repos/AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac/releases/latest")!
    private var timer: Timer?

    private init() {}

    /// Check now if auto-check is on, then every 12 hours.
    func startAutomaticChecks() {
        guard autoCheck else { return }
        Task { await check() }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.autoCheck else { return }
                Task { await self.check() }
            }
        }
    }

    func check() async {
        if case .installing = state { return }
        // A periodic re-check that fails (offline) must not hide an update
        // we already found; keep offering it.
        let known = available
        state = .checking
        do {
            #if DEBUG
            // Test hook: `defaults write local.bskv3xhs BSKUpdateFeedURL <url>`
            // points the check at a local copy of the releases/latest JSON.
            let feed = UserDefaults.standard.string(forKey: "BSKUpdateFeedURL").flatMap(URL.init(string:)) ?? Self.latestAPI
            #else
            let feed = Self.latestAPI
            #endif
            var req = URLRequest(url: feed)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("BSKV3XHS-Updater", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse).map({ $0.statusCode == 200 }) ?? true else {
                throw UpdateError("GitHub returned HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            let release = try Self.parseRelease(data)
            if Self.isNewer(release.version, than: Self.currentVersion) {
                Log.info("update: \(release.version) available (running \(Self.currentVersion))")
                state = .available(release)
            } else {
                state = .upToDate
            }
        } catch {
            Log.warn("update: check failed: \(error)")
            state = known.map(State.available) ?? .failed(String(describing: error))
        }
    }

    func install() async {
        guard let release = available else { return }
        state = .installing
        var work: URL?
        do {
            let newApp = try await download(release)
            work = newApp.deletingLastPathComponent()
            // Unzip already ran off the main thread; signature checks on a
            // whole bundle take long enough to stall the UI too.
            try await Task.detached(priority: .userInitiated) {
                try Self.verify(newApp, ownRequirement: Self.runningCertRequirement(),
                                bundleID: Self.bundleID, minimumVersion: release.version)
            }.value
            try replaceRunningApp(with: newApp)
            Log.info("update: installed \(release.version), relaunching")
            relaunch()
        } catch {
            Log.warn("update: install failed: \(error)")
            if let work { try? FileManager.default.removeItem(at: work) }
            state = .failed(String(describing: error))
        }
    }

    // MARK: - Parsing / version compare (internal for tests)

    nonisolated static func parseRelease(_ data: Data) throws -> Release {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        struct Payload: Decodable { let tag_name: String; let html_url: URL; let assets: [Asset] }
        let p = try JSONDecoder().decode(Payload.self, from: data)
        guard let zip = p.assets.first(where: { $0.name.hasSuffix(".app.zip") }) else {
            throw UpdateError("release \(p.tag_name) has no .app.zip asset")
        }
        guard zip.browser_download_url.scheme == "https" else {
            throw UpdateError("release asset is not served over https")
        }
        let version = p.tag_name.hasPrefix("v") ? String(p.tag_name.dropFirst()) : p.tag_name
        return Release(version: version, pageURL: p.html_url, zipURL: zip.browser_download_url)
    }

    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - Install steps

    private func download(_ release: Release) async throws -> URL {
        let (tmpZip, resp) = try await URLSession.shared.download(from: release.zipURL)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: tmpZip)
            throw UpdateError("download returned HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("bskv3xhs-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        do {
            try await Task.detached(priority: .userInitiated) {
                try Self.run("/usr/bin/ditto", ["-x", "-k", tmpZip.path, work.path])
            }.value
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw error
        }
        try? FileManager.default.removeItem(at: tmpZip)
        // The one .app in the zip, whatever the running copy is named (the
        // user may have renamed it in Finder).
        let apps = (try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "app" } ?? []
        guard apps.count == 1, let app = apps.first else {
            try? FileManager.default.removeItem(at: work)
            throw UpdateError("expected one .app in the downloaded zip, found \(apps.count)")
        }
        return app
    }

    /// The new bundle must have a valid signature, the same bundle id, and
    /// (when the running app is certificate-signed) the same leaf
    /// certificate, i.e. satisfy the running app's designated requirement
    /// minus any cdhash pin. Its own version must be at least the release's,
    /// so an older signed build can't be installed as an "update".
    nonisolated private static func verify(_ app: URL, ownRequirement: String?,
                                           bundleID: String, minimumVersion: String) throws {
        let newVersion = Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        guard !isNewer(minimumVersion, than: newVersion), isNewer(newVersion, than: currentVersion) else {
            throw UpdateError("downloaded app is version \(newVersion), expected \(minimumVersion); not installing")
        }
        var newCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &newCode) == errSecSuccess, let newCode else {
            throw UpdateError("can't read the new app's signature")
        }
        let strict = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let rc = SecStaticCodeCheckValidity(newCode, strict, nil)
        guard rc == errSecSuccess else { throw UpdateError("new app's signature is invalid (\(rc))") }

        // Accept the project release certificate, or whatever certificate
        // signed the running build (a maintainer's local build).
        var candidates = ["identifier \"\(bundleID)\" and certificate leaf = H\"\(Self.releaseCertSHA1)\""]
        if let own = ownRequirement { candidates.append(own) }
        for text in candidates {
            var req: SecRequirement?
            if SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req,
               SecStaticCodeCheckValidity(newCode, [], req) == errSecSuccess {
                return
            }
        }
        throw UpdateError("new app is not signed by the BSK V3 X HS release certificate; not installing")
    }

    nonisolated private static var bundleID: String { Bundle.main.bundleIdentifier ?? "local.bskv3xhs" }

    /// The running app's designated requirement, when it names a certificate
    /// (an ad-hoc build's requirement is a cdhash no other build can meet).
    nonisolated private static func runningCertRequirement() -> String? {
        AppRelaunch.designatedRequirement().flatMap { $0.contains("certificate") ? $0 : nil }
    }

    /// SHA-1 of the "BSK V3 X HS Release" certificate that release.sh signs with.
    nonisolated static let releaseCertSHA1 = "a0b1a540dcd011b804f89a8d06cc7b2f2775472d"

    private func replaceRunningApp(with newApp: URL) throws {
        let current = Bundle.main.bundleURL
        guard FileManager.default.isWritableFile(atPath: current.deletingLastPathComponent().path) else {
            throw UpdateError("no write access to \(current.deletingLastPathComponent().path)")
        }
        _ = try FileManager.default.replaceItemAt(current, withItemAt: newApp)
        try? FileManager.default.removeItem(at: newApp.deletingLastPathComponent())
    }

    private func relaunch() {
        AppRelaunch.relaunch { [weak self] err in
            self?.state = .failed("installed, but relaunch failed: \(String(describing: err)). Quit and reopen the app.")
        }
    }

    nonisolated private static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw UpdateError("\((tool as NSString).lastPathComponent) exited \(p.terminationStatus)")
        }
    }
}

struct UpdateError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
