import AppKit
import SwiftUI

/// Borderless window that hosts `TrayPopover` under the menu bar item.
/// Background is the system menu material (what Wi-Fi / Bluetooth menus
/// use) so it matches the rest of the menu bar. Opens with a short scale +
/// fade from the item, closes with a fade.
@MainActor
final class TrayPopoverWindow: NSPanel {
    private let effect = NSVisualEffectView()

    init<V: View>(root: V) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
        animationBehavior = .none
        hidesOnDeactivate = false

        effect.material = .menu
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true

        let host = NSHostingView(rootView: root)
        host.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            host.topAnchor.constraint(equalTo: effect.topAnchor),
            host.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        contentView = effect
    }

    override var canBecomeKey: Bool { true }


    /// Places the window under `anchor` (screen coordinates of the status
    /// item), right-aligned to it like system extras, and keeps it on screen.
    func present(below anchor: NSRect) {
        guard let host = effect.subviews.first else { return }
        let size = host.fittingSize
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main
        let vis = screen?.visibleFrame ?? .zero
        var x = anchor.maxX - size.width
        x = max(vis.minX + 8, min(x, vis.maxX - size.width - 8))
        let y = anchor.minY - 6 - size.height
        setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)

        let layer = effect.layer
        alphaValue = 0
        layer?.anchorPoint = CGPoint(x: 1, y: 1)
        layer?.position = CGPoint(x: effect.bounds.maxX, y: effect.bounds.maxY)
        orderFrontRegardless()
        makeKey()

        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduce, let layer {
            let spring = CASpringAnimation(keyPath: "transform.scale")
            spring.fromValue = 0.92
            spring.toValue = 1
            spring.mass = 1
            spring.stiffness = 420
            spring.damping = 30
            spring.duration = spring.settlingDuration
            layer.add(spring, forKey: "open")
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduce ? 0.12 : 0.16
            animator().alphaValue = 1
        }
    }

    func dismiss(animated: Bool) {
        guard isVisible else { return }
        guard animated else { orderOut(nil); return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.orderOut(nil) }
        })
    }

    override func cancelOperation(_ sender: Any?) { dismiss(animated: true) }
}
