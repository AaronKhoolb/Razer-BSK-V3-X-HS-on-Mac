import Foundation

/// Physical buttons on the Basilisk V3 X HyperSpeed. Core domain type —
/// referenced by ButtonMap (remapping), Settings (persistence), the
/// DeviceController (DPI cycle), the tray menu, and the diagram view.
enum MouseButton: String, CaseIterable, Identifiable {
    case leftClick, rightClick
    case scrollClick, scrollUp, scrollDown
    case mouseButton4, mouseButton5
    case dpiCycle
    /// Small side button above Mouse Button 5. Factory function: Razer
    /// Hypershift (hold to switch layers). Emits no macOS event by default.
    case hypershift

    var id: String { rawValue }

    /// Labels match Razer Synapse exactly so muscle memory transfers between
    /// the two apps.
    var label: String {
        switch self {
        case .leftClick:    return "Left Click"
        case .rightClick:   return "Right Click"
        case .scrollClick:  return "Scroll Click"
        case .scrollUp:     return "Scroll Up"
        case .scrollDown:   return "Scroll Down"
        case .mouseButton4: return "Mouse Button 4"
        case .mouseButton5: return "Mouse Button 5"
        case .dpiCycle:     return "Cycle Up Sensitivity Stages"
        case .hypershift:   return "Razer Hypershift"
        }
    }

    /// Left Click stays locked to its OS default to avoid bricking basic
    /// clicking. Everything else is remappable, the DPI button included
    /// (through its on-board binding, or an F20 host trigger).
    var remappable: Bool {
        switch self {
        case .leftClick: return false
        default: return true
        }
    }
}
