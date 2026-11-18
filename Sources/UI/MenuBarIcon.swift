import Cocoa

/// The menu-bar item: a little jelly (filled when on, outlined when off) that wobbles when
/// JellyScreen switches on.
final class MenuBarIcon {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let onClick: () -> Void
    private var isOn = true
    private var wobbleTimer: Timer?
    private var wobbleStart = 0.0

    init(onClick: @escaping () -> Void) {
        self.onClick = onClick
        if let b = item.button {
            b.target = self
            b.action = #selector(clicked)
            b.sendAction(on: [.leftMouseDown, .rightMouseDown])
            b.toolTip = "JellyScreen"
            b.image = Self.render(on: true, squash: 0, lean: 0)
        }
    }

    /// The button's frame in screen coordinates, if it's visible.
    var buttonFrame: NSRect? {
        guard let w = item.button?.window, w.frame.width > 0 else { return nil }
        return w.frame
    }

    func setOn(_ on: Bool, animated: Bool) {
        isOn = on
        if on && animated { wobble() } else { item.button?.image = Self.render(on: on, squash: 0, lean: 0) }
    }

    @objc private func clicked() { onClick() }

    private func wobble() {
        wobbleTimer?.invalidate()
        wobbleStart = CACurrentMediaTime()
        wobbleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            let e = CGFloat(CACurrentMediaTime() - self.wobbleStart)
            let decay = exp(-e * 5)
            let squash = 0.5 * decay * sin(e * 26)
            let lean = 0.6 * decay * sin(e * 19 + 1)
            self.item.button?.image = Self.render(on: self.isOn, squash: squash, lean: lean)
            if e > 1.1 {
                t.invalidate()
                self.item.button?.image = Self.render(on: self.isOn, squash: 0, lean: 0)
            }
        }
    }

    private static func render(on: Bool, squash: CGFloat, lean: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let r = rect.insetBy(dx: 2, dy: 2.5).offsetBy(dx: 0, dy: 0.5)
            let body = JellyShape.body(in: r, squash: squash, lean: lean)
            if on {
                ctx.addPath(body)
                ctx.setFillColor(NSColor.black.cgColor)
                ctx.fillPath()
                ctx.setBlendMode(.clear)
                ctx.addPath(JellyShape.highlight(in: r, squash: squash, lean: lean))
                ctx.fillPath()
            } else {
                ctx.addPath(body)
                ctx.setStrokeColor(NSColor.black.cgColor)
                ctx.setLineWidth(1.4)
                ctx.setLineJoin(.round)
                ctx.strokePath()
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}
