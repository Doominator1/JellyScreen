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

/// The little wobble the whole screen does when JellyScreen switches on: a bulge from the
/// centre, a squash, then a side-to-side jiggle.
enum SwitchOnWobble {
    static func schedule(into q: ImpulseQueue, now: Double, gain: Float) {
        let g = max(gain, 0.5)
        q.add(ImpulseSpec(pos: [0.5, 0.5], radius: 0.32, dv: 0.9 * g, duration: 0.09), now: now)
        q.add(ImpulseSpec(pos: [0.5, -0.05], radius: 0.42, dv: 0.55 * g, dir: [0, 1], radial: 0.2, duration: 0.08),
              now: now, delay: 0.11)
        q.add(ImpulseSpec(pos: [0.5, 1.05], radius: 0.42, dv: 0.55 * g, dir: [0, -1], radial: 0.2, duration: 0.08),
              now: now, delay: 0.11)
        q.add(ImpulseSpec(pos: [0.5, 0.5], radius: 0.5, dv: 0.35 * g, dir: [1, 0], radial: 0, duration: 0.06),
              now: now, delay: 0.24)
        q.add(ImpulseSpec(pos: [0.5, 0.5], radius: 0.5, dv: 0.3 * g, dir: [-1, 0], radial: 0, duration: 0.06),
              now: now, delay: 0.36)
    }
}
