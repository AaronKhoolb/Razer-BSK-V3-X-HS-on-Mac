import AppKit
import SwiftUI

/// Borderless window that hosts `TrayPopover` under the menu bar item.
/// Background is the system menu material (what Wi-Fi / Bluetooth menus
/// use) so it matches the rest of the menu bar. Opens with a short scale +
/// fade from the item, closes with a fade.
@MainActor
final class TrayPopoverWindow: NSPanel {
    /// Rounded surface that hosts the SwiftUI content. Liquid Glass on
    /// macOS 26+ (what Control Center uses); a menu-material view with a
    /// real mask image before that. The window itself is fully clear, so
    /// nothing rectangular shows around the rounded corners.
    private let effect: NSView
    private static let radius: CGFloat = 18

    init<V: View>(root: V) {
        let host = NSHostingView(rootView: root)
        if #available(macOS 26.0, *) {
            // Glass as a background *sibling* of the content, not its
            // contentView. Inside contentView AppKit renders controls in
            // their vibrant form (the tabs-role segmented thumb turns
            // grey); laid over the glass they draw like Find My's.
            let root = NSView()
            let g = NSGlassEffectView()
            g.cornerRadius = Self.radius
            for v in [g, host] as [NSView] {
                v.translatesAutoresizingMaskIntoConstraints = false
                root.addSubview(v)
                NSLayoutConstraint.activate([
                    v.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                    v.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                    v.topAnchor.constraint(equalTo: root.topAnchor),
                    v.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                ])
            }
            // Clip everything to the rounded shape. The glass view paints a
            // faint edge glow (alpha ~3%) into the square corners; with that
            // the window server computes the shadow from the full rectangle
            // and a rectangular outline shows around the popover.
            root.wantsLayer = true
            root.layer?.cornerRadius = Self.radius
            root.layer?.cornerCurve = .continuous
            root.layer?.masksToBounds = true
            effect = root
        } else {
            let v = NSVisualEffectView()
            v.material = .menu
            v.blendingMode = .behindWindow
            v.state = .active
            v.maskImage = Self.roundedMask(radius: Self.radius)
            host.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: v.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: v.trailingAnchor),
                host.topAnchor.constraint(equalTo: v.topAnchor),
                host.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            ])
            effect = v
        }
        self.host = host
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
        effect.wantsLayer = true
        contentView = effect
    }

    private let host: NSView

    /// Stretchable rounded-rect mask for NSVisualEffectView (pre-26).
    private static func roundedMask(radius: CGFloat) -> NSImage {
        let d = radius * 2 + 1
        let img = NSImage(size: NSSize(width: d, height: d), flipped: false) { r in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }

    override var canBecomeKey: Bool { true }


    /// Places the window under `anchor` (screen coordinates of the status
    /// item), right-aligned to it like system extras, and keeps it on screen.
    /// Bumped on every present/dismiss so a fade-out that finishes after
    /// the popover was reopened doesn't hide the new one.
    private var transition = 0

    /// Resize to the content after it changed while open, keeping the
    /// top-right corner pinned under the status item. Deferred one runloop
    /// turn so SwiftUI has laid out the new content first.
    func refit() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible else { return }
            let size = self.host.fittingSize
            let f = self.frame
            guard size != f.size else { return }
            self.setFrame(NSRect(x: f.maxX - size.width, y: f.maxY - size.height,
                                 width: size.width, height: size.height), display: true)
            self.invalidateShadow()
        }
    }

    func present(below anchor: NSRect) {
        transition &+= 1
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
        invalidateShadow()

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
        transition &+= 1
        guard animated else { orderOut(nil); return }
        let t = transition
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.transition == t else { return }
                self.orderOut(nil)
            }
        })
    }

    override func cancelOperation(_ sender: Any?) { dismiss(animated: true) }
}
