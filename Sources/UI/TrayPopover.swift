import SwiftUI
import AppKit

/// Content of the window that opens under the menu bar item on left click.
/// Laid out like the system Wi-Fi / Bluetooth menus: a device header,
/// optional quick controls, the profile list, then one row that opens
/// the full panel. Quit / About live in the right-click menu.
struct TrayPopover: View {
    @EnvironmentObject var status: Status
    @ObservedObject private var store = SettingsStore.shared
    @ObservedObject private var productImage = ProductImage.shared
    @AppStorage(MenuBarPreference.quickControlsKey) private var showQuickControls = false

    let openPanel: () -> Void
    let applyQuick: (AppSettings) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if showQuickControls && status.connection == .dongle {
                separator
                quickControls
            }
            separator
            profiles
            separator
            MenuRow(action: openPanel) {
                Text("BSK V3 X HS Settings…")
                Spacer(minLength: 8)
            }
        }
        .padding(6)
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Group {
                if let img = productImage.mouse {
                    Image(nsImage: img).resizable().interpolation(.high).scaledToFit()
                } else {
                    Image(systemName: "computermouse").font(.system(size: 22, weight: .light))
                }
            }
            .frame(width: 36, height: 42)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: "BSK V3 X HS").font(.system(size: 13, weight: .semibold))
                Text(verbatim: connectionText)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if status.connection != .none, let pct = status.battery {
                Text(verbatim: "\(pct)%")
                    .font(.system(size: 22, weight: .light))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(pct)))
                    .foregroundStyle(status.awake ? .primary : .secondary)
                    .animation(.snappy, value: pct)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 6).padding(.bottom, 8)
    }

    private var connectionText: String {
        switch status.connection {
        case .none: return String(localized: "Disconnected")
        case .bluetooth:
            return status.awake ? String(localized: "Bluetooth") : String(localized: "Bluetooth · Idle")
        case .dongle:
            return status.awake ? String(localized: "Dongle") : String(localized: "Dongle · Idle")
        }
    }

    // MARK: Quick controls

    private var quickControls: some View {
        let s = store.current
        return VStack(alignment: .leading, spacing: 0) {
            sectionHeader("Sensitivity")
            FullWidthSegments(
                labels: s.dpi.stages.map { "\($0.x)" },
                selected: s.dpi.activeStage - 1
            ) { i in var n = store.current; n.dpi.activeStage = i + 1; applyQuick(n) }
            .padding(.horizontal, 8).padding(.bottom, 6)

            sectionHeader("Report rate")
            FullWidthSegments(
                labels: ["125", "500", "1000"],
                selected: [125, 500, 1000].firstIndex(of: s.pollRateHz) ?? 2
            ) { i in var n = store.current; n.pollRateHz = [125, 500, 1000][i]; applyQuick(n) }
            .padding(.horizontal, 8).padding(.bottom, 6)
        }
    }

    // MARK: Profiles

    private var profiles: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Profiles")
                Spacer()
                Text("Switch automatically").fontWeight(.regular)
                Toggle("", isOn: Binding(
                    get: { store.file.autoSwitch },
                    set: { store.setAutoSwitch($0) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)

            ForEach(store.file.profiles) { p in
                MenuRow(action: { store.setActive(p.id) }) {
                    ProfileIcon(profile: p)
                    Text(verbatim: p.name).lineLimit(1)
                    Spacer(minLength: 8)
                    if p.id == store.file.activeID {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }
        }
    }

    // MARK: Pieces

    private var separator: some View {
        Divider().padding(.horizontal, 8).padding(.vertical, 4)
    }

    private func sectionHeader(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 4)
    }
}

/// A row that highlights under the pointer like a menu item.
private struct MenuRow<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) { content() }
                .font(.system(size: 13))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(hovering ? 0.08 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// The first trigger app's icon, or a generic person glyph.
private struct ProfileIcon: View {
    let profile: Profile
    var body: some View {
        Group {
            if let id = profile.triggerBundleIDs.first,
               let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
            } else {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 18, height: 18)
    }
}

/// NSSegmentedControl whose segments share the full width equally.
/// SwiftUI's segmented Picker keeps its intrinsic width on macOS.
private struct FullWidthSegments: NSViewRepresentable {
    let labels: [String]
    let selected: Int
    let onSelect: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelect) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let c = NSSegmentedControl(labels: labels, trackingMode: .selectOne,
                                   target: context.coordinator,
                                   action: #selector(Coordinator.changed(_:)))
        c.segmentDistribution = .fillEqually
        c.controlSize = .small
        c.setContentHuggingPriority(.defaultLow, for: .horizontal)
        c.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return c
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width,
               height: nsView.intrinsicContentSize.height)
    }

    func updateNSView(_ c: NSSegmentedControl, context: Context) {
        context.coordinator.onSelect = onSelect
        if c.segmentCount != labels.count { c.segmentCount = labels.count }
        for (i, l) in labels.enumerated() where c.label(forSegment: i) != l { c.setLabel(l, forSegment: i) }
        if c.selectedSegment != selected { c.selectedSegment = selected }
    }

    final class Coordinator: NSObject {
        var onSelect: (Int) -> Void
        init(_ f: @escaping (Int) -> Void) { onSelect = f }
        @objc func changed(_ sender: NSSegmentedControl) { onSelect(sender.selectedSegment) }
    }
}
