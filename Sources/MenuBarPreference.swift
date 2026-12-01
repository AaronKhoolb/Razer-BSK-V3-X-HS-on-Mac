import Foundation

enum MenuBarPreference {
    static let visibleKey = "bskv3xhs.menuBarVisible"
    static let batteryKey = "bskv3xhs.menuBarBatteryPercentage"
    /// Old on/off Dock setting (0.5.1–0.5.3). Read once to migrate.
    static let legacyDockKey = "bskv3xhs.showInDockWhilePanelOpen"
    static let dockModeKey = "bskv3xhs.dockMode"
    /// Shows DPI stage and poll rate pickers in the menu bar popover. Off by default.
    static let quickControlsKey = "bskv3xhs.menuBarQuickControls"

    static var isVisible: Bool {
        UserDefaults.standard.object(forKey: visibleKey) as? Bool ?? true
    }

    enum DockMode: String, CaseIterable, Identifiable {
        case never, whilePanelOpen, always
        var id: String { rawValue }
        var label: String {
            switch self {
            case .never: "Never"
            case .whilePanelOpen: "While the panel is open"
            case .always: "Always"
            }
        }
    }

    /// Never by default: menu bar only. An "on" from the old toggle, which
    /// kept the icon while the app ran, becomes `.always`.
    static var dockMode: DockMode {
        let d = UserDefaults.standard
        if let raw = d.string(forKey: dockModeKey), let m = DockMode(rawValue: raw) { return m }
        if d.object(forKey: legacyDockKey) != nil {
            let m: DockMode = d.bool(forKey: legacyDockKey) ? .always : .never
            d.set(m.rawValue, forKey: dockModeKey)
            d.removeObject(forKey: legacyDockKey)
            return m
        }
        return .never
    }

    static var showsBatteryPercentage: Bool {
        UserDefaults.standard.object(forKey: batteryKey) as? Bool ?? true
    }
}
