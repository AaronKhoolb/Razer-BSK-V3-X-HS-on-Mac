import SwiftUI
import AppKit

/// Capsule track with a white thumb that slides to the selected option,
/// like Find My's People / Devices / Items / Me switcher.
///
/// macOS 27: the system's own control — NSSegmentedControl with
/// `role = .tabs` and `borderShape = .capsule`, which AppKit draws as a
/// Liquid Glass thumb on a capsule track and animates itself.
/// Earlier systems: a SwiftUI drawing of the same shape.
struct PillPicker<T: Hashable>: View {
    @Binding var selection: T
    let options: [(T, LocalizedStringKey)]
    var fill: Bool = false
    /// Fixed width per segment, so pickers stacked together line up
    /// segment-for-segment instead of each stretching to its own count.
    var segmentWidth: CGFloat? = nil
    /// The main control of its section: 36 pt track instead of 28 pt.
    var prominent: Bool = false

    var body: some View {
        if #available(macOS 27.0, *) {
            NativePill(selection: $selection,
                       labels: options.map { NSLocalizedString(Self.key($0.1), comment: "") },
                       values: options.map(\.0), fill: fill, segmentWidth: segmentWidth,
                       size: prominent ? .extraLarge : .large)
                .fixedSize(horizontal: !fill, vertical: true)
        } else {
            DrawnPill(selection: $selection, options: options, fill: fill)
        }
    }

    /// The literal key inside a LocalizedStringKey, for AppKit labels.
    private static func key(_ k: LocalizedStringKey) -> String {
        Mirror(reflecting: k).children.first { $0.label == "key" }?.value as? String ?? ""
    }
}

@available(macOS 27.0, *)
private struct NativePill<T: Hashable>: NSViewRepresentable {
    @Binding var selection: T
    let labels: [String]
    let values: [T]
    let fill: Bool
    let segmentWidth: CGFloat?
    let size: NSControl.ControlSize

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let c = NSSegmentedControl(labels: labels, trackingMode: .selectOne,
                                   target: context.coordinator,
                                   action: #selector(Coordinator.changed(_:)))
        c.role = .tabs
        c.borderShape = .capsule
        c.controlSize = size
        // .fillEqually overrides setWidth and sizes every segment to the
        // widest label; with explicit widths use .fit so they are honoured.
        c.segmentDistribution = segmentWidth == nil ? .fillEqually : .fit
        if let w = segmentWidth {
            for i in 0..<labels.count { c.setWidth(w, forSegment: i) }
        } else if fill {
            c.setContentHuggingPriority(.defaultLow, for: .horizontal)
            c.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        return c
    }

    func updateNSView(_ c: NSSegmentedControl, context: Context) {
        // SwiftUI pushes the surrounding `.controlSize` into the NSView on
        // every update (rows use .small for their buttons), which shrank
        // the track to 20 pt. Re-pin the Find My size here.
        if c.controlSize != size { c.controlSize = size; c.invalidateIntrinsicContentSize() }
        context.coordinator.onSelect = { i in selection = values[i] }
        if c.segmentCount != labels.count { c.segmentCount = labels.count }
        for (i, l) in labels.enumerated() where c.label(forSegment: i) != l { c.setLabel(l, forSegment: i) }
        c.isEnabled = context.environment.isEnabled
        let idx = values.firstIndex(of: selection) ?? -1
        if c.selectedSegment != idx { c.selectedSegment = idx }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        let size = nsView.intrinsicContentSize
        // fillEqually ignores per-segment widths on macOS 27 and sizes to the
        // widest label (~61 pt), so five segments overflowed the 300 pt
        // popover. Pin the total width instead and let the control fill it.
        let w: CGFloat
        if let sw = segmentWidth { w = sw * CGFloat(labels.count) }
        else { w = fill ? (proposal.width ?? size.width) : size.width }
        return CGSize(width: w, height: size.height)
    }

    final class Coordinator: NSObject {
        var onSelect: (Int) -> Void = { _ in }
        @objc func changed(_ sender: NSSegmentedControl) { onSelect(sender.selectedSegment) }
    }
}

/// Pre-27 fallback drawn in SwiftUI.
private struct DrawnPill<T: Hashable>: View {
    @Binding var selection: T
    let options: [(T, LocalizedStringKey)]
    /// Stretch segments to the available width instead of hugging labels.
    var fill: Bool = false

    @Namespace private var ns
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let on = option.0 == selection
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { selection = option.0 }
                } label: {
                    Text(option.1)
                        .font(.system(size: 12, weight: on ? .semibold : .regular))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(on ? Color.primary : Color.primary.opacity(0.7))
                        .padding(.horizontal, fill ? 4 : 12)
                        .frame(maxWidth: fill ? .infinity : nil)
                        .frame(height: 24)  // + 2 pt track inset each side = 28
                        .background {
                            if on {
                                Capsule()
                                    .fill(Self.thumb)
                                    .shadow(color: .black.opacity(0.14), radius: 1.5, y: 1)
                                    .matchedGeometryEffect(id: "thumb", in: ns)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
        .opacity(isEnabled ? 1 : 0.5)
        .fixedSize(horizontal: !fill, vertical: true)
    }

    /// White in light mode, a lifted grey in dark mode.
    private static var thumb: Color {
        Color(nsColor: NSColor(name: nil) { a in
            a.bestMatch(from: [.darkAqua, .vibrantDark]) != nil
                ? NSColor(white: 1, alpha: 0.22) : .white
        })
    }
}

/// Label on the left, small switch pinned to the right edge — the
/// System Settings row layout. Plain `.switch` style on macOS puts the
/// switch right after the label text instead.
struct RowSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 12) {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("", isOn: configuration.$isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

extension ToggleStyle where Self == RowSwitchStyle {
    static var rowSwitch: RowSwitchStyle { RowSwitchStyle() }
}
