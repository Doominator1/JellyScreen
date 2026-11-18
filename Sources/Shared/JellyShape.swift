import CoreGraphics
import Foundation

/// The jelly silhouette used by both the app icon (Tools/MakeIcon) and the menu-bar icon,
/// so the two always match. Coordinates are y-up (Core Graphics).
enum JellyShape {
    /// A moulded jelly: wide scalloped base, gently tapering sides, rounded top.
    /// `squash` > 0 flattens and widens it; `lean` tips the top sideways (for wobble animations).
    static func body(in r: CGRect, squash: CGFloat = 0, lean: CGFloat = 0) -> CGPath {
        let w = r.width * (1 + squash * 0.18)
        let h = r.height * (1 - squash * 0.22)
        let cx = r.midX
        let base = r.minY + r.height * 0.06
        let half = w / 2
        let topHalf = half * 0.6
        let top = base + h * 0.94
        let shift = lean * half * 0.22

        let p = CGMutablePath()
        p.move(to: CGPoint(x: cx - half, y: base))
        // scalloped base: three soft bumps
        let bumps = 3
        for i in 0..<bumps {
            let x0 = cx - half + w * CGFloat(i) / CGFloat(bumps)
            let x1 = cx - half + w * CGFloat(i + 1) / CGFloat(bumps)
            p.addQuadCurve(to: CGPoint(x: x1, y: base), control: CGPoint(x: (x0 + x1) / 2, y: base - h * 0.045))
        }
        // right side up to the rounded top
        p.addCurve(to: CGPoint(x: cx + topHalf * 1.08 + shift * 0.7, y: base + h * 0.70),
                   control1: CGPoint(x: cx + half * 1.0, y: base + h * 0.28),
                   control2: CGPoint(x: cx + topHalf * 1.12 + shift * 0.5, y: base + h * 0.52))
        p.addCurve(to: CGPoint(x: cx + shift, y: top),
                   control1: CGPoint(x: cx + topHalf * 1.02 + shift, y: base + h * 0.92),
                   control2: CGPoint(x: cx + topHalf * 0.62 + shift, y: top))
        p.addCurve(to: CGPoint(x: cx - topHalf * 1.08 + shift * 0.7, y: base + h * 0.70),
                   control1: CGPoint(x: cx - topHalf * 0.62 + shift, y: top),
                   control2: CGPoint(x: cx - topHalf * 1.02 + shift, y: base + h * 0.92))
        p.addCurve(to: CGPoint(x: cx - half, y: base),
                   control1: CGPoint(x: cx - topHalf * 1.12 + shift * 0.5, y: base + h * 0.52),
                   control2: CGPoint(x: cx - half * 1.0, y: base + h * 0.28))
        p.closeSubpath()
        return p
    }

    /// A mould ridge running across the body at `fraction` of its height (icon detail).
    static func ridge(in r: CGRect, at fraction: CGFloat, squash: CGFloat = 0, lean: CGFloat = 0) -> CGPath {
        let w = r.width * (1 + squash * 0.18)
        let h = r.height * (1 - squash * 0.22)
        let base = r.minY + r.height * 0.06
        let y = base + h * fraction
        let halfAt = w / 2 * (1 - 0.36 * fraction) * 0.97
        let shift = lean * w * 0.5 * 0.22 * fraction
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.midX - halfAt + shift, y: y))
        p.addQuadCurve(to: CGPoint(x: r.midX + halfAt + shift, y: y), control: CGPoint(x: r.midX + shift, y: y - h * 0.06))
        return p
    }

    /// The glossy highlight streak on the upper-left of the body.
    static func highlight(in r: CGRect, squash: CGFloat = 0, lean: CGFloat = 0) -> CGPath {
        let w = r.width * (1 + squash * 0.18)
        let h = r.height * (1 - squash * 0.22)
        let base = r.minY + r.height * 0.06
        let shift = lean * w * 0.5 * 0.22
        let x = r.midX - w * 0.28 + shift * 0.8
        let rect = CGRect(x: x, y: base + h * 0.42, width: w * 0.11, height: h * 0.36)
        return CGPath(roundedRect: rect, cornerWidth: rect.width / 2, cornerHeight: rect.width / 2, transform: nil)
    }
}
