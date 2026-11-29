import SwiftUI
import AppKit
import UniformTypeIdentifiers

// ─── Profiles pane ───────────────────────────────────────────────────
//
// The one place where profile management lives: switch/add/rename/delete,
// bind apps to a profile so it auto-activates on focus, and pick the
// default profile that auto-switch falls back to when no rule matches.
//
// Kept out of DetailPanes.swift because ProfilePane is a full mini-screen
// on its own (three cards, a picker sheet, a delete confirmation) —
// crowding it into the shared file made both harder to navigate.

struct ProfilePane: View {
    @ObservedObject private var store = SettingsStore.shared
    /// Profile currently being renamed. UUID? so `.sheet(item:)` binds.
    @State private var renamingID: UUID? = nil
    @State private var renameDraft: String = ""
    /// Profile pending deletion — shown via `.confirmationDialog` so a
    /// misclick doesn't wipe a carefully-tuned profile.
    @State private var pendingDelete: Profile? = nil

    private var activeProfile: Profile? {
        store.file.profiles.first { $0.id == store.file.activeID }
    }

    var body: some View {
        Card(title: "Profiles") {
            VStack(spacing: 2) {
                ForEach(store.file.profiles) { p in profileRow(p) }
            }
            HStack(spacing: 8) {
                Button {
                    store.addProfile(name: suggestNewProfileName())
                } label: { Label("New profile", systemImage: "plus") }
                Button { importProfile() } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
                Spacer()
            }
            .buttonStyle(.bordered)
            .padding(.top, 4)
        }
        if let active = activeProfile {
            Card(title: "Auto-switch") { autoSwitchCardBody(active) }
        }
        EmptyView()
            .sheet(item: $renamingID) { id in
                RenameProfileSheet(name: $renameDraft) { newName in
                    let trimmed = newName.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { store.renameProfile(id, to: trimmed) }
                    renamingID = nil
                } onCancel: { renamingID = nil }
            }
            .confirmationDialog(
                pendingDelete.map { String(localized: "Delete profile \"\($0.name)\"?") } ?? "",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDelete
            ) { profile in
                Button("Delete", role: .destructive) {
                    store.deleteProfile(profile.id)
                    pendingDelete = nil
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: { _ in
                Text("This can't be undone. All settings on this profile will be lost.")
            }
    }

    // MARK: - Profile list

    /// One row per profile: click to make it active. Name, Default tag and
    /// the linked apps' icons on the left; every per-profile action lives in
    /// the "…" menu on the right, so the card has no row of global buttons
    /// that act on whichever profile happens to be active.
    @ViewBuilder
    private func profileRow(_ p: Profile) -> some View {
        let isActive = (p.id == store.file.activeID)
        let isDefault = (p.id == store.file.defaultID)
        HStack(spacing: 10) {
            Button {
                store.setActive(p.id)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(isActive ? Color.accentColor : Color.secondary.opacity(0.5))
                        .frame(width: 18)
                    Text(p.name)
                        .font(.system(size: 13, weight: isActive ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if isDefault {
                        Text("Default")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                    Spacer(minLength: 8)
                    linkedAppIcons(p)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverPointer()

            Menu {
                Button("Rename…") { renameDraft = p.name; renamingID = p.id }
                Button("Duplicate") { store.duplicateProfile(p.id) }
                Button("Export…") { exportProfile(p) }
                Divider()
                if isDefault {
                    Button("Stop using as default") { store.setDefaultProfile(nil) }
                } else {
                    Button("Use as default") { store.setDefaultProfile(p.id) }
                }
                Divider()
                Button("Delete…", role: .destructive) { pendingDelete = p }
                    .disabled(store.file.profiles.count <= 1)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Profile actions")
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isActive ? Color.accentColor.opacity(0.10) : Color.clear)
        )
        .hoverHighlight(cornerRadius: 8)
    }

    /// Up to four app icons, then "+N".
    @ViewBuilder
    private func linkedAppIcons(_ p: Profile) -> some View {
        let ids = p.triggerBundleIDs
        if !ids.isEmpty {
            HStack(spacing: -4) {
                ForEach(ids.prefix(4), id: \.self) { bid in
                    appIcon(resolved: resolveApp(bid)).frame(width: 18, height: 18)
                }
                if ids.count > 4 {
                    Text("+\(ids.count - 4)")
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                        .padding(.leading, 6)
                }
            }
            .help(ids.map { resolveApp($0)?.name ?? $0 }.joined(separator: ", "))
        }
    }

    private func suggestNewProfileName() -> String {
        // Match Synapse: "Profile 2", "Profile 3", … avoiding collisions.
        var n = store.file.profiles.count + 1
        var candidate = "Profile \(n)"
        while store.file.profiles.contains(where: { $0.name == candidate }) {
            n += 1
            candidate = "Profile \(n)"
        }
        return candidate
    }

    // MARK: - Import / export

    private func exportProfile(_ p: Profile) {
        let panel = NSSavePanel()
        panel.title = String(localized: "Export profile")
        panel.nameFieldStringValue = p.name + ".bskprofile.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.exportProfile(p.id).write(to: url, options: [.atomic])
        } catch {
            showError("Export failed", error)
        }
    }

    private func importProfile() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import profile")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.importProfile(from: Data(contentsOf: url))
        } catch {
            showError("Import failed", error)
        }
    }

    private func showError(_ title: String.LocalizationValue, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = String(localized: title)
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    // MARK: - Auto-switch card

    @ViewBuilder
    private func autoSwitchCardBody(_ active: Profile) -> some View {
        Text("When one of these apps comes to the front, \(active.name) turns on.")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        triggerAppsList(for: active)
        Menu {
            Button {
                pickAppToAdd(profileID: active.id)
            } label: {
                Label("Choose from Applications…", systemImage: "folder")
            }
            // For triggers that aren't the visible /Applications binary
            // (Minecraft under a Java runtime, a Steam game): pick the
            // process that's actually frontmost while playing.
            let running = runningAppsForPicker()
            if !running.isEmpty {
                Menu("Choose from running…") {
                    ForEach(running, id: \.key) { entry in
                        Button(entry.name) { store.addTriggerBundleID(entry.key, to: active.id) }
                    }
                }
            }
        } label: {
            Label("Add app", systemImage: "plus")
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .fixedSize()
        Divider().opacity(0.4)
        Text(defaultFootnote)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var defaultFootnote: String {
        if let did = store.file.defaultID, let d = store.file.profiles.first(where: { $0.id == did }) {
            return String(localized: "In any other app, \(d.name) (the default) is used. Change the default from a profile's … menu.")
        }
        return String(localized: "No default profile: in other apps the current profile stays on. Pick one with Use as default in a profile's … menu.")
    }

    /// List of trigger-app rows for `profile`. Each row resolves the bundle
    /// ID to an installed app when possible so users see the icon + real
    /// name; a stale bundle ID (app uninstalled since binding) still shows
    /// with an "unknown" glyph and remains removable.
    @ViewBuilder
    private func triggerAppsList(for profile: Profile) -> some View {
        if profile.triggerBundleIDs.isEmpty {
            Text("No apps yet.")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
                .padding(.vertical, 2)
        } else {
            VStack(spacing: 4) {
                ForEach(profile.triggerBundleIDs, id: \.self) { bid in
                    triggerAppRow(bundleID: bid, profileID: profile.id)
                }
            }
        }
    }

    /// One trigger-app row. Big icon + name, faint bundle-ID underneath
    /// (helps users notice when two apps share a name), remove button on
    /// the right. Uses `.thinMaterial` so it blends with the Card's own
    /// material instead of sitting on top of it as an opaque slab.
    @ViewBuilder
    private func triggerAppRow(bundleID: String, profileID: UUID) -> some View {
        let resolved = resolveApp(bundleID)
        HStack(spacing: 12) {
            appIcon(resolved: resolved)
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(resolved?.name ?? bundleID)
                    .font(.system(size: 13, weight: .medium))
                Text(bundleID)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                store.removeTriggerBundleID(bundleID, from: profileID)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 14))
                    .symbolRenderingMode(.hierarchical)
            }
            .buttonStyle(.plain)
            .help("Remove this app from the trigger list")
            .hoverPointer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .selectableCard(selected: false, stroke: .always)
    }

    /// Name and icon for a trigger key (bundle ID or `exe:<name>`).
    ///
    /// A running instance wins: its icon is the one shown in the Dock, which
    /// for a launcher-started Java game (Minecraft via Prism) is the game's
    /// icon set at runtime, not the generic `java` binary's. Otherwise fall
    /// back to the installed app bundle, then to a generic app icon.
    private func resolveApp(_ triggerKey: String) -> (icon: NSImage?, name: String)? {
        let running = NSWorkspace.shared.runningApplications.filter { app in
            if triggerKey.hasPrefix("exe:") {
                return app.executableURL?.lastPathComponent == String(triggerKey.dropFirst(4))
            }
            return app.bundleIdentifier == triggerKey
        }
        // Several `java` processes may run (Gradle daemons, IDEs); prefer the
        // one that has a Dock icon, i.e. the game window.
        if let app = running.first(where: { $0.activationPolicy == .regular }) ?? running.first {
            let dock = TriggerAppIcon.dockOverrides(pid: app.processIdentifier)
            if let icon = dock.icon { TriggerAppIcon.store(icon, for: triggerKey) }
            let name = dock.name ?? app.localizedName ?? String(triggerKey.split(separator: ":").last ?? "")
            // A bare executable's own icon is the generic "exec" document;
            // only a bundled app's icon means anything.
            let own = app.bundleURL?.pathExtension == "app" ? app.icon : nil
            return (dock.icon ?? own, name)
        }
        if triggerKey.hasPrefix("exe:") {
            // Not running: show the icon cached the last time it was.
            return (TriggerAppIcon.cached(for: triggerKey), String(triggerKey.dropFirst(4)))
        }
        guard
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: triggerKey),
              let bundle = Bundle(url: url) else { return nil }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
        return (NSWorkspace.shared.icon(forFile: url.path), name)
    }

    /// App icon, or a dimmed generic app icon when the app isn't installed
    /// or running right now.
    @ViewBuilder
    private func appIcon(resolved: (icon: NSImage?, name: String)?) -> some View {
        if let icon = resolved?.icon {
            Image(nsImage: icon).resizable().interpolation(.high).scaledToFit()
        } else {
            Image(nsImage: NSWorkspace.shared.icon(for: .application))
                .resizable().interpolation(.high).scaledToFit()
                .opacity(0.6)
        }
    }

    /// Snapshot the currently-running apps for the "Choose from running…"
    /// submenu. Each entry's `key` is what we'll store in the trigger
    /// list — either the bundle identifier (preferred) or an
    /// `exe:<executable-name>` fallback when the process has no bundle
    /// (Java-based games opened by Prism/MultiMC, Electron dev builds,
    /// Steam-launched binaries — Activity Monitor still shows them but
    /// they never register a proper Info.plist). Deduped by key so
    /// multiple Chrome helpers don't spam the menu.
    private func runningAppsForPicker() -> [(key: String, name: String)] {
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications
            .compactMap { app -> (key: String, name: String)? in
                let key: String
                if let bid = app.bundleIdentifier, !bid.isEmpty {
                    key = bid
                } else if let exe = app.executableURL?.lastPathComponent, !exe.isEmpty {
                    key = "exe:\(exe)"
                } else {
                    return nil
                }
                let name = app.localizedName ?? key
                guard !name.isEmpty, !seen.contains(key) else { return nil }
                seen.insert(key)
                return (key: key, name: name)
            }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// Open NSOpenPanel scoped to /Applications so users pick apps
    /// visually rather than typing a bundle ID. We then read the app's
    /// Info.plist to extract the real bundle ID — matching whatever
    /// NSWorkspace's activation notifications will emit.
    private func pickAppToAdd(profileID: UUID) {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose an app to link")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = String(localized: "Link")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let bundle = Bundle(url: url),
              let bid = bundle.bundleIdentifier else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Couldn't read that app's bundle ID")
            alert.informativeText = String(localized: "The picked app is missing a valid Info.plist. Pick a different app.")
            alert.alertStyle = .warning
            alert.runModal()
            return
        }
        store.addTriggerBundleID(bid, to: profileID)
    }
}

// ─── Rename sheet (Profile pane's own copy) ─────────────────────────
//
// The one in MainView.swift is `private` so we can't reach it. Duplicate
// here — it's ~15 lines and giving the two panes their own sheets keeps
// scoping simple (no cross-file `internal` leak on a tiny detail).

private struct RenameProfileSheet: View {
    @Binding var name: String
    let onSave: (String) -> Void
    let onCancel: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename profile").font(.system(size: 14, weight: .semibold))
            TextField("Profile name", text: $name)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                Button("Save") { onSave(name) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 320)
        .liquidGlassSheet()
    }
}
