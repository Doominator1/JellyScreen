import Metal

/// Turns the live screen into body-sized motion forces for the jelly.
///
/// For each new frame: luminance at two scales → Lucas-Kanade flow that also tells motion apart
/// from fresh content → per-cell velocity / acceleration / habituation state → a wide blur.
/// When the screen holds still (ScreenCaptureKit sends no frames), "settle" passes feed zero motion
/// so things register as having stopped — that's what throws the jelly forward on a stop.
final class MotionAnalyzer {
    /// xy = acceleration (uv/s²), zw = velocity (uv/s); blurred and habituation-gated.
    private(set) var forces: MTLTexture
    /// x = freshly appeared content on the coarse grid (lightly blurred, habituated) — a measure of
    /// how BIG a change is.
    private(set) var fresh: MTLTexture
    /// z = novelty at the jelly grid's own resolution — where small new things (letters) appear.
    private(set) var novel: MTLTexture
    private var novelNext: MTLTexture
    private var lumaPix, lumaPixPrev: MTLTexture
    private let novPSO: MTLComputePipelineState

    private let gpu: GPUContext
    private let lumaPSO, flowPSO, mergePSO, motionPSO, spreadPSO: MTLComputePipelineState
    private var lumaFine, lumaFinePrev, lumaCoarse, lumaCoarsePrev: MTLTexture
    private let flowFine, flowCoarse, merged: MTLTexture
    private var state, stateNext, habit, habitNext: MTLTexture
    private var seeded = false

    init?(gpu: GPUContext, aspect: Float) {
        self.gpu = gpu
        guard let l = gpu.compute("lumaK"), let f = gpu.compute("flowK"), let m = gpu.compute("mergeK"),
              let mo = gpu.compute("motionK"), let sp = gpu.compute("spreadK"), let nv = gpu.compute("novK") else { return nil }
        novPSO = nv
        let pw = Tuning.simWidth, ph = max(64, Int((Float(pw) / aspect).rounded()))     // same grid as the jelly
        guard let lp = gpu.texture(.r32Float, pw, ph), let lpp = gpu.texture(.r32Float, pw, ph),
              let n0 = gpu.texture(.rgba32Float, pw, ph), let n1 = gpu.texture(.rgba32Float, pw, ph) else { return nil }
        lumaPix = lp; lumaPixPrev = lpp; novel = n0; novelNext = n1
        lumaPSO = l; flowPSO = f; mergePSO = m; motionPSO = mo; spreadPSO = sp

        let w = Tuning.motionWidth, h = max(24, Int((Float(w) / aspect).rounded()))
        let cw = w / 2, ch = max(12, h / 2)
        func t(_ fmt: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture? { gpu.texture(fmt, w, h) }
        guard let a = t(.r32Float, w, h), let b = t(.r32Float, w, h),
              let c = t(.r32Float, cw, ch), let d = t(.r32Float, cw, ch),
              let ff = t(.rgba32Float, w, h), let fc = t(.rgba32Float, cw, ch), let mg = t(.rgba32Float, w, h),
              let s0 = t(.rgba32Float, w, h), let s1 = t(.rgba32Float, w, h),
              let h0 = t(.rgba32Float, w, h), let h1 = t(.rgba32Float, w, h),
              let fo = t(.rgba32Float, w, h), let fr = t(.rgba32Float, w, h) else { return nil }
        lumaFine = a; lumaFinePrev = b; lumaCoarse = c; lumaCoarsePrev = d
        flowFine = ff; flowCoarse = fc; merged = mg
        state = s0; stateNext = s1; habit = h0; habitNext = h1
        forces = fo; fresh = fr
    }

    func clear(_ ce: MTLComputeCommandEncoder) {
        gpu.clear(ce, [lumaFine, lumaFinePrev, lumaCoarse, lumaCoarsePrev, flowFine, flowCoarse, merged,
                       state, stateNext, habit, habitNext, forces, fresh,
                       lumaPix, lumaPixPrev, novel, novelNext])
        seeded = false
    }

    /// `screen` = the new frame, or nil for a settle pass (the screen held still).
    func encode(_ ce: MTLComputeCommandEncoder, screen: MTLTexture?, dt: Double) {
        if let screen = screen {
            if !seeded {          // seed "previous" so the very first frame isn't one giant change
                luma(ce, screen, into: lumaFine, taps: 6)
                luma(ce, screen, into: lumaCoarse, taps: 8)
                luma(ce, screen, into: lumaPix, taps: 3)
                seeded = true
            }
            swap(&lumaFine, &lumaFinePrev)
            swap(&lumaCoarse, &lumaCoarsePrev)
            swap(&lumaPix, &lumaPixPrev)
            luma(ce, screen, into: lumaPix, taps: 3)
            luma(ce, screen, into: lumaFine, taps: 6)
            luma(ce, screen, into: lumaCoarse, taps: 8)
            flow(ce, lumaFine, lumaFinePrev, into: flowFine)
            flow(ce, lumaCoarse, lumaCoarsePrev, into: flowCoarse)
            ce.setComputePipelineState(mergePSO)
            ce.setTexture(flowFine, index: 0); ce.setTexture(flowCoarse, index: 1); ce.setTexture(merged, index: 2)
            gpu.dispatch(ce, over: merged)
        }

        // fine novelty (a settle pass compares the image with itself, so novelty decays)
        ce.setComputePipelineState(novPSO)
        ce.setTexture(lumaPix, index: 0)
        ce.setTexture(screen == nil ? lumaPix : lumaPixPrev, index: 1)
        ce.setTexture(novel, index: 2); ce.setTexture(novelNext, index: 3)
        gpu.dispatch(ce, over: novel)
        swap(&novel, &novelNext)

        var mp = MotionParams(dt: Float(dt), habitRate: Tuning.habituationRate, synthetic: screen == nil ? 1 : 0)
        ce.setComputePipelineState(motionPSO)
        ce.setTexture(merged, index: 0)
        ce.setTexture(state, index: 1); ce.setTexture(stateNext, index: 2)
        ce.setTexture(habit, index: 3); ce.setTexture(habitNext, index: 4)
        ce.setBytes(&mp, length: MemoryLayout<MotionParams>.stride, index: 0)
        gpu.dispatch(ce, over: merged)
        swap(&state, &stateNext)
        swap(&habit, &habitNext)

        ce.setComputePipelineState(spreadPSO)
        ce.setTexture(state, index: 0); ce.setTexture(habit, index: 1)
        ce.setTexture(forces, index: 2); ce.setTexture(fresh, index: 3)
        gpu.dispatch(ce, over: forces)
    }

    private func luma(_ ce: MTLComputeCommandEncoder, _ screen: MTLTexture, into out: MTLTexture, taps: UInt32) {
        var t = taps
        ce.setComputePipelineState(lumaPSO)
        ce.setTexture(screen, index: 0)
        ce.setTexture(out, index: 1)
        ce.setBytes(&t, length: 4, index: 0)
        gpu.dispatch(ce, over: out)
    }

    private func flow(_ ce: MTLComputeCommandEncoder, _ cur: MTLTexture, _ prev: MTLTexture, into out: MTLTexture) {
        ce.setComputePipelineState(flowPSO)
        ce.setTexture(cur, index: 0); ce.setTexture(prev, index: 1); ce.setTexture(out, index: 2)
        gpu.dispatch(ce, over: out)
    }
}
