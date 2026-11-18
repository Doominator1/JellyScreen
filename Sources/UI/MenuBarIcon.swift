import Cocoa

/// The menu-bar item: a tiny full-colour copy of the app icon's jelly. It squishes down and springs
/// back whenever it's clicked, and turns grey and see-through when JellyScreen is off.
final class MenuBarIcon {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let onClick: () -> Void
    private var isOn = true
    private var timer: Timer?
    private var animStart = 0.0

    init(onClick: @escaping () -> Void) {
        self.onClick = onClick
        if let b = item.button {
            b.target = self
            b.action = #selector(clicked)
            b.sendAction(on: [.leftMouseDown, .rightMouseDown])
            b.toolTip = "JellyScreen"
            b.imageScaling = .scaleNone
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
        if animated { squish() } else { item.button?.image = Self.render(on: on, squash: 0, lean: 0) }
    }

    @objc private func clicked() {
        squish()
        onClick()
    }

    /// Squash down hard, then spring back with a couple of wobbles.
    private func squish() {
        timer?.invalidate()
        animStart = CACurrentMediaTime()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            let e = CGFloat(CACurrentMediaTime() - self.animStart)
            // fast press-down (first 70 ms), then a damped spring release
            let squash: CGFloat = e < 0.07 ? 0.75 * (e / 0.07)
                                           : 0.75 * exp(-(e - 0.07) * 7) * cos((e - 0.07) * 24)
            let lean = 0.35 * exp(-e * 6) * sin(e * 17)
            self.item.button?.image = Self.render(on: self.isOn, squash: squash, lean: lean)
            if e > 0.9 {
                t.invalidate()
                self.item.button?.image = Self.render(on: self.isOn, squash: 0, lean: 0)
            }
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private static func render(on: Bool, squash: CGFloat, lean: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let space = CGColorSpace(name: CGColorSpace.displayP3)!
            func c(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
                CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 255) / 255,
                                                        CGFloat((hex >> 8) & 255) / 255, CGFloat(hex & 255) / 255, a])!
            }
            let alpha: CGFloat = on ? 1 : 0.45
            // the body is anchored to the plate, so squashing presses it down onto it
            let r = CGRect(x: 3, y: 2.6, width: 14, height: 13.4)
            // plate
            ctx.addEllipse(in: CGRect(x: 1.5, y: 1.2, width: 17, height: 3))
            ctx.setFillColor(on ? c(0xE7E2FF, 0.95) : c(0xBBBBBB, 0.6))
            ctx.fillPath()
            // body with the app icon's gradient
            let body = JellyShape.body(in: r, squash: squash, lean: lean)
            ctx.saveGState()
            ctx.addPath(body)
            ctx.clip()
            let colors = on ? [c(0xFF7FB0), c(0xF23A72), c(0xB0103F)] : [c(0xC8C8C8, alpha), c(0x9A9A9A, alpha), c(0x777777, alpha)]
            let grad = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 0.5, 1])!
            ctx.drawLinearGradient(grad, start: CGPoint(x: 10, y: r.maxY), end: CGPoint(x: 10, y: r.minY), options: [])
            ctx.restoreGState()
            // rim + gloss
            ctx.addPath(body)
            ctx.setStrokeColor(c(0xFFFFFF, 0.3 * alpha))
            ctx.setLineWidth(0.6)
            ctx.strokePath()
            ctx.addPath(JellyShape.highlight(in: r, squash: squash, lean: lean))
            ctx.setFillColor(c(0xFFFFFF, 0.85 * alpha))
            ctx.fillPath()
            return true
        }
        img.isTemplate = false
        return img
    }
}
