import SwiftUI
import AppKit
import UniformTypeIdentifiers

// The five section panes that populate MainView's detail column.
// One AppSection → one pane. Split out of MainView.swift so the root file
// stays focused on layout / sidebar / profile picking.

struct SensitivityPane: View {
    @Binding var dpi: DPIConfig
    var body: some View {
        Card(title: "Sensitivity Stages") {
            DPIStagesList(dpi: $dpi)
            HStack(spacing: 8) {
                Button(action: addStage) {
                    Label("Add Stage", systemImage: "plus")
                        .font(.system(size: 12))
                }
                .disabled(dpi.stages.count >= 5)
                Spacer()
                Text("\(dpi.stages.count) of 5")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.top, 4)
            Divider().opacity(0.4)
            Toggle(isOn: Binding(
                get: { dpi.xyIndependent },
                set: { newVal in
                    dpi.xyIndependent = newVal
                    if !newVal {
                        // Collapsing back to synced X=Y: mirror X onto Y
                        // so the mouse doesn't retain a hidden Y drift
                        // the UI can't show.
                        for i in dpi.stages.indices { dpi.stages[i].y = dpi.stages[i].x }
                    }
                }
            )) {
                Text("Enable X-Y Sensitivity")
                    .font(.system(size: 13))
            }
            .toggleStyle(.rowSwitch)
        }
    }
    private func addStage() {
        guard dpi.stages.count < 5 else { return }
        let last = dpi.stages.last.map { max($0.x, $0.y) } ?? 1600
        dpi.stages.append(DPIStageValue(x: last, y: last))
    }
}

struct ReportingPane: View {
    @Binding var hz: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsGroup {
                SettingRow("Polling rate",
                           detail: "Higher rates lower latency and use a little more battery.") {
                    PillPicker(selection: $hz, options: [(125, "125 Hz"), (500, "500 Hz"), (1000, "1000 Hz")])
                }
            }
            GroupFootnote("Bluetooth is capped at ~125 Hz on macOS. Connect via the 2.4 GHz dongle for 500 or 1000 Hz.")
        }
    }
}

struct ScrollPane: View {
    @Binding var draft: AppSettings
    var body: some View {
        AccessibilityGate()
        SettingsGroup {
            SettingRow("Enhanced scrolling",
                       detail: "Reverses and smooths the wheel. Trackpad untouched.",
                       isOn: $draft.scroll.enabled)
        }
        Group {
            VStack(alignment: .leading, spacing: 6) {
                SettingsGroup("Direction") {
                    SettingRow("Reverse vertical scroll", isOn: $draft.scroll.reverseVertical)
                    SettingRow("Reverse horizontal scroll", isOn: $draft.scroll.reverseHorizontal)
                }
                GroupFootnote("Pairs with macOS's Natural scrolling — wheel goes Windows-style, trackpad stays natural.")
            }
            VStack(alignment: .leading, spacing: 6) {
                SettingsGroup("Speed and smoothing") {
                    SliderRow(title: "Speed",
                              valueText: String(format: "%.2f×", draft.scroll.speed),
                              value: $draft.scroll.speed, range: 0.25...3.0,
                              minLabel: "0.25×", maxLabel: "3.00×")
                    SettingRow("Interpolate between ticks",
                               detail: "Turns each notch into a short glide. Off keeps raw steps.",
                               isOn: $draft.scroll.smoothingEnabled)
                    SliderRow(title: "Glide",
                              valueText: "\(Int((draft.scroll.smoothness * 100).rounded()))%",
                              value: $draft.scroll.smoothness, range: 0...1,
                              minLabel: String(localized: "Snappy"), maxLabel: String(localized: "Long"))
                        .disabled(!draft.scroll.smoothingEnabled)
                }
                GroupFootnote("Speed is pixels per wheel notch; 1× ≈ macOS default. Glide lasts up to ~400 ms.")
            }
        }
        .disabled(!draft.scroll.enabled)
        .opacity(draft.scroll.enabled ? 1.0 : 0.5)
    }
}

struct PowerPane: View {
    @EnvironmentObject var status: Status
    @Binding var draft: AppSettings
    /// Below this the bar turns red. Aligns with macOS's own low-battery level.
    private let batteryWarnPct = 20
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsGroup("Battery") {
                SettingRow("Battery level") {
                    HStack(spacing: 12) {
                        ProgressView(value: Double(status.battery ?? 0), total: 100)
                            .progressViewStyle(.linear)
                            .tint(fill)
                            .frame(width: 160)
                        Text(status.battery.map { "\($0)%" } ?? "—")
                            .font(.system(size: DS.fMediumBody, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(status.awake ? .primary : .secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            }
            GroupFootnote(status.connection == .bluetooth
                          ? "1× AA. macOS refreshes the reading every ~30 s."
                          : "1× AA. Smoothed over 30 min to hide AA voltage recovery.")
        }
        VStack(alignment: .leading, spacing: 6) {
            SettingsGroup("Idle sleep") {
                SliderRow(title: "Sleep after",
                          valueText: "\(draft.idleMinutes) min",
                          value: Binding(get: { Double(draft.idleMinutes) },
                                         set: { draft.idleMinutes = Int($0.rounded()) }),
                          range: 1...15, step: 1,
                          minLabel: "1 min", maxLabel: "15 min")
                    .disabled(status.connection != .dongle)
                ValueRow("Mouse reports", status.idleActual.map { "\($0) min" } ?? "—")
            }
            if status.connection == .bluetooth {
                GroupFootnote("Requires the HyperSpeed dongle.")
            } else if let actual = status.idleActual, actual != draft.idleMinutes {
                GroupFootnote("Mouse reports \(actual) min — firmware may ignore custom idle time.")
            } else {
                GroupFootnote("How long without input before the radio sleeps. Shorter = better battery, slower wake.")
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            SettingsGroup("Low battery") {
                SliderRow(title: "Low Power Mode below",
                          valueText: "\(draft.lowBattery.lowPowerPercent)%",
                          value: Binding(get: { Double(draft.lowBattery.lowPowerPercent) },
                                         set: { draft.lowBattery.lowPowerPercent = Int(($0 / 5).rounded()) * 5 }),
                          range: 5...100,
                          minLabel: "5%", maxLabel: "100%")
                SliderRow(title: "Warn below",
                          valueText: "\(draft.lowBattery.threshold)%",
                          value: Binding(get: { Double(draft.lowBattery.threshold) },
                                         set: { draft.lowBattery.threshold = Int($0.rounded()) }),
                          range: 1...100,
                          minLabel: "1%", maxLabel: "100%")
                SettingRow("Show HUD at threshold",
                           detail: "Again on every further drop.",
                           isOn: $draft.lowBattery.alertEnabled)
                SettingRow("Dim LED at threshold",
                           detail: "Halves LED brightness to extend AA life.",
                           isOn: $draft.lowBattery.dimLEDEnabled)
            }
            GroupFootnote("Low Power Mode is stored in the mouse: below the level it lowers tracking speed and sensor acceleration.")
        }
    }
    private var fill: Color {
        guard let p = status.battery else { return .secondary.opacity(0.3) }
        return p < batteryWarnPct ? .red : .green
    }
}

struct DevicePane: View {
    @EnvironmentObject var status: Status
    @EnvironmentObject var controller: DeviceController

    private var connectionLabel: String {
        switch status.connection {
        case .none:      return "Offline"
        case .bluetooth: return "Bluetooth"
        case .dongle:    return "HyperSpeed dongle (2.4 GHz)"
        }
    }
    /// Firmware / serial row value. Over BT the vendor protocol isn't
    /// reachable so we show an explicit "Dongle only" label instead of a
    /// bare em-dash — it makes the pane feel intentional rather than broken.
    private func vendorReadValue(_ raw: String?) -> String {
        if let s = raw { return s }
        return status.connection == .bluetooth ? "Dongle only" : "—"
    }

    var body: some View {
        SettingsGroup("Hardware") {
            ValueRow("Product", "Razer Basilisk V3 X HyperSpeed")
            ValueRow("USB VID / PID", "0x1532 / 0x00B9")
            ValueRow("Firmware", vendorReadValue(status.firmware.map { "v\($0)" }))
            ValueRow("Serial", vendorReadValue(status.serial))
            ValueRow("Connection", connectionLabel)
            SettingRow("Device info") {
                HStack(spacing: 8) {
                    Button("Refresh") { Task { await controller.refresh() } }
                        .disabled(status.connection == .none)
                        .help({
                            switch status.connection {
                            case .dongle:    return LocalizedStringKey("Re-read onboard settings")
                            case .bluetooth: return LocalizedStringKey("Re-read battery")
                            case .none:      return LocalizedStringKey("Mouse not connected")
                            }
                        }())
                    Button("Copy") {
                        let info = [
                            "Product: Razer Basilisk V3 X HyperSpeed",
                            "VID/PID: 0x1532 / 0x00B9",
                            "Firmware: \(status.firmware.map { "v\($0)" } ?? "—")",
                            "Serial: \(status.serial ?? "—")",
                            "Connection: \(connectionLabel)",
                            "Battery: \(status.battery.map { "\($0)%" } ?? "—")",
                        ].joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(info, forType: .string)
                    }
                }
                .controlSize(.small)
            }
        }
    }
}

/// The app's own settings, grouped like System Settings: what shows where,
/// startup and language, updates, then troubleshooting.
struct AppPane: View {
    @ObservedObject private var loginItem = LoginItem.shared
    @AppStorage(Log.debugPrefKey) private var debugLoggingEnabled = false
    @AppStorage(MenuBarPreference.visibleKey) private var menuBarVisible = true
    @AppStorage(MenuBarPreference.batteryKey) private var menuBarBatteryPercentage = true
    @AppStorage(MenuBarPreference.quickControlsKey) private var menuBarQuickControls = false
    @State private var dockMode = MenuBarPreference.dockMode

    private var dockModeDetail: String {
        switch dockMode {
        case .never: "Menu bar only."
        case .whilePanelOpen: "Shown only while this window is open."
        case .always: "Always shown. Open this window from the Dock or Cmd-Tab."
        }
    }

    var body: some View {
        SettingsGroup("Menu bar and Dock") {
            SettingRow("Show in menu bar",
                       detail: "When hidden, open BSK V3 X HS from Finder or Spotlight.",
                       isOn: $menuBarVisible)
            SettingRow("Show battery percentage", isOn: $menuBarBatteryPercentage)
                .disabled(!menuBarVisible)
            SettingRow("Quick controls in the menu bar",
                       detail: "Sensitivity and report rate in the menu bar window. Needs the dongle.",
                       isOn: $menuBarQuickControls)
                .disabled(!menuBarVisible)
            SettingRow("Show in Dock", detail: LocalizedStringKey(dockModeDetail)) {
                Picker("", selection: $dockMode) {
                    ForEach(MenuBarPreference.DockMode.allCases) { m in
                        Text(LocalizedStringKey(m.label)).tag(m)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .onChange(of: dockMode) {
                    UserDefaults.standard.set(dockMode.rawValue, forKey: MenuBarPreference.dockModeKey)
                    PanelController.applyDockPreference()
                }
            }
        }
        SettingsGroup("General") {
            SettingRow("Launch at login",
                       detail: loginItem.lastError.map { LocalizedStringKey($0) },
                       isOn: Binding(get: { loginItem.isEnabled },
                                     set: { loginItem.setEnabled($0) }))
            // Each label stays in its own language so users can find their
            // choice even when the current UI is in a language they don't read.
            SettingRow("Language", detail: "Applies after the app restarts.") {
                Picker("", selection: Binding(
                    get: { LanguagePreference.current },
                    set: { newValue in
                        guard newValue != LanguagePreference.current else { return }
                        LanguagePreference.set(newValue)
                        promptLanguageRestart()
                    }
                )) {
                    ForEach(LanguagePreference.Choice.allCases) { c in
                        Text(LocalizedStringKey(c.label)).tag(c)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        DevicePane()
        UpdatesCard()
        SettingsGroup("Troubleshooting") {
            SettingRow("Debug logging",
                       detail: Log.debugOverriddenByEnv
                           ? "Overridden by the BSKV3XHS_DEBUG environment variable this session."
                           : "Logs every button press, scroll tick and Bluetooth change. The log grows fast.",
                       isOn: $debugLoggingEnabled)
                .disabled(Log.debugOverriddenByEnv)
            SettingRow("Log and settings") {
                HStack(spacing: 8) {
                    Button("Show log") { NSWorkspace.shared.activateFileViewerSelecting([Log.fileURL]) }
                    Button("Clear log") { Log.clear() }
                        .help("Wipe /tmp/bskv3xhs.log so the next repro starts fresh.")
                    Button("Show settings.json") {
                        NSWorkspace.shared.activateFileViewerSelecting([SettingsStore.shared.fileURL])
                    }
                }
                .controlSize(.small)
            }
            SettingRow("Quit BSK V3 X HS") {
                Button("Quit", role: .destructive) { NSApp.terminate(nil) }
                    .controlSize(.small)
            }
        }
    }

    /// Ask whether to relaunch now so the new language kicks in. Users
    /// who dismiss the prompt still see the change on the next natural
    /// launch (LanguagePreference.applyEarly picks it up on `main()`).
    private func promptLanguageRestart() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Restart to change language")
        alert.informativeText = String(localized: "The new language takes effect after the app relaunches.")
        alert.addButton(withTitle: String(localized: "Relaunch now"))
        alert.addButton(withTitle: String(localized: "Later"))
        alert.alertStyle = .informational
        if alert.runModal() == .alertFirstButtonReturn {
            LanguagePreference.relaunch()
        }
    }
}

/// Switch row with an optional one-line explanation under the label.
private struct SettingToggle: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey?
    @Binding var isOn: Bool
    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil, isOn: Binding<Bool>) {
        self.title = title; self.detail = detail; self._isOn = isOn
    }
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

struct ButtonsPane: View {
    @Binding var draft: AppSettings
    @ObservedObject private var buttonMap = ButtonMap.shared
    @State private var selected: MouseButton? = nil
    @State private var layer: Razer.ButtonLayer = .normal
    @State private var editingHotspots: Bool = false
    // Working copy of the diagram positions while editing — commits back to
    // `draft` only when the user clicks Done, so we don't fire auto-apply /
    // hit the mouse for every drag frame.
    @State private var editHotspots: [String: NormalizedPoint] = [:]
    @State private var editCallouts: [String: NormalizedPoint] = [:]

    private var mappingActions: [MouseButton: ButtonAction] {
        var out: [MouseButton: ButtonAction] = [:]
        for b in MouseButton.allCases {
            if layer == .hypershift {
                // The button holding the layer reads as Hypershift there.
                out[b] = draft.buttons.activatesHypershift(b) ? .hypershiftKey : draft.buttons.hypershiftAction(for: b)
            } else {
                out[b] = draft.buttons.action(for: b)
            }
        }
        return out
    }

    /// Greyed out on the diagram. Standard layer: left click (as before).
    /// Hypershift layer: the button holding the layer, as in Synapse —
    /// remapping it there would leave no way back to the standard layer.
    private var lockedButtons: Set<MouseButton> {
        if layer == .hypershift {
            return Set(MouseButton.allCases.filter { draft.buttons.activatesHypershift($0) })
        }
        return Set(MouseButton.allCases.filter { !$0.remappable })
    }

    /// Snap all left-flank labels to a common x, and all right-flank labels
    /// to a common x — averaging whatever the user has already dragged. Y
    /// positions are preserved so vertical order stays.
    private func alignLabelColumns() {
        // Operates on the in-flight editing copy so the change lands only if
        // the user then clicks Done.
        let leftSide: Set<MouseButton> = [.leftClick, .scrollClick, .hypershift, .mouseButton5, .mouseButton4]
        let rightSide: Set<MouseButton> = [.rightClick, .scrollUp, .scrollDown, .dpiCycle]

        func averageX(_ buttons: Set<MouseButton>, fallback: Double) -> Double {
            let xs = buttons.compactMap { editCallouts[$0.rawValue]?.x }
            guard !xs.isEmpty else { return fallback }
            return xs.reduce(0, +) / Double(xs.count)
        }

        let leftX = averageX(leftSide, fallback: -0.24)
        let rightX = averageX(rightSide, fallback: 1.24)

        for btn in MouseButton.allCases {
            if let existing = editCallouts[btn.rawValue] {
                let newX = leftSide.contains(btn) ? leftX : rightX
                editCallouts[btn.rawValue] = NormalizedPoint(x: newX, y: existing.y)
            }
        }
    }

    var body: some View {
        AccessibilityGate()

        // Header controls sit in their own Card so the diagram's
        // extreme-top callout (rightClick, normalized y = -0.05) can't
        // spill into the header row visually — two distinct Cards give
        // a hard visual break that a single VStack inside one Card
        // could not.
        Card {
            HStack {
                Text(LocalizedStringKey(editingHotspots ? "Drag to reposition callouts" : "Buttons"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !editingHotspots {
                    // Same switch Synapse has under the mouse picture.
                    PillPicker(selection: $layer, options: [
                        (Razer.ButtonLayer.normal, "Standard"),
                        (Razer.ButtonLayer.hypershift, "Hypershift"),
                    ])
                    .help(LocalizedStringKey("Hypershift: what each button does while a button set to Razer Hypershift is held."))
                }
                if editingHotspots {
                    Button("Align labels") { alignLabelColumns() }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                        .font(.system(size: 11, weight: .medium))
                    Button("Reset all") {
                        editHotspots.removeAll()
                        editCallouts.removeAll()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .font(.system(size: 11))
                }
                Button {
                    if editingHotspots {
                        // Done: commit working copy to draft (this is the
                        // only place we fire auto-apply for the diagram).
                        draft.hotspotOverrides = editHotspots
                        draft.calloutOverrides = editCallouts
                        editingHotspots = false
                    } else {
                        // Enter edit: seed working copy from current draft.
                        editHotspots = draft.hotspotOverrides
                        editCallouts = draft.calloutOverrides
                        editingHotspots = true
                    }
                } label: {
                    Label(editingHotspots ? "Done" : "Edit hotspots",
                          systemImage: editingHotspots ? "checkmark.circle.fill" : "pencil.tip.crop.circle")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(editingHotspots ? Color.accentColor : .secondary)
                .help(editingHotspots
                      ? LocalizedStringKey("Click Done to save positions.")
                      : LocalizedStringKey("Fine-tune where callouts point at the mouse image."))
            }
        }

        Card {
            MouseDiagram(
                selection: $selected,
                actions: mappingActions,
                hotspots: editingHotspots ? editHotspots : draft.hotspotOverrides,
                callouts: editingHotspots ? editCallouts : draft.calloutOverrides,
                editing: editingHotspots,
                locked: lockedButtons,
                onMoveHotspot: { btn, p in editHotspots[btn.rawValue] = p },
                onMoveCallout: { btn, p in editCallouts[btn.rawValue] = p }
            )
            // Cap the diagram so it doesn't balloon vertically inside a
            // wider window. MouseDiagram internally reserves callout
            // headroom (see `calloutHeadroom` there), so this frame is
            // the outer bound; the actual image lands smaller than the
            // max so extreme-top callouts stay inside these bounds.
            .frame(minHeight: 360, maxHeight: 420)
        }
        .sheet(item: $selected) { btn in
            RemapPicker(button: btn, layer: layer, draft: $draft) { selected = nil }
        }
    }
}

/// Shared Accessibility-permission prompt. Both `ScrollPane` and
/// `ButtonsPane` rely on the same CGEventTap, so both need to surface the
/// missing-permission state — otherwise a user who only cares about
/// scroll reversal sees the toggle turn on but nothing happens, with no
/// explanation of why.
private struct AccessibilityGate: View {
    @ObservedObject private var buttonMap = ButtonMap.shared
    var body: some View {
        if !buttonMap.accessibilityTrusted {
            PermissionCard(
                title: "Accessibility permission required",
                detail: "Button remap and scroll enhancements need permission to inject events on your behalf.",
                button: "Grant Accessibility",
                action: { Permissions.shared.fixAccessibility() }
            )
        }
    }
}

/// Shown above every pane while Input Monitoring is missing: without it the
/// app can't talk to the dongle at all, so no pane works.
struct InputMonitoringGate: View {
    @ObservedObject private var permissions = Permissions.shared
    var body: some View {
        if !permissions.inputMonitoringGranted {
            PermissionCard(
                title: "Input Monitoring permission required",
                detail: "Without it the app can't talk to the mouse over the dongle.",
                button: "Grant Input Monitoring",
                action: { Permissions.shared.fixInputMonitoring() }
            )
        }
    }
}

/// The grant button clears this app's old permission record first, so it
/// also fixes the case where System Settings shows the switch on but macOS
/// still denies access (left over from a build with a different signature).
private struct PermissionCard: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let button: LocalizedStringKey
    let action: () -> Void
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 15))
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                }
                Text(detail)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action: action) {
                    Text(button)
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 12).padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                Text("Then turn on BSK V3 X HS in the System Settings page that opens. If it is already on, turn it off and on again. The app picks up the change by itself.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Version, update check and one-click install.
private struct UpdatesCard: View {
    @ObservedObject private var updater = Updater.shared
    var body: some View {
        SettingsGroup("Updates") {
            SettingRow("Version \(Updater.currentVersion)", detail: statusLine) {
                switch updater.state {
                case .available(let r):
                    HStack(spacing: 8) {
                        Button("Release notes") { NSWorkspace.shared.open(r.pageURL) }
                        Button("Install \(r.version)") { Task { await updater.install() } }
                            .buttonStyle(.borderedProminent)
                    }
                    .controlSize(.small)
                case .checking, .installing:
                    ProgressView().controlSize(.small)
                default:
                    Button("Check for updates") { Task { await updater.check() } }
                        .controlSize(.small)
                }
            }
            SettingRow("Check for updates automatically", isOn: Binding(
                get: { updater.autoCheck },
                set: { updater.autoCheck = $0; if $0 { updater.startAutomaticChecks() } }
            ))
        }
    }

    private var statusLine: LocalizedStringKey? {
        switch updater.state {
        case .upToDate:   return "You have the latest version."
        case .installing: return "Downloading and installing… The app restarts when it's done."
        case .available:  return "Installing keeps your settings and macOS permissions."
        case .failed(let e): return "Update failed: \(e)"
        default: return nil
        }
    }
}
