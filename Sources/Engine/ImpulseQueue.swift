import Foundation
import simd

/// A short push on the jelly, described in physical terms. The queue turns it into per-frame
/// `Impulse`s with a smooth envelope that delivers `dv` (uv/s) at its centre in total.
struct ImpulseSpec {
    var pos: SIMD2<Float>
    var radius: Float
    var dv: Float
    var dir = SIMD2<Float>(0, 0)     // directional part
    var radial: Float = 1            // +1 pushes outward, −1 sucks inward
    var duration: Double = 0.045
}

/// Schedules impulses from every input (clicks, keys, the switch-on wobble). Main thread only.
final class ImpulseQueue {
    private struct Pending { var start: Double; var spec: ImpulseSpec; var applied = false }
    private var pending: [Pending] = []
    private static let capacity = 96

    func add(_ spec: ImpulseSpec, now: Double, delay: Double = 0) {
        pending.append(Pending(start: now + delay, spec: spec))
        if pending.count > ImpulseQueue.capacity { pending.removeFirst(pending.count - ImpulseQueue.capacity) }
    }

    func clear() { pending.removeAll() }

    var isEmpty: Bool { pending.isEmpty }

    /// Impulses acting this frame. Each one lands at least once even if a frame was skipped.
    func active(now: Double) -> [Impulse] {
        var out: [Impulse] = []
        for i in pending.indices where pending[i].start <= now && out.count < GPUTypes.maxImpulses {
            let s = pending[i].spec
            let t = (now - pending[i].start) / s.duration
            let envelope: Float = t < 1 ? Float(sin(Double.pi * max(t, 0.15))) : 0.7
            // ∫ sin(πt) dt over the duration = 0.637 · duration
            let strength = s.dv / (0.637 * Float(s.duration)) * envelope
            out.append(Impulse(pos: s.pos, dir: s.dir, strength: strength, radius: s.radius, radial: s.radial))
            pending[i].applied = true
        }
        pending.removeAll { $0.applied && now >= $0.start + $0.spec.duration }
        return out
    }
}

/// Switch-on / switch-off animations, both anchored at the menu-bar icon.
/// On: a burst at the icon, then rings of pushes sweeping outward across the whole screen.
/// Off: the reverse, rings sweeping inward from the far corners, ending in a gulp at the icon.
enum SwitchAnimation {
    static let offDuration = 0.95       // implosion, then a stiff settle back to rest
    static let settleAt = 0.55          // when the settle phase starts

    static func on(into q: ImpulseQueue, now: Double, gain: Float, origin: SIMD2<Float>, aspect: Float) {
        let g = max(gain, 0.5)
        q.add(ImpulseSpec(pos: origin, radius: 0.18, dv: 1.3 * g, duration: 0.07), now: now)
        for (ring, dist) in ringDistances.enumerated() {
            for p in ringPoints(origin: origin, distance: dist, aspect: aspect) {
                let away = simd_normalize((p - origin) * SIMD2(aspect, 1) + 1e-5)
                q.add(ImpulseSpec(pos: p, radius: 0.13, dv: 0.75 * g * (1 - 0.12 * Float(ring)), dir: away, radial: 0.3,
                                  duration: 0.07), now: now, delay: 0.05 + 0.075 * Double(ring))
            }
        }
    }

    static func off(into q: ImpulseQueue, now: Double, gain: Float, origin: SIMD2<Float>, aspect: Float) {
        let g = max(gain, 0.5)
        for (i, dist) in ringDistances.reversed().enumerated() {
            for p in ringPoints(origin: origin, distance: dist, aspect: aspect) {
                let toward = simd_normalize((origin - p) * SIMD2(aspect, 1) + 1e-5)
                q.add(ImpulseSpec(pos: p, radius: 0.13, dv: 0.7 * g, dir: toward, radial: 0, duration: 0.07),
                      now: now, delay: 0.07 * Double(i))
            }
        }
        q.add(ImpulseSpec(pos: origin, radius: 0.22, dv: 1.2 * g, radial: -1, duration: 0.1),
              now: now, delay: 0.07 * Double(ringDistances.count))
    }

    /// Ring radii (in height units) that together cover the whole screen from any origin.
    private static let ringDistances: [Float] = [0.22, 0.45, 0.7, 0.95, 1.25, 1.6]

    /// Points on a ring around `origin` that land on screen (at most ~7 per ring, GPU budget 32/frame).
    private static func ringPoints(origin: SIMD2<Float>, distance: Float, aspect: Float) -> [SIMD2<Float>] {
        let n = 14
        var pts: [SIMD2<Float>] = []
        for i in 0..<n {
            let a = Float(i) / Float(n) * 2 * .pi + distance * 1.7
            let p = origin + SIMD2(cos(a) / aspect, sin(a)) * distance
            if p.x > -0.05 && p.x < 1.05 && p.y > -0.05 && p.y < 1.05 { pts.append(p) }
        }
        return pts.count > 7 ? stride(from: 0, to: pts.count, by: 2).map { pts[$0] } : pts
    }
}
