import Metal

/// Draws the screen through the jelly: refraction, colour fringe, thickness shading, highlight,
/// and (optionally) the cursor inside the jelly.
final class Compositor {
    private let pipeline: MTLRenderPipelineState
    private let blankCursor: MTLTexture

    init?(gpu: GPUContext, pixelFormat: MTLPixelFormat) {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = gpu.library.makeFunction(name: "vs")
        d.fragmentFunction = gpu.library.makeFunction(name: "fs")
        d.colorAttachments[0].pixelFormat = pixelFormat
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        guard d.vertexFunction != nil, d.fragmentFunction != nil,
              let p = try? gpu.device.makeRenderPipelineState(descriptor: d),
              let blank = gpu.device.makeTexture(descriptor: td) else { return nil }
        var zero: UInt32 = 0
        blank.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 4)
        pipeline = p
        blankCursor = blank
    }

    /// With no `screen` yet the pass just clears to transparent, so the real desktop shows through.
    func encode(_ cmd: MTLCommandBuffer, _ rpd: MTLRenderPassDescriptor, screen: MTLTexture?, renderField: MTLTexture,
                pop: MTLTexture, cursor: MTLTexture?, params: CompositeParams) {
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let re = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
        if let screen = screen {
            var cp = params
            re.setRenderPipelineState(pipeline)
            re.setFragmentTexture(screen, index: 0)
            re.setFragmentTexture(renderField, index: 1)
            re.setFragmentTexture(cursor ?? blankCursor, index: 2)
            re.setFragmentTexture(pop, index: 3)
            re.setFragmentBytes(&cp, length: MemoryLayout<CompositeParams>.stride, index: 0)
            re.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        re.endEncoding()
    }
}
