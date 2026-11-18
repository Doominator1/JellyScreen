import Foundation

/// Console logging. The UI never shows status text (DESIGN.md rule 6); diagnostics go here.
/// Verbose output: `JELLYSCREEN_DEBUG=1 build/JellyScreen.app/Contents/MacOS/JellyScreen`
enum Log {
    static let verbose = ProcessInfo.processInfo.environment["JELLYSCREEN_DEBUG"] != nil

    static func info(_ message: @autoclosure () -> String) {
        print("[JellyScreen] \(message())")
        fflush(stdout)
    }

    static func debug(_ message: @autoclosure () -> String) {
        if verbose { info(message()) }
    }
}

/// Per-second event counters for diagnosing load (`JELLYSCREEN_DEBUG=1`). No-ops otherwise.
enum Diag {
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]
    private static var maxima: [String: Double] = [:]

    /// Track the largest value seen this second (e.g. a stall in ms).
    static func max(_ name: String, _ value: Double) {
        guard Log.verbose else { return }
        lock.withLock { maxima[name] = Swift.max(maxima[name] ?? 0, value) }
    }
    private static var lastPrint = 0.0

    static func count(_ name: String) {
        guard Log.verbose else { return }
        lock.withLock { counts[name, default: 0] += 1 }
    }

    /// Call often (e.g. every display frame); prints and resets once a second.
    static func tick(_ now: Double, _ extra: @autoclosure () -> String = "") {
        guard Log.verbose, now - lastPrint >= 1 else { return }
        lastPrint = now
        let line = lock.withLock { () -> String in
            defer { counts.removeAll(); maxima.removeAll() }
            let c = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            let m = maxima.sorted { $0.key < $1.key }.map { String(format: "%@=%.0fms", $0.key, $0.value) }
            return (c + m).joined(separator: " ")
        }
        Log.info("per-second: \(line) \(extra())")
    }
}
