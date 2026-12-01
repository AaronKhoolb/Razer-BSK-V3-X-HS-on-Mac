import SwiftUI

// Sensitivity list — one row per DPI stage, styled like a macOS System
// Settings pane. Radio picks the active stage; the slider + numeric
// readout edit DPI. Value is buffered while the slider is being
// scrubbed and only commits on drag-end, so the mouse's real DPI can't
// change mid-scrub (which reads as 突然快突然慢 on the pointer).

/// One row per stage. Emits the rows directly (no wrapper) so a
/// surrounding SettingsGroup draws its separators between them.
struct DPIStagesList: View {
    @Binding var dpi: DPIConfig
    var body: some View {
        ForEach(dpi.stages.indices, id: \.self) { idx in
            DPIStageRow(idx: idx, dpi: $dpi)
        }
    }
}

private struct DPIStageRow: View {
    let idx: Int
    @Binding var dpi: DPIConfig
    @EnvironmentObject var controller: DeviceController
    @State private var xScrub: Int? = nil
    @State private var yScrub: Int? = nil

    private var isActive: Bool { idx + 1 == dpi.activeStage }
    private var canRemove: Bool { dpi.stages.count > 1 }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            Button(action: activate) {
                HStack(spacing: 8) {
                    Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isActive ? Color.accentColor : Color.secondary.opacity(0.6))
                        .font(.system(size: 15))
                        .contentTransition(.symbolEffect(.replace))
                    Text("Stage \(idx + 1)")
                        .font(.system(size: DS.fMediumBody, weight: isActive ? .semibold : .regular))
                        .foregroundStyle(.primary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 150, alignment: .leading)

            // Bindings route through safeBinding/syncedBinding so a
            // stale idx from a removed row's still-mounted view can't
            // trap on out-of-range subscript. See
            // [[feedback-swiftui-idx-binding-crash]].
            if dpi.xyIndependent {
                VStack(spacing: 6) {
                    DPIAxisEditor(label: "X",
                                  value: safeBinding(\.x),
                                  scrub: $xScrub)
                    DPIAxisEditor(label: "Y",
                                  value: safeBinding(\.y),
                                  scrub: $yScrub)
                }
            } else {
                DPIAxisEditor(label: nil,
                              value: syncedBinding(),
                              scrub: $xScrub)
            }

            HStack(spacing: 6) {
                StageIconButton(symbol: "minus", enabled: canRemove,
                                help: "Remove this stage", action: removeSelf)
                StageIconButton(symbol: "plus", enabled: dpi.stages.count < 5,
                                help: "Add a stage after this one", action: insertAfter)
            }
        }
        .padding(.horizontal, DS.s4)
        .padding(.vertical, 6)
        .frame(minHeight: dpi.xyIndependent ? 64 : 44)
    }

    /// New stage right after this one, starting at this stage's DPI.
    private func insertAfter() {
        let target = idx
        DispatchQueue.main.async {
            guard dpi.stages.count < 5, dpi.stages.indices.contains(target) else { return }
            dpi.stages.insert(dpi.stages[target], at: target + 1)
            if dpi.activeStage > target + 1 { dpi.activeStage += 1 }
        }
    }

    private func activate() {
        dpi.activeStage = idx + 1
        Task { try? await controller.setActiveStage(idx + 1) }
    }
    private func removeSelf() {
        // Defer to the next runloop tick — mutating `dpi.stages` inside
        // the Button's action while SwiftUI is still holding view state
        // for the current row is what triggered the crash. By the time
        // the async block fires SwiftUI has settled and the ForEach can
        // unmount cleanly.
        let target = idx
        DispatchQueue.main.async {
            guard dpi.stages.count > 1,
                  dpi.stages.indices.contains(target) else { return }
            dpi.stages.remove(at: target)
            if dpi.activeStage > dpi.stages.count {
                dpi.activeStage = dpi.stages.count
            }
        }
    }
    /// Bounds-safe sub-binding for one axis (`\.x` or `\.y`).
    private func safeBinding(_ axis: WritableKeyPath<DPIStageValue, Int>) -> Binding<Int> {
        Binding(
            get: { dpi.stages.indices.contains(idx) ? dpi.stages[idx][keyPath: axis] : 0 },
            set: { new in
                guard dpi.stages.indices.contains(idx) else { return }
                dpi.stages[idx][keyPath: axis] = new
            }
        )
    }
    /// Bounds-safe binding that mirrors writes onto both axes (used
    /// when X-Y independent is off).
    private func syncedBinding() -> Binding<Int> {
        Binding(
            get: { dpi.stages.indices.contains(idx) ? dpi.stages[idx].x : 0 },
            set: { new in
                guard dpi.stages.indices.contains(idx) else { return }
                dpi.stages[idx].x = new
                dpi.stages[idx].y = new
            }
        )
    }
}

// Numeric editor + native Slider. `scrub` holds the mid-drag value so
// `value` (which propagates to the HID apply pipeline) only writes on
// slider drag end. The numeric field is editable so users who want to
// jump to an exact DPI (say, 800) don't have to nudge a 358-step
// slider one 50-pixel increment at a time.
private struct DPIAxisEditor: View {
    let label: String?
    @Binding var value: Int
    @Binding var scrub: Int?
    /// Local buffer for the TextField so the user can type freely
    /// without every keystroke clamping / snapping into `value`
    /// mid-type (e.g. typing "1600" would otherwise pass through
    /// intermediate states 1, 16, 160, 1600 — each triggering an
    /// apply). Committed on return / focus loss / arrow keys via
    /// `.onSubmit` and `.onChange(of: focused)`.
    @State private var typing: String = ""
    @FocusState private var focused: Bool

    private var displayed: Int { scrub ?? value }

    var body: some View {
        HStack(spacing: 12) {
            if let label {
                Text(LocalizedStringKey(label))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)
            }
            // No `step:` on the Slider — that parameter makes SwiftUI
            // draw a tick mark for every step across the range (358 of
            // them at step:50 in [100, 18000]), which renders as a
            // dashed second line under the track. We snap to the
            // nearest 50 inside the setter instead; scrubbing stays
            // continuous, and the track matches System Settings' look.
            Slider(
                value: Binding<Double>(
                    get: { Double(displayed) },
                    set: { new in
                        let snapped = Int((new / 50).rounded()) * 50
                        scrub = min(max(snapped, 100), 18000)
                    }
                ),
                in: 100...18000,
                onEditingChanged: { editing in
                    if !editing, let s = scrub {
                        value = s
                        scrub = nil
                    }
                }
            )
            TextField("", text: $typing)
                .textFieldStyle(.plain)
                .font(.system(size: DS.fMediumBody))
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .frame(width: 50)
                .focused($focused)
                .focusEffectDisabled()
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4)
                    .fill(focused ? Color(nsColor: .textBackgroundColor) : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .stroke(focused ? DS.accentBorderSubtle : Color.clear, lineWidth: 0.5))
                .onAppear { typing = "\(displayed)" }
                // Keep the field in sync when the value changes from
                // outside (slider commit, HID reconcile, profile switch)
                // — but only while the user isn't actively typing, so
                // we don't overwrite what they're mid-way through.
                .onChange(of: displayed) { _, new in
                    if !focused { typing = "\(new)" }
                }
                .onSubmit {
                    commitTyping()
                }
                .onChange(of: focused) { _, isFocused in
                    if !isFocused { commitTyping() }
                }
        }
    }

    /// Parse the TextField's text, clamp + snap to the DPI range and
    /// step, commit to `value`, and re-format `typing` so a garbage
    /// input like "abcd" doesn't stay stuck in the field.
    private func commitTyping() {
        // Strip commas / spaces so "1,600" or "1 600" work too.
        let cleaned = typing.filter { $0.isNumber }
        guard let raw = Int(cleaned) else {
            // Bad input — snap back to whatever the current value is.
            typing = "\(displayed)"
            return
        }
        let clamped = min(max(raw, 100), 18000)
        let snapped = (clamped / 50) * 50
        // If the user typed the same value that's already there, no
        // need to re-commit (which would trigger an apply pipeline).
        if snapped != value {
            value = snapped
        }
        typing = "\(snapped)"
    }
}

/// Small round +/− button at the end of a stage row. Neutral grey with a
/// slightly darker fill on hover, like System Settings' list buttons.
private struct StageIconButton: View {
    let symbol: String
    let enabled: Bool
    let help: LocalizedStringKey
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.primary.opacity(isHovered && enabled ? 0.12 : 0.06)))
                .contentShape(Circle())
                .animation(.easeOut(duration: 0.12), value: isHovered)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .onHover { isHovered = $0 }
        .help(help)
    }
}
