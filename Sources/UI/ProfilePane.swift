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
    /// Profile the app picker is adding a trigger to.
    @State private var pickingFor: UUID? = nil

    private var activeProfile: Profile? {
        store.file.profiles.first { $0.id == store.file.activeID }
    }

    var body: some View {
        SettingsGroup("Profiles") {
            ForEach(store.file.profiles) { p in profileRow(p) }
            SettingRow(store.file.profiles.count == 1 ? LocalizedStringKey("1 profile") : "\(store.file.profiles.count) profiles") {
                HStack(spacing: 8) {
                    Button { importProfile() } label: {
                        Label("Import…", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        store.addProfile(name: suggestNewProfileName())
                    } label: { Label("New profile", systemImage: "plus") }
                }
            }
        }
        if let active = activeProfile {
            VStack(alignment: .leading, spacing: 6) {
                SettingsGroup("Auto-switch") {
                    SettingRow("Switch profiles automatically",
                               detail: store.file.autoSwitch
                                   ? "The app in front picks the profile."
                                   : "Off: the profile only changes when you pick one.",
                               isOn: Binding(get: { store.file.autoSwitch },
                                             set: { store.setAutoSwitch($0) }))
                }
                GroupFootnote(LocalizedStringKey(defaultFootnote))
            }
            VStack(alignment: .leading, spacing: 6) {
                SettingsGroup("Apps for \(active.name)") {
                    ForEach(active.triggerBundleIDs, id: \.self) { bid in
                        triggerAppRow(bundleID: bid, profileID: active.id)
                    }
                    SettingRow(active.triggerBundleIDs.isEmpty ? "No apps yet." : "Add another app") {
                        Button { pickingFor = active.id } label: {
                            Label("Add app", systemImage: "plus")
                        }
                    }
                }
                GroupFootnote("When one of these apps comes to the front, \(active.name) turns on.")
            }
            .disabled(!store.file.autoSwitch)
            .opacity(store.file.autoSwitch ? 1 : 0.5)
        }
        // Host for the sheets and the delete dialog. Must be a real view:
        // modifiers on EmptyView are dropped, so they'd never present.
        Color.clear.frame(height: 0)
            .sheet(item: $pickingFor) { pid in
                AppPickerSheet(
                    linked: Set(store.file.profiles.first { $0.id == pid }?.triggerBundleIDs ?? []),
                    onPick: { key in
                        store.addTriggerBundleID(key, to: pid)
                        pickingFor = nil
                    },
                    onBrowse: {
                        pickingFor = nil
                        DispatchQueue.main.async { pickAppToAdd(profileID: pid) }
                    },
                    onCancel: { pickingFor = nil }
                )
            }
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
                        .font(.system(size: DS.fMediumBody, weight: isActive ? .semibold : .regular))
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
        .padding(.horizontal, DS.s4)
        .frame(minHeight: 40)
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
        var candidate = String(localized: "Profile \(n)")
        while store.file.profiles.contains(where: { $0.name == candidate }) {
            n += 1
            candidate = String(localized: "Profile \(n)")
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
            let r = try store.importProfile(from: Data(contentsOf: url))
            if r.removedLaunches > 0 {
                let alert = NSAlert()
                alert.messageText = String(localized: "Profile imported")
                alert.informativeText = String(localized: "Buttons set to run a command or open a file were cleared, for safety. Set them again if you need them.")
                alert.runModal()
            }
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

    private var defaultFootnote: String {
        if let did = store.file.defaultID, let d = store.file.profiles.first(where: { $0.id == did }) {
            return String(localized: "In any other app, \(d.name) (the default) is used. Change the default from a profile's … menu.")
        }
        return String(localized: "No default profile: in other apps the current profile stays on. Pick one with Use as default in a profile's … menu.")
    }

    /// One trigger-app row. Big icon + name, faint bundle-ID underneath
    /// (helps users notice when two apps share a name), remove button on
    /// the right.
    @ViewBuilder
    private func triggerAppRow(bundleID: String, profileID: UUID) -> some View {
        let resolved = resolveApp(bundleID)
        HStack(spacing: 12) {
            appIcon(resolved: resolved)
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(resolved?.name ?? bundleID)
                    .font(.system(size: DS.fMediumBody))
                Text(bundleID)
                    .font(.system(size: DS.fCaption))
                    .foregroundStyle(.secondary)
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
        .padding(.horizontal, DS.s4)
        .padding(.vertical, 6)
        .frame(minHeight: 52)
    }

    private func resolveApp(_ triggerKey: String) -> (icon: NSImage?, name: String)? {
        TriggerAppIcon.resolve(triggerKey)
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

// ─── Rename sheet ────────────────────────────────────────────────────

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
