import AppKit
import Combine

/// Owns the NSStatusItem — subscribes to Status changes and re-renders.
///
/// Interaction model (matches Apple's Weather menu extra):
///   • Left click opens `TrayPopover` in a borderless window under the
///     item. On macOS 27 this goes through `expandedInterfaceDelegate`, so
///     the item gets the system's pressed highlight and joins menu-bar
///     keyboard navigation. On older systems a plain button action does
///     the same job.
///   • Right click (or ctrl-click) opens a short native menu.
@MainActor
final class TrayController: NSObject {
    private let status: Status
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var cancellables = Set<AnyCancellable>()
    private var popover: TrayPopoverWindow?
    private var outsideMonitor: Any?

    struct Actions {
        let openPanel: (NSStatusBarButton?) -> Void
        let applyQuick: (AppSettings) -> Void
    }
    private let actions: Actions

    init(status: Status, actions: Actions) {
        self.status = status
        self.actions = actions
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let btn = statusItem.button {
            btn.imagePosition = .imageLeading
            btn.target = self
            btn.action = #selector(buttonClicked(_:))
            btn.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        if #available(macOS 27.0, *) {
            statusItem.expandedInterfaceDelegate = self
        }
        menu.delegate = self

        subscribeToStatus()
        render()
    }

    // MARK: - Rendering (icon + battery in the menu bar itself)

    private func subscribeToStatus() {
        Publishers.MergeMany(
            status.$present.map { _ in () }.eraseToAnyPublisher(),
            status.$connection.map { _ in () }.eraseToAnyPublisher(),
            status.$awake.map { _ in () }.eraseToAnyPublisher(),
            status.$battery.map { _ in () }.eraseToAnyPublisher(),
            status.$error.map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] in self?.render() }
        .store(in: &cancellables)
    }

    private func render() {
        statusItem.isVisible = MenuBarPreference.isVisible
        guard let btn = statusItem.button else { return }
        btn.image = TrayIcon.image(for: iconState())
        btn.attributedTitle = title()
        btn.toolTip = tooltip()
        // Idle / offline: fade the whole item like system extras do for
        // unavailable state, instead of mixing a grey number with a black icon.
        btn.alphaValue = iconState() == .awake ? 1 : 0.45
    }

    private func iconState() -> TrayIconState {
        switch status.connection {
        case .none: return .unplugged
        case .bluetooth, .dongle: return status.awake ? .awake : .asleep
        }
    }

    /// Same font Weather uses for its temperature: the menu bar's own font
    /// (13 pt), label colour, no kerning tweaks. A leading space gives the
    /// 4 pt gap between symbol and number.
    private func title() -> NSAttributedString {
        guard MenuBarPreference.showsBatteryPercentage,
              status.connection != .none, let pct = status.battery else {
            return NSAttributedString(string: "")
        }
        return NSAttributedString(string: " \(pct)%", attributes: [
            .font: NSFont.menuBarFont(ofSize: 0),
        ])
    }

    private func tooltip() -> String {
        let name = "BSK V3 X HS"
        switch status.connection {
        case .none:
            return "\(name) · " + String(localized: "Disconnected")
        case .bluetooth:
            let battery = status.battery.map { " · \($0)%" } ?? ""
            let awake = status.awake
                ? String(localized: "Bluetooth")
                : String(localized: "Bluetooth · Idle")
            return "\(name) · " + awake + battery
        case .dongle:
            let battery = status.battery.map { " · \($0)%" } ?? ""
            let awake = status.awake
                ? String(localized: "Dongle")
                : String(localized: "Dongle · Idle")
            return "\(name) · " + awake + battery
        }
    }

    // MARK: - Clicks

    @objc private func buttonClicked(_ sender: NSStatusBarButton) {
        let ev = NSApp.currentEvent
        let wantsMenu = ev?.type == .rightMouseDown
            || (ev?.modifierFlags.contains(.control) ?? false)
        if wantsMenu {
            closePopover()
            popUpMenu()
            return
        }
        // macOS 27 routes left clicks through expandedInterfaceDelegate and
        // never calls this for them; this path is the pre-27 fallback.
        if popover?.isVisible == true { closePopover() } else { showPopover() }
    }

    /// Native menu under the item, for right / ctrl click.
    fileprivate func popUpMenu() {
        guard let btn = statusItem.button else { return }
        rebuildMenu()
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: btn.bounds.maxY + 5),
                   in: btn)
    }

    // MARK: - Popover

    fileprivate func showPopover() {
        guard let btn = statusItem.button, let btnWindow = btn.window else { return }
        if popover == nil {
            popover = TrayPopoverWindow(
                root: TrayPopover(
                    openPanel: { [weak self] in
                        guard let self else { return }
                        self.closePopover()
                        self.actions.openPanel(self.statusItem.button)
                    },
                    applyQuick: actions.applyQuick
                ).environmentObject(status))
        }
        guard let pop = popover else { return }
        let anchor = btnWindow.convertToScreen(btn.convert(btn.bounds, to: nil))
        pop.present(below: anchor)
        if #unavailable(macOS 27.0) { btn.highlight(true) }
        installOutsideMonitor()
    }

    fileprivate func closePopover(animated: Bool = true) {
        removeOutsideMonitor()
        popover?.dismiss(animated: animated)
        if #available(macOS 27.0, *) {
            statusItem.expandedInterfaceSession?.cancel()
        } else {
            statusItem.button?.highlight(false)
        }
    }

    private func installOutsideMonitor() {
        removeOutsideMonitor()
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.closePopover() }
        }
    }

    private func removeOutsideMonitor() {
        if let m = outsideMonitor { NSEvent.removeMonitor(m) }
        outsideMonitor = nil
    }

    // MARK: - Menu

    /// Rebuild from scratch each open — the menu is small and state changes
    /// (profile switch, awake/idle, battery) need to be reflected without
    /// bookkeeping. Called by NSMenuDelegate.menuNeedsUpdate right before
    /// the menu becomes visible.
    private func rebuildMenu() {
        menu.removeAllItems()

        let open = NSMenuItem(title: String(localized: "BSK V3 X HS Settings…"),
                              action: #selector(fireOpen), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        if let r = Updater.shared.available {
            let up = NSMenuItem(title: String(localized: "Install update \(r.version)"),
                                action: #selector(fireInstallUpdate), keyEquivalent: "")
            up.target = self
            menu.addItem(up)
        }

        menu.addItem(.separator())
        let about = NSMenuItem(title: String(localized: "About BSK V3 X HS"),
                               action: #selector(fireAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        let quit = NSMenuItem(title: String(localized: "Quit"),
                              action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    // MARK: - Menu actions

    @objc private func fireOpen() { actions.openPanel(statusItem.button) }

    @objc private func fireAbout() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func fireInstallUpdate() { Task { await Updater.shared.install() } }

}

extension TrayController: NSMenuDelegate {
    /// Called by AppKit on the main thread right before the menu opens.
    /// Rebuild synchronously so the freshly-built items are what the user
    /// sees — dispatching to a Task would race the menu opening.
    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            self.rebuildMenu()
        }
    }
}

@available(macOS 27.0, *)
extension TrayController: NSStatusItemExpandedInterfaceDelegate {
    nonisolated func statusItem(_ statusItem: NSStatusItem,
                                didBegin session: NSStatusItemExpandedInterfaceSession) {
        MainActor.assumeIsolated {
            // A right / ctrl click also begins a session; the button action
            // shows the native menu for those, so end the session here.
            let ev = NSApp.currentEvent
            if ev?.type == .rightMouseDown || ev?.type == .rightMouseUp
                || (ev?.modifierFlags.contains(.control) ?? false) {
                session.cancel()
                self.popUpMenu()
                return
            }
            self.showPopover()
        }
    }

    nonisolated func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        MainActor.assumeIsolated {
            self.removeOutsideMonitor()
            self.popover?.dismiss(animated: animated)
        }
    }
}
