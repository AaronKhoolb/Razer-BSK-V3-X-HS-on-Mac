import SwiftUI

// ─── Slider commit coordinator ──────────────────────────────────────
//
// Sliders normally fire `onChange(of: draft)` on every scrubbed value,
// which the debounce path then commits ~150 ms after the user pauses —
// but the user reads "pause mid-drag" as "still holding the slider, do
// not save yet." Standard native-macOS behaviour is "commit on mouse
// up," so we track a global counter of active drags. `MainView` gates
// its auto-apply on this: as long as any slider is still in flight,
// disk / HID writes are deferred, and on the drop-to-zero transition
// the final draft snapshot is committed once. Sliders opt in via
// `.onEditingChanged` — see the modifier helper below.

@MainActor
final class SliderCommitCoordinator: ObservableObject {
    static let shared = SliderCommitCoordinator()
    /// Number of sliders whose mouse-down has fired without a matching
    /// mouse-up. Bumped from every Slider `.onEditingChanged` handler.
    @Published var activeDrags: Int = 0

    private init() {}

    /// Standard `onEditingChanged` closure — pass this to every Slider
    /// so the coordinator sees drag start / end without every call
    /// site having to spell out the increment/decrement logic.
    static var editingChanged: (Bool) -> Void {
        { editing in
            if editing {
                Self.shared.activeDrags += 1
            } else {
                Self.shared.activeDrags = max(0, Self.shared.activeDrags - 1)
            }
        }
    }
}

// ─── SectionLabel: small heading inside a card or sheet ──────────────

struct SectionLabel: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: DS.fCaption, weight: .semibold)).foregroundStyle(.secondary)
    }
}

// ─── Card: grouped box for free-form content ────────────────────────
// For content that isn't a list of rows (the lighting effect editor, the
// mouse diagram). Row lists use SettingsGroup below.

struct Card<Content: View>: View {
    let title: String?
    let content: () -> Content
    init(title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.content = content
    }
    var body: some View {
        VStack(alignment: .leading, spacing: DS.s2 - 2) {
            if let title {
                // LocalizedStringKey lookup on the title string — cards
                // always use natural-language labels ("Hardware", "Battery
                // level" …) so this makes the entire app react to the
                // user's locale without touching each call site.
                Text(LocalizedStringKey(title))
                    .font(.system(size: DS.fBody, weight: .semibold))
                    .foregroundStyle(.secondary).padding(.leading, 2)
            }
            VStack(alignment: .leading, spacing: DS.s3 - 2) { content() }
                .padding(DS.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Grouped box on the white window, System Settings style:
                // a faint grey fill, no border, no shadow.
                .background(DS.cardFill,
                            in: RoundedRectangle(cornerRadius: DS.rLarge, style: .continuous))
        }
    }
}

// ─── SelectableCard: the "list-row card" surface used across panes ────
//
// RemapPicker's bigRow / chip / aiRow / shortcutRow and ProfilePane's
// triggerAppRow were all building the same "thin-material fill + optional
// accent wash + optional stroke" shape by hand. Extract as a ViewModifier
// so callers keep their own content + layout and just apply the surface.
// Corner radius / accent-wash opacity / stroke behaviour stay as knobs.

extension View {
    /// Wrap `content` in the shared "selectable list-row card" surface.
    ///
    /// - Parameters:
    ///   - selected: True when the row represents the currently-chosen
    ///     option; drives the accent wash + accent-tinted stroke.
    ///   - cornerRadius: 8 by default.
    ///   - accentWashOpacity: How strong the "this is picked" tint reads;
    ///     0.15 by default, 0.12 on the small chips.
    ///   - stroke: Whether to draw a hairline outline. `.none` leaves
    ///     the card borderless; `.always` draws it in every state, tinted
    ///     accent when selected (chips, shortcut rows).
    func selectableCard(selected: Bool,
                        cornerRadius: CGFloat = 8,
                        accentWashOpacity: Double = 0.15,
                        stroke: SelectableCardStroke = .none) -> some View {
        modifier(SelectableCardStyle(selected: selected,
                                     cornerRadius: cornerRadius,
                                     accentWashOpacity: accentWashOpacity,
                                     stroke: stroke))
    }
}

enum SelectableCardStroke {
    case none
    case always
}

private struct SelectableCardStyle: ViewModifier {
    let selected: Bool
    let cornerRadius: CGFloat
    let accentWashOpacity: Double
    let stroke: SelectableCardStroke

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        content
            .background(shape.fill(Color(nsColor: .textBackgroundColor)))
            .overlay(shape.stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
            .background(shape.fill(selected
                                   ? Color.accentColor.opacity(accentWashOpacity)
                                   : Color.clear))
            .overlay {
                switch stroke {
                case .none:
                    EmptyView()
                case .always:
                    shape.stroke(selected
                                 ? DS.accentBorderSubtle
                                 : DS.border,
                                 lineWidth: 0.5)
                }
            }
    }
}

// ─── Grouped settings list (System Settings layout) ─────────────────
//
// One rounded group, rows separated by inset hairlines, every row the
// same minimum height (52 pt with a subtitle, 40 pt without). Label
// column on the left, control pinned right and vertically centred.

struct SettingsGroup<Content: View>: View {
    let title: LocalizedStringKey?
    @ViewBuilder let content: () -> Content
    init(_ title: LocalizedStringKey? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.content = content
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(.system(size: DS.fBody, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
            }
            _VariadicView.Tree(GroupLayout()) { content() }
                .background(DS.cardFill,
                            in: RoundedRectangle(cornerRadius: DS.rLarge, style: .continuous))
        }
    }

    private struct GroupLayout: _VariadicView_MultiViewRoot {
        func body(children: _VariadicView.Children) -> some View {
            VStack(spacing: 0) {
                ForEach(children) { child in
                    child
                    if child.id != children.last?.id {
                        Divider().padding(.leading, DS.s4)
                    }
                }
            }
        }
    }
}

struct SettingRow<Control: View>: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey?
    @ViewBuilder let control: () -> Control
    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil,
         @ViewBuilder control: @escaping () -> Control) {
        self.title = title; self.detail = detail; self.control = control
    }
    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: DS.fMediumBody))
                if let detail {
                    Text(detail)
                        .font(.system(size: DS.fCaption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control()
        }
        .padding(.horizontal, DS.s4)
        .padding(.vertical, 8)
        .frame(minHeight: detail == nil ? 40 : 52)
    }
}

extension SettingRow {
    /// Row with a small switch on the right.
    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil,
         isOn: Binding<Bool>) where Control == AnyView {
        self.init(title, detail: detail) {
            AnyView(Toggle("", isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small))
        }
    }
}

/// Key / value row inside a SettingsGroup.
struct ValueRow: View {
    let title: LocalizedStringKey
    let value: String
    init(_ title: LocalizedStringKey, _ value: String) { self.title = title; self.value = value }
    var body: some View {
        SettingRow(title) {
            Text(LocalizedStringKey(value))
                .font(.system(size: DS.fMediumBody))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }
}

/// Value + slider row inside a SettingsGroup, with min / max captions.
/// Value column has a fixed width so stacked sliders start at the same x.
struct SliderRow: View {
    let title: LocalizedStringKey
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    let minLabel: String
    let maxLabel: String
    /// This row's own share of `SliderCommitCoordinator.activeDrags`, so a
    /// row removed mid-drag (pane switch on dongle loss) can give it back.
    @State private var dragging = false

    private func editingChanged(_ editing: Bool) {
        guard editing != dragging else { return }
        dragging = editing
        SliderCommitCoordinator.editingChanged(editing)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            Text(title).font(.system(size: DS.fMediumBody))
                .frame(width: 150, alignment: .leading)
            // Captions sit under the track; the track itself is what the
            // title and value centre on, so they get matching padding above.
            VStack(spacing: 2) {
                Group {
                    if let step {
                        Slider(value: $value, in: range, step: step,
                               onEditingChanged: editingChanged)
                    } else {
                        Slider(value: $value, in: range,
                               onEditingChanged: editingChanged)
                    }
                }
                .onDisappear { if dragging { editingChanged(false) } }
                HStack {
                    Text(verbatim: minLabel)
                    Spacer()
                    Text(verbatim: maxLabel)
                }
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            }
            .padding(.top, 14)
            Text(verbatim: valueText)
                .font(.system(size: DS.fMediumBody))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)
        }
        .padding(.horizontal, DS.s4)
        .padding(.vertical, 6)
        .frame(minHeight: 52)
    }
}

/// Explanatory text under a SettingsGroup, outside the box (System
/// Settings puts footnotes below the group, not as a row inside it).
struct GroupFootnote: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: DS.fCaption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, DS.s4)
    }
}
