import Cocoa
import Metal
import MetalKit

/// Everything the engine reads input from.
struct EngineInputs {
    let keyboard: KeyboardInput
    let pointer: PointerInput
    let sensor: MotionSensor
    let haptics: HapticDirector
    let cursor: CursorLayer
}

/// Runs one display frame: gather inputs → screen-motion analysis → physics → draw.
/// Inputs only ever become SimParams fields or Impulses (DESIGN.md rule 4). Main thread.
final class JellyEngine: NSObject, MTKViewDelegate {
    let display: DisplayInfo
    let frames: FrameSource

    private let gpu: GPUContext
    private let sim: JellySimulation
    private let motion: MotionAnalyzer
    private let compositor: Compositor
    private let sumPSO, maxPSO: MTLComputePipelineState
    private let inputs: EngineInputs
    private let settings = Settings.shared
    private let impulses = ImpulseQueue()
    private let keyEffects = KeyEffects()
    private let stats = GPUStats()
    private let inflight = DispatchSemaphore(value: 3)

    private var needsClear = true
    private var lastTime = CACurrentMediaTime()
    private var physicsTime = 0.0
    private var lastFrameID = -1
    private var lastAnalyzed = 0.0
    private var framesSinceNew = 0
    private var quietSettles = 0
    private var wobblePending = false
    /// Where the switch animations start (the menu-bar icon), in uv.
    var animationOrigin = SIMD2<Float>(0.9, 0.0)
    /// True while the switch-off animation plays (the engine keeps drawing although "enabled" is off).
    private(set) var isWindingDown = false
    private var windDownStart = 0.0
    /// Called once per (re)start, right after the first real frame has been drawn — the overlay
    /// becomes visible only then, so a stale image from last time can never flash.
    var onFirstDraw: (() -> Void)?
    private var drewFirstFrame = false

    // Idle skipping: when nothing on screen would change, don't simulate or draw at all — the
    // window keeps showing the last frame, which is pixel-identical.
    private var needsRedraw = true
    private var quietFrames = 0
    private var lastDrawTime = 0.0
    private var lastDrawnMouse = SIMD2<Float>(-1, -1)
    private var lastInputs = SIMD4<Float>(0, 0, 0, 0)
    private var lastSeenMouse = SIMD2<Float>(-1, -1)
    private var heldUniform = SIMD2<Float>(0, 0)
    private var heldSwirl: Float = 0

    // Passthrough (see DESIGN.md › Performance)
    private var passthrough = false
    private var restFrames = 0
    /// The small window that carries the cursor lens during passthrough.
    var lensView: MTKView?
    /// Called (main queue) once the change is on screen: (jelly overlay shown, lens window in use).
    var onPresentation: ((Bool, Bool) -> Void)?
    /// Called just before passthrough starts: move the lens window to this frame.
    var onPositionLens: ((NSRect) -> Void)?
    /// Called just before leaving passthrough: put the overlay back on screen, still invisible.
    var onPrepareOverlay: (() -> Void)?

    private struct RenderJob { let view: MTKView; let frame: CapturedFrame?; let cursor: MTLTexture?; let look: CompositeParams }
    private var pendingJob: RenderJob?
    private var pendingVisibility: (() -> Void)?

    // Overlay health: frames must actually reach the screen. WindowServer can stop showing them
    // (measured: after dragging a window in Mission Control every later frame was rendered but
    // never shown, and one drawable wait blocked the main thread for 1 s).
    private var unpresentedOverlayFrames = 0
    private var lastOverlayOnScreen = 0.0
    private var lastOverlayDraw = 0.0               // last tick that wanted an overlay picture
    private var lastRecovery = 0.0
    private var stallLevel = 0
    private var lastProbe = 0.0
    /// Called when the overlay's frames stop reaching the screen; the level escalates while it lasts.
    var onOverlayStalled: ((Int) -> Void)?
    /// Called when frames reach the screen again after a stall.
    var onOverlayRecovered: (() -> Void)?
    private var lastCursorVersion = -1

    init?(gpu: GPUContext, display: DisplayInfo, inputs: EngineInputs) {
        guard let sim = JellySimulation(gpu: gpu, aspect: display.aspect),
              let motion = MotionAnalyzer(gpu: gpu, aspect: display.aspect),
              let compositor = Compositor(gpu: gpu, pixelFormat: .bgra8Unorm),
              let sum = gpu.compute("sumK"), let mx = gpu.compute("maxK") else { return nil }
        self.gpu = gpu; self.display = display; self.inputs = inputs
        self.sim = sim; self.motion = motion; self.compositor = compositor; self.sumPSO = sum; self.maxPSO = mx
        frames = FrameSource(device: gpu.device)
        super.init()
    }

    /// Fresh state (after switching on, waking, or a display change). `wobble` plays the
    /// switch-on wobble as soon as the first frame is on screen.
    func reset(wobble: Bool) {
        needsClear = true
        lastFrameID = -1
        framesSinceNew = 0
        lastAnalyzed = 0
        impulses.clear()
        stats.reset()
        wobblePending = wobble
        drewFirstFrame = false
        passthrough = false
        restFrames = 0
        invalidate()
        inputs.cursor.setHidden(false)
    }

    /// Something outside the engine changed the picture (a setting): draw the next frame.
    func invalidate() {
        needsRedraw = true
        quietFrames = 0
    }

    /// Play the switch-off implosion. `completion` runs (main queue) when it's done.
    func windDown(completion: @escaping () -> Void) {
        guard frames.latest != nil else { completion(); return }
        isWindingDown = true
        restFrames = 0
        windDownStart = CACurrentMediaTime()
        wobblePending = false
        SwitchAnimation.off(into: impulses, now: CACurrentMediaTime(),
                            gain: Tuning.forceGain(Float(settings[Prefs.jellyness])),
                            origin: animationOrigin, aspect: display.aspect)
        DispatchQueue.main.asyncAfter(deadline: .now() + SwitchAnimation.offDuration) { [weak self] in
            self?.isWindingDown = false
            completion()
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}


    /// One frame of the engine, driven by the app's display link (also while the overlay is off
    /// screen). Pictures are drawn through each view's own `draw()` → `draw(in:)` below: presenting
    /// a drawable grabbed outside that path was measured to reach the screen 0 times out of 123.
    private var lastTickTime = 0.0

    func tick(overlay view: MTKView) {
        if Log.verbose {
            let t = CACurrentMediaTime()
            if lastTickTime > 0 { Diag.max("max.tickGap", (t - lastTickTime) * 1000) }
            lastTickTime = t
        }
        // window changes decided last tick: that tick's picture is on screen now
        if let apply = pendingVisibility { pendingVisibility = nil; apply() }
        checkOverlayHealth(view: view)
        guard settings[Prefs.enabled] || isWindingDown else { return }

        let now = CACurrentMediaTime()
        let frameDt = min(max(now - lastTime, 1.0 / 240), 0.1)
        lastTime = now
        let frame = frames.latest
        let j = Float(settings[Prefs.jellyness])
        let gain = Tuning.forceGain(j)

        if wobblePending, frame != nil {
            wobblePending = false
            SwitchAnimation.on(into: impulses, now: now, gain: gain, origin: animationOrigin, aspect: display.aspect)
        }

        var params = SimParams()
        params.aspect = display.aspect
        params.kHome = Tuning.homeStiffness(j)
        params.damp = Tuning.damping(j)
        params.maxD = Tuning.maxDisplacement(j)
        params.dt = Float(1 / Tuning.physicsHz)

        // mouse & trackpad
        let pointer = inputs.pointer.sample(display: display, dt: Float(frameDt))
        let pointerEvents = inputs.pointer.drainEvents()
        let mouse = settings.strength(Prefs.mouseOn, Prefs.mouse) * gain
        params.mouse = pointer.position
        if mouse > 0 {
            params.mouseVel = pointer.velocity
            params.mouseDrag = Tuning.mouseDrag * mouse
            params.press = pointer.isDown ? Tuning.pressDent * powf(pointer.pressure / 0.5, Tuning.pressureContrast) * mouse : 0
            for e in pointerEvents {
                switch e {
                case .click(let p):
                    impulses.add(ImpulseSpec(pos: pointer.position, radius: Tuning.clickRadius,
                                             dv: Tuning.clickDV * min(powf(p / 0.5, Tuning.pressureContrast), 5) * mouse,
                                             duration: 0.025), now: now)
                case .forceClick:
                    impulses.add(ImpulseSpec(pos: pointer.position, radius: Tuning.forceClickRadius,
                                             dv: Tuning.forceClickDV * mouse, duration: 0.06), now: now)
                    impulses.add(ImpulseSpec(pos: pointer.position, radius: Tuning.forceClickRadius * 1.8,
                                             dv: Tuning.forceClickDV * 0.4 * mouse, radial: -1, duration: 0.08),
                                 now: now, delay: 0.09)
                }
            }
        }

        // typing
        let typing = isWindingDown ? 0 : settings.strength(Prefs.typingOn, Prefs.typing) * gain
        let keys = inputs.keyboard.drain()
        for key in keys { keyEffects.schedule(key, into: impulses, now: now, strength: typing) }

        // motion sensor
        var shake: Float = 0
        let sensor = settings.strength(Prefs.sensorOn, Prefs.sensor) * gain
        if sensor <= 0 { heldUniform = .zero; heldSwirl = 0 }
        if sensor > 0, let s = inputs.sensor.snapshot() {
            var u = SIMD2<Float>(s.tilt.x, -s.tilt.y) * Tuning.tilt              // slides downhill
            u += SIMD2<Float>(-s.linear.x, s.linear.y) * Tuning.shake          // lags behind a shake
            u += SIMD2<Float>(s.gyro.y, -s.gyro.x) * Tuning.slosh              // roll / pitch rate
            u *= sensor
            let m = simd_length(u)
            if m > Tuning.uniformForceClamp { u *= Tuning.uniformForceClamp / m }
            // sensor noise below the deadband can't move anything visibly: hold the last force, so
            // it doesn't keep the jelly (and the GPU) busy forever
            if simd_length(u - heldUniform) > Tuning.forceDeadband { heldUniform = u }
            let swirl = s.gyro.z * Tuning.gyroSwirl * sensor
            if abs(swirl - heldSwirl) > Tuning.forceDeadband { heldSwirl = swirl }
            params.uniformForce = heldUniform
            params.swirl = heldSwirl
            shake = simd_length(s.linear)
        }

        // switching off: no new input, and after the implosion a stiff, critically damped settle
        // puts every pixel back exactly where it belongs before the overlay goes away
        if isWindingDown {
            params.mouseVel = .zero; params.mouseDrag = 0; params.press = 0
            params.uniformForce = .zero; params.swirl = 0
            if now - windDownStart > SwitchAnimation.settleAt {
                params.kHome = 260
                params.damp = 2 * sqrt(params.kHome)
            }
        }

        // screen motion
        let motionGain = settings.strength(Prefs.motionOn, Prefs.motion) * gain
        params.inertGain = Tuning.motionInertia * motionGain
        params.carryGain = Tuning.motionCarry * motionGain
        if isWindingDown { params.inertGain = 0; params.carryGain = 0 }

        // haptics (from last frame's GPU stats)
        let (speed, accel, maxVelocity, motionActivity, maxDisplacement, popMax) = stats.read()
        inputs.haptics.update(HapticDirector.Frame(now: now, jellySpeed: speed, motionAccel: accel,
                                                   clicks: mouse > 0 ? pointerEvents : [], shake: shake),
                              sensitivity: settings.strength(Prefs.hapticsOn, Prefs.haptics) * 0.6)

        // decide the screen-motion pass: a new image, or a "settle" pass while the screen holds still
        var analyze = false
        var analyzeImage: MTLTexture?
        var motionDt = 1.0 / 60
        if let f = frame {
            if f.id != lastFrameID {
                lastFrameID = f.id
                framesSinceNew = 0
                quietSettles = 0
                analyze = true
                analyzeImage = f.texture
                if lastAnalyzed > 0 { motionDt = f.time - lastAnalyzed }
                lastAnalyzed = f.time
            } else {
                framesSinceNew += 1
                // settling is done once the GPU reports no motion or pop-in left (stats lag a few
                // frames, so it needs several quiet readings in a row)
                quietSettles = motionActivity < Tuning.settleActivity ? quietSettles + 1 : 0
                if quietSettles >= Tuning.quietFramesBeforeIdle { framesSinceNew = max(framesSinceNew, Tuning.settleForFrames) }
                if framesSinceNew > Tuning.settleAfterFrames && framesSinceNew < Tuning.settleForFrames {
                    analyze = true
                    if lastAnalyzed > 0 { motionDt = now - lastAnalyzed }
                    lastAnalyzed = now
                }
            }
        }
        motionDt = min(max(motionDt, 1.0 / 240), 0.1)

        // fixed-rate physics substeps
        physicsTime += frameDt
        var steps = Int(physicsTime * Tuning.physicsHz)
        physicsTime -= Double(steps) / Tuning.physicsHz
        steps = min(steps, Tuning.maxSubsteps)
        let active = impulses.active(now: now)

        // cursor inside the jelly
        let wantCursor = settings[Prefs.cursorInJelly] && frame != nil && !isWindingDown
        inputs.cursor.setHidden(wantCursor)
        // draw ours only while the real one is actually hidden (never two cursors)
        let cursorImage = inputs.cursor.isHidden && !inputs.cursor.isRealCursorVisible
            ? inputs.cursor.currentImage(device: gpu.device, now: now) : nil

        // ---- what to show ----
        quietFrames = maxVelocity < Tuning.restVelocity ? quietFrames + 1 : 0
        let inputSignature = SIMD4<Float>(params.press, params.uniformForce.x, params.uniformForce.y, params.swirl)
        let inputsChanged = simd_length(inputSignature - lastInputs) > 1e-4
        let cursorChanged = cursorImage != nil && inputs.cursor.imageVersion != lastCursorVersion
        let pointerMoved = pointer.position != lastSeenMouse
        lastSeenMouse = pointer.position
        let noInput = active.isEmpty && impulses.isEmpty && pointerEvents.isEmpty && keys.isEmpty
            && !pointerMoved && pointer.velocity == .zero && !inputsChanged

        // Passthrough: a flat, still jelly shows exactly the real screen, so hide the overlay and let
        // WindowServer draw the screen as if JellyScreen weren't there (the cursor lens moves to a
        // tiny window). The overlay returns the moment anything would visibly move.
        let atRest = Tuning.passthrough && frame != nil && drewFirstFrame && !needsClear && !wobblePending
            && !isWindingDown && !settings[Prefs.cursorInJelly] && noInput && !pointer.isDown
            && maxDisplacement < Tuning.restDisplacement && maxVelocity < Tuning.restVelocity
            && popMax * Tuning.popIn < Tuning.restDisplacement
        if Log.verbose, !atRest, restFrames > 0 {
            var why: [String] = []
            if !noInput { why.append("input(imp=\(active.count)/\(impulses.isEmpty ? 0 : 1) ptrEv=\(pointerEvents.count) keys=\(keys.count) moved=\(pointerMoved) vel=\(pointer.velocity) inCh=\(inputsChanged))") }
            if pointer.isDown { why.append("down") }
            if maxDisplacement >= Tuning.restDisplacement { why.append("disp=\(maxDisplacement)") }
            if maxVelocity >= Tuning.restVelocity { why.append("vel=\(maxVelocity)") }
            if popMax * Tuning.popIn >= Tuning.restDisplacement { why.append("pop=\(popMax)") }
            Diag.count("restBreak:" + why.joined(separator: ","))
        }
        restFrames = atRest ? restFrames + 1 : 0
        let wantPassthrough = restFrames > Tuning.quietFramesBeforeIdle

        let idle = frame != nil && !needsRedraw && !needsClear && !wobblePending && !isWindingDown && !analyze
            && noInput && pointer.position == lastDrawnMouse && quietFrames >= Tuning.quietFramesBeforeIdle
            && !cursorChanged && wantPassthrough == passthrough
        Diag.tick(now, "passthrough=\(passthrough) rest=\(restFrames) maxV=\(maxVelocity) maxD=\(maxDisplacement) pop=\(popMax) act=\(motionActivity)")
        if idle {
            Diag.count("draw.idle")
            physicsTime = 0                             // resume cleanly, no catch-up burst
            return
        }
        guard inflight.wait(timeout: .now()) == .success else { return }
        guard let cmd = gpu.queue.makeCommandBuffer() else { inflight.signal(); return }
        Diag.count(analyze ? (analyzeImage != nil ? "draw.analyzeNew" : "draw.analyzeSettle") : "draw.noAnalyze")
        let redrawLens = needsRedraw
        needsRedraw = false
        lastDrawTime = now
        lastDrawnMouse = pointer.position
        lastInputs = inputSignature
        lastCursorVersion = inputs.cursor.imageVersion

        // ---- GPU: simulation and analysis ----
        let statBuffer = stats.next(device: gpu.device)
        let cells = (sim: Float(sim.field.width * sim.field.height), motion: Float(motion.forces.width * motion.forces.height))
        let sema = inflight
        let stats = self.stats
        cmd.addCompletedHandler { _ in
            _ = frame                                       // keep the captured image alive for the GPU
            stats.store(statBuffer, cells: cells)
            sema.signal()
        }

        if let ce = cmd.makeComputeCommandEncoder() {
            if needsClear {
                sim.clear(ce)
                motion.clear(ce)
                needsClear = false
            }
            if analyze { motion.encode(ce, screen: analyzeImage, dt: motionDt) }
            sim.encode(ce, params: params, impulses: active, motion: motion, steps: steps)
            ce.setComputePipelineState(sumPSO)
            ce.setBuffer(statBuffer, offset: 0, index: 0)
            for (tex, sel) in [(sim.field, SIMD2<UInt32>(0, 1)), (motion.forces, SIMD2<UInt32>(1, 0))] {
                var s = sel
                ce.setTexture(tex, index: 0)
                ce.setBytes(&s, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
                gpu.dispatch(ce, over: tex)
            }
            // maxima: jelly velocity and displacement (idle + passthrough), and leftover screen-motion /
            // pop-in activity (ends settle passes as soon as there's nothing left to settle)
            ce.setComputePipelineState(maxPSO)
            for (tex, sel) in [(sim.field, SIMD2<UInt32>(2, 1)), (sim.field, SIMD2<UInt32>(4, 0)),
                               (motion.forces, SIMD2<UInt32>(3, 2)), (motion.popDisplacement, SIMD2<UInt32>(3, 0)),
                               (motion.popDisplacement, SIMD2<UInt32>(5, 0))] {
                var s = sel
                ce.setTexture(tex, index: 0)
                ce.setBytes(&s, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
                gpu.dispatch(ce, over: tex)
            }
            ce.endEncoding()
        }

        // ---- GPU: display ----
        var look = CompositeParams()
        look.shine = settings.strength(Prefs.shineOn, Prefs.shine) * Tuning.shine
        look.fringe = settings.strength(Prefs.fringeOn, Prefs.fringe) * Tuning.fringe
        look.mouse = pointer.position
        look.lensRadius = Tuning.cursorLensRadius
        look.lensStrength = min(Tuning.cursorLens * settings.strength(Prefs.mouseOn, Prefs.mouse), 0.3)
        look.popStrength = isWindingDown ? 0 : Tuning.popIn * min(settings.strength(Prefs.motionOn, Prefs.motion), 2)
        if let c = cursorImage {
            let size = SIMD2<Float>(Float(display.frame.width), Float(display.frame.height))
            look.cursorOn = 1
            look.cursorPos = pointer.position - SIMD2(Float(c.hotSpot.x), Float(c.hotSpot.y)) / size
            look.cursorSize = SIMD2(Float(c.size.width), Float(c.size.height)) / size
        }

        let entering = wantPassthrough && !passthrough
        let leaving = !wantPassthrough && passthrough
        passthrough = wantPassthrough

        cmd.commit()

        if !passthrough {
            // full overlay
            if leaving { onPrepareOverlay?(); lastOverlayOnScreen = now }   // back on screen (still invisible)
            // Never block waiting for a drawable: only when ALL of the layer's drawables are still on
            // their way to the screen would the next request block, so only then skip this tick's
            // picture. (Two in flight is normal: the screen confirms a frame ~2 frames after it's drawn —
            // skipping at two was throwing away 8–17 frames a second.)
            lastOverlayDraw = now                          // wanted a picture (drawn or skipped)
            let drawables = (view.layer as? CAMetalLayer)?.maximumDrawableCount ?? 3
            if stallLevel >= 2 && now - lastProbe < 0.25 {
                // WindowServer isn't showing our frames (e.g. a Mission Control drag): don't keep
                // rendering 60 full-screen frames nobody sees — just probe a few times a second
                Diag.count("render.stalledSkip")
            } else if drewFirstFrame && !leaving && (unpresentedOverlayFrames >= drawables
                       || (unpresentedOverlayFrames > 0 && now - lastOverlayOnScreen > 0.06)) {
                // a healthy pipeline confirms a frame every ~16 ms; if nothing has been confirmed for
                // 60 ms, asking for another drawable could block the main thread for up to 1 s
                Diag.count("render.skipBusy")
            } else {
                pendingJob = RenderJob(view: view, frame: frame, cursor: cursorImage?.texture, look: look)
                view.draw()
                lastProbe = now
                Diag.count("render.overlay")
            }
            var then: [() -> Void] = []
            if leaving { then.append { [weak self] in self?.onPresentation?(true, false) } }
            if frame != nil && !drewFirstFrame {
                drewFirstFrame = true
                if let reveal = onFirstDraw { then.append(reveal) }
            }
            if !then.isEmpty { pendingVisibility = { then.forEach { $0() } } }
        } else if look.lensStrength > 0, let lens = lensView,
                  entering || analyzeImage != nil || redrawLens {
            // passthrough with the cursor lens: draw just the little square around the cursor
            let r = lensRect(around: pointer.position)
            if entering { onPositionLens?(r.frame) }
            look.uvOrigin = r.uvOrigin
            look.uvScale = r.uvSize
            pendingJob = RenderJob(view: lens, frame: frame, cursor: nil, look: look)
            lens.draw()
            Diag.count("render.lens")
            if entering { pendingVisibility = { [weak self] in self?.onPresentation?(false, true) } }
        } else if entering {
            pendingVisibility = { [weak self] in self?.onPresentation?(false, false) }
        }
    }

    /// If we've been drawing the overlay for a while but none of it has reached the screen, ask the
    /// app to recover (escalating), instead of leaving a frozen picture up.
    private func checkOverlayHealth(view: MTKView) {
        let now = CACurrentMediaTime()
        guard !passthrough, drewFirstFrame, lastOverlayDraw - lastOverlayOnScreen > 0.12,
              now - lastRecovery > 0.25 else { return }
        lastRecovery = now
        lastOverlayOnScreen = now                         // give the recovery step time to work
        unpresentedOverlayFrames = 0
        stallLevel += 1
        if stallLevel == 1 { frames.setThrottled(true) }     // stop competing with WindowServer at once
        Log.info("overlay frames aren't reaching the screen — recovering (step \(stallLevel))")
        onOverlayStalled?(stallLevel)
    }

    /// MTKView delegate: draws the picture `tick` prepared for this view.
    func draw(in view: MTKView) {
        guard let job = pendingJob, job.view === view, let cmd = gpu.queue.makeCommandBuffer() else { return }
        let waitStart = CACurrentMediaTime()
        guard let rpd = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return }
        Diag.max("max.drawableWait", (CACurrentMediaTime() - waitStart) * 1000)
        pendingJob = nil
        compositor.encode(cmd, rpd, screen: job.frame?.texture, renderField: sim.renderField,
                          pop: motion.popDisplacement, cursor: job.cursor, params: job.look)
        let keep = job.frame
        cmd.addCompletedHandler { _ in _ = keep }          // keep the captured image alive for the GPU
        if view === lensView {
            if Log.verbose { drawable.addPresentedHandler { d in if d.presentedTime > 0 { Diag.count("onScreen.lens") } } }
        } else {
            unpresentedOverlayFrames += 1
            drawable.addPresentedHandler { [weak self] d in
                let shown = d.presentedTime > 0
                if shown { Diag.count("onScreen.overlay") }
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.unpresentedOverlayFrames = max(0, self.unpresentedOverlayFrames - 1)
                    if shown {
                        self.lastOverlayOnScreen = CACurrentMediaTime()
                        if self.stallLevel > 0 {
                            Log.debug("overlay frames reach the screen again")
                            self.stallLevel = 0
                            self.frames.setThrottled(false)
                            self.onOverlayRecovered?()
                        }
                    }
                }
            }
        }
        cmd.present(drawable)
        cmd.commit()
    }

    /// The lens window's square around the cursor: its Cocoa frame (whole points) and its uv rect.
    func lensRect(around mouse: SIMD2<Float>) -> (frame: NSRect, uvOrigin: SIMD2<Float>, uvSize: SIMD2<Float>) {
        let f = display.frame
        let side = CGFloat(Tuning.lensWindowScale * Tuning.cursorLensRadius) * f.height
        let cx = f.minX + CGFloat(mouse.x) * f.width, cy = f.minY + CGFloat(1 - mouse.y) * f.height
        let rect = NSRect(x: (cx - side / 2).rounded(), y: (cy - side / 2).rounded(), width: side.rounded(), height: side.rounded())
        let origin = SIMD2<Float>(Float((rect.minX - f.minX) / f.width), Float(1 - (rect.maxY - f.minY) / f.height))
        let size = SIMD2<Float>(Float(rect.width / f.width), Float(rect.height / f.height))
        return (rect, origin, size)
    }
}

/// GPU → CPU readback of mean jelly speed and mean screen-motion acceleration (for haptics).
/// Written from command-buffer completion handlers, read on the main thread.
final class GPUStats {
    private let lock = NSLock()
    private var buffers: [MTLBuffer] = []
    private var index = 0
    private var speed: Float = 0
    private var accel: Float = 0
    private var maxVelocity: Float = .infinity       // unknown until the first readback: not at rest
    private var motionActivity: Float = .infinity
    private var maxDisplacement: Float = .infinity
    private var popMax: Float = .infinity

    func next(device: MTLDevice) -> MTLBuffer {
        if buffers.isEmpty {
            for _ in 0..<4 { if let b = device.makeBuffer(length: 32, options: .storageModeShared) { buffers.append(b) } }
        }
        let b = buffers[index % buffers.count]
        index += 1
        memset(b.contents(), 0, 32)
        return b
    }

    func store(_ b: MTLBuffer, cells: (sim: Float, motion: Float)) {
        let p = b.contents().bindMemory(to: UInt32.self, capacity: 8)
        let s = Float(p[0]) / 1000 / cells.sim, a = Float(p[1]) / 1000 / cells.motion
        let m = Float(p[2]) / 1e6, act = Float(p[3]) / 1e6, disp = Float(p[4]) / 1e6, pop = Float(p[5]) / 1e6
        lock.withLock { speed = s; accel = a; maxVelocity = m; motionActivity = act; maxDisplacement = disp; popMax = pop }
    }

    func read() -> (Float, Float, Float, Float, Float, Float) {
        lock.withLock { (speed, accel, maxVelocity, motionActivity, maxDisplacement, popMax) }
    }
    func reset() {
        lock.withLock {
            speed = 0; accel = 0; maxVelocity = .infinity; motionActivity = .infinity
            maxDisplacement = .infinity; popMax = .infinity
        }
    }
}
