import Foundation

enum MenuBarPreference {
    static let visibleKey = "bskv3xhs.menuBarVisible"
    static let batteryKey = "bskv3xhs.menuBarBatteryPercentage"
    static let dockKey = "bskv3xhs.showInDockWhilePanelOpen"

    static var isVisible: Bool {
        UserDefaults.standard.object(forKey: visibleKey) as? Bool ?? true
    }

    /// Off by default: menu bar only, no Dock icon.
    static var showsInDock: Bool {
        UserDefaults.standard.bool(forKey: dockKey)
    }

    static var showsBatteryPercentage: Bool {
        UserDefaults.standard.object(forKey: batteryKey) as? Bool ?? true
    }
}
