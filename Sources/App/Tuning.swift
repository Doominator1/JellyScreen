import Foundation

/// Every tunable number in the app lives here (DESIGN.md rule 2).
/// Strengths are the values at slider = 1 and Jellyness gain = 1.
/// "dv" values are the velocity kick an impulse delivers at its centre, in uv/s.
enum Tuning {
    // MARK: Grids & timing
    static let simWidth = 320                  // jelly grid columns; rows follow the display aspect
    static let motionWidth = 96                // screen-motion grid columns (plus a half-size level)
    static let physicsHz: Double = 120
    static let maxSubsteps = 4

    // MARK: Jellyness knob (0 = stiff and dead … 1 = floppy and jiggly)
    static func homeStiffness(_ j: Float) -> Float { 140 * powf(22.0 / 140.0, j) }
    static func damping(_ j: Float) -> Float { 6.0 * powf(0.2, j) }
    static func maxDisplacement(_ j: Float) -> Float { 0.04 + 0.08 * j }
    static func forceGain(_ j: Float) -> Float { 0.45 * powf(4.9, j) }      // 1.0 at j = 0.5

    // MARK: Mouse & trackpad
    static let mouseDrag: Float = 4.0
    static let mouseVelocityClamp: Float = 8
    static let mouseVelocityDeadzone: Float = 0.02   // uv/s: a resting hand never drags the jelly
    static let pressDent: Float = 2.5          // dent while pressed, × (pressure / ordinary)^2.5
    static let cursorLensRadius: Float = 0.045 // the soft lens that always rides under the cursor
    static let cursorLens: Float = 0.12        // its magnification (× Mouse slider)
    static let clickDV: Float = 0.12           // an ordinary click; × (pressure / ordinary)^contrast, so a
                                               // light tap is ~5× softer and a hard click ~2.5× stronger
    static let pressureContrast: Float = 1.8   // the exponent above (higher = more light/hard contrast)
    static let forceTouchLevel: Float = 1.9    // × ordinary click pressure = a Force Touch press
    static let clickRadius: Float = 0.11
    static let forceClickDV: Float = 0.5
    static let forceClickRadius: Float = 0.17

    // MARK: Typing
    static let keyDV: Float = 1.7              // a key in the row nearest the screen
    static let keyRowSpacing: Float = 0.022    // one keyboard row of distance below the screen, in uv
    static let keyRadius: Float = 0.10         // size of a key's hit (nearest row; farther rows spread wider)
    static let keyDistanceFalloff: Float = 0.35  // strength = 1 / (1 + falloff · rows farther than the top row)
    static let keyboardWidth: Float = 0.9      // keyboard width as a fraction of the screen width

    // MARK: Screen motion
    static let motionCarry: Float = 9.0        // velocity → moving things drag the jelly along
    static let motionInertia: Float = 1.1      // acceleration → lurch on start, fling on stop
    static let popWidth = 360                  // pop-in map columns (≈4 pt cells on a laptop screen)
    static let popIn: Float = 0.012            // bulge around newly appeared content (uv per unit), × Screen motion
    static let habituationRate: Float = 1.0    // 1/s
    static let settleAfterFrames = 3           // no new frame for this many display frames → "held still"
    static let settleForFrames = 60            // keep settling the motion state this long

    // MARK: Idle (skips frames where nothing would change on screen)
    static let restVelocity: Float = 2e-4      // uv/s: below this everywhere, the jelly counts as at rest
    static let quietFramesBeforeIdle = 4       // GPU stats lag a few frames; wait this many quiet ones
    static let settleActivity: Float = 0.003   // max leftover motion force / pop displacement that counts as settled

    // MARK: Passthrough (the overlay steps aside while the jelly is flat and still)
    static let passthrough = true
    static let restDisplacement: Float = 0.00025   // uv (≈ 0.4 px): flatter than this counts as flat
    static let forceDeadband: Float = 0.01     // sensor force changes smaller than this (< 0.2 px of
                                               // displacement) are ignored, so sensor noise can't keep it busy
    static let lensWindowScale: Float = 2.4    // lens window side = this × lens radius × screen height

    // MARK: Motion sensor
    static let tilt: Float = 10
    static let shake: Float = 14
    static let slosh: Float = 0.02
    static let gyroSwirl: Float = 0.06
    static let uniformForceClamp: Float = 28
    static let tiltSettleStill: Float = 6      // s: how fast a held-still pose becomes "level"
    static let tiltSettleMoving: Float = 40    // s: same, while the laptop is moving

    // MARK: Look
    static let shine: Float = 0.7              // highlight at slider = 1
    static let fringe: Float = 0.36            // dispersion at slider = 1

    // MARK: Haptics
    static let hapticJump: Float = 0.00045     // sudden gain in mean jelly speed
    static let hapticMotion: Float = 0.6       // mean screen-motion acceleration
    static let hapticWobble: Float = 0.001     // mean jelly speed for idle wobble ticks
    static let hapticShake: Float = 0.3        // g of linear acceleration
}
