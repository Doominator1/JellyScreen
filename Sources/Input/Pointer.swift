import Cocoa
import simd

/// The mouse / trackpad: position, velocity, how hard it's pressed, clicks and Force Touch clicks.
/// All permissionless: clicks come from NSEvent global + local monitors, pressure from the raw
/// trackpad driver (TrackpadPressure). A mouse has no pressure and counts as an ordinary click.
final class PointerInput {
    enum Event {
        case click(pressure: Float)     // 0…1: light tap … hard click
        case forceClick                 // pressed through to a Force Touch
    }

    struct Sample {
        var position: SIMD2<Float>      // uv
        var velocity: SIMD2<Float>      // uv/s, smoothed
        var isDown: Bool
        var pressure: Float             // 0…1 while down
    }

    private var monitors: [Any] = []
    private var events: [Event] = []
    private var down = false
    private var forceFired = false
    private var lastPosition: SIMD2<Float>?
    private var velocity = SIMD2<Float>(0, 0)
    private let trackpad = TrackpadPressure.start()

    func start() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e) }) {
            monitors.append(g)
        }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e); return e }) {
            monitors.append(l)
        }
    }

    /// Clicks and Force Touch clicks since the last call. Main thread.
    func drainEvents() -> [Event] {
        if down && (NSEvent.pressedMouseButtons & 1) == 0 { down = false }      // missed release
        if down, !forceFired, trackpad.level > Tuning.forceTouchLevel {
            forceFired = true
            events.append(.forceClick)
        }
        defer { events.removeAll() }
        return events
    }

    func sample(display: DisplayInfo, dt: Float) -> Sample {
        let p = display.uv(NSEvent.mouseLocation)
        if let last = lastPosition {
            var raw = (p - last) / max(dt, 1e-3)
            let m = simd_length(raw)
            if m > Tuning.mouseVelocityClamp { raw *= Tuning.mouseVelocityClamp / m }   // e.g. jumping displays
            velocity += (raw - velocity) * 0.35
            if simd_length(velocity) < Tuning.mouseVelocityDeadzone { velocity = .zero }
        }
        lastPosition = p
        return Sample(position: p, velocity: velocity, isDown: down, pressure: down ? currentPressure() : 0)
    }

    /// 0…1, where an ordinary click ≈ 0.5 and a Force Touch reaches 1. A mouse reads 0.5.
    private func currentPressure() -> Float {
        let level = trackpad.level
        return level > 0 ? min(level * 0.5, 1) : 0.5
    }

    private func handle(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown:
            down = true
            forceFired = false
            let p = currentPressure()
            trackpad.noteClick()
            events.append(.click(pressure: p))
        case .leftMouseUp:
            down = false
        default:
            break
        }
        if events.count > 16 { events.removeFirst() }
    }
}
