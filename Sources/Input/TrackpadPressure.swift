import Foundation
import QuartzCore

/// Raw finger pressure from the trackpad, read straight from the multitouch driver through the
/// private MultitouchSupport framework (what gesture utilities use). Needs no permission, and works
/// whichever app is frontmost — unlike NSEvent pressure events, which only reach the app under the
/// cursor.
///
/// Raw pressure units vary by trackpad, so values are normalised against how hard you usually
/// click: 1.0 ≈ an ordinary click, a light tap is well below, a Force Touch press well above.
final class TrackpadPressure {
    private typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias Callback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias RegisterFn = @convention(c) (UnsafeMutableRawPointer, Callback) -> Void
    private typealias StartFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void

    // MTTouch layout (96 bytes): …, float zTotal @48, float pressure @52, …
    private static let touchStride = 96
    private static let pressureOffset = 52

    fileprivate static let shared = TrackpadPressure()
    private let lock = NSLock()
    private var raw: Float = 0                 // current max finger pressure (raw units)
    private var clickLevel: Float = 0          // typical raw pressure at the moment of a click
    private var devices: CFArray?
    private(set) var isAvailable = false

    /// Starts listening (once). Safe to call repeatedly.
    static func start() -> TrackpadPressure {
        shared.startIfNeeded()
        return shared
    }

    private func startIfNeeded() {
        guard devices == nil else { return }
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let h = dlopen(path, RTLD_NOW),
              let c = dlsym(h, "MTDeviceCreateList"), let r = dlsym(h, "MTRegisterContactFrameCallback"),
              let s = dlsym(h, "MTDeviceStart") else { Log.info("Trackpad pressure unavailable"); return }
        guard let list = unsafeBitCast(c, to: CreateListFn.self)()?.takeRetainedValue() else { return }
        devices = list                                      // keep the devices alive
        let register = unsafeBitCast(r, to: RegisterFn.self), start = unsafeBitCast(s, to: StartFn.self)
        let callback: Callback = { _, touches, count, _, _ in
            var maxP: Float = 0
            if let t = touches {
                for i in 0..<Int(count) {
                    let p = t.load(fromByteOffset: i * TrackpadPressure.touchStride + TrackpadPressure.pressureOffset, as: Float.self)
                    if p.isFinite { maxP = max(maxP, p) }
                }
            }
            TrackpadPressure.shared.update(maxP)
            return 0
        }
        for i in 0..<CFArrayGetCount(list) {
            guard let dev = CFArrayGetValueAtIndex(list, i) else { continue }
            let ptr = UnsafeMutableRawPointer(mutating: dev)
            register(ptr, callback)
            start(ptr, 0)
        }
        isAvailable = CFArrayGetCount(list) > 0
    }

    private func update(_ p: Float) { lock.withLock { raw = p } }

    /// Normalised pressure right now (0 = not touching, ≈1 = an ordinary click).
    var level: Float {
        lock.withLock {
            if raw <= 0 { return 0 }
            return clickLevel > 0 ? raw / clickLevel : 1          // nothing learned yet: treat as ordinary
        }
    }

    /// Call at each click: learns how hard this person usually clicks.
    func noteClick() {
        lock.withLock {
            guard raw > 0 else { return }
            clickLevel = clickLevel == 0 ? raw : clickLevel * 0.85 + raw * 0.15
        }
    }
}
