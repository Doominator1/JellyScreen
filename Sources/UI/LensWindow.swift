import Cocoa
import MetalKit

/// A small click-through window that carries the cursor lens while the main overlay is hidden
/// (passthrough). It renders the same shader over the same captured image, just for a little
/// square around the cursor, so it's pixel-identical to the full overlay there.
final class LensWindow: NSWindow {
    let metalView: MTKView

    init(side: CGFloat, device: MTLDevice, level: NSWindow.Level) {
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        metalView = MTKView(frame: rect, device: device)
        super.init(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        self.level = level
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        animationBehavior = .none                    // no fade on show/hide: changes must be instant
        alphaValue = 0
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        metalView.colorPixelFormat = .bgra8Unorm
        metalView.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        metalView.framebufferOnly = true
        metalView.layer?.isOpaque = false
        metalView.isPaused = true                    // drawn on demand by the engine
        metalView.enableSetNeedsDisplay = false
        // present in step with window changes (see JellyEngine: no presented-handlers needed)
        (metalView.layer as? CAMetalLayer)?.presentsWithTransaction = true
        contentView = metalView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
