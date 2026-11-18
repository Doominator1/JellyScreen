import Cocoa
import simd

/// The mouse / trackpad: position, velocity, how hard it's pressed, clicks and Force Touch clicks.
/// Pressure comes from a listen-only event tap on mouse and pressure events (no permission needed
/// for mouse events). If the tap can't be created, it falls back to plain button polling.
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

    private var tap: CFMachPort?
    private var events: [Event] = []
    private var down = false
    private var pressure: Float = 0
    private var stage = 0
    private var lastPosition: SIMD2<Float>?
    private var velocity = SIMD2<Float>(0, 0)
    private var polledDown = false

    func start() {
        let types: [UInt32] = [CGEventType.leftMouseDown.rawValue, CGEventType.leftMouseUp.rawValue,
                               CGEventType.leftMouseDragged.rawValue, 34 /* NSEvent.EventType.pressure */]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1)) }
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info = info else { return Unmanaged.passUnretained(event) }
            Unmanaged<PointerInput>.fromOpaque(info).takeUnretainedValue().handle(type, event)
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                        eventsOfInterest: mask, callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.info("Pointer: no event tap; trackpad pressure unavailable")
            return
        }
        tap = t
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    /// Clicks and Force Touch clicks since the last call. Main thread.
    func drainEvents() -> [Event] {
        if tap == nil {                                   // fallback: edge-detect the button
            let isDown = (NSEvent.pressedMouseButtons & 1) != 0
            if isDown && !polledDown { events.append(.click(pressure: 1)) }
            polledDown = isDown
            down = isDown
            pressure = isDown ? 0.6 : 0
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
        return Sample(position: p, velocity: velocity, isDown: down, pressure: down ? pressure : 0)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
        case .leftMouseDown:
            down = true
            let p = Float(event.getDoubleValueField(.mouseEventPressure))
            pressure = p > 0 ? p : 1
            events.append(.click(pressure: pressure))
        case .leftMouseUp:
            down = false; pressure = 0; stage = 0
        case .leftMouseDragged:
            if stage == 0 {
                let p = Float(event.getDoubleValueField(.mouseEventPressure))
                if p > 0 { pressure = p }
            }
        default:
            guard type.rawValue == 34, let ns = NSEvent(cgEvent: event), ns.type == .pressure else { return }
            // stage 1 = normal click (pressure 0…1 within it), stage 2 = Force Touch click
            pressure = ns.stage >= 2 ? 1 : max(0, min(1, ns.pressure))
            if ns.stage >= 2 && stage < 2 { events.append(.forceClick) }
            stage = ns.stage
        }
        if events.count > 16 { events.removeFirst() }
    }
}
