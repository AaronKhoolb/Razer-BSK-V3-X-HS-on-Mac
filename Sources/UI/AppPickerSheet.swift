import SwiftUI
import AppKit

/// One app the user can link to a profile.
struct PickableApp: Identifiable, Hashable {
    let key: String          // bundle id, or "exe:<name>" for a bare process
    let name: String
    let icon: NSImage
    let running: Bool
    var id: String { key }
    static func == (a: PickableApp, b: PickableApp) -> Bool { a.key == b.key }
    func hash(into h: inout Hasher) { h.combine(key) }
}

enum AppCatalog {
    /// Running apps the user can see (Dock apps, plus bare processes like a
    /// Java game that never registers as a regular app) and every installed
    /// app in the usual Applications folders. Background agents, helpers and
    /// XPC services are left out.
    static func load(excluding linked: Set<String>) -> [PickableApp] {
        var out: [String: PickableApp] = [:]
        let me = Bundle.main.bundleIdentifier

        // PIDs that own an on-screen window: keeps a bare Java game, drops
        // background agents like GamePolicyAgent.
        let windowPIDs = Set(((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                          kCGNullWindowID) as? [[String: Any]]) ?? [])
            .filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
            .compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })

        for app in NSWorkspace.shared.runningApplications {
            let key: String
            if let bid = app.bundleIdentifier, !bid.isEmpty, app.bundleURL?.pathExtension == "app" {
                guard app.activationPolicy == .regular else { continue }
                key = bid
            } else if let exe = app.executableURL?.lastPathComponent, !exe.isEmpty,
                      windowPIDs.contains(app.processIdentifier) {
                key = "exe:\(exe)"
            } else { continue }
            guard key != me, !linked.contains(key) else { continue }
            let dock = TriggerAppIcon.dockOverrides(pid: app.processIdentifier)
            let name = dock.name ?? app.localizedName ?? key
            let icon = dock.icon
                ?? (app.bundleURL?.pathExtension == "app" ? app.icon : nil)
                ?? NSWorkspace.shared.icon(for: .application)
            out[key] = PickableApp(key: key, name: name, icon: icon, running: true)
        }

        let fm = FileManager.default
        let roots = ["/Applications", "/Applications/Utilities", "/System/Applications",
                     "/System/Applications/Utilities",
                     fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for item in items where item.hasSuffix(".app") {
                let url = URL(fileURLWithPath: root).appendingPathComponent(item)
                guard let bundle = Bundle(url: url), let bid = bundle.bundleIdentifier,
                      bid != me, out[bid] == nil, !linked.contains(bid) else { continue }
                let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                out[bid] = PickableApp(key: bid, name: name,
                                       icon: NSWorkspace.shared.icon(forFile: url.path), running: false)
            }
        }
        return out.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Section letter: A–Z, "#" for anything else (digits, symbols). Chinese
    /// names go under the first letter of their pinyin.
    static func letter(for name: String) -> String {
        let latin = name.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? name
        guard let c = latin.uppercased().first, c.isASCII, c.isLetter else { return "#" }
        return String(c)
    }
}

/// Searchable app picker: icon + name rows, "Open now" first, then A–Z
/// sections with a letter index on the right.
struct AppPickerSheet: View {
    let linked: Set<String>
    let onPick: (String) -> Void
    let onBrowse: () -> Void
    let onCancel: () -> Void

    @State private var apps: [PickableApp] = []
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var filtered: [PickableApp] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return apps }
        return apps.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.key.localizedCaseInsensitiveContains(q)
        }
    }

    private var sections: [(title: String, apps: [PickableApp])] {
        let list = filtered
        var result: [(String, [PickableApp])] = []
        let running = list.filter(\.running)
        if !running.isEmpty && query.isEmpty {
            result.append((String(localized: "Open now"), running))
        }
        let rest = query.isEmpty ? list.filter { !$0.running } : list
        let grouped = Dictionary(grouping: rest) { AppCatalog.letter(for: $0.name) }
        for key in grouped.keys.sorted(by: { ($0 == "#" ? "~" : $0) < ($1 == "#" ? "~" : $1) }) {
            result.append((key, grouped[key]!))
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Add app").font(.system(size: 14, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 10)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search apps", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.12)))
            .padding(.horizontal, 16).padding(.bottom, 8)

            Divider()

            if apps.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filtered.isEmpty {
                Text("No matching apps.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    HStack(spacing: 0) {
                        List {
                            ForEach(sections, id: \.title) { section in
                                Section(section.title) {
                                    ForEach(section.apps) { app in row(app) }
                                }
                                .id(section.title)
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)

                        if query.isEmpty { letterIndex(proxy) }
                    }
                }
            }

            Divider()
            HStack {
                Button("Other…") { onBrowse() }
                    .help("Pick an app from anywhere on disk")
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 420, height: 520)
        .liquidGlassSheet()
        .task {
            let linked = linked
            apps = await Task.detached { AppCatalog.load(excluding: linked) }.value
            searchFocused = true
        }
    }

    private func row(_ app: PickableApp) -> some View {
        Button {
            onPick(app.key)
        } label: {
            HStack(spacing: 10) {
                Image(nsImage: app.icon).resizable().interpolation(.high)
                    .frame(width: 26, height: 26)
                Text(app.name).font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverPointer()
    }

    private func letterIndex(_ proxy: ScrollViewProxy) -> some View {
        let titles = sections.map(\.title).filter { $0.count == 1 }
        return VStack(spacing: 1) {
            ForEach(titles, id: \.self) { t in
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { proxy.scrollTo(t, anchor: .top) }
                } label: {
                    Text(t).font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 18)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.trailing, 4)
        .frame(maxHeight: .infinity)
    }
}
