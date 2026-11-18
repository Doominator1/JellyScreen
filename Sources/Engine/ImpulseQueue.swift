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

/// The switch-off "implosion": everything collapses inward toward the centre, with a few pulls
/// scattered across the screen, while the overlay fades out.
enum SwitchOffWobble {
    static let duration = 0.65

    static func schedule(into q: ImpulseQueue, now: Double, gain: Float) {
        let g = max(gain, 0.5)
        q.add(ImpulseSpec(pos: [0.5, 0.5], radius: 0.45, dv: 1.0 * g, radial: -1, duration: 0.12), now: now)
        for i in 0..<12 {
            let a = Float(i) / 12 * 2 * .pi
            let pos = SIMD2<Float>(0.5 + 0.38 * cos(a), 0.5 + 0.38 * sin(a))
            q.add(ImpulseSpec(pos: pos, radius: 0.12, dv: 0.5 * g, dir: (SIMD2<Float>(0.5, 0.5) - pos) * 2, radial: 0,
                              duration: 0.08), now: now, delay: 0.04)
        }
    }
}

/// The switch-on "big bang": the whole screen erupts at once, a field of bursts everywhere with
/// random sizes and directions, then a second, softer aftershock, so it settles everywhere at once
/// rather than spreading out from one point.
enum SwitchOnWobble {
    static func schedule(into q: ImpulseQueue, now: Double, gain: Float) {
        let g = max(gain, 0.5)
        var rng = SystemRandomNumberGenerator()
        func r(_ a: Float, _ b: Float) -> Float { Float.random(in: a...b, using: &rng) }
        let cols = 6, rows = 4
        for i in 0..<cols {
            for j in 0..<rows {
                let pos = SIMD2<Float>((Float(i) + r(0.15, 0.85)) / Float(cols), (Float(j) + r(0.15, 0.85)) / Float(rows))
                let angle = r(0, 2 * .pi)
                q.add(ImpulseSpec(pos: pos, radius: r(0.07, 0.14), dv: r(0.45, 0.85) * g,
                                  dir: SIMD2(cos(angle), sin(angle)) * r(0, 0.6), radial: r(-0.4, 1),
                                  duration: Double(r(0.05, 0.09))),
                      now: now, delay: Double(r(0, 0.03)))
            }
        }
        for _ in 0..<8 {
            q.add(ImpulseSpec(pos: [r(0.05, 0.95), r(0.05, 0.95)], radius: r(0.12, 0.22), dv: r(0.25, 0.4) * g,
                              radial: r(-1, 1), duration: 0.08), now: now, delay: Double(r(0.14, 0.22)))
        }
    }
}
