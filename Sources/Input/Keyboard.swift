import Cocoa

struct KeyPress {
    let code: Int          // virtual key code, or -1 = "some key" (no Input Monitoring permission)
    let isRepeat: Bool
}

/// Key presses from a listen-only event tap (needs Input Monitoring), plus the ⌃⌥J shortcut.
/// Without the permission it still notices *that* a key was pressed, via the system's key timer.
final class KeyboardInput {
    var onHotkey: (() -> Void)?
    private(set) var isTapActive = false
    private var tap: CFMachPort?
    private var pending: [KeyPress] = []
    private var lastSinceKey = Double.infinity
    private var fallbackCountdown = 0

    func start() {
        guard !isTapActive else { return }
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        let mask = CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info = info else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<KeyboardInput>.fromOpaque(info).takeUnretainedValue()
            me.handle(type, event)
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                        eventsOfInterest: mask, callback: callback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.info("Typing: no Input Monitoring permission — key positions and ⌃⌥J need it "
                     + "(System Settings › Privacy & Security › Input Monitoring › JellyScreen).")
            return
        }
        tap = t
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        isTapActive = true
    }

    /// Presses since the last call. Main thread.
    func drain() -> [KeyPress] {
        if !isTapActive { pollFallback() }
        defer { pending.removeAll() }
        return pending
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return
        }
        guard type == .keyDown else { return }
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let f = event.flags
        if code == 0x26, !isRepeat, f.contains(.maskControl), f.contains(.maskAlternate), !f.contains(.maskCommand) {
            onHotkey?()           // ⌃⌥J
            return
        }
        pending.append(KeyPress(code: code, isRepeat: isRepeat))
        if pending.count > 32 { pending.removeFirst() }
    }

    private func pollFallback() {
        let since = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        if since < lastSinceKey - 0.0005 { fallbackCountdown = 2 }
        lastSinceKey = since
        if fallbackCountdown > 0 {
            fallbackCountdown -= 1
            if fallbackCountdown == 0 { pending.append(KeyPress(code: -1, isRepeat: false)) }
        }
    }
}

/// Where each key physically sits on a Mac laptop keyboard (US/ISO layout), in key units across
/// a 15-unit-wide board. Row 0 (function keys) is nearest the screen.
enum KeyboardLayout {
    struct Key { let x: Float; let row: Float; let width: Float }

    static let keys: [Int: Key] = {
        var m: [Int: Key] = [:]
        func row(_ r: Float, _ entries: [(Int, Float, Float)]) { for (c, x, w) in entries { m[c] = Key(x: x, row: r, width: w) } }
        row(0, [(0x35, 0.75, 1.5), (0x7A, 2, 1), (0x78, 3, 1), (0x63, 4, 1), (0x76, 5, 1), (0x60, 6, 1), (0x61, 7, 1),
                (0x62, 8, 1), (0x64, 9, 1), (0x65, 10, 1), (0x6D, 11, 1), (0x67, 12, 1), (0x6F, 13, 1)])
        row(1, [(0x32, 0.5, 1), (0x12, 1.5, 1), (0x13, 2.5, 1), (0x14, 3.5, 1), (0x15, 4.5, 1), (0x17, 5.5, 1),
                (0x16, 6.5, 1), (0x1A, 7.5, 1), (0x1C, 8.5, 1), (0x19, 9.5, 1), (0x1D, 10.5, 1), (0x1B, 11.5, 1),
                (0x18, 12.5, 1), (0x33, 14, 2)])
        row(2, [(0x30, 0.75, 1.5), (0x0C, 2, 1), (0x0D, 3, 1), (0x0E, 4, 1), (0x0F, 5, 1), (0x11, 6, 1), (0x10, 7, 1),
                (0x20, 8, 1), (0x22, 9, 1), (0x1F, 10, 1), (0x23, 11, 1), (0x21, 12, 1), (0x1E, 13, 1), (0x2A, 14.25, 1.5)])
        row(3, [(0x00, 2.25, 1), (0x01, 3.25, 1), (0x02, 4.25, 1), (0x03, 5.25, 1), (0x05, 6.25, 1), (0x04, 7.25, 1),
                (0x26, 8.25, 1), (0x28, 9.25, 1), (0x25, 10.25, 1), (0x29, 11.25, 1), (0x27, 12.25, 1), (0x24, 13.875, 2.25)])
        row(4, [(0x0A, 1.8, 1), (0x06, 2.75, 1), (0x07, 3.75, 1), (0x08, 4.75, 1), (0x09, 5.75, 1), (0x0B, 6.75, 1),
                (0x2D, 7.75, 1), (0x2E, 8.75, 1), (0x2B, 9.75, 1), (0x2F, 10.75, 1), (0x2C, 11.75, 1), (0x7E, 14, 1)])
        row(5, [(0x31, 7.25, 6), (0x7B, 13.5, 1), (0x7D, 14, 1), (0x7C, 14.5, 1)])
        return m
    }()

    static let fallback = Key(x: 7.5, row: 3, width: 1)
}

/// What each key does to the jelly. Every hit starts where the key physically is: horizontally
/// under its spot on the screen, and further below the bottom edge the further its row is from
/// the screen (so far rows land softer, wider and a touch later).
final class KeyEffects {
    private var lastPress = 0.0
    private var interval = 0.3

    func schedule(_ key: KeyPress, into q: ImpulseQueue, now: Double, strength: Float) {
        guard strength > 0 else { return }
        let k = KeyboardLayout.keys[key.code] ?? KeyboardLayout.fallback
        let x = 0.5 + (k.x / 15 - 0.5) * Tuning.keyboardWidth
        let y = 1.02 + Tuning.keyRowSpacing * k.row

        // fast typing: each key a little softer so a burst doesn't saturate the jelly
        interval = interval * 0.7 + min(now - lastPress, 1.0) * 0.3
        lastPress = now
        var g = strength * Float(min(max(interval / 0.18, 0.45), 1.0))
        if key.isRepeat { g *= 0.45 }
        let delay = Double(k.row) * 0.012
        let dv = Tuning.keyDV * g

        switch key.code {
        case 0x31:                                   // space: a wide trampoline bounce
            for dx: Float in [-0.16, -0.08, 0, 0.08, 0.16] {
                q.add(ImpulseSpec(pos: [x + dx, y], radius: 0.12, dv: dv * 0.55, dir: [0, -1], radial: 0.25,
                                  duration: 0.07), now: now, delay: delay)
            }
        case 0x24, 0x4C:                             // return: a big slam up the screen
            q.add(ImpulseSpec(pos: [x, y], radius: 0.2, dv: dv * 1.9, dir: [0, -1], radial: 0.6, duration: 0.08),
                  now: now, delay: delay)
        case 0x33, 0x75:                             // delete: sucks the jelly back toward the key
            q.add(ImpulseSpec(pos: [x, y], radius: 0.16, dv: dv, dir: [0, 0.3], radial: -1, duration: 0.08),
                  now: now, delay: delay)
        case 0x30:                                   // tab: a shove to the right
            q.add(ImpulseSpec(pos: [x, y - 0.1], radius: 0.35, dv: dv * 0.8, dir: [1, 0], radial: 0.2, duration: 0.07),
                  now: now, delay: delay)
        case 0x7B, 0x7C, 0x7D, 0x7E:                 // arrows: slide the jelly that way
            let dir: SIMD2<Float> = key.code == 0x7B ? [-1, 0] : key.code == 0x7C ? [1, 0] : key.code == 0x7D ? [0, 1] : [0, -1]
            q.add(ImpulseSpec(pos: [x, y - 0.15], radius: 0.45, dv: dv * 0.75, dir: dir, radial: 0, duration: 0.06),
                  now: now, delay: delay)
        case 0x35:                                   // escape: a quick shiver
            for i in 0..<4 {
                q.add(ImpulseSpec(pos: [x, y - 0.2], radius: 0.3, dv: dv * 0.4, dir: [i % 2 == 0 ? 1 : -1, 0], radial: 0,
                                  duration: 0.04), now: now, delay: delay + 0.05 * Double(i))
            }
        default:                                     // a punch up from the key
            let rowFalloff = 1 - 0.07 * k.row
            let radius = 0.075 + 0.012 * k.row
            let duration = 0.045 + 0.006 * Double(k.row)
            let xs: [Float] = k.width >= 2 ? [x - 0.025, x + 0.025] : [x]
            for kx in xs {
                q.add(ImpulseSpec(pos: [kx, y], radius: radius, dv: dv * rowFalloff / Float(xs.count).squareRoot(),
                                  dir: [0, -0.8], radial: 1, duration: duration), now: now, delay: delay)
            }
        }
    }
}
