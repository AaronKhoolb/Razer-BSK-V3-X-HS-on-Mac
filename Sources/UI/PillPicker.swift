import SwiftUI
import AppKit

/// Capsule track with a white thumb that slides to the selected option —
/// the control Find My uses for People / Devices / Items / Me. Replaces
/// NSSegmentedControl across the app.
struct PillPicker<T: Hashable>: View {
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
                        .frame(height: 24)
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
