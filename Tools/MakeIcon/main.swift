// MakeIcon <output.png>
// Draws JellyScreen's 1024×1024 app icon: a glossy raspberry jelly on a night-indigo tile whose
// faint screen grid bends around it. Uses the same silhouette as the menu-bar icon (JellyShape).

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let space = CGColorSpace(name: CGColorSpace.displayP3)!
guard CommandLine.arguments.count > 1,
      let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    fputs("usage: MakeIcon out.png\n", stderr)
    exit(1)
}

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 255) / 255, CGFloat((hex >> 8) & 255) / 255,
                                            CGFloat(hex & 255) / 255, a])!
}
func gradient(_ stops: [(UInt32, CGFloat)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map { color($0.0) } as CFArray, locations: stops.map { $0.1 })!
}
/// One colour fading from alpha `a0` (centre) to `a1` (edge).
func fade(_ hex: UInt32, _ a0: CGFloat, _ a1: CGFloat) -> CGGradient {
    CGGradient(colorsSpace: space, colors: [color(hex, a0), color(hex, a1)] as CFArray, locations: [0, 1])!
}

// Tile (Apple's grid: 824 pt body inside 1024, continuous-ish corners)
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)

// drop shadow under the tile
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: color(0x000000, 0.35))
ctx.addPath(tilePath); ctx.setFillColor(color(0x1A1145)); ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(tilePath); ctx.clip()
ctx.drawLinearGradient(gradient([(0x4B37B8, 0), (0x24186E, 0.55), (0x120A3A, 1)]),
                       start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

// the "screen": a grid that bulges around the jelly
let bulge = CGPoint(x: 512, y: 470), sigma: CGFloat = 230
func warp(_ p: CGPoint) -> CGPoint {
    let dx = p.x - bulge.x, dy = p.y - bulge.y
    let k = 0.28 * exp(-(dx * dx + dy * dy) / (2 * sigma * sigma))      // push outward near the jelly
    return CGPoint(x: p.x + dx * k, y: p.y + dy * k)
}
ctx.setStrokeColor(color(0xFFFFFF, 0.10))
ctx.setLineWidth(4)
for i in stride(from: 132, through: 900, by: 64) {
    let v = CGFloat(i)
    for vertical in [true, false] {
        let path = CGMutablePath()
        for (n, t) in stride(from: CGFloat(100), through: 924, by: 8).enumerated() {
            let p = warp(vertical ? CGPoint(x: v, y: t) : CGPoint(x: t, y: v))
            if n == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        ctx.addPath(path); ctx.strokePath()
    }
}

// soft glow behind the jelly
ctx.drawRadialGradient(fade(0xFF5C9A, 0.35, 0),
                       startCenter: bulge, startRadius: 0, endCenter: bulge, endRadius: 420, options: [])

// plate
let plate = CGRect(x: 196, y: 214, width: 632, height: 92)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 22, color: color(0x000000, 0.45))
ctx.addEllipse(in: plate); ctx.setFillColor(color(0xE7E2FF)); ctx.fillPath()
ctx.restoreGState()
ctx.addEllipse(in: plate.insetBy(dx: 40, dy: 14)); ctx.setFillColor(color(0xC9C0F2)); ctx.fillPath()

// jelly body
let jr = CGRect(x: 250, y: 236, width: 524, height: 520)
let body = JellyShape.body(in: jr, squash: 0.06, lean: 0.12)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 26, color: color(0x6B0730, 0.55))
ctx.addPath(body); ctx.setFillColor(color(0xE8285F)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(body); ctx.clip()
ctx.drawLinearGradient(gradient([(0xFF7FB0, 0), (0xF23A72, 0.5), (0xB0103F, 1)]),
                       start: CGPoint(x: 512, y: 756), end: CGPoint(x: 512, y: 230), options: [])
// inner depth: darker core lower-right, light scattering upper-left
ctx.drawRadialGradient(fade(0x7A0A2E, 0.45, 0),
                       startCenter: CGPoint(x: 600, y: 330), startRadius: 0,
                       endCenter: CGPoint(x: 600, y: 330), endRadius: 330, options: [])
ctx.drawRadialGradient(fade(0xFFFFFF, 0.38, 0),
                       startCenter: CGPoint(x: 400, y: 640), startRadius: 0,
                       endCenter: CGPoint(x: 400, y: 640), endRadius: 260, options: [])
ctx.restoreGState()
// mould ridges
ctx.saveGState()
ctx.addPath(body); ctx.clip()
for f: CGFloat in [0.36, 0.62] {
    ctx.addPath(JellyShape.ridge(in: jr, at: f, squash: 0.06, lean: 0.12))
    ctx.setStrokeColor(color(0x8E0C38, 0.35)); ctx.setLineWidth(10); ctx.strokePath()
    ctx.addPath(JellyShape.ridge(in: jr, at: f + 0.012, squash: 0.06, lean: 0.12))
    ctx.setStrokeColor(color(0xFFFFFF, 0.22)); ctx.setLineWidth(4); ctx.strokePath()
}
ctx.restoreGState()
// rim light + gloss
ctx.addPath(body); ctx.setStrokeColor(color(0xFFFFFF, 0.28)); ctx.setLineWidth(6); ctx.strokePath()
ctx.addPath(JellyShape.highlight(in: jr, squash: 0.06, lean: 0.12))
ctx.setFillColor(color(0xFFFFFF, 0.85)); ctx.fillPath()
ctx.addEllipse(in: CGRect(x: 610, y: 610, width: 46, height: 30))
ctx.setFillColor(color(0xFFFFFF, 0.55)); ctx.fillPath()

// subtle tile edge
ctx.restoreGState()
ctx.addPath(tilePath); ctx.setStrokeColor(color(0xFFFFFF, 0.10)); ctx.setLineWidth(3); ctx.strokePath()

guard let img = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL,
                                                 UTType.png.identifier as CFString, 1, nil) else { exit(1) }
CGImageDestinationAddImage(dest, img, nil)
exit(CGImageDestinationFinalize(dest) ? 0 : 1)
