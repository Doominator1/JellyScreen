import Foundation
import Metal

/// The Metal device, queue and shader library, plus small helpers shared by the engine parts.
final class GPUContext {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    private var pipelines: [String: MTLComputePipelineState] = [:]

    static let threadgroup = MTLSize(width: 16, height: 16, depth: 1)

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            Log.info("No Metal device")
            return nil
        }
        guard let url = Bundle.main.url(forResource: "Shaders", withExtension: "metal"),
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            Log.info("Shaders.metal not found in the app bundle — build with ./build.sh and run build/JellyScreen.app")
            return nil
        }
        do {
            let options = MTLCompileOptions()
            options.languageVersion = .version2_4
            library = try device.makeLibrary(source: source, options: options)
        } catch {
            Log.info("Shader compile error: \(error)")
            return nil
        }
        self.device = device
        self.queue = queue
    }

    func compute(_ name: String) -> MTLComputePipelineState? {
        if let p = pipelines[name] { return p }
        guard let fn = library.makeFunction(name: name),
              let p = try? device.makeComputePipelineState(function: fn) else {
            Log.info("Missing compute shader \(name)")
            return nil
        }
        pipelines[name] = p
        return p
    }

    /// A private float texture the GPU reads and writes.
    func texture(_ format: MTLPixelFormat, _ width: Int, _ height: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    static func groups(_ t: MTLTexture) -> MTLSize {
        MTLSize(width: (t.width + 15) / 16, height: (t.height + 15) / 16, depth: 1)
    }

    func dispatch(_ ce: MTLComputeCommandEncoder, over t: MTLTexture) {
        ce.dispatchThreadgroups(GPUContext.groups(t), threadsPerThreadgroup: GPUContext.threadgroup)
    }

    func clear(_ ce: MTLComputeCommandEncoder, _ textures: [MTLTexture]) {
        guard let p = compute("clearK") else { return }
        ce.setComputePipelineState(p)
        for t in textures {
            ce.setTexture(t, index: 0)
            dispatch(ce, over: t)
        }
    }
}
