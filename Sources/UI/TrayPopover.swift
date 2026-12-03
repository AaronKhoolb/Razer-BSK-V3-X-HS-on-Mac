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

    /// Content width: 300 pt window minus 6 pt padding and 8 pt gutter per side.
    /// One segment width for both quick pickers, so 125 / 500 / 1000 sit
    /// under the first three DPI stages and the rows share a left edge.
    /// Five stages draw 5 × 49 + 24 = 269 pt, inside the 272 pt content
    /// width (300 pt window minus 6 pt padding and 8 pt gutter per side).
    private static let quickSegment: CGFloat = 49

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
                    .font(.system(size: 22, weight: .semibold))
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
            PillPicker(selection: Binding(
                get: { s.dpi.activeStage },
                set: { v in var n = store.current; n.dpi.activeStage = v; applyQuick(n) }
            ), options: s.dpi.stages.enumerated().map { (i, st) in (i + 1, LocalizedStringKey(String(st.x))) },
               segmentWidth: Self.quickSegment)
            .padding(.horizontal, 8).padding(.bottom, 8)

            sectionHeader("Report rate")
            PillPicker(selection: Binding(
                get: { s.pollRateHz },
                set: { v in var n = store.current; n.pollRateHz = v; applyQuick(n) }
            ), options: [(125, "125"), (500, "500"), (1000, "1000")], segmentWidth: Self.quickSegment)
            .padding(.horizontal, 8).padding(.bottom, 8)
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
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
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
            if let icon = profile.triggerBundleIDs.lazy.compactMap({ TriggerAppIcon.resolve($0)?.icon }).first {
                Image(nsImage: icon).resizable().interpolation(.high)
            } else {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 18, height: 18)
    }
}
