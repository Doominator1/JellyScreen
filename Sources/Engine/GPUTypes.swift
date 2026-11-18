import simd

// Swift mirrors of the structs in Resources/Shaders.metal. Field order and types must match
// exactly; `GPUTypes.verifyLayouts()` checks the sizes at launch.

struct SimParams {
    var mouse = SIMD2<Float>(0.5, 0.5)
    var mouseVel = SIMD2<Float>(0, 0)
    var uniformForce = SIMD2<Float>(0, 0)
    var aspect: Float = 1
    var kHome: Float = 55
    var damp: Float = 2.7
    var maxD: Float = 0.08
    var mouseDrag: Float = 0
    var press: Float = 0
    var swirl: Float = 0
    var inertGain: Float = 0
    var carryGain: Float = 0
    var pad0: Float = 0
    var dt: Float = 1.0 / 120.0
    var impulseCount: Int32 = 0
}

struct Impulse {
    var pos = SIMD2<Float>(0.5, 0.5)
    var dir = SIMD2<Float>(0, 0)
    var strength: Float = 0
    var radius: Float = 0.1
    var radial: Float = 1
    var pad: Float = 0
}

struct MotionParams {
    var dt: Float = 1.0 / 60.0
    var habitRate: Float = 1
    var synthetic: Int32 = 0
    var pad: Float = 0
}

struct CompositeParams {
    var cursorPos = SIMD2<Float>(0, 0)
    var cursorSize = SIMD2<Float>(0, 0)
    var shine: Float = 0
    var fringe: Float = 0
    var cursorOn: Int32 = 0
    var lensRadius: Float = 0
    var mouse = SIMD2<Float>(0, 0)
    var lensStrength: Float = 0
    var popStrength: Float = 0
    var uvOrigin = SIMD2<Float>(0, 0)
    var uvScale = SIMD2<Float>(1, 1)
}

enum GPUTypes {
    static let maxImpulses = 32

    static func verifyLayouts() {
        precondition(MemoryLayout<SimParams>.stride == 72, "SimParams layout drifted from Shaders.metal")
        precondition(MemoryLayout<Impulse>.stride == 32, "Impulse layout drifted from Shaders.metal")
        precondition(MemoryLayout<MotionParams>.stride == 16, "MotionParams layout drifted from Shaders.metal")
        precondition(MemoryLayout<CompositeParams>.stride == 64, "CompositeParams layout drifted from Shaders.metal")
    }
}
