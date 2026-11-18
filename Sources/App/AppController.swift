import Cocoa

/// Owns every component and wires them together. Holds no effect logic of its own.
final class AppController: NSObject, NSApplicationDelegate {
    private let settings = Settings.shared
    private let keyboard = KeyboardInput()
    private let pointer = PointerInput()
    private let sensor = MotionSensor()
    private let haptics = HapticDirector()
    private let cursor = CursorLayer()
    private var gpu: GPUContext!
    private var overlay: OverlayWindow?
    private var lens: LensWindow?
    private var jellyShown = true             // false while the engine is in passthrough
    private var lensShown = false             // the lens window carries the cursor lens in passthrough
    private var engine: JellyEngine?
    private var panel: SettingsPanel!
    private var icon: MenuBarIcon!
    private var system: SystemEvents!
    private var paused = false
    private var wasEnabled = false
    private var keepOnTop: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        GPUTypes.verifyLayouts()
        guard let gpu = GPUContext() else { fail("JellyScreen couldn't start its GPU renderer."); return }
        self.gpu = gpu
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }

        sensor.startListening()
        keyboard.onHotkey = { [weak self] in self?.togglePanel() }
        keyboard.start()
        pointer.start()

        icon = MenuBarIcon { [weak self] in self?.togglePanel() }
        panel = SettingsPanel(settings: settings)
        panel.onQuit = { NSApp.terminate(nil) }
        settings.onChange = { [weak self] name in self?.settingChanged(name) }
        system = SystemEvents(onPause: { [weak self] in self?.setPaused(true) },
                              onResume: { [weak self] in self?.setPaused(false) },
                              onDisplayChange: { [weak self] in self?.rebuildDisplay() })

        rebuildDisplay()
        if settings[Prefs.sensorOn] { sensor.launchHelperIfNeeded() }
        if !settings[Prefs.hasShownPanel] {
            settings[Prefs.hasShownPanel] = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.togglePanel() }
        }
        Log.info("running — click the jelly in the menu bar or press ⌃⌥J for settings")
    }

    /// Quitting plays the switch-off animation first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let engine = engine, let overlay = overlay, revealed, !engine.isWindingDown else { return .terminateNow }
        windDown(engine, overlay) { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// Implode into the menu-bar icon, settle every pixel back to rest, then a brief fade (by then
    /// the jelly shows the screen exactly as it is, so the fade is seamless). Then call `done`.
    private func windDown(_ engine: JellyEngine, _ overlay: OverlayWindow, done: @escaping () -> Void) {
        cursor.setHidden(false)
        engine.animationOrigin = iconOrigin(engine)
        engine.windDown { [weak self] in
            guard let self = self, !(self.settings[Prefs.enabled] && !self.paused) else { done(); return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12
                overlay.animator().alphaValue = 0
            }, completionHandler: done)
        }
    }

    private var revealed = false

    /// Show the overlay once a fresh frame is up, and keep it in front. (Cheap on purpose: no window
    /// list scanning, which stalled Mission Control.)
    /// The engine switched between the jelly overlay and passthrough (also mid switch-off, which
    /// always brings the overlay back so the implosion is visible).
    private func applyPresentation(_ shown: Bool, lens useLens: Bool) {
        jellyShown = shown
        lensShown = !shown && useLens
        guard revealed, let overlay = overlay else { return }
        // In passthrough the overlay leaves the screen entirely: a transparent full-screen window
        // still costs WindowServer a full composite every time anything beneath it changes.
        if shown {
            overlay.alphaValue = 1
            overlay.orderFrontRegardless()
        } else {
            overlay.orderOut(nil)
        }
        lens?.alphaValue = lensShown ? 1 : 0
        lens?.orderFrontRegardless()
    }

    // MARK: - Overlay recovery

    /// WindowServer stopped showing the overlay's frames (measured after dragging a window in Mission
    /// Control). Step 1 re-attaches the window; step 2 swaps in one brand-new drawing view (it holds no
    /// old picture, so there's never a frozen image — just the real screen). After that the engine only
    /// probes a few times a second and the capture slows to 10 fps until frames show again: repeated
    /// view swaps (≈85 MB of buffers each) were making Mission Control itself stutter.
    private func recoverOverlay(_ level: Int) {
        guard let overlay = overlay else { return }
        if level == 1 {
            overlay.orderOut(nil)
            overlay.orderFrontRegardless()
        } else if level == 2 {
            _ = overlay.replaceMetalView()
            Log.debug("overlay: fresh drawing view")
        }
    }

    // MARK: - Frame loop (a display link of our own, independent of the overlay being on screen)

    private var displayLink: CADisplayLink?

    private func startFrameLoop() {
        guard displayLink == nil, let screen = NSScreen.screens.first else { return }
        let link = screen.displayLink(target: self, selector: #selector(frameTick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopFrameLoop() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func frameTick() {
        guard let engine = engine, let overlay = overlay else { return }
        engine.tick(overlay: overlay.metalView)
    }

    private func updateOverlayVisibility() {
        guard let overlay = overlay, let engine = engine, !engine.isWindingDown else { return }
        overlay.alphaValue = (revealed && jellyShown) ? 1 : 0
        lens?.alphaValue = (revealed && lensShown) ? 1 : 0
        if jellyShown { overlay.orderFrontRegardless() }
        lens?.orderFrontRegardless()              // the lens window sits just above the overlay
    }

    func applicationWillTerminate(_ notification: Notification) {
        cursor.setHidden(false)
        engine?.frames.stop()
        sensor.stopListening()
    }

    // MARK: - Wiring

    private func togglePanel() { panel.toggle(anchor: icon.buttonFrame) }

    private func settingChanged(_ name: String) {
        engine?.invalidate()                          // any setting can change the picture: redraw
        switch name {
        case Prefs.enabled.name, "*":
            if settings[Prefs.enabled] != wasEnabled { applyRunState() }
            if name == "*" { panel.sync() }
        case Prefs.sensorOn.name:
            if settings[Prefs.sensorOn] { sensor.launchHelperIfNeeded() }
        default:
            break
        }
    }

    /// (Re)create the overlay and engine for the current main display.
    private func rebuildDisplay() {
        engine?.frames.stop()
        stopFrameLoop()
        overlay?.orderOut(nil)
        lens?.orderOut(nil)
        cursor.setHidden(false)
        guard let screen = NSScreen.screens.first else { return }
        let display = DisplayInfo(screen: screen)
        let inputs = EngineInputs(keyboard: keyboard, pointer: pointer, sensor: sensor, haptics: haptics, cursor: cursor)
        guard let engine = JellyEngine(gpu: gpu, display: display, inputs: inputs) else {
            fail("JellyScreen couldn't set up its renderer.")
            return
        }
        let overlay = OverlayWindow(display: display, device: gpu.device)
        overlay.metalView.delegate = engine
        let lens = LensWindow(side: engine.lensRect(around: [0.5, 0.5]).frame.width, device: gpu.device, level: overlay.level)
        engine.lensView = lens.metalView
        lens.metalView.delegate = engine
        engine.onPrepareOverlay = { [weak overlay] in overlay?.alphaValue = 0; overlay?.orderFrontRegardless() }
        engine.onOverlayStalled = { [weak self] level in self?.recoverOverlay(level) }
        engine.onPositionLens = { [weak lens] frame in lens?.setFrame(frame, display: false) }
        engine.onPresentation = { [weak self] shown, lens in self?.applyPresentation(shown, lens: lens) }
        self.engine = engine
        self.overlay = overlay
        self.lens = lens
        wasEnabled = false
        applyRunState()
    }

    private func setPaused(_ p: Bool) {
        guard paused != p else { return }
        paused = p
        Log.debug(p ? "paused (sleep / lock)" : "resuming")
        applyRunState()
    }

    /// Start or stop everything according to the On switch and sleep/lock state.
    private func applyRunState() {
        guard let engine = engine, let overlay = overlay else { return }
        let on = settings[Prefs.enabled]
        let run = on && !paused
        if run {
            let switchedOn = !wasEnabled
            engine.reset(wobble: switchedOn)
            engine.animationOrigin = iconOrigin(engine)
            revealed = false
            jellyShown = true
            lensShown = false
            overlay.alphaValue = 0                    // shown only once a fresh frame is drawn
            lens?.alphaValue = 0
            lens?.orderFrontRegardless()              // must be on screen for the capture to exclude it
            engine.onFirstDraw = { [weak self] in self?.revealed = true; self?.updateOverlayVisibility() }
            overlay.orderFrontRegardless()
            startFrameLoop()
            // Keep the jelly above everything.
            keepOnTop?.invalidate()
            keepOnTop = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                self?.updateOverlayVisibility()
            }
            RunLoop.main.add(keepOnTop!, forMode: .common)
            engine.frames.start(display: engine.display) { [weak self] in self?.excludedWindowIDs() ?? [] }
        } else {
            keepOnTop?.invalidate()
            keepOnTop = nil
            let stop = { [weak self] in
                guard let self = self, !(self.settings[Prefs.enabled] && !self.paused) else { return }
                overlay.alphaValue = 0
                self.revealed = false
                self.stopFrameLoop()
                overlay.orderOut(nil)
                self.lens?.orderOut(nil)
                engine.frames.stop()
                self.cursor.setHidden(false)
            }
            // Switching off by hand gets the implosion; sleep/lock just stops.
            if wasEnabled && !on && revealed {
                overlay.alphaValue = 1                // the implosion plays on the overlay, even from passthrough
                overlay.orderFrontRegardless()
                windDown(engine, overlay, done: stop)
            } else { stop() }
        }
        icon.setOn(on, animated: on && !wasEnabled)
        wasEnabled = on
    }

    /// The menu-bar icon's centre in uv (top-right corner if it's hidden).
    private func iconOrigin(_ engine: JellyEngine) -> SIMD2<Float> {
        guard let f = icon?.buttonFrame else { return SIMD2(0.92, 0.01) }
        return engine.display.uv(NSPoint(x: f.midX, y: f.midY))
    }

    /// Windows hidden from the capture: the overlay (first — required) and the lens window.
    /// Everything else — the menu bar, our icon, the settings popup — is captured and jellied.
    private func excludedWindowIDs() -> [CGWindowID] {
        [overlay, lens].compactMap { $0 }.map { CGWindowID($0.windowNumber) }
    }

    private func fail(_ message: String) {
        Log.info(message)
        let a = NSAlert()
        a.messageText = message
        a.informativeText = "Rebuild with ./build.sh and open build/JellyScreen.app."
        a.runModal()
        NSApp.terminate(nil)
    }
}
