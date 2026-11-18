import Cocoa
import MetalKit

/// The borderless window covering the WHOLE display (menu bar and Dock included) that the jelly is
/// drawn into. Clicks pass straight through it. It's transparent until the first captured frame
/// arrives, so a missing capture can never black out the screen.
final class OverlayWindow: NSWindow {
    private(set) var metalView: MTKView

    init(display: DisplayInfo, device: MTLDevice) {
        metalView = OverlayWindow.makeView(size: display.frame.size, device: device)
        super.init(contentRect: display.frame, styleMask: .borderless, backing: .buffered, defer: false)
        // Above everything that can appear on screen (menus, Spotlight, Notification Center,
        // the Dock, screen savers), so nothing ever pokes out of the jelly.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)) + 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        animationBehavior = .none                    // no fade on show/hide: changes must be instant
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        setFrame(display.frame, display: false)
        contentView = metalView
    }

    /// Swap in a brand-new drawing view (same window, so the capture still excludes it). Used to
    /// recover when WindowServer stops showing this view's frames — measured after dragging a
    /// window in Mission Control.
    func replaceMetalView() -> MTKView {
        let fresh = OverlayWindow.makeView(size: frame.size, device: metalView.device)
        fresh.delegate = metalView.delegate
        metalView = fresh
        contentView = fresh
        return fresh
    }

    private static func makeView(size: NSSize, device: MTLDevice?) -> MTKView {
        let v = MTKView(frame: NSRect(origin: .zero, size: size), device: device)
        v.colorPixelFormat = .bgra8Unorm
        v.colorspace = CGColorSpace(name: CGColorSpace.displayP3)      // matches the capture
        v.framebufferOnly = true
        v.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        v.layer?.isOpaque = false
        // the app's display link drives frames (so the engine keeps running while this window is off
        // screen); each picture is drawn by calling draw() on this view
        v.isPaused = true
        v.enableSetNeedsDisplay = false
        return v
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
