import AppKit

/// Menu bar glyph. Uses the SF Symbol `computermouse` at the menu bar
/// font size, as a template image so macOS tints it like every system
/// extra (Weather does the same with its condition symbol). Idle and
/// offline states are shown by fading the whole button, see TrayController.
enum TrayIconState { case awake, asleep, unplugged }

enum TrayIcon {
    private static let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)

    /// The glyph is the same in every state; TrayController fades it.
    static func image() -> NSImage? {
        let img = NSImage(systemSymbolName: "computermouse", accessibilityDescription: "BSK V3 X HS")?
            .withSymbolConfiguration(config)
        img?.isTemplate = true
        return img
    }
}
