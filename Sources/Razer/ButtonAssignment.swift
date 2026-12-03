import Foundation
import Carbon.HIToolbox

// ─── On-board button assignment (Synapse's protocol) ──────────────────
//
// Captured from Razer Synapse 4 driving this mouse (see the RE notes):
//
//   Set: class 0x02 id 0x0C, data size 0x0A
//   Get: class 0x02 id 0x8C, data size 0x0A
//   args = [profile, buttonID, layer, fnID, fnDataSize, fnData...]
//
// Synapse always writes profile 0x01 (the stored on-board profile). The
// firmware mirrors that write into profile 0x00, which is the live slot,
// so the change takes effect immediately and survives replug / sleep /
// another computer.
//
// Because the binding lives in the mouse, the *firmware* produces the key
// or button events, with a real down edge on press and a real up edge on
// release. Holding the button therefore holds the key: macOS auto-repeat,
// the accent popup and game "hold" actions all work, which a host-side
// down+up synthesis can never provide.
extension Razer {

    enum ButtonID: UInt8 {
        case left = 0x01, right = 0x02, middle = 0x03
        case button4 = 0x04, button5 = 0x05
        case scrollUp = 0x09, scrollDown = 0x0A
        case hypershift = 0x39
        case dpi = 0x60
    }

    enum ButtonLayer: UInt8 { case normal = 0x00, hypershift = 0x01 }

    /// Synapse's `fnId` enum (subset this mouse uses).
    enum FnID: UInt8 {
        case off = 0x00
        case buttonCode = 0x01
        case keyCode = 0x02
        case dpi = 0x06
        case profile = 0x07
        case mediaKeys = 0x0A
        case doubleClick = 0x0B
        case hypershiftKey = 0x0C
        case turboKey = 0x0D
        case turboButton = 0x0E
        case scrollWheelMode = 0x12
    }

    /// Button codes inside a `buttonCode` / `turboButton` payload.
    enum MouseButtonCode: UInt8 {
        case left = 1, right = 2, middle = 3, button4 = 4, button5 = 5
        case scrollUp = 9, scrollDown = 10, scrollLeft = 104, scrollRight = 105
    }

    /// One firmware binding: the function and its data bytes.
    struct FnBinding: Equatable {
        let fn: FnID
        let data: [UInt8]

        static let off = FnBinding(fn: .off, data: [])
        static func button(_ b: MouseButtonCode) -> FnBinding { .init(fn: .buttonCode, data: [b.rawValue]) }
        static func key(usage: UInt8, mods: UInt8 = 0) -> FnBinding { .init(fn: .keyCode, data: [mods, usage]) }
        static func turboKey(usage: UInt8, mods: UInt8 = 0, perSecond: Int) -> FnBinding {
            let ms = turboInterval(perSecond)
            return .init(fn: .turboKey, data: [mods, usage, UInt8(ms >> 8), UInt8(ms & 0xFF)])
        }
        static func turboButton(_ b: MouseButtonCode, perSecond: Int) -> FnBinding {
            let ms = turboInterval(perSecond)
            return .init(fn: .turboButton, data: [b.rawValue, UInt8(ms >> 8), UInt8(ms & 0xFF)])
        }
        /// Consumer-page usage, big-endian (Synapse's MediaKeys payload).
        static func media(_ usage: UInt16) -> FnBinding { .init(fn: .mediaKeys, data: [UInt8(usage >> 8), UInt8(usage & 0xFF)]) }
        static let doubleClick = FnBinding(fn: .doubleClick, data: [0x01])
        static let dpiCycleUp = FnBinding(fn: .dpi, data: [0x06])
        static let dpiCycleDown = FnBinding(fn: .dpi, data: [0x07])
        static let dpiUp = FnBinding(fn: .dpi, data: [0x01])
        static let dpiDown = FnBinding(fn: .dpi, data: [0x02])
        /// Synapse DPI_Clutch: [5, x hi, x lo, y hi, y lo].
        static func dpiClutch(_ dpi: Int) -> FnBinding {
            let d = UInt16(max(100, min(18000, dpi)))
            return .init(fn: .dpi, data: [0x05, UInt8(d >> 8), UInt8(d & 0xFF), UInt8(d >> 8), UInt8(d & 0xFF)])
        }

        /// Synapse: interval = floor(1000 / keysPerSecond) ms, default 7/s.
        static func turboInterval(_ perSecond: Int) -> UInt16 {
            UInt16(1000 / max(1, min(1000, perSecond)))
        }
    }

    static func buttonAssignmentWrite(button: ButtonID, layer: ButtonLayer = .normal,
                                      binding: FnBinding, profile: UInt8 = 0x01) -> [UInt8] {
        precondition(binding.data.count <= 5)
        var args: [UInt8] = [profile, button.rawValue, layer.rawValue,
                             binding.fn.rawValue, UInt8(binding.data.count)] + binding.data
        while args.count < 0x0A { args.append(0) }
        return frame(class: 0x02, id: 0x0C, args: args)
    }

    static func buttonAssignmentRead(button: ButtonID, layer: ButtonLayer = .normal,
                                     profile: UInt8 = 0x01) -> [UInt8] {
        var args: [UInt8] = [profile, button.rawValue, layer.rawValue]
        while args.count < 0x0A { args.append(0) }
        return frame(class: 0x02, id: 0x8C, args: args)
    }

    /// Parse a Get reply's args. Byte 2 of the reply is NOT the layer echo
    /// (the firmware reports a per-button flag there), so it is ignored.
    static func parseButtonAssignment(_ args: [UInt8]) -> FnBinding? {
        guard args.count >= 5, let fn = FnID(rawValue: args[3]) else { return nil }
        let n = min(5, Int(args[4]))
        guard args.count >= 5 + n else { return nil }
        return FnBinding(fn: fn, data: Array(args[5..<(5 + n)]))
    }

    /// The factory binding for each remappable button.
    static func defaultBinding(for b: ButtonID) -> FnBinding {
        switch b {
        case .left:       return .button(.left)
        case .right:      return .button(.right)
        case .middle:     return .button(.middle)
        case .button4:    return .button(.button4)
        case .button5:    return .button(.button5)
        case .scrollUp:   return .button(.scrollUp)
        case .scrollDown: return .button(.scrollDown)
        case .hypershift: return FnBinding(fn: .hypershiftKey, data: [0x00])
        case .dpi:        return .dpiCycleUp
        }
    }

    // ─── USB HID keyboard usages ────────────────────────────────────

    /// USB modifier bitmask (byte 0 of a KeyCode payload).
    enum HIDModifier {
        static let lCtrl: UInt8 = 0x01, lShift: UInt8 = 0x02, lAlt: UInt8 = 0x04, lGUI: UInt8 = 0x08
        static let rCtrl: UInt8 = 0x10, rShift: UInt8 = 0x20, rAlt: UInt8 = 0x40, rGUI: UInt8 = 0x80
    }

    /// macOS virtual keycode → USB HID keyboard usage (page 0x07).
    static func hidUsage(forMacKeyCode code: UInt16) -> UInt8? {
        macToHID[Int(code)]
    }

    /// Keys a Mac keyboard reports with the Fn flag set on a physical press
    /// (arrows, Home / End, Page Up / Down, Forward Delete). A shortcut that
    /// carries Fn is only firmware-expressible for these, and a posted
    /// keystroke for them needs the flag to look like a real press.
    static let fnImplicitKeyCodes: Set<Int> = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
                                                kVK_PageUp, kVK_PageDown, kVK_Home, kVK_End,
                                                kVK_ForwardDelete]

    private static let macToHID: [Int: UInt8] = {
        var m: [Int: UInt8] = [:]
        let letters: [Int] = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
                              kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
                              kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
                              kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
                              kVK_ANSI_Y, kVK_ANSI_Z]
        for (i, k) in letters.enumerated() { m[k] = UInt8(0x04 + i) }
        let digits: [Int] = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                             kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0]
        for (i, k) in digits.enumerated() { m[k] = UInt8(0x1E + i) }
        let fkeys: [Int] = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
                            kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
        for (i, k) in fkeys.enumerated() { m[k] = UInt8(0x3A + i) }
        let fhigh: [Int] = [kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        for (i, k) in fhigh.enumerated() { m[k] = UInt8(0x68 + i) }
        let rest: [(Int, UInt8)] = [
            (kVK_Return, 0x28), (kVK_Escape, 0x29), (kVK_Delete, 0x2A), (kVK_Tab, 0x2B),
            (kVK_Space, 0x2C), (kVK_ANSI_Minus, 0x2D), (kVK_ANSI_Equal, 0x2E),
            (kVK_ANSI_LeftBracket, 0x2F), (kVK_ANSI_RightBracket, 0x30), (kVK_ANSI_Backslash, 0x31),
            (kVK_ANSI_Semicolon, 0x33), (kVK_ANSI_Quote, 0x34), (kVK_ANSI_Grave, 0x35),
            (kVK_ANSI_Comma, 0x36), (kVK_ANSI_Period, 0x37), (kVK_ANSI_Slash, 0x38),
            (kVK_CapsLock, 0x39),
            (kVK_Home, 0x4A), (kVK_PageUp, 0x4B), (kVK_ForwardDelete, 0x4C), (kVK_End, 0x4D),
            (kVK_PageDown, 0x4E), (kVK_RightArrow, 0x4F), (kVK_LeftArrow, 0x50),
            (kVK_DownArrow, 0x51), (kVK_UpArrow, 0x52),
            (kVK_ANSI_KeypadDivide, 0x54), (kVK_ANSI_KeypadMultiply, 0x55),
            (kVK_ANSI_KeypadMinus, 0x56), (kVK_ANSI_KeypadPlus, 0x57), (kVK_ANSI_KeypadEnter, 0x58),
            (kVK_ANSI_Keypad1, 0x59), (kVK_ANSI_Keypad2, 0x5A), (kVK_ANSI_Keypad3, 0x5B),
            (kVK_ANSI_Keypad4, 0x5C), (kVK_ANSI_Keypad5, 0x5D), (kVK_ANSI_Keypad6, 0x5E),
            (kVK_ANSI_Keypad7, 0x5F), (kVK_ANSI_Keypad8, 0x60), (kVK_ANSI_Keypad9, 0x61),
            (kVK_ANSI_Keypad0, 0x62), (kVK_ANSI_KeypadDecimal, 0x63),
            (kVK_ANSI_KeypadEquals, 0x67),
            (kVK_Control, 0xE0), (kVK_Shift, 0xE1), (kVK_Option, 0xE2), (kVK_Command, 0xE3),
            (kVK_RightControl, 0xE4), (kVK_RightShift, 0xE5), (kVK_RightOption, 0xE6),
            (kVK_RightCommand, 0xE7),
        ]
        for (k, u) in rest { m[k] = u }
        return m
    }()
}
