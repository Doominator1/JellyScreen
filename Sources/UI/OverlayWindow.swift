import Cocoa
import MetalKit

/// The borderless window covering the WHOLE display (menu bar and Dock included) that the jelly is
/// drawn into. Clicks pass straight through it. It's transparent until the first captured frame
/// arrives, so a missing capture can never black out the screen.
final class OverlayWindow: NSWindow {
    let metalView: MTKView

    init(display: DisplayInfo, device: MTLDevice) {
        metalView = MTKView(frame: NSRect(origin: .zero, size: display.frame.size), device: device)
        super.init(contentRect: display.frame, styleMask: .borderless, backing: .buffered, defer: false)
        // Above everything that can appear on screen (menus, Spotlight, Notification Center,
        // the Dock, screen savers), so nothing ever pokes out of the jelly.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)) + 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        setFrame(display.frame, display: false)

        metalView.colorPixelFormat = .bgra8Unorm
        metalView.colorspace = CGColorSpace(name: CGColorSpace.displayP3)      // matches the capture
        metalView.framebufferOnly = true
        metalView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        metalView.layer?.isOpaque = false
        metalView.preferredFramesPerSecond = display.maxFPS
        metalView.isPaused = true
        contentView = metalView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
