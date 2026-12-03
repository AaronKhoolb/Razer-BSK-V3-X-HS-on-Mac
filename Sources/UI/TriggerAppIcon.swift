import AppKit
import Darwin

/// Icon and name for a running process that sets them at launch with
/// `-Xdock:icon=` / `-Xdock:name=` (Java apps such as Minecraft started from
/// Prism Launcher). NSRunningApplication only knows the `java` binary's own
/// icon, so the arguments are read from the process itself.
///
/// Icons found this way are cached on disk per trigger key, so the profile
/// list still shows the game's icon after the game has quit.
enum TriggerAppIcon {
    /// Name and icon for a trigger key (bundle ID or `exe:<name>`).
    ///
    /// A running instance wins: its icon is the one shown in the Dock, which
    /// for a launcher-started Java game (Minecraft via Prism) is the game's
    /// icon set at runtime, not the generic `java` binary's. Otherwise fall
    /// back to the installed app bundle, then to a generic app icon.
    /// Views call this from `body` on every render. The lookup enumerates
    /// processes, reads their arguments and may write a PNG, so results are
    /// reused for a few seconds; an app that launches or quits still shows
    /// up on the next render after that.
    @MainActor
    static func resolve(_ triggerKey: String) -> (icon: NSImage?, name: String)? {
        let now = Date()
        if let hit = memo[triggerKey], now.timeIntervalSince(hit.at) < memoTTL { return hit.value }
        let value = lookup(triggerKey)
        memo[triggerKey] = (now, value)
        return value
    }
    @MainActor private static var memo: [String: (at: Date, value: (icon: NSImage?, name: String)?)] = [:]
    private static let memoTTL: TimeInterval = 3

    private static func lookup(_ triggerKey: String) -> (icon: NSImage?, name: String)? {
        let running = NSWorkspace.shared.runningApplications.filter { app in
            if triggerKey.hasPrefix("exe:") {
                return app.executableURL?.lastPathComponent == String(triggerKey.dropFirst(4))
            }
            return app.bundleIdentifier == triggerKey
        }
        // Several `java` processes may run (Gradle daemons, IDEs); prefer the
        // one that has a Dock icon, i.e. the game window.
        if let app = running.first(where: { $0.activationPolicy == .regular }) ?? running.first {
            let dock = dockOverrides(pid: app.processIdentifier)
            if let icon = dock.icon { store(icon, for: triggerKey) }
            let name = dock.name ?? app.localizedName ?? String(triggerKey.split(separator: ":").last ?? "")
            // A bare executable's own icon is the generic "exec" document;
            // only a bundled app's icon means anything.
            let own = app.bundleURL?.pathExtension == "app" ? app.icon : nil
            return (dock.icon ?? own, name)
        }
        if triggerKey.hasPrefix("exe:") {
            // Not running: show the icon cached the last time it was.
            return (cached(for: triggerKey), String(triggerKey.dropFirst(4)))
        }
        guard
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: triggerKey),
              let bundle = Bundle(url: url) else { return nil }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
        return (NSWorkspace.shared.icon(forFile: url.path), name)
    }


    static func dockOverrides(pid: pid_t) -> (icon: NSImage?, name: String?) {
        guard let args = arguments(pid: pid) else { return (nil, nil) }
        var iconPath: String?
        var name: String?
        for a in args {
            if a.hasPrefix("-Xdock:icon=") { iconPath = String(a.dropFirst("-Xdock:icon=".count)) }
            if a.hasPrefix("-Xdock:name=") { name = String(a.dropFirst("-Xdock:name=".count)) }
        }
        var icon: NSImage?
        if let p = iconPath, !p.isEmpty {
            let path = p.hasPrefix("/") ? p : (workingDirectory(pid: pid).map { ($0 as NSString).appendingPathComponent(p) } ?? p)
            icon = NSImage(contentsOfFile: path)
        }
        return (icon, name?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
    }

    // MARK: - Cache

    private static var cacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("local.bskv3xhs/trigger-icons", isDirectory: true)
    }

    private static func cacheURL(_ key: String) -> URL {
        let safe = key.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" }
        return cacheDir.appendingPathComponent(String(safe) + ".png")
    }

    static func store(_ icon: NSImage, for key: String) {
        guard let tiff = icon.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        let url = cacheURL(key)
        if (try? Data(contentsOf: url)) == png { return }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? png.write(to: url, options: .atomic)
    }

    static func cached(for key: String) -> NSImage? {
        NSImage(contentsOf: cacheURL(key))
    }

    // MARK: - Process info

    /// argv of another process owned by this user (KERN_PROCARGS2).
    private static func arguments(pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = MemoryLayout<Int32>.size
        while i < size, buf[i] != 0 { i += 1 }   // executable path
        while i < size, buf[i] == 0 { i += 1 }   // padding
        var args: [String] = []
        while args.count < argc, i < size {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }

    private static func workingDirectory(pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let n = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout<proc_vnodepathinfo>.size))
        guard n == MemoryLayout<proc_vnodepathinfo>.size else { return nil }
        return withUnsafePointer(to: info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }
}
