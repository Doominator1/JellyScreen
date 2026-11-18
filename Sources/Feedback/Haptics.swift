import Cocoa

/// The trackpad's Taptic Engine, driven directly through the private MultitouchSupport actuator
/// API (works without a finger on the pad), with the public API as a fallback.
final class TrackpadActuator {
    private typealias CreateFn = @convention(c) (UInt64) -> UnsafeMutableRawPointer?
    private typealias OpenFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias ActuateFn = @convention(c) (UnsafeMutableRawPointer, Int32, UInt32, Float, Float) -> Int32

    /// Actuation patterns understood by the trackpad.
    enum Pattern: Int32 { case weakClick = 1, strongClick = 2, lightTap = 4, mediumTap = 5, strongTap = 6 }

    private var actuators: [UnsafeMutableRawPointer] = []
    private var actuate: ActuateFn?
    private var lastFire = 0.0

    init() {
        // dlopen/dlsym rather than linking the private framework
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let h = dlopen(path, RTLD_NOW),
              let c = dlsym(h, "MTActuatorCreateFromDeviceID"), let o = dlsym(h, "MTActuatorOpen"),
              let a = dlsym(h, "MTActuatorActuate") else { return }
        let create = unsafeBitCast(c, to: CreateFn.self), open = unsafeBitCast(o, to: OpenFn.self)
        actuate = unsafeBitCast(a, to: ActuateFn.self)
        // The trackpad's "Multitouch ID" differs per Mac, so read it from the registry.
        var ids = Self.registryIDs("AppleMultitouchDevice", "Multitouch ID")
        for id in Self.registryIDs("AppleMultitouchTrackpadHIDEventDriver", "mt-device-id") where !ids.contains(id) { ids.append(id) }
        if ids.isEmpty { ids = [0x200000001000000] }
        for id in ids { if let ref = create(id), open(ref) == 0 { actuators.append(ref) } }
        Log.debug(actuators.isEmpty ? "haptics: public API fallback (needs a finger on the trackpad)" : "haptics: actuator ready")
    }

    func fire(_ pattern: Pattern) {
        let now = CACurrentMediaTime()
        guard now - lastFire > 0.045 else { return }
        lastFire = now
        var ok = false
        if let actuate = actuate { for r in actuators where actuate(r, pattern.rawValue, 0, 0, 0) == 0 { ok = true } }
        if !ok { NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now) }
    }

    private static func registryIDs(_ cls: String, _ key: String) -> [UInt64] {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) == KERN_SUCCESS else { return [] }
        var out: [UInt64] = []
        var s = IOIteratorNext(it)
        while s != 0 {
            if let n = IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber {
                out.append(n.uint64Value)
            }
            IOObjectRelease(s)
            s = IOIteratorNext(it)
        }
        IOObjectRelease(it)
        return out
    }
}

/// Decides when the jelly should be felt: hard hits, things on screen starting or stopping,
/// knocks to the laptop, and light ticks while it wobbles.
final class HapticDirector {
    struct Frame {
        var now: Double
        var jellySpeed: Float          // mean |velocity| over the jelly
        var motionAccel: Float         // mean screen-motion acceleration
        var clicks: [PointerInput.Event]
        var shake: Float               // g
    }

    private lazy var actuator = TrackpadActuator()
    private var previousSpeed: Float = 0
    private var lastFire = 0.0, lastShake = 0.0, lastDebug = 0.0
    private var peaks = (speed: Float(0), jump: Float(0), motion: Float(0))

    /// `sensitivity` 0…1; 0 disables.
    func update(_ f: Frame, sensitivity: Float) {
        let jump = f.jellySpeed - previousSpeed
        previousSpeed = f.jellySpeed
        logPeaks(f, jump)
        guard sensitivity > 0.02 else { return }
        let k = 1 / (0.2 + sensitivity)                 // higher sensitivity → lower thresholds

        for c in f.clicks {
            if case .click = c { actuator.fire(.mediumTap); lastFire = f.now; return }
        }
        if f.shake > Tuning.hapticShake * k, f.now - lastShake > 0.15 {
            actuator.fire(.strongTap); lastFire = f.now; lastShake = f.now; return
        }
        guard f.now - lastFire > 0.07 else { return }
        let jumpThr = Tuning.hapticJump * k, motionThr = Tuning.hapticMotion * k
        if jump > jumpThr * 4 || f.motionAccel > motionThr * 4 {
            actuator.fire(sensitivity > 0.7 ? .strongTap : .mediumTap); lastFire = f.now
        } else if jump > jumpThr || f.motionAccel > motionThr {
            actuator.fire(sensitivity > 0.5 ? .mediumTap : .lightTap); lastFire = f.now
        } else if f.jellySpeed > Tuning.hapticWobble * k,
                  f.now - lastFire > Double(max(0.12, 0.45 - f.jellySpeed * 60)) {
            actuator.fire(.lightTap); lastFire = f.now
        }
    }

    private func logPeaks(_ f: Frame, _ jump: Float) {
        guard Log.verbose else { return }
        peaks = (max(peaks.speed, f.jellySpeed), max(peaks.jump, jump), max(peaks.motion, f.motionAccel))
        if f.now - lastDebug > 1 {
            Log.debug(String(format: "levels: jelly speed %.5f  jump %.5f  screen-motion accel %.3f",
                             peaks.speed, peaks.jump, peaks.motion))
            peaks = (0, 0, 0)
            lastDebug = f.now
        }
    }
}
