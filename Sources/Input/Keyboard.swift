import Cocoa

struct KeyPress {
    let code: Int          // virtual key code
    let isRepeat: Bool
}

/// Key presses WITHOUT any permission, from the keyboard's physical up/down state.
///
/// Every mapped key's state (`CGEventSource.keyState`) is read 250×/s on a dedicated
/// high-priority thread, and each up→down edge is a press. That's all — and it's exact: measured
/// latency is 1–4 ms, even 10 ms taps register, and a full scan costs ~11 µs (0.3% of one core).
///
/// Earlier versions also trusted `CGEventSource.secondsSinceLastEventType(…, .keyDown)` to say
/// "a key was just pressed". Measured directly, that timer often doesn't reset on key presses at
/// all — which is what caused missed keys, "unknown key" centre hits and delays. It's not used.
/// Auto-repeat is generated from the user's own key-repeat delay and rate settings.
final class KeyboardInput {
    var onHotkey: (() -> Void)?

    private let queue = DispatchQueue(label: "jellyscreen.keyboard", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var activity: NSObjectProtocol?
    private let lock = NSLock()
    private var pending: [KeyPress] = []

    // polling-thread state
    private var downSince: [Int: Double] = [:]      // key → when it went down
    private var lastRepeat: [Int: Double] = [:]
    private var ignored = Set<Int>()                 // stuck keys: ignored until they read up
    private var primed = false
    /// A key "held" longer than this is assumed stuck (a lost key-up — remote-control and automation
    /// tools can leave one behind), so it stops repeating until it's released.
    private static let stuckAfter = 6.0
    private static let watched = Array(KeyboardLayout.keys.keys)
    private static let pollHz = 250.0

    func start() {
        guard timer == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                         reason: "JellyScreen reacts to input in real time")
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: 1 / Self.pollHz, leeway: .microseconds(500))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    /// Presses since the last call. Any thread.
    func drain() -> [KeyPress] {
        lock.withLock {
            defer { pending.removeAll() }
            return pending
        }
    }

    private func emit(_ keys: [KeyPress]) {
        guard !keys.isEmpty else { return }
        for k in keys { Diag.count(k.isRepeat ? "key.repeat" : "key.\(k.code)") }
        lock.withLock {
            pending.append(contentsOf: keys)
            if pending.count > 64 { pending.removeFirst(pending.count - 64) }
        }
    }

    private func poll() {
        let now = CACurrentMediaTime()
        var presses: [KeyPress] = []
        for code in Self.watched {
            let isDown = CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code))
            if !primed && isDown { ignored.insert(code) }    // already down at start: not a press
            if ignored.contains(code) {
                if !isDown { ignored.remove(code) }
                continue
            }
            if isDown, let t0 = downSince[code], now - t0 > Self.stuckAfter {
                ignored.insert(code)
                downSince[code] = nil
                lastRepeat[code] = nil
                Log.debug("key \(code) looks stuck (held > \(Int(Self.stuckAfter)) s): ignoring it until it's released")
                continue
            }
            if isDown, downSince[code] == nil {
                downSince[code] = now
                presses.append(KeyPress(code: code, isRepeat: false))
            } else if !isDown, downSince[code] != nil {
                downSince[code] = nil
                lastRepeat[code] = nil
            } else if isDown, let t0 = downSince[code], now - t0 > NSEvent.keyRepeatDelay {
                // held: repeat at the system's key-repeat rate, like the key itself does
                let last = lastRepeat[code] ?? t0 + NSEvent.keyRepeatDelay - NSEvent.keyRepeatInterval
                if now - last >= NSEvent.keyRepeatInterval {
                    lastRepeat[code] = now
                    presses.append(KeyPress(code: code, isRepeat: true))
                }
            }
        }
        primed = true
        guard !presses.isEmpty else { return }
        if presses.contains(where: { $0.code == 0x26 && !$0.isRepeat }) {
            let flags = CGEventSource.flagsState(.combinedSessionState)
            if flags.contains(.maskControl), flags.contains(.maskAlternate), !flags.contains(.maskCommand) {
                DispatchQueue.main.async { [weak self] in self?.onHotkey?() }        // ⌃⌥J
                presses.removeAll { $0.code == 0x26 }
            }
        }
        emit(presses)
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

/// What a key press does to the jelly — the same physical punch for every key, analog in where it
/// lands and how hard: horizontally the key's real position (Q far left, Delete far right), and the
/// key's real distance below the screen sets both how far below the bottom edge it starts and how
/// strong it is (the 6 key hits far harder than the space bar).
final class KeyEffects {
    func schedule(_ key: KeyPress, into q: ImpulseQueue, now: Double, strength: Float) {
        guard strength > 0 else { return }
        let k = KeyboardLayout.keys[key.code] ?? KeyboardLayout.fallback
        let x = 0.5 + (k.x / 15 - 0.5) * Tuning.keyboardWidth
        // physical distance from the screen's bottom edge, in key rows (≈19 mm each); row 0 sits
        // ~1.5 rows below the hinge
        let distance = 1.5 + k.row
        // the hit lands just under the bottom edge (so most of it reaches the screen) — farther
        // rows sit a little lower and spread wider, and are weaker in proportion to their distance
        let y = 1.0 + Tuning.keyRowSpacing * distance
        let proximity = 1 / (1 + Tuning.keyDistanceFalloff * (distance - 1.5))
        var dv = Tuning.keyDV * strength * proximity
        if key.isRepeat { dv *= 0.7 }
        let radius = Tuning.keyRadius + 0.012 * k.row
        let duration = 0.05 + 0.005 * Double(k.row)
        let delay = 0.006 * Double(k.row)                     // farther keys arrive a touch later
        // wide keys push across their width
        let span = (k.width - 1) / 15 * Tuning.keyboardWidth
        let count = max(1, Int((k.width / 1.5).rounded()))
        for i in 0..<count {
            let t = count == 1 ? 0 : Float(i) / Float(count - 1) - 0.5
            q.add(ImpulseSpec(pos: [x + t * span, y], radius: radius, dv: dv / Float(count).squareRoot(),
                              dir: [0, -0.8], radial: 1, duration: duration), now: now, delay: delay)
        }
    }
}
