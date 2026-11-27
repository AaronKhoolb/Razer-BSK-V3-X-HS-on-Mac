import Foundation
import AppKit
import Carbon.HIToolbox

/// How long a `.tap` modifier binding holds the key down before releasing it.
/// Not a trigger delay — the keyDown fires immediately; see `postModifierTap`
/// for why this isn't zero.
let ModifierTapDwell: TimeInterval = 0.05

// ─── Sided modifier keys ─────────────────────────────────────────────

/// Which physical side of the keyboard a modifier key sits on. macOS carries
/// this in the event's *device-dependent* flag bits — `CGEventFlags`' public
/// masks (`.maskControl` etc.) only say "control is active", never which one.
enum ModifierSide: String, Codable, CaseIterable, Identifiable {
    case left, right
    var id: String { rawValue }
    /// Short label for the L / R chips in the picker.
    var shortLabel: String { self == .left ? "L" : "R" }
    var label: String { self == .left ? "Left" : "Right" }
}

enum ModifierKeyKind: String, Codable, CaseIterable, Identifiable {
    case control, option, shift, command
    var id: String { rawValue }
    /// Glyph order across the app is fixed ⌃⌥⇧⌘ — see `sortIndex`.
    var glyph: String {
        switch self {
        case .control: return "⌃"
        case .option:  return "⌥"
        case .shift:   return "⇧"
        case .command: return "⌘"
        }
    }
    var label: String {
        switch self {
        case .control: return "Control"
        case .option:  return "Option"
        case .shift:   return "Shift"
        case .command: return "Command"
        }
    }
    /// SF Symbol for the picker chips, matching the names already used by the
    /// keyboard pane's modifier row.
    var symbol: String { rawValue }
    fileprivate var sortIndex: Int {
        switch self {
        case .control: return 0
        case .option:  return 1
        case .shift:   return 2
        case .command: return 3
        }
    }
}

/// One modifier key, with its side. Posting it correctly needs all three of
/// `keyCode`, `cgFlag` and `deviceFlag` together: `cgFlag` is what macOS reads
/// to decide the modifier is active at all, while `deviceFlag` is the only bit
/// that distinguishes left from right.
///
/// Caveat worth knowing: apps reading the standard event stream (NSEvent, and
/// SDL/GLFW which sit on top of it) see the side; a game reading raw HID
/// straight from the device cannot, because there is no physical key here to
/// report. That's a limit of synthesizing events on macOS, not of this code.
struct SidedModifier: Codable, Equatable, Hashable, Identifiable {
    let kind: ModifierKeyKind
    let side: ModifierSide

    var id: String { "\(kind.rawValue).\(side.rawValue)" }

    /// Virtual keycodes from `HIToolbox/Events.h`.
    var keyCode: CGKeyCode {
        switch (kind, side) {
        case (.control, .left):  return CGKeyCode(kVK_Control)        // 0x3B
        case (.control, .right): return CGKeyCode(kVK_RightControl)   // 0x3E
        case (.option,  .left):  return CGKeyCode(kVK_Option)         // 0x3A
        case (.option,  .right): return CGKeyCode(kVK_RightOption)    // 0x3D
        case (.shift,   .left):  return CGKeyCode(kVK_Shift)          // 0x38
        case (.shift,   .right): return CGKeyCode(kVK_RightShift)     // 0x3C
        case (.command, .left):  return CGKeyCode(kVK_Command)        // 0x37
        case (.command, .right): return CGKeyCode(kVK_RightCommand)   // 0x36
        }
    }

    /// The side-agnostic "this modifier is down" bit.
    var cgFlag: CGEventFlags {
        switch kind {
        case .control: return .maskControl
        case .option:  return .maskAlternate
        case .shift:   return .maskShift
        case .command: return .maskCommand
        }
    }

    /// Device-dependent bit carrying the side. Values are the `NX_DEVICE*`
    /// constants from `IOKit/hidsystem/IOLLEvent.h` (lines 253-261).
    ///
    /// Note right-control is 0x2000, NOT adjacent to the other three pairs
    /// (which live in 0x01-0x40). Guessing the pattern here gets it wrong.
    var deviceFlag: UInt64 {
        switch (kind, side) {
        case (.control, .left):  return 0x00000001   // NX_DEVICELCTLKEYMASK
        case (.control, .right): return 0x00002000   // NX_DEVICERCTLKEYMASK
        case (.shift,   .left):  return 0x00000002   // NX_DEVICELSHIFTKEYMASK
        case (.shift,   .right): return 0x00000004   // NX_DEVICERSHIFTKEYMASK
        case (.command, .left):  return 0x00000008   // NX_DEVICELCMDKEYMASK
        case (.command, .right): return 0x00000010   // NX_DEVICERCMDKEYMASK
        case (.option,  .left):  return 0x00000020   // NX_DEVICELALTKEYMASK
        case (.option,  .right): return 0x00000040   // NX_DEVICERALTKEYMASK
        }
    }

    /// "⌃" for left, "⌃ᴿ" for right — compact enough for a button badge while
    /// still distinguishing the pair. Left carries no marker because it's the
    /// side people mean when they don't say.
    var glyph: String { side == .right ? kind.glyph + "ᴿ" : kind.glyph }

    /// "Left Control" / "Right Command", for the picker's chip labels.
    var label: String { "\(side.label) \(kind.label)" }
}

/// Whether a modifier binding fires once per press or stays down while the
/// mouse button is held.
enum ModifierFireMode: String, Codable, CaseIterable, Identifiable {
    /// Send a complete press-and-release on each button-down. What you want
    /// for a game action bound to a bare modifier (crouch, slide, …).
    case tap
    /// Keep the modifier down for as long as the mouse button is held, so
    /// hold-and-drag patterns (⌘-drag to move a window) work.
    case hold
    var id: String { rawValue }
    var label: String { self == .tap ? "Tap" : "Hold" }
    var explainer: String {
        switch self {
        case .tap:  return "Sends one press-and-release per click."
        case .hold: return "Stays held while the mouse button is down — for ⌘-drag and similar."
        }
    }
}

/// Sort a modifier set into the app-wide ⌃⌥⇧⌘ order, left before right, so a
/// given set always renders and posts identically.
func canonicalOrder(_ mods: [SidedModifier]) -> [SidedModifier] {
    mods.sorted {
        $0.kind.sortIndex != $1.kind.sortIndex
            ? $0.kind.sortIndex < $1.kind.sortIndex
            : ($0.side == .left && $1.side == .right)
    }
}

// ─── Remap actions ───────────────────────────────────────────────────

/// What a physical mouse button should do when pressed. `passthrough` is the
/// button's default OS behavior; other cases swallow the original event and
/// synthesize a substitute.
enum ButtonAction: Codable, Equatable {
    case passthrough
    case disabled
    case keyStroke(KeyCombo)
    case mouseClick(SynthMouseButton)
    case syntheticMouse(SyntheticMouse)   // Double click, scroll left/right, boss key
    case multimedia(MediaKey)
    case sensitivity(SensitivityAction)
    case launch(LaunchTarget)
    case typeText(String)
    /// Send one or more modifier keys as the binding itself, rather than as a
    /// prefix to some other key. `.hold` keeps them down for the length of the
    /// button press (so ⌘-drag works); `.tap` sends a complete press-release
    /// per click, which is what a game bound to a bare modifier expects.
    ///
    /// Each modifier carries its side, so "left Control" and "right Control"
    /// are distinct bindings — see `SidedModifier`.
    case modifierKeys([SidedModifier], ModifierFireMode)
    /// Hold to switch the mouse to its Hypershift layer (firmware only).
    case hypershiftKey

    var label: String {
        switch self {
        case .passthrough:            return "Default"
        case .disabled:               return "Disabled"
        case .keyStroke(let k):       return k.label
        case .mouseClick(let m):      return m.label
        case .syntheticMouse(let s):  return s.label
        case .multimedia(let m):      return m.label
        case .sensitivity(let s):     return s.label
        case .launch(let t):          return "Launch: \(t.displayName)"
        case .typeText(let s):        return "Type: \"\(s.prefix(24))\(s.count > 24 ? "…" : "")\""
        case .hypershiftKey:          return "Razer Hypershift"
        case .modifierKeys(let m, let mode):
            // "Tap %@" / "Hold %@" are the localized format keys.
            let fmt = String(localized: mode == .tap ? "Tap %@" : "Hold %@")
            return String(format: fmt, sidedModifierGlyphs(m))
        }
    }
}

/// Compact glyph string for a sided modifier set — `[left .control]` → "⌃",
/// `[left .control, right .shift]` → "⌃⇧ᴿ". Canonical ⌃⌥⇧⌘ order so labels
/// stay stable regardless of the order the user tapped the chips.
func sidedModifierGlyphs(_ m: [SidedModifier]) -> String {
    canonicalOrder(m).map(\.glyph).joined()
}

enum SynthMouseButton: String, Codable, CaseIterable {
    case left, right, middle
    var label: String {
        switch self {
        case .left:   return "Left click"
        case .right:  return "Right click"
        case .middle: return "Middle click"
        }
    }
}

struct KeyCombo: Codable, Equatable, Hashable {
    let keyCode: UInt16
    let mods: NSEvent.ModifierFlags
    let label: String

    func hash(into hasher: inout Hasher) {
        hasher.combine(keyCode)
        hasher.combine(mods.rawValue)
        hasher.combine(label)
    }
    static func == (lhs: KeyCombo, rhs: KeyCombo) -> Bool {
        lhs.keyCode == rhs.keyCode && lhs.mods == rhs.mods && lhs.label == rhs.label
    }

    enum CodingKeys: String, CodingKey { case keyCode, mods, label }
    init(keyCode: UInt16, mods: NSEvent.ModifierFlags, label: String) {
        self.keyCode = keyCode; self.mods = mods; self.label = label
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyCode = try c.decode(UInt16.self, forKey: .keyCode)
        mods    = NSEvent.ModifierFlags(rawValue: try c.decode(UInt.self, forKey: .mods))
        label   = try c.decode(String.self, forKey: .label)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(keyCode, forKey: .keyCode)
        try c.encode(mods.rawValue, forKey: .mods)
        try c.encode(label, forKey: .label)
    }

}

// ─── Persistence-friendly bag ────────────────────────────────────────

/// A keyboard-event signature that a physical mouse button currently emits
/// (because the mouse's firmware was configured by a prior app to remap the
/// button to a key). If we know the trigger, we can intercept that keyDown
/// and run the user's chosen action.
struct KeyTrigger: Codable, Equatable {
    let keyCode: UInt16
    let modsRaw: UInt64                // raw bits of CGEventFlags
    var flags: CGEventFlags { CGEventFlags(rawValue: modsRaw) }
    func matches(_ eventFlags: CGEventFlags) -> Bool {
        let mask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn]
        return (eventFlags.intersection(mask)) == (self.flags.intersection(mask))
    }
}

struct ButtonMappings: Codable, Equatable {
    var leftClick:    ButtonAction = .passthrough
    var rightClick:   ButtonAction = .passthrough
    var scrollClick:  ButtonAction = .passthrough
    var scrollUp:     ButtonAction = .passthrough
    var scrollDown:   ButtonAction = .passthrough
    var mouseButton4: ButtonAction = .passthrough
    var mouseButton5: ButtonAction = .passthrough
    /// The DPI button under the wheel. It never emits a macOS event in its
    /// factory state, so it only works through the on-board binding.
    var dpiCycle:     ButtonAction = .passthrough
    /// The Hypershift side button. `.passthrough` = its factory function.
    var hypershiftButton: ButtonAction = .passthrough

    /// Hypershift layer: what each button does while the Hypershift button
    /// is held. Firmware-only (the mouse switches layers itself), so only
    /// actions the firmware can perform are stored here. Keyed by
    /// MouseButton.rawValue; absent = Off, which is Synapse's default.
    var hypershift: [String: ButtonAction] = [:]
    var hypershiftTurbo: [String: TurboSettings] = [:]

    func hypershiftAction(for b: MouseButton) -> ButtonAction { hypershift[b.rawValue] ?? .passthrough }

    /// Buttons that switch the mouse to its Hypershift layer while held.
    func activatesHypershift(_ b: MouseButton) -> Bool {
        let a = action(for: b)
        return a == .hypershiftKey || (b == .hypershift && a == .passthrough)
    }
    mutating func setHypershift(_ a: ButtonAction, for b: MouseButton) {
        if a == .passthrough { hypershift.removeValue(forKey: b.rawValue) } else { hypershift[b.rawValue] = a }
    }
    func hypershiftTurbo(for b: MouseButton) -> TurboSettings { hypershiftTurbo[b.rawValue] ?? .disabled }
    mutating func setHypershiftTurbo(_ t: TurboSettings, for b: MouseButton) {
        if t.enabled { hypershiftTurbo[b.rawValue] = t } else { hypershiftTurbo.removeValue(forKey: b.rawValue) }
    }

    /// Keyboard triggers used when a button's HID output has been firmware-
    /// remapped to a key (e.g. Synapse set button 4 → fn+F5). Keyed by the
    /// MouseButton rawValue.
    var triggers: [String: KeyTrigger] = [:]

    /// Per-button turbo (rate-fire). Keyed by MouseButton.rawValue.
    /// Absent key = turbo disabled.
    var turbo: [String: TurboSettings] = [:]

    func action(for b: MouseButton) -> ButtonAction {
        switch b {
        case .rightClick:   return rightClick
        case .scrollClick:  return scrollClick
        case .scrollUp:     return scrollUp
        case .scrollDown:   return scrollDown
        case .mouseButton4: return mouseButton4
        case .mouseButton5: return mouseButton5
        case .dpiCycle:     return dpiCycle
        case .hypershift:   return hypershiftButton
        case .leftClick:    return .passthrough
        }
    }
    mutating func set(_ a: ButtonAction, for b: MouseButton) {
        switch b {
        case .leftClick:    break             // locked
        case .dpiCycle:     dpiCycle = a
        case .hypershift:   hypershiftButton = a
        case .rightClick:   rightClick = a
        case .scrollClick:  scrollClick = a
        case .scrollUp:     scrollUp = a
        case .scrollDown:   scrollDown = a
        case .mouseButton4: mouseButton4 = a
        case .mouseButton5: mouseButton5 = a
        }
    }

    func turbo(for b: MouseButton) -> TurboSettings {
        turbo[b.rawValue] ?? .disabled
    }
    mutating func setTurbo(_ t: TurboSettings, for b: MouseButton) {
        if !t.enabled {
            turbo.removeValue(forKey: b.rawValue)
        } else {
            turbo[b.rawValue] = t
        }
    }
    /// True when some button's trigger is a plain (non-modifier) key AND its
    /// action holds a modifier. That's the only combination whose release edge
    /// arrives as `keyUp`; everything else is covered by `flagsChanged`.
    var needsKeyUpForHold: Bool {
        MouseButton.allCases.contains { b in
            guard let t = virtualTrigger(for: b),
                  !ButtonMap.isModifierKeyCode(t.keyCode) else { return false }
            if case .modifierKeys(_, .hold) = action(for: b) { return true }
            return false
        }
    }

    init() {}

    private enum CodingKeys: String, CodingKey {
        case leftClick, rightClick, scrollClick, scrollUp, scrollDown
        case mouseButton4, mouseButton5, dpiCycle, hypershiftButton, triggers, turbo
        case hypershift, hypershiftTurbo
    }

    // Every key is optional so profiles saved by older builds (no
    // `dpiCycle`, no `turbo`, …) still load instead of resetting buttons.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func a(_ k: CodingKeys) throws -> ButtonAction { try c.decodeIfPresent(ButtonAction.self, forKey: k) ?? .passthrough }
        leftClick    = try a(.leftClick)
        rightClick   = try a(.rightClick)
        scrollClick  = try a(.scrollClick)
        scrollUp     = try a(.scrollUp)
        scrollDown   = try a(.scrollDown)
        mouseButton4 = try a(.mouseButton4)
        mouseButton5 = try a(.mouseButton5)
        dpiCycle     = try a(.dpiCycle)
        hypershiftButton = try a(.hypershiftButton)
        triggers = try c.decodeIfPresent([String: KeyTrigger].self, forKey: .triggers) ?? [:]
        turbo    = try c.decodeIfPresent([String: TurboSettings].self, forKey: .turbo) ?? [:]
        hypershift = try c.decodeIfPresent([String: ButtonAction].self, forKey: .hypershift) ?? [:]
        hypershiftTurbo = try c.decodeIfPresent([String: TurboSettings].self, forKey: .hypershiftTurbo) ?? [:]
    }

    func virtualTrigger(for b: MouseButton) -> KeyTrigger? { triggers[b.rawValue] }
    mutating func setTrigger(_ t: KeyTrigger?, for b: MouseButton) {
        if let t { triggers[b.rawValue] = t } else { triggers.removeValue(forKey: b.rawValue) }
    }
}

extension ButtonAction {
    private enum Kind: String, Codable { case passthrough, disabled, keyStroke, mouseClick, syntheticMouse, multimedia, sensitivity, launch, typeText, modifier, hypershift }
    /// `mods` is legacy-only (decode path) — see the `.modifier` case in
    /// `init(from:)`. New saves write `sidedMods` + `fireMode` instead.
    private enum CodingKeys: String, CodingKey {
        case kind, key, click, synth, media, sens, launch, text
        case mods                        // legacy: NSEvent.ModifierFlags raw
        case sidedMods, fireMode         // current
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let k = try c.decode(Kind.self, forKey: .kind)
        switch k {
        case .passthrough:    self = .passthrough
        case .disabled:       self = .disabled
        case .keyStroke:      self = .keyStroke(try c.decode(KeyCombo.self, forKey: .key))
        case .mouseClick:     self = .mouseClick(try c.decode(SynthMouseButton.self, forKey: .click))
        case .syntheticMouse: self = .syntheticMouse(try c.decode(SyntheticMouse.self, forKey: .synth))
        case .multimedia:     self = .multimedia(try c.decode(MediaKey.self, forKey: .media))
        case .sensitivity:    self = .sensitivity(try c.decode(SensitivityAction.self, forKey: .sens))
        case .launch:         self = .launch(try c.decode(LaunchTarget.self, forKey: .launch))
        case .typeText:       self = .typeText(try c.decode(String.self, forKey: .text))
        case .hypershift:     self = .hypershiftKey
        case .modifier:
            // Current format first; fall back to the pre-sided payload.
            if let mods = try c.decodeIfPresent([SidedModifier].self, forKey: .sidedMods) {
                let mode = try c.decodeIfPresent(ModifierFireMode.self, forKey: .fireMode) ?? .hold
                self = .modifierKeys(mods, mode)
            } else {
                // Legacy: `{"kind":"modifier","mods":<NSEvent.ModifierFlags raw>}`.
                // That format had no side and always held-while-pressed, and we
                // posted the left-side keycodes for it — so left + .hold
                // reproduces the old behavior exactly and existing bindings
                // keep working untouched.
                let raw = try c.decode(UInt.self, forKey: .mods)
                let legacy = NSEvent.ModifierFlags(rawValue: raw)
                var mods: [SidedModifier] = []
                if legacy.contains(.control) { mods.append(.init(kind: .control, side: .left)) }
                if legacy.contains(.option)  { mods.append(.init(kind: .option,  side: .left)) }
                if legacy.contains(.shift)   { mods.append(.init(kind: .shift,   side: .left)) }
                if legacy.contains(.command) { mods.append(.init(kind: .command, side: .left)) }
                self = .modifierKeys(mods, .hold)
            }
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .passthrough:            try c.encode(Kind.passthrough, forKey: .kind)
        case .disabled:               try c.encode(Kind.disabled, forKey: .kind)
        case .keyStroke(let k):       try c.encode(Kind.keyStroke, forKey: .kind); try c.encode(k, forKey: .key)
        case .mouseClick(let m):      try c.encode(Kind.mouseClick, forKey: .kind); try c.encode(m, forKey: .click)
        case .syntheticMouse(let s):  try c.encode(Kind.syntheticMouse, forKey: .kind); try c.encode(s, forKey: .synth)
        case .multimedia(let m):      try c.encode(Kind.multimedia, forKey: .kind); try c.encode(m, forKey: .media)
        case .sensitivity(let s):     try c.encode(Kind.sensitivity, forKey: .kind); try c.encode(s, forKey: .sens)
        case .launch(let t):          try c.encode(Kind.launch, forKey: .kind); try c.encode(t, forKey: .launch)
        case .typeText(let s):        try c.encode(Kind.typeText, forKey: .kind); try c.encode(s, forKey: .text)
        case .hypershiftKey:          try c.encode(Kind.hypershift, forKey: .kind)
        case .modifierKeys(let m, let mode):
            try c.encode(Kind.modifier, forKey: .kind)
            try c.encode(canonicalOrder(m), forKey: .sidedMods)
            try c.encode(mode, forKey: .fireMode)
        }
    }
}

// ─── CGEventTap engine ────────────────────────────────────────────────
// Listens for buttonNumber 3 (side back) and 4 (side forward) globally.
// If mapping is not `.passthrough`, swallows the mouse event and synthesizes
// the mapped key stroke. Requires Accessibility permission.

@MainActor
final class ButtonMap: ObservableObject {
    static let shared = ButtonMap()

    @Published var mappings: ButtonMappings = .init()

    /// Buttons whose binding currently lives in the mouse firmware (see
    /// FirmwareBindings). nil = firmware state unknown, so the tap falls back
    /// to host-side handling, including firmware-remap triggers. Non-nil
    /// means every remappable button was written: owned ones are skipped
    /// entirely, the rest emit their factory event and triggers are stale.
    private(set) var firmwareOwned: Set<MouseButton>?

    /// Keys the firmware was told to emit for buttons whose action only the
    /// app can perform but which have no factory macOS event (the DPI
    /// button). Matched like a learned trigger, echo-checked against the
    /// mouse's own HID stream so a real keyboard press never fires them.
    private(set) var firmwareTriggers: [String: KeyTrigger] = [:]

    func setFirmwareOwned(_ owned: Set<MouseButton>?, triggers: [MouseButton: KeyTrigger] = [:]) {
        let t = owned == nil ? [:] : Dictionary(uniqueKeysWithValues: triggers.map { ($0.key.rawValue, $0.value) })
        guard owned != firmwareOwned || t != firmwareTriggers else { return }
        firmwareOwned = owned
        firmwareTriggers = t
        Log.info(.button, "firmware-owned buttons: \(owned.map { $0.map(\.rawValue).sorted().joined(separator: ",") } ?? "unknown")")
        stopAllTurbo()
        suppressedButtons.removeAll()
        releaseAllHeldModifiers()
        reconfigureTap()
    }

    /// The action the event tap should run for `b`.
    func hostAction(for b: MouseButton) -> ButtonAction {
        if firmwareOwned?.contains(b) == true { return .passthrough }
        return mappings.action(for: b)
    }

    /// Triggers only mean something while the firmware state is unknown.
    private var activeTriggers: [String: KeyTrigger] {
        firmwareOwned == nil ? mappings.triggers : firmwareTriggers
    }
    @Published var accessibilityTrusted: Bool = false

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private var trustTimer: Timer?
    private init() {
        refreshTrust()
        // No tap yet — reconfigureTap() runs on apply() and on trust change.
        // With default all-passthrough mappings we don't want any tap.
        // Watch for the user granting Accessibility so we can install the
        // tap without needing an app restart. Only arm the poll while trust
        // is still missing — refreshTrust() stops it the moment it flips, so
        // long-running sessions don't burn an XPC every 2 s forever.
        if !accessibilityTrusted { armTrustTimer() }
    }

    private func armTrustTimer() {
        trustTimer?.invalidate()
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            // scheduledTimer fires on the current runloop; since init runs on
            // main (ButtonMap is @MainActor) that runloop is main. The
            // compiler can't see that on its own, so assume isolation
            // explicitly — the alternative is a Task hop per tick.
            MainActor.assumeIsolated { self?.refreshTrust() }
        }
    }

    func refreshTrust() {
        let now = AXIsProcessTrusted()
        let changed = accessibilityTrusted != now
        accessibilityTrusted = now
        // Whenever trust flips, re-evaluate the tap: on grant, install if the
        // current mappings need it; on revoke, tear the old (now-dead) one down.
        if changed {
            // A trust flip means the tap is going to be torn down and
            // possibly rebuilt — same reasoning as `apply()`: any
            // suppression tracking, held modifier, or turbo timer from
            // the pre-flip tap is stale under the new one. Start clean.
            stopAllTurbo()
            suppressedButtons.removeAll()
            releaseAllHeldModifiers()
            reconfigureTap()
        }
        // Trust is one-way in practice — once granted for this bundle, macOS
        // does not silently revoke. Kill the poll to stop the every-2-s XPC.
        // If the user revokes via System Settings and toggles it back later,
        // the tap will fail on next event (macOS also posts .tapDisabled...
        // which we handle) and requestTrust() re-arms the poll on demand.
        if now, trustTimer != nil {
            trustTimer?.invalidate()
            trustTimer = nil
        }
    }

    /// Prompt the user (once) — pops the standard macOS "would like to
    /// control your computer" dialog + jumps them to System Settings if
    /// permission isn't granted.
    func requestTrust() {
        let opts = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        refreshTrust()
        // If the user hasn't granted yet (they'll do it in System Settings
        // asynchronously), make sure the 2 s poll is running so we notice
        // the grant without needing a relaunch. refreshTrust() will stop it
        // again the moment `trusted` flips true.
        if !accessibilityTrusted { armTrustTimer() }
    }

    /// Apply a button map AND the scroll settings in one shot, rebuilding the
    /// tap exactly once.
    ///
    /// The three callers in DeviceController (`start`, `applyActiveProfile`,
    /// `apply`) all used to do `apply(buttons)` → `ScrollTransformer.settings
    /// = scroll` → `scrollSettingsChanged()`, and since both `apply` and
    /// `scrollSettingsChanged` end in `reconfigureTap()`, every one of those
    /// sites tore down and rebuilt the tap twice. A CGEventTap's mask is fixed
    /// at creation, so a "reconfigure" is a real uninstall + `tapCreate` +
    /// `CFRunLoopAddSource` round trip, and the window between them is time
    /// with no tap installed at all — i.e. dropped remaps. Batching also means
    /// the intermediate state (new buttons, old scroll settings) never gets a
    /// mask computed for it.
    func applyProfile(buttons: ButtonMappings, scroll: ScrollSettings) {
        applyMappings(buttons)
        ScrollTransformer.shared.settings = scroll
        reconfigureTap()
    }

    func apply(_ new: ButtonMappings) {
        applyMappings(new)
        // Rebuilds the tap with the minimum event mask the new mappings need;
        // if nothing is remapped, tears the tap down entirely.
        reconfigureTap()
    }

    /// Everything `apply` does except the tap rebuild, so `applyProfile` can
    /// coalesce its own rebuild with the scroll-settings change.
    private func applyMappings(_ new: ButtonMappings) {
        mappings = new
        // Full mapping snapshot — useful when debugging "why doesn't
        // this button do what I set it to", but noisy in the steady-
        // state log (fires on every profile switch and every slider
        // debounce). Debug-only.
        Log.debug(.button, "map applied — left=\(new.leftClick.label) right=\(new.rightClick.label) mid=\(new.scrollClick.label) btn4=\(new.mouseButton4.label) btn5=\(new.mouseButton5.label) scrollUp=\(new.scrollUp.label) scrollDown=\(new.scrollDown.label)")
        // In-flight Turbo timers captured the OLD action at button-down time.
        // If the user changed the mapping (or the tap mask shrinks below the
        // button's UP events), the timer would keep firing the stale action
        // forever with no way to stop it. Kill everything now — the next
        // physical press restarts turbo with the new settings.
        stopAllTurbo()
        // Same reasoning applies to suppression tracking — the newly-installed
        // tap may not include the up-mask for a button that's still held, so
        // its release event might never reach us. Start clean.
        suppressedButtons.removeAll()
        // If the user swapped a held-modifier mapping for something else
        // while still physically holding the button, we'll never fire the
        // matching keyUp path through the tap — release now so the
        // modifier doesn't stay stuck down after the swap.
        releaseAllHeldModifiers()
        // NOTE: no reconfigureTap() here — the caller owns that, so
        // `applyProfile` can fold it in with the scroll-settings change.
    }

    // (There used to be a `scrollSettingsChanged()` here that just called
    // `reconfigureTap()`. Every scroll edit now arrives through
    // `applyProfile(buttons:scroll:)` — the scroll pane's draft goes
    // MainView.scheduleAutoApply → DeviceController.apply → applyProfile —
    // so a separate entry point only existed to be paired with a second,
    // redundant tap rebuild. Removed rather than left dead: the scroll
    // transformer's `enabled` flag feeds `neededEventTypes()`, so anything
    // that changes it must go through applyProfile to get a mask that
    // matches.)

    // ─── Tap install ─────────────────────────────────────────────────

    /// Bitmask of the CGEventTypes the currently-installed tap is listening
    /// for. Used to detect no-op reconfigure calls.
    private var currentMask: UInt64 = 0

    /// Raw CG button numbers whose mouseDown we've consumed (non-passthrough
    /// action) and whose mouseUp is still pending. macOS's HID layer still
    /// treats the physical button as held, so mouse movement gets classified
    /// as .rightMouseDragged / .otherMouseDragged with this button number
    /// attached — games whose input tap only listens for .mouseMoved (GLFW's
    /// captured-cursor path, used by Minecraft) drop those samples on the
    /// floor. While a button number is in this set, the tap rewrites its
    /// drag events back into .mouseMoved so mouse-look keeps working.
    private var suppressedButtons: Set<Int64> = []

    /// Bring the tap in line with the current mappings. When nothing is
    /// remapped, the tap is torn down entirely so we don't wake on every
    /// system-wide click or keystroke. Called from apply(), refreshTrust(),
    /// and (indirectly) on macOS-triggered tap timeouts. Idempotent.
    func reconfigureTap() {
        var mask: UInt64 = 0
        for t in neededEventTypes() { mask |= (1 << t.rawValue) }

        // Nothing to intercept → tear down whatever's live.
        if mask == 0 {
            uninstallTap()
            return
        }
        // Already configured correctly.
        if let existing = tap, CGEvent.tapIsEnabled(tap: existing), currentMask == mask {
            return
        }
        // Rebuild — CGEventTap's mask is fixed at creation.
        uninstallTap()
        installTap(mask: mask)
    }

    /// Minimum CGEventTypes required by the current mappings. Buttons whose
    /// action is `.passthrough` don't need their event types in the mask —
    /// leaving them out means macOS never wakes us for those events at all.
    private func neededEventTypes() -> Set<CGEventType> {
        var types = Set<CGEventType>()
        let buttons: [(MouseButton, [CGEventType])] = [
            (.rightClick,   [.rightMouseDown, .rightMouseUp]),
            (.scrollClick,  [.otherMouseDown, .otherMouseUp]),
            (.scrollUp,     [.scrollWheel]),
            (.scrollDown,   [.scrollWheel]),
            (.mouseButton4, [.otherMouseDown, .otherMouseUp]),
            (.mouseButton5, [.otherMouseDown, .otherMouseUp]),
        ]
        var anyRemap = false
        for (btn, evts) in buttons {
            if hostAction(for: btn) != .passthrough {
                types.formUnion(evts)
                anyRemap = true
            }
        }
        // When we swallow a mouseDown, the physical button stays "held" at
        // the HID layer, so motion events arrive as rightMouseDragged /
        // otherMouseDragged instead of mouseMoved. Intercept those so the
        // callback can rewrite them (see tapCallback). Left drags are always
        // legitimate (left is locked to passthrough), so we leave them out.
        if anyRemap {
            types.insert(.rightMouseDragged)
            types.insert(.otherMouseDragged)
        }
        // Firmware-remapped side buttons emit keys instead of mouse events.
        // Only listen for keyDown when we actually have a trigger to match —
        // otherwise typing anywhere would wake this app on every keystroke.
        if !activeTriggers.isEmpty {
            types.insert(.keyDown)
            // A firmware-remapped button set to a BARE MODIFIER (Synapse's
            // "Hold Ctrl" etc.) never produces keyDown at all — macOS reports
            // modifier-only presses as flagsChanged. Without this the trigger
            // for such a button could never fire, which is a silent dead end
            // for the exact case KeyTrigger exists to handle.
            if activeTriggers.values.contains(where: { Self.isModifierKeyCode($0.keyCode) }) {
                types.insert(.flagsChanged)
            }
            // A held modifier driven by a PLAIN-key trigger (e.g. firmware
            // sends F5, action is "hold ⌃") needs the key's release edge to
            // know when to let go, and a plain key's release is keyUp. Modifier
            // triggers don't need this — flagsChanged already carries both
            // edges — so this stays off unless that exact combination exists.
            // Kept narrow deliberately: keyUp in the mask means the tap sees
            // every key release on the machine, which is a real privacy and
            // wake-up cost to impose on users who don't need it.
            if firmwareOwned == nil && mappings.needsKeyUpForHold {
                types.insert(.keyUp)
            }
        }
        // Scroll transform also lives on this tap. When it's on we need
        // scrollWheel events even if no scrollUp/scrollDown button remap
        // is set.
        if ScrollTransformer.shared.settings.enabled {
            types.insert(.scrollWheel)
        }
        // Debug aid: with logging on, also watch flagsChanged / keyDown so the
        // log can show what a firmware-remapped modifier button actually
        // reports.
        //
        // Deliberately gated on `!types.isEmpty` — i.e. debug only *widens* a
        // tap we were already installing, it never brings one into existence.
        // Unconditionally inserting these made the debug switch a behaviour
        // switch: with all-passthrough mappings and scroll off, the mask would
        // otherwise be 0 (no tap at all, macOS never wakes us), but turning on
        // debug installed a session-wide tap seeing every keystroke on the
        // machine. That's a privacy cost the user didn't ask for by flipping a
        // *logging* toggle, an extra tap-callback on every keypress, and the
        // source of the third redundant tap install at startup.
        if !types.isEmpty && Log.debugEnabled {
            types.insert(.flagsChanged)
            types.insert(.keyDown)
        }
        return types
    }

    private func installTap(mask: UInt64) {
        guard AXIsProcessTrusted() else {
            Log.warn("skip event tap install — Accessibility not granted")
            return
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: ButtonMap.tapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Log.warn("CGEventTap create failed")
            return
        }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.runLoopSource = src
        self.currentMask = mask
        Log.info(.button, "event tap installed mask=0x\(String(mask, radix: 16))")
    }

    private func uninstallTap() {
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            self.runLoopSource = nil
        }
        if let existing = tap {
            CGEvent.tapEnable(tap: existing, enable: false)
            // Explicit invalidate so the port sheds its runloop retain now;
            // ARC releasing the CFMachPort alone leaves the port drifting
            // until the last source retain drains.
            CFMachPortInvalidate(existing)
            self.tap = nil
            Log.info(.button, "event tap uninstalled")
        }
        self.currentMask = 0
    }

    /// Map a raw CG event's button + type into (MouseButton, isDown).
    /// Scroll-wheel events are handled earlier in tapCallback so they never
    /// reach this classifier.
    private static func classify(type: CGEventType, event: CGEvent) -> (MouseButton, Bool)? {
        let btn = event.getIntegerValueField(.mouseEventButtonNumber)
        let isDown = (type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown)
        switch (type, btn) {
        case (.leftMouseDown, _), (.leftMouseUp, _):   return (.leftClick,    isDown)
        case (.rightMouseDown, _), (.rightMouseUp, _): return (.rightClick,   isDown)
        case (.otherMouseDown, 2), (.otherMouseUp, 2): return (.scrollClick,  isDown)
        case (.otherMouseDown, 3), (.otherMouseUp, 3): return (.mouseButton4, isDown)
        case (.otherMouseDown, 4), (.otherMouseUp, 4): return (.mouseButton5, isDown)
        default:
            // An `otherMouse*` event we have no mapping slot for. This used
            // to return nil silently, which made the single most common
            // support question — "I set button 4 and nothing happens" —
            // undiagnosable: the log looked *identical* whether the mouse
            // sent a button number we don't handle (5, 6, …, e.g. after a
            // Synapse remap) or sent nothing at all. Log the raw number on
            // down so the log distinguishes the two. Debug-only; a stray
            // 5-button mouse would otherwise spam this on every click.
            if type == .otherMouseDown {
                Log.debug(.button, "tap saw UNMAPPED otherMouseDown buttonNumber=\(btn) — no MouseButton slot for it (handled: 2=scrollClick, 3=btn4, 4=btn5)")
            }
            return nil
        }
    }

    private static let tapCallback: CGEventTapCallBack = { _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let this = Unmanaged<ButtonMap>.fromOpaque(refcon).takeUnretainedValue()

        // Fast-path our own synthesized events. Mapping a physical button
        // to `.mouseClick(.middle)` or `.typeText(…)` produces events whose
        // types are in our own mask — without this early-return we'd re-enter
        // the tap forever. The marker is stamped by stampedSource(); the
        // scroll transformer uses its own separate marker below.
        let mark = event.getIntegerValueField(.eventSourceUserData)
        if mark == ButtonMap.ownEventMarker || mark == ScrollTransformer.ownEventMarker {
            return Unmanaged.passUnretained(event)
        }

        // Re-enable the tap if macOS ever times it out on us. Also drop any
        // in-flight Turbo timers — during the disabled window the physical
        // button's UP event never reached us, so we don't know if it's
        // still held. Best case scenario, the timer would keep auto-firing
        // whatever action was mapped forever, until the user opens the app
        // and changes the mapping.
        //
        // Just as critical: any modifier we sent keyDown for (via a
        // held-modifier mapping) is still virtually "held" from the
        // OS's point of view. If we don't release them here they stay
        // stuck until the app relaunches — user reports Cmd or Option
        // frozen down across every app on the system. Release them all
        // and log a warning; the next physical press of the mapped
        // button starts the modifier lifecycle fresh.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            this.stopAllTurbo()
            // We missed however many up events during the disabled window;
            // don't try to guess which physical buttons are still held.
            this.suppressedButtons.removeAll()
            // Always record the disable. macOS kills a tap whose callback
            // ran long (timeout) or on certain user-input sequences, and
            // until now that left NO trace unless a modifier happened to be
            // held — so "my buttons randomly stopped working" was
            // indistinguishable in the log from "the mouse sent nothing".
            // This is a real symptom with a real cause; it belongs in the
            // log unconditionally.
            Log.warn("event tap DISABLED by macOS (\(type == .tapDisabledByTimeout ? "timeout — callback ran too long" : "user input")) — re-enabling; button remaps were dead until now")
            if !this.heldModifiers.isEmpty {
                Log.warn("event tap disabled with \(this.heldModifiers.count) held modifier(s) — releasing to avoid stuck-key state")
                this.releaseAllHeldModifiers()
            }
            if let tap = this.tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        // Physical buttons whose down we consumed still register as held at
        // the HID layer, so the corresponding movement events arrive here as
        // drag types. Rewrite them into mouseMoved so downstream taps (e.g.
        // GLFW's raw-motion tap in Minecraft) still see cursor deltas while
        // the button is held.
        if type == .rightMouseDragged || type == .otherMouseDragged {
            let btnNum = event.getIntegerValueField(.mouseEventButtonNumber)
            if this.suppressedButtons.contains(btnNum) {
                let dx = event.getIntegerValueField(.mouseEventDeltaX)
                let dy = event.getIntegerValueField(.mouseEventDeltaY)
                let loc = event.location
                let src = this.stampedSource()
                if let moved = CGEvent(mouseEventSource: src,
                                       mouseType: .mouseMoved,
                                       mouseCursorPosition: loc,
                                       mouseButton: .left) {
                    moved.setIntegerValueField(.mouseEventDeltaX, value: dx)
                    moved.setIntegerValueField(.mouseEventDeltaY, value: dy)
                    moved.post(tap: .cghidEventTap)
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        // keyDown is only in the tap mask when we actually have a virtual
        // trigger to match (see reconfigureTap). Match silently — do NOT
        // log the raw keycode/modifiers here: /tmp/bskv3xhs.log is world-
        // readable and we don't want a plaintext record of every keystroke
        // the user makes while a trigger is configured.
        // Bare-modifier presses (a firmware-remapped "Hold Ctrl" button)
        // arrive as flagsChanged, never keyDown. Handle them on the press
        // edge only — flagsChanged fires for both down and up, and the only
        // way to tell them apart is whether the modifier's bit is now set.
        if type == .flagsChanged {
            let kc = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let isDown = ButtonMap.modifierBitIsSet(keyCode: kc, in: flags)
            // Diagnostic: modifier keycodes only — never a printable key, so
            // this cannot become a record of what the user typed.
            Log.debug(.button, "flagsChanged keyCode=0x\(String(kc, radix: 16)) \(isDown ? "DOWN" : "up") flags=0x\(String(flags.rawValue, radix: 16))")
            if isDown, let (btn, action) = this.matchKeyTrigger(keyCode: kc, flags: flags) {
                Log.debug(.button, "matched virtual trigger (modifier) for \(btn.rawValue) → \(action.label)")
                if action != .passthrough {
                    // A held modifier must engage here rather than through
                    // fire(): fire() can only do one-shot work, and this path
                    // (not the mouse-button path) is the only place a
                    // firmware-remapped button's press is ever seen.
                    if case .modifierKeys(let mods, .hold) = action {
                        this.beginTriggerHold(mods, for: btn, triggerKeyCode: kc)
                    } else {
                        this.fire(action)
                    }
                    return nil
                }
            }
            // Release edge of a hold we started. Swallow it too, so the
            // firmware's own modifier-up can't reach the OS unpaired — we
            // posted our own down and we post our own up.
            if !isDown, this.endTriggerHold(triggerKeyCode: kc) {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown {
            let kc = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            // Diagnostic for firmware-remap hunting: log ONLY non-printable
            // keys (function row, arrows, nav cluster). Printable keycodes
            // are never logged, so this can't accumulate into a transcript of
            // the user's typing even with debug left on.
            if Log.debugEnabled, ButtonMap.isDiagnosticSafeKeyCode(UInt16(kc)) {
                Log.debug(.button, "keyDown keyCode=0x\(String(kc, radix: 16)) flags=0x\(String(flags.rawValue, radix: 16))")
            }
            if let (btn, action) = this.matchKeyTrigger(keyCode: UInt16(kc), flags: flags) {
                // Per-keystroke match — noisy on any user with a
                // firmware-remapped side button (fires every press
                // during gaming). Debug-only.
                Log.debug(.button, "matched virtual trigger for \(btn.rawValue) → \(action.label)")
                if action != .passthrough {
                    // Same reasoning as the flagsChanged branch above — a
                    // hold can't be expressed through fire().
                    if case .modifierKeys(let mods, .hold) = action {
                        this.beginTriggerHold(mods, for: btn, triggerKeyCode: UInt16(kc))
                    } else {
                        this.fire(action)
                    }
                    return nil
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // keyUp is only in the mask when some trigger drives a held modifier
        // from a NON-modifier key (a modifier-key trigger gets both edges from
        // flagsChanged instead). Its sole job is ending such a hold.
        if type == .keyUp {
            let kc = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            if this.endTriggerHold(triggerKeyCode: kc) {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        // Scroll goes through its own path: a direction-based button remap
        // (scrollUp / scrollDown → action) wins over the transformer; if
        // no such remap is set, run the event through ScrollTransformer
        // (reverse + smoothing). Handling scroll here means the transformer
        // never runs on events we've already consumed for a button action.
        if type == .scrollWheel {
            let dy = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            let mappedBtn: MouseButton? = {
                if dy > 0 { return .scrollUp }
                if dy < 0 { return .scrollDown }
                return nil
            }()
            if let btn = mappedBtn {
                let action = this.hostAction(for: btn)
                if action != .passthrough {
                    // Fires on every wheel tick — very hot. Debug-only.
                    Log.debug(.scroll, "tap saw \(btn.rawValue) → action=\(action.label)")
                    // Turbo (rate-fire) is meaningless for scroll actions:
                    // wheel events are one-shot with no matching "up"
                    // event, so startTurbo would launch a repeating timer
                    // with no way to stop it — actions fire forever until
                    // the mapping changes or the app relaunches. Always
                    // fire once per wheel tick regardless of the toggle.
                    this.fire(action)
                    return nil
                }
            }
            switch ScrollTransformer.shared.handle(event) {
            case .passthrough, .modified: return Unmanaged.passUnretained(event)
            case .consumed:               return nil
            }
        }

        guard let (btn, isDown) = classify(type: type, event: event) else {
            return Unmanaged.passUnretained(event)
        }

        // Always terminate any in-flight turbo for this button on UP —
        // before the passthrough guard. If the mapping was changed to
        // passthrough while the button was still held down, the guard
        // below would return early and the timer would never be stopped.
        if !isDown { this.stopTurbo(btn: btn) }

        let action = this.hostAction(for: btn)
        let turbo = this.mappings.turbo(for: btn)
        if isDown {
            // Fires on every button-down that has a non-passthrough
            // mapping — every mouseback / mouseforward click, every
            // scroll-click, every right-click. Debug-only.
            Log.debug(.button, "tap saw button=\(btn.rawValue) down → action=\(action.label)\(turbo.enabled ? " [turbo \(turbo.rate)Hz]" : "")")
        }
        guard action != .passthrough else {
            return Unmanaged.passUnretained(event)
        }
        // Remember (or forget) that this physical button's down was consumed
        // so drag→moved rewriting above can gate on it.
        let rawBtnNum = event.getIntegerValueField(.mouseEventButtonNumber)
        if isDown {
            this.suppressedButtons.insert(rawBtnNum)
        } else {
            this.suppressedButtons.remove(rawBtnNum)
        }
        // A .hold modifier binding honors the whole press/release lifecycle —
        // post keyDown on button-down and keyUp on button-up so hold-drag
        // (⌘-drag etc.) works. Turbo is meaningless for a hold so it's ignored.
        //
        // .tap deliberately does NOT intercept here: letting it fall through to
        // the normal fire() path means turbo (rate-fire) applies to it for free.
        if case .modifierKeys(let mods, .hold) = action {
            this.applyModifierHold(mods, for: btn, down: isDown)
            return nil
        }
        // Safety net: if the mapping just changed away from a held modifier
        // while the button was still down, we still need to release whatever
        // keys we had down for it.
        if !isDown { this.releaseHeldModifier(for: btn) }
        if isDown {
            if turbo.enabled {
                this.startTurbo(btn: btn, action: action, rate: turbo.rate)
            } else {
                this.fire(action)
            }
        }
        return nil
    }

    // MARK: - Turbo scheduling
    private var turboTimers: [String: DispatchSourceTimer] = [:]
    // Dedicated high-priority background queue so timer ticks aren't dropped
    // when the main thread is busy with SwiftUI redraws.
    private let turboQueue = DispatchQueue(label: "bskv3xhs.turbo", qos: .userInteractive)

    private func startTurbo(btn: MouseButton, action: ButtonAction, rate: Int) {
        stopTurbo(btn: btn)
        // Nanosecond precision + tight leeway so schedule is accurate.
        let ns = UInt64(1_000_000_000 / max(1, rate))
        let timer = DispatchSource.makeTimerSource(queue: turboQueue)
        timer.schedule(deadline: .now() + .nanoseconds(Int(ns)),
                       repeating: .nanoseconds(Int(ns)),
                       leeway: .nanoseconds(500_000))    // 0.5 ms
        timer.setEventHandler { [weak self] in
            // fire() reaches AppKit APIs that are documented main-only
            // (NSWorkspace.open, NSEvent.mouseLocation, NSScreen.main) and
            // ButtonMap itself is @MainActor — so hop back to main. If main
            // is genuinely swamped, Turbo ticks queue up rather than
            // crashing on a background AppKit access.
            DispatchQueue.main.async { self?.fire(action) }
        }
        timer.resume()
        turboTimers[btn.rawValue] = timer
    }
    private func stopTurbo(btn: MouseButton) {
        if let t = turboTimers.removeValue(forKey: btn.rawValue) { t.cancel() }
    }

    private func stopAllTurbo() {
        for (_, t) in turboTimers { t.cancel() }
        turboTimers.removeAll()
    }

    /// Which MouseButton (if any) is bound to a specific keyboard-event
    /// trigger. Used for firmware-remapped side buttons that emit keys.
    private func matchKeyTrigger(keyCode: UInt16, flags: CGEventFlags) -> (MouseButton, ButtonAction)? {
        let triggers = activeTriggers
        for b in MouseButton.allCases {
            switch triggers[b.rawValue] {
            case .some(let t) where t.keyCode == keyCode && t.matches(flags):
                // Keycode alone is NOT enough. A CGEventTap sees identical
                // events whether the key came from the mouse's firmware-
                // remapped side button or from the user's real keyboard, so
                // matching on keycode fired the action for both — pressing
                // Control on the keyboard would switch Spaces. Require that
                // the mouse itself produced a matching keyboard HID event
                // within the last few ms (InputActivity knows the source
                // because its IOHIDManager is bound to this VID/PID).
                let wantUsage = MouseKeyboardEcho.hidUsage(forKeyCode: keyCode)
                guard MouseKeyboardEcho.sawRecently(expectedUsage: wantUsage) else {
                    Log.debug(.button, "trigger keycode matched \(b.rawValue) but no recent HID echo from the mouse — ignoring (real keyboard press)")
                    return nil
                }
                return (b, mappings.action(for: b))
            default: continue
            }
        }
        return nil
    }

    /// DeviceController installs a handler here so a Sensitivity action can
    /// reach the mouse. Kept as a closure so ButtonMap doesn't need to know
    /// about the controller directly.
    var onSensitivity: ((SensitivityAction) -> Void)?

    private func fire(_ action: ButtonAction) {
        switch action {
        case .passthrough:
            return
        case .disabled:
            return                              // event was already consumed
        case .keyStroke(let k):
            var flags = translate(k.mods)
            if isFunctionLayerKey(UInt16(k.keyCode)) { flags.insert(.maskSecondaryFn) }
            postKeyStroke(CGKeyCode(k.keyCode), flags: flags)
        case .mouseClick(let m):
            let button: CGMouseButton = {
                switch m {
                case .left:   return .left
                case .right:  return .right
                case .middle: return .center
                }
            }()
            postMouseClickPair(button, at: currentMouseLocation())
        case .multimedia(let m):
            MediaKeyPoster.post(m)
        case .sensitivity(let s):
            onSensitivity?(s)
        case .launch(let target):
            if target.runInTerminal {
                launchInTerminal(command: target.url)
            } else {
                guard let url = URL(string: target.url) else { return }
                NSWorkspace.shared.open(url)
            }
        case .syntheticMouse(let s):
            fireSynthetic(s)
        case .typeText(let text):
            typeText(text)
        case .hypershiftKey:
            return                              // firmware-only; never fired by the app
        case .modifierKeys(let mods, let mode):
            switch mode {
            case .tap:
                postModifierTap(mods)
            case .hold:
                // Handled in the tap callback with proper down/up lifecycle.
                // Reaching here would mean fire() was called for a hold
                // binding outside the tap path — treat as no-op.
                return
            }
        }
    }

    // ─── Modifier-hold ───────────────────────────────────────────────
    // Per-button record of which modifier virtual keys we currently have
    // "held down" via SetReport. Keyed by MouseButton.rawValue. On the
    // matching button-up we post keyUp for each; on a stray up (mapping
    // changed mid-hold) `releaseHeldModifier` fires the cleanup.
    private var heldModifiers: [String: [SidedModifier]] = [:]

    /// Buttons currently holding a modifier that was engaged through the
    /// *virtual-trigger* path (a firmware-remapped button, whose press reaches
    /// us as a keystroke rather than a mouse button), keyed by the trigger
    /// keyCode that started it.
    ///
    /// Needed because the release edge cannot go back through
    /// `matchKeyTrigger`, for two independent reasons:
    ///   1. On release the modifier's bit is already cleared from the event
    ///      flags, so `KeyTrigger.matches(_:)` fails (a Control trigger wants
    ///      0x40000; the release event carries 0x100).
    ///   2. `MouseKeyboardEcho` only stamps the press edge, so the
    ///      "did this really come from the mouse?" check has nothing to match.
    /// Releasing purely on keyCode is safe here: we only ever release a hold
    /// this code started. Worst case the user's real keyboard releases the same
    /// modifier and ends our hold slightly early, which is the behavior you'd
    /// want anyway.
    private var triggerHolds: [UInt16: MouseButton] = [:]

    /// Engage a held modifier for a firmware-remapped button, remembering which
    /// trigger keyCode started it so `endTriggerHold` can find it on release.
    private func beginTriggerHold(_ mods: [SidedModifier],
                                  for btn: MouseButton,
                                  triggerKeyCode kc: UInt16) {
        // A repeat press without an intervening release (key autorepeat, or a
        // release we never saw) would otherwise stack holds and leak a keyDown.
        if let prev = triggerHolds[kc], prev != btn {
            releaseHeldModifier(for: prev)
        }
        applyModifierHold(mods, for: btn, down: true)
        triggerHolds[kc] = btn
        Log.debug(.button, "trigger hold engaged for \(btn.rawValue) "
            + "(trigger keyCode=0x\(String(kc, radix: 16)))")
    }

    /// Release a hold started by `beginTriggerHold`. Returns whether there was
    /// one for this keyCode — the caller uses that to decide whether to swallow
    /// the event.
    @discardableResult
    private func endTriggerHold(triggerKeyCode kc: UInt16) -> Bool {
        guard let btn = triggerHolds.removeValue(forKey: kc) else { return false }
        releaseHeldModifier(for: btn)
        Log.debug(.button, "trigger hold released for \(btn.rawValue) "
            + "(trigger keyCode=0x\(String(kc, radix: 16)))")
        return true
    }

    private func applyModifierHold(_ mods: [SidedModifier], for btn: MouseButton, down: Bool) {
        if down {
            // If somehow already recorded (rapid re-press with a stale up
            // never delivered), tear the previous set down first so the
            // OS's flag state stays consistent.
            releaseHeldModifier(for: btn)
            postModifierEvents(mods, down: true)
            heldModifiers[btn.rawValue] = mods
        } else {
            releaseHeldModifier(for: btn)
        }
    }

    private func releaseHeldModifier(for btn: MouseButton) {
        guard let mods = heldModifiers.removeValue(forKey: btn.rawValue) else { return }
        postModifierEvents(mods, down: false)
    }

    /// Release every currently-held modifier and clear the dict. Called
    /// from the tap-disabled recovery path so a modifier we sent keyDown
    /// for doesn't stay virtually pressed across the whole OS after we
    /// lose the ability to see the physical button's up event.
    private func releaseAllHeldModifiers() {
        for (_, mods) in heldModifiers {
            postModifierEvents(mods, down: false)
        }
        heldModifiers.removeAll()
        // Drop the trigger ledger with it. Leaving stale entries would make a
        // later release edge swallow an event for a hold that's already gone.
        triggerHolds.removeAll()
    }

    /// Send a complete press-and-release for `mods`.
    ///
    /// Timing note: the keyDown goes out the instant the button is pressed, so
    /// there is NO added trigger latency — `ModifierTapDwell` only controls how
    /// long the key reads as held. A zero-length tap is the risky option, not
    /// the fast one: games poll input per frame (16.7 ms at 60 fps), and a
    /// down+up landing inside one poll interval can be missed entirely. 50 ms
    /// guarantees at least three frames observe the key down at 60 fps, and
    /// matches the 50-100 ms a human keypress actually lasts.
    private func postModifierTap(_ mods: [SidedModifier]) {
        guard !mods.isEmpty else { return }
        postModifierEvents(mods, down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + ModifierTapDwell) { [weak self] in
            self?.postModifierEvents(mods, down: false)
        }
    }

    /// Post keyDown or keyUp for each modifier in `mods`, carrying both the
    /// side-agnostic `cgFlag` (what makes macOS consider the modifier active)
    /// and the `deviceFlag` that identifies which side it was.
    private func postModifierEvents(_ mods: [SidedModifier], down: Bool) {
        let src = stampedSource()
        // Post in canonical ⌃⌥⇧⌘ order so ordering artefacts in event
        // coalescing can't produce different behavior between two "identical"
        // modifier sets. Each event carries the CUMULATIVE flag state so the OS
        // ends up correct whether we're pressing or releasing.
        let ordered = canonicalOrder(mods)
        /// Union of both flag kinds for a set — device bits included, since
        /// that's what carries left vs right.
        func flags(_ set: [SidedModifier]) -> CGEventFlags {
            var f: CGEventFlags = []
            for m in set {
                f.insert(m.cgFlag)
                f.insert(CGEventFlags(rawValue: m.deviceFlag))
            }
            return f
        }
        if down {
            // Grow the set one modifier at a time, in order.
            var active: [SidedModifier] = []
            for m in ordered {
                active.append(m)
                let f = flags(active)
                let ev = CGEvent(keyboardEventSource: src, virtualKey: m.keyCode, keyDown: true)
                ev?.flags = f
                ev?.post(tap: .cghidEventTap)
                logPosted(m, down: true, flags: f)
            }
        } else {
            // Shrink it in reverse, each event carrying what remains after
            // this key goes up.
            var active = ordered
            for m in ordered.reversed() {
                active.removeAll { $0 == m }
                let f = flags(active)
                let ev = CGEvent(keyboardEventSource: src, virtualKey: m.keyCode, keyDown: false)
                ev?.flags = f
                ev?.post(tap: .cghidEventTap)
                logPosted(m, down: false, flags: f)
            }
        }
    }

    /// Record exactly what went onto the event stream. The device-flag column
    /// is the whole point: it's the only bit distinguishing left from right, so
    /// when a game doesn't respond to a sided binding this line answers "did we
    /// send the wrong side, or is the game ignoring the side entirely?"
    private func logPosted(_ m: SidedModifier, down: Bool, flags: CGEventFlags) {
        Log.debug(.button, "posted \(m.label) \(down ? "DOWN" : "up") "
            + "keyCode=0x\(String(m.keyCode, radix: 16)) "
            + "deviceFlag=0x\(String(m.deviceFlag, radix: 16)) "
            + "eventFlags=0x\(String(flags.rawValue, radix: 16))")
    }

    private func fireSynthetic(_ s: SyntheticMouse) {
        switch s {
        case .doubleClick:
            let pt = currentMouseLocation()
            // Two left clicks with clickState 2 on the second for macOS to
            // register a proper double-click.
            postMouseClickPair(.left, at: pt, clickState: 1)
            postMouseClickPair(.left, at: pt, clickState: 2)
        case .scrollUp, .scrollDown:
            let dy: Int32 = (s == .scrollUp) ? 3 : -3
            postScroll(axis: .vertical, delta: dy)
        case .scrollLeft, .scrollRight:
            let dx: Int32 = (s == .scrollRight) ? 3 : -3
            postScroll(axis: .horizontal, delta: dx)
        case .bossKey:
            // "Hide app" — ⌘H on the frontmost app.
            postKeyStroke(CGKeyCode(kVK_ANSI_H), flags: .maskCommand)
        }
    }

    // MARK: - Event synthesis helpers

    /// Post a key-down followed by a delayed key-up. The 2 ms gap gives
    /// target apps' text input pipelines a beat to register each event
    // ─── Own-event marker ────────────────────────────────────────────
    // Every event we synthesize below gets stamped with this magic value
    // on its `CGEventSource.userData`. The tap callback checks the field
    // FIRST and passes through anything that carries the marker — without
    // this, mapping a button to `.mouseClick(.middle)` or `.typeText(…)`
    // would re-enter the tap and loop forever (the very same otherMouseDown
    // / keyDown types are in our mask).
    static let ownEventMarker: Int64 = 0x4253_4B53_5459_5000  // "BSKSTYP\0"

    /// Build a stamped event source. Callers pass the result into
    /// `CGEvent(...Source:)` factories, and every event derived from it
    /// carries the marker in `.eventSourceUserData`.
    private func stampedSource() -> CGEventSource? {
        let src = CGEventSource(stateID: .hidSystemState)
        src?.userData = ButtonMap.ownEventMarker
        return src
    }

    /// instead of coalescing them at high Turbo rates. asyncAfter (not
    /// usleep) so we don't stall the runloop the tap callback runs on.
    private func postKeyStroke(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        let src = stampedSource()
        let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true)
        let up   = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(2)) {
            up?.post(tap: .cghidEventTap)
        }
    }

    /// Post a paired mouse down/up at the given point. Optional
    /// `clickState` is used for double-click sequences (macOS keys off it
    /// to decide whether two clicks fuse into one double-click).
    private func postMouseClickPair(_ button: CGMouseButton, at point: CGPoint, clickState: Int64? = nil) {
        let src = stampedSource()
        let (downType, upType): (CGEventType, CGEventType) = {
            switch button {
            case .left:  return (.leftMouseDown, .leftMouseUp)
            case .right: return (.rightMouseDown, .rightMouseUp)
            default:     return (.otherMouseDown, .otherMouseUp)
            }
        }()
        let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: point, mouseButton: button)
        let up   = CGEvent(mouseEventSource: src, mouseType: upType,   mouseCursorPosition: point, mouseButton: button)
        if let state = clickState {
            down?.setIntegerValueField(.mouseEventClickState, value: state)
            up?.setIntegerValueField(.mouseEventClickState, value: state)
        }
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private enum ScrollAxis { case vertical, horizontal }
    private func postScroll(axis: ScrollAxis, delta: Int32) {
        let src = stampedSource()
        let event: CGEvent? = {
            switch axis {
            case .vertical:
                return CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0)
            case .horizontal:
                return CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: 0, wheel2: delta, wheel3: 0)
            }
        }()
        event?.post(tap: .cghidEventTap)
    }

    /// Current cursor position translated into CGEvent's flipped-Y coord
    /// space. AppKit reports mouseLocation with y growing upward from the
    /// primary display's bottom-left; CGEvent expects y growing downward
    /// from top-left.
    private func currentMouseLocation() -> CGPoint {
        let loc = NSEvent.mouseLocation
        return CGPoint(x: loc.x, y: (NSScreen.main?.frame.height ?? 0) - loc.y)
    }

    /// Types a string at the current keyboard focus using
    /// `CGEventKeyboardSetUnicodeString`. Works with any Unicode text and any
    /// keyboard layout because we're passing the resolved characters, not
    /// virtual key codes.
    private func typeText(_ text: String) {
        let src = stampedSource()
        for scalar in text.unicodeScalars {
            var chars: [UniChar] = Array(String(scalar).utf16)
            let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)
            let up   = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
            down?.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
            up?.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }
    }

    /// Open Terminal and run `command` in a fresh window. Uses AppleScript
    /// because Terminal has no `x-command:` URL scheme, and a stray temp
    /// `.command` file left in /tmp reads as junk on the user's disk. First
    /// invocation triggers a one-time Automation permission prompt for
    /// Terminal — that's a fair price for launching a CLI from a mouse
    /// button. `command` is expected to already be shell-quoted (the CLI
    /// preset resolves the absolute binary path with quotes).
    ///
    /// On failure (typically Automation permission denied — errorNumber
    /// -1743) we surface a HUD toast so the user knows the button click
    /// didn't disappear into a void. Without this, a denied Automation
    /// prompt made every future click of that button silently do nothing.
    private func launchInTerminal(command: String) {
        // Escape backslashes and double-quotes so the AppleScript literal
        // survives command paths with spaces / unusual characters.
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        DispatchQueue.global(qos: .userInitiated).async {
            guard let script = NSAppleScript(source: source) else {
                Log.warn("Terminal launch: failed to build AppleScript for \(command)")
                Task { @MainActor in
                    SystemHUD.shared.showActionError(String(localized: "Couldn't launch Terminal"))
                }
                return
            }
            var error: NSDictionary?
            script.executeAndReturnError(&error)
            if let error {
                let num = (error[NSAppleScript.errorNumber] as? Int) ?? 0
                let msg = (error[NSAppleScript.errorMessage] as? String) ?? "unknown"
                Log.warn("Terminal launch failed: errorNumber=\(num) message=\(msg)")
                // -1743 = "Not authorized to send Apple events to Terminal"
                // — the Automation TCC prompt for Terminal was denied.
                // If this fires *without* a prompt ever appearing, check that
                // Info.plist still carries NSAppleEventsUsageDescription:
                // macOS suppresses the prompt entirely when that key is
                // missing, which reads identically to a denial from here.
                let hint: String
                if num == -1743 {
                    hint = String(localized: "Terminal automation blocked. Enable it in System Settings → Privacy & Security → Automation.")
                } else {
                    hint = String(localized: "Terminal launch failed. See log for details.")
                }
                Task { @MainActor in
                    SystemHUD.shared.showActionError(hint)
                }
            }
        }
    }

    /// Whether `keyCode`'s modifier bit is currently set in `flags` — i.e.
    /// whether this flagsChanged event is a press rather than a release.
    static func modifierBitIsSet(keyCode: UInt16, in flags: CGEventFlags) -> Bool {
        switch Int(keyCode) {
        case kVK_Control, kVK_RightControl: return flags.contains(.maskControl)
        case kVK_Shift, kVK_RightShift:     return flags.contains(.maskShift)
        case kVK_Option, kVK_RightOption:   return flags.contains(.maskAlternate)
        case kVK_Command, kVK_RightCommand: return flags.contains(.maskCommand)
        case kVK_Function:                  return flags.contains(.maskSecondaryFn)
        case kVK_CapsLock:                  return flags.contains(.maskAlphaShift)
        default:                            return false
        }
    }

    /// Keycodes safe to write to the log: function row, arrows, and the
    /// navigation cluster. Deliberately excludes every printable key so
    /// debug logging can never become a transcript of the user's typing.
    static func isDiagnosticSafeKeyCode(_ code: UInt16) -> Bool {
        let ids: Set<Int> = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
                             kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
                             kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17,
                             kVK_F18, kVK_F19, kVK_F20,
                             kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
                             kVK_PageUp, kVK_PageDown, kVK_Home, kVK_End,
                             kVK_ForwardDelete, kVK_Escape]
        return ids.contains(Int(code))
    }

    /// Virtual keycodes that macOS reports via `flagsChanged` rather than
    /// `keyDown`. A firmware-remapped button bound to one of these (Synapse's
    /// "Hold Ctrl" / "Hold Shift" …) is invisible to a keyDown-only tap.
    /// `nonisolated`: a pure lookup over a keycode with no actor state, so
    /// value types like `ButtonMappings` can consult it off the main actor.
    nonisolated static func isModifierKeyCode(_ code: UInt16) -> Bool {
        let ids: Set<Int> = [kVK_Control, kVK_RightControl,
                             kVK_Shift, kVK_RightShift,
                             kVK_Option, kVK_RightOption,
                             kVK_Command, kVK_RightCommand,
                             kVK_Function, kVK_CapsLock]
        return ids.contains(Int(code))
    }

    private func isFunctionLayerKey(_ code: UInt16) -> Bool {
        // These are the keys that the Mac keyboard reports with `.function`
        // set on physical press.
        let ids: Set<Int> = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
                             kVK_PageUp, kVK_PageDown, kVK_Home, kVK_End,
                             kVK_ForwardDelete]
        return ids.contains(Int(code))
    }

    private func translate(_ m: NSEvent.ModifierFlags) -> CGEventFlags {
        var f: CGEventFlags = []
        if m.contains(.command) { f.insert(.maskCommand) }
        if m.contains(.shift)   { f.insert(.maskShift) }
        if m.contains(.option)  { f.insert(.maskAlternate) }
        if m.contains(.control) { f.insert(.maskControl) }
        if m.contains(.function){ f.insert(.maskSecondaryFn) }
        return f
    }
}
