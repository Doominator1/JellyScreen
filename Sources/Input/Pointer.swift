import Cocoa
import simd

/// The mouse / trackpad: position, velocity, how hard it's pressed, clicks and Force Touch clicks.
///
/// Clicks come from NSEvent global + local monitors (every app, no permission needed). Trackpad
/// pressure and Force Touch stages are only delivered to the app under the cursor, so they also
/// come from a listen-only event tap, created as soon as InputPermission is granted.
final class PointerInput {
    enum Event {
        case click(pressure: Float)     // 0…1 (a mouse reports 1)
        case forceClick                 // trackpad pressed through to the deep "Force Touch" click
    }

    struct Sample {
        var position: SIMD2<Float>      // uv
        var velocity: SIMD2<Float>      // uv/s, smoothed
        var isDown: Bool
        var pressure: Float             // 0…1 while down
    }

    private var monitors: [Any] = []
    private var pressureTap: CFMachPort?
    private var lastTapAttempt = 0.0
    private var events: [Event] = []
    private var down = false
    private var pressure: Float = 0
    private var stage = 0
    private var lastPosition: SIMD2<Float>?
    private var velocity = SIMD2<Float>(0, 0)

    func start() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .pressure]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e) }) {
            monitors.append(g)
        }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e); return e }) {
            monitors.append(l)
        }
    }

    private func startPressureTap() {
        guard pressureTap == nil, InputPermission.isGranted else { return }
        let mask = CGEventMask(1) << 34                     // NSEvent.EventType.pressure
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info = info else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<PointerInput>.fromOpaque(info).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.pressureTap { CGEvent.tapEnable(tap: t, enable: true) }
            } else if type.rawValue == 34, let ns = NSEvent(cgEvent: event) {
                me.handle(ns)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                        eventsOfInterest: mask, callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        pressureTap = t
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    /// Clicks and Force Touch clicks since the last call. Main thread.
    func drainEvents() -> [Event] {
        if pressureTap == nil {
            let now = CACurrentMediaTime()
            if now - lastTapAttempt > 1 { lastTapAttempt = now; startPressureTap() }
        }
        // safety net: a release we never saw shouldn't leave us "down"
        if down && (NSEvent.pressedMouseButtons & 1) == 0 { down = false; pressure = 0; stage = 0 }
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
        return Sample(position: p, velocity: velocity, isDown: down, pressure: down ? pressure : 0)
    }

    private func handle(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown:
            down = true
            // a Force Touch trackpad has already reported stage-1 pressure; a mouse reports 1
            pressure = e.pressure > 0 ? max(pressure, e.pressure) : 1
            events.append(.click(pressure: pressure))
        case .leftMouseUp:
            down = false; pressure = 0; stage = 0
        case .leftMouseDragged:
            if stage == 0 && e.pressure > 0 { pressure = e.pressure }
        case .pressure:
            // stage 1 = normal click (pressure 0…1 within it), stage 2 = Force Touch click
            pressure = e.stage >= 2 ? 1 : max(0, min(1, e.pressure))
            if e.stage >= 2 && stage < 2 { events.append(.forceClick) }
            stage = e.stage
        default:
            break
        }
        if events.count > 16 { events.removeFirst() }
    }
}
