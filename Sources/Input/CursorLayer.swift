import Cocoa
import Metal

/// "Cursor in the jelly": hides the real cursor and hands the engine the current cursor image so
/// it can be drawn *inside* the warped screen.
///
/// Hiding the cursor while another app is frontmost uses the long-standing WindowServer connection
/// property "SetsCursorInBackground". If that isn't available, the real cursor stays visible and
/// nothing is drawn (never a double cursor). WindowServer restores the cursor if we crash.
final class CursorLayer {
    struct Image {
        let texture: MTLTexture
        let hotSpot: CGPoint          // points from the image's top-left
        let size: CGSize              // points
    }

    private(set) var isHidden = false
    private var hideCount = 0               // CGDisplayHideCursor calls to undo when showing again
    private let canHideInBackground: Bool
    private var isVisibleFn: (@convention(c) () -> Int32)?
    private var lastCheck = 0.0
    private var image: Image?
    private var imageKey: Int?
    /// Bumps whenever the cursor image changes, so the engine only redraws for real changes.
    private(set) var imageVersion = 0
    private var lastPoll = 0.0

    init() {
        typealias ConnFn = @convention(c) () -> Int32
        typealias SetPropFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let c = dlsym(rtldDefault, "_CGSDefaultConnection") ?? dlsym(rtldDefault, "CGSMainConnectionID"),
              let s = dlsym(rtldDefault, "CGSSetConnectionProperty") else {
            canHideInBackground = false
            return
        }
        if let v = dlsym(rtldDefault, "CGCursorIsVisible") { isVisibleFn = unsafeBitCast(v, to: (@convention(c) () -> Int32).self) }
        let conn = unsafeBitCast(c, to: ConnFn.self)()
        let r = unsafeBitCast(s, to: SetPropFn.self)(conn, conn, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        canHideInBackground = r == 0
        if !canHideInBackground { Log.info("Cursor: can't hide the cursor in the background on this system") }
    }

    /// Whether the real cursor is showing right now. System UI such as Mission Control can force it
    /// back on; while it is, the engine doesn't draw its own, so there is never a second cursor.
    var isRealCursorVisible: Bool {
        guard let visible = isVisibleFn else { return !isHidden }
        return visible() != 0
    }

    /// Hide (or show) the real cursor. Idempotent. While hidden, it re-checks a few times a second:
    /// app switches and cursor changes can make WindowServer show it again behind our back.
    func setHidden(_ hide: Bool) {
        let target = hide && canHideInBackground
        if target && isHidden {
            let now = CACurrentMediaTime()
            if now - lastCheck > 0.25, let visible = isVisibleFn {
                lastCheck = now
                // System UI (Mission Control, etc.) forces the cursor back on, effectively resetting
                // the hide count. Re-hide WITHOUT stacking: undo our recorded hides (harmless if the
                // system already cleared them), then hide exactly once. Stacking extra hides behind a
                // cap is what left the real cursor showing after Mission Control closed.
                if visible() != 0 {
                    for _ in 0..<hideCount { CGDisplayShowCursor(CGMainDisplayID()) }
                    CGDisplayHideCursor(CGMainDisplayID())
                    hideCount = 1
                }
            }
            return
        }
        guard target != isHidden else { return }
        if target {
            CGDisplayHideCursor(CGMainDisplayID())
            hideCount = 1
        } else {
            for _ in 0..<max(hideCount, 1) { CGDisplayShowCursor(CGMainDisplayID()) }
            hideCount = 0
        }
        isHidden = target
    }

    /// The current system cursor as a texture, refreshed ~10×/s. Main thread.
    func currentImage(device: MTLDevice, now: Double) -> Image? {
        if now - lastPoll > 0.1 {
            lastPoll = now
            refresh(device: device)
        }
        return image
    }

    private func refresh(device: MTLDevice) {
        guard let cursor = NSCursor.currentSystem else { return }
        let ns = cursor.image
        let key = ns.tiffRepresentation?.hashValue ?? 0
        guard key != imageKey else { return }
        let scale: CGFloat = 2
        let w = max(1, Int(ns.size.width * scale)), h = max(1, Int(ns.size.height * scale))
        var rect = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
        guard let cg = ns.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        guard let tex = device.makeTexture(descriptor: td), let data = ctx.data else { return }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
        image = Image(texture: tex, hotSpot: cursor.hotSpot, size: ns.size)
        imageKey = key
        imageVersion += 1
    }
}
