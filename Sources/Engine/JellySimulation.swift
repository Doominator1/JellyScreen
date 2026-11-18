import Metal

/// The jelly itself: a spring-mass grid of displacements, stepped at a fixed 120 Hz.
final class JellySimulation {
    /// xy = displacement (uv), zw = velocity (uv/s). Always the latest state after `encode`.
    private(set) var field: MTLTexture
    /// Per-cell render data (half float, hardware-filterable): xy = displacement, z = divergence.
    private(set) var renderField: MTLTexture
    private var scratch: MTLTexture
    private let gpu: GPUContext
    private let stepPSO, prepPSO: MTLComputePipelineState

    init?(gpu: GPUContext, aspect: Float) {
        self.gpu = gpu
        let w = Tuning.simWidth, h = max(64, Int((Float(w) / aspect).rounded()))
        guard let p = gpu.compute("stepK"), let pr = gpu.compute("prepK"),
              let a = gpu.texture(.rgba32Float, w, h), let b = gpu.texture(.rgba32Float, w, h),
              let r = gpu.texture(.rgba16Float, w, h) else { return nil }
        stepPSO = p; prepPSO = pr; field = a; scratch = b; renderField = r
    }

    func clear(_ ce: MTLComputeCommandEncoder) { gpu.clear(ce, [field, scratch, renderField]) }

    func encode(_ ce: MTLComputeCommandEncoder, params: SimParams, impulses: [Impulse],
                motion: MotionAnalyzer, steps: Int) {
        guard steps > 0 else { return }
        var imps = [Impulse](repeating: Impulse(), count: GPUTypes.maxImpulses)
        for (i, imp) in impulses.prefix(GPUTypes.maxImpulses).enumerated() { imps[i] = imp }
        var p = params
        p.impulseCount = Int32(min(impulses.count, GPUTypes.maxImpulses))

        ce.setComputePipelineState(stepPSO)
        ce.setTexture(motion.forces, index: 2)
        ce.setBytes(&p, length: MemoryLayout<SimParams>.stride, index: 0)
        imps.withUnsafeBytes { ce.setBytes($0.baseAddress!, length: $0.count, index: 1) }
        for _ in 0..<steps {
            ce.setTexture(field, index: 0)
            ce.setTexture(scratch, index: 1)
            gpu.dispatch(ce, over: field)
            swap(&field, &scratch)
        }
        ce.setComputePipelineState(prepPSO)
        ce.setTexture(field, index: 0)
        ce.setTexture(renderField, index: 1)
        gpu.dispatch(ce, over: renderField)
    }
}
