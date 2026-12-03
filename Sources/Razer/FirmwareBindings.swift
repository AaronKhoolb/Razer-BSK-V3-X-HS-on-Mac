import Foundation
import AppKit
import Carbon.HIToolbox

// ─── App action → on-board binding ─────────────────────────────────────
//
// Decides, per button, whether the mouse firmware can perform the user's
// action itself (Synapse's approach) or whether the app has to synthesize
// it from the event tap.
//
// Firmware-handled actions get real press/release edges from the mouse, so
// hold, auto-repeat and drag all behave like a physical key or button. The
// app only keeps what firmware cannot express: launching apps, typing text,
// jumping to a specific DPI stage, and shortcuts that need the Mac-only fn
// modifier. For those the button is reset to its factory code so the event
// tap still sees the original mouse event.
enum FirmwareBindings {

    /// Remappable buttons on the standard layer and their firmware IDs.
    /// Left click stays locked there.
    static let buttons: [(MouseButton, Razer.ButtonID)] = [
        (.rightClick, .right), (.scrollClick, .middle),
        (.scrollUp, .scrollUp), (.scrollDown, .scrollDown),
        (.mouseButton4, .button4), (.mouseButton5, .button5),
        (.dpiCycle, .dpi), (.hypershift, .hypershift),
    ]

    /// Buttons with no factory macOS event. When their action is app-only,
    /// the firmware is told to emit a key no Mac keyboard has (F20 / F19)
    /// and the event tap matches it.
    static let hostTriggerKeys: [MouseButton: (usage: UInt8, keyCode: Int)] = [
        .dpiCycle: (0x6F, kVK_F20),
        .hypershift: (0x6E, kVK_F19),
    ]

    struct Entry: Equatable {
        let button: MouseButton
        let id: Razer.ButtonID
        var layer: Razer.ButtonLayer = .normal
        let binding: Razer.FnBinding
        /// True when firmware performs a non-default action, so the event tap
        /// must leave this button alone.
        let firmwareOwned: Bool
        /// Set when the app performs the action but needs the firmware to
        /// emit this key so the event tap can see the press.
        var hostTrigger: KeyTrigger? = nil
    }

    /// Both layers, normal first.
    static func plan(_ m: ButtonMappings) -> [Entry] {
        normalPlan(m) + hypershiftPlan(m)
    }

    /// Hypershift slots are firmware-only. Unset or not firmware-expressible
    /// → Off, which is what Synapse writes for an empty Hypershift slot.
    static func hypershiftPlan(_ m: ButtonMappings) -> [Entry] {
        // Left click is locked on the standard layer only; Synapse lets the
        // Hypershift layer remap it.
        ([(MouseButton.leftClick, Razer.ButtonID.left)] + buttons).map { (b, id) in
            let isWheel = (b == .scrollUp || b == .scrollDown)
            let turbo = isWheel ? .disabled : m.hypershiftTurbo(for: b)
            // The button that activates Hypershift must stay Hypershift on
            // its own layer too, or releasing it would never switch back.
            let action: ButtonAction = m.activatesHypershift(b) ? .hypershiftKey : m.hypershiftAction(for: b)
            let fw: Razer.FnBinding
            if action == .passthrough { fw = hypershiftDefault(id) }
            else if action == .hypershiftKey && b == .hypershift { fw = Razer.defaultBinding(for: id) }
            else { fw = binding(for: action, turbo: turbo) ?? hypershiftDefault(id) }
            return Entry(button: b, id: id, layer: .hypershift, binding: fw, firmwareOwned: action != .passthrough)
        }
    }

    /// Synapse's empty Hypershift slot: side buttons Off, every other button
    /// keeps its factory function (what the mouse ships with on that layer).
    static func hypershiftDefault(_ id: Razer.ButtonID) -> Razer.FnBinding {
        (id == .button4 || id == .button5) ? .off : Razer.defaultBinding(for: id)
    }

    /// Whether the Hypershift layer can hold `action` (no host fallback there).
    static func hypershiftSupports(_ action: ButtonAction) -> Bool {
        action == .passthrough || binding(for: action, turbo: .disabled) != nil
    }

    static func normalPlan(_ m: ButtonMappings) -> [Entry] {
        buttons.map { (b, id) in
            // "Razer Hypershift" on the Hypershift button is its factory state.
            let raw = m.action(for: b)
            let action: ButtonAction = (b == .hypershift && raw == .hypershiftKey) ? .passthrough : raw
            let isWheel = (b == .scrollUp || b == .scrollDown)
            // Turbo on a wheel tick has no release edge; the host ignores it
            // too, so keep the two paths identical.
            let turbo = isWheel ? .disabled : m.turbo(for: b)
            if action == .passthrough {
                return Entry(button: b, id: id, binding: Razer.defaultBinding(for: id), firmwareOwned: false)
            }
            if let fw = binding(for: action, turbo: turbo) {
                return Entry(button: b, id: id, binding: fw, firmwareOwned: true)
            }
            if let t = hostTriggerKeys[b] {
                return Entry(button: b, id: id, binding: .key(usage: t.usage), firmwareOwned: false,
                             hostTrigger: KeyTrigger(keyCode: UInt16(t.keyCode), modsRaw: 0))
            }
            return Entry(button: b, id: id, binding: Razer.defaultBinding(for: id), firmwareOwned: false)
        }
    }

    /// The firmware binding for `action`, or nil when only the app can do it.
    static func binding(for action: ButtonAction, turbo: TurboSettings) -> Razer.FnBinding? {
        let rate = turbo.enabled ? turbo.rate : nil
        switch action {
        case .passthrough:
            return nil
        case .disabled:
            return .off
        case .keyStroke(let k):
            guard let (mods, usage) = keyPayload(k) else { return nil }
            if let rate { return .turboKey(usage: usage, mods: mods, perSecond: rate) }
            return .key(usage: usage, mods: mods)
        case .modifierKeys(let mods, let mode):
            guard let (bits, usage) = modifierPayload(mods) else { return nil }
            if mode == .tap, let rate { return .turboKey(usage: usage, mods: bits, perSecond: rate) }
            return .key(usage: usage, mods: bits)
        case .mouseClick(let c):
            let code: Razer.MouseButtonCode = { switch c { case .left: return .left; case .right: return .right; case .middle: return .middle } }()
            if let rate { return .turboButton(code, perSecond: rate) }
            return .button(code)
        case .syntheticMouse(let s):
            let code: Razer.MouseButtonCode
            switch s {
            case .doubleClick: return .doubleClick
            case .bossKey:     return .key(usage: 0x0B, mods: Razer.HIDModifier.lGUI)   // ⌘H
            case .scrollUp:    code = .scrollUp
            case .scrollDown:  code = .scrollDown
            case .scrollLeft:  code = .scrollLeft
            case .scrollRight: code = .scrollRight
            }
            if let rate { return .turboButton(code, perSecond: rate) }
            return .button(code)
        case .multimedia(let key):
            return .media(consumerUsage(key))
        case .sensitivity(let s):
            switch s {
            case .nextStage:      return .dpiCycleUp
            case .previousStage:  return .dpiCycleDown
            case .specificStage:  return nil
            case .clutch(let d):  return .dpiClutch(d)
            }
        case .hypershiftKey:
            // Synapse's ModeButtonkey payload.
            return Razer.FnBinding(fn: .hypershiftKey, data: [0x01])
        case .launch, .typeText:
            return nil
        }
    }

    /// Whether the mouse can repeat `action` itself (TurboKey / TurboButton).
    /// Turbo is firmware-only, as in Synapse, so the picker offers it only
    /// for these.
    static func supportsTurbo(_ action: ButtonAction) -> Bool {
        let fn = binding(for: action, turbo: TurboSettings(enabled: true, rate: 7))?.fn
        return fn == .turboKey || fn == .turboButton
    }

    /// [modifier bitmask, usage] for a key combo, or nil if firmware can't
    /// send it. The fn flag is only allowed on keys that macOS tags with fn
    /// by itself (arrows, navigation cluster) — anything else needs the app.
    static func keyPayload(_ k: KeyCombo) -> (UInt8, UInt8)? {
        guard let usage = Razer.hidUsage(forMacKeyCode: k.keyCode) else { return nil }
        if k.mods.contains(.function) && !fnImplicitUsages.contains(usage) { return nil }
        var bits: UInt8 = 0
        if k.mods.contains(.control) { bits |= Razer.HIDModifier.lCtrl }
        if k.mods.contains(.shift)   { bits |= Razer.HIDModifier.lShift }
        if k.mods.contains(.option)  { bits |= Razer.HIDModifier.lAlt }
        if k.mods.contains(.command) { bits |= Razer.HIDModifier.lGUI }
        return (bits, usage)
    }

    /// Synapse binds a bare modifier as usage = that modifier (e.g. LCtrl →
    /// [00, E0]). For a set, the last modifier is the key and the rest ride
    /// in the bitmask.
    static func modifierPayload(_ mods: [SidedModifier]) -> (UInt8, UInt8)? {
        let ordered = canonicalOrder(mods)
        guard let last = ordered.last else { return nil }
        var bits: UInt8 = 0
        for m in ordered.dropLast() { bits |= modifierBit(m) }
        return (bits, modifierUsage(last))
    }

    static func modifierBit(_ m: SidedModifier) -> UInt8 {
        let left: UInt8
        switch m.kind {
        case .control: left = Razer.HIDModifier.lCtrl
        case .shift:   left = Razer.HIDModifier.lShift
        case .option:  left = Razer.HIDModifier.lAlt
        case .command: left = Razer.HIDModifier.lGUI
        }
        return m.side == .left ? left : left << 4
    }

    static func modifierUsage(_ m: SidedModifier) -> UInt8 {
        let base: UInt8
        switch m.kind {
        case .control: base = 0xE0
        case .shift:   base = 0xE1
        case .option:  base = 0xE2
        case .command: base = 0xE3
        }
        return m.side == .left ? base : base + 4
    }

    /// Consumer-page usages (the values Synapse's MediaKeys table uses).
    static func consumerUsage(_ k: MediaKey) -> UInt16 {
        switch k {
        case .volumeUp:       return 0x00E9
        case .volumeDown:     return 0x00EA
        case .mute:           return 0x00E2
        case .play:           return 0x00CD
        case .next:           return 0x00B5
        case .previous:       return 0x00B6
        case .brightnessUp:   return 0x006F
        case .brightnessDown: return 0x0070
        }
    }

    /// Arrows, Home/End, PageUp/Down, forward delete.
    private static let fnImplicitUsages: Set<UInt8> =
        Set(Razer.fnImplicitKeyCodes.compactMap { Razer.hidUsage(forMacKeyCode: UInt16($0)) })
}
