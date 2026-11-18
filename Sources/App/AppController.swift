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
        guard let engine = engine, let overlay = overlay, overlay.isVisible, !engine.isWindingDown else { return .terminateNow }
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

    /// Mission Control draws its own layer above every window, so while it's open the jelly steps
    /// aside (hidden, real cursor back) instead of fighting it and duplicating things.
    private func isMissionControlOpen(_ display: DisplayInfo) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        for w in list where (w[kCGWindowOwnerName as String] as? String) == "Dock" {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer >= 18, layer != 20,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let width = b["Width"], let height = b["Height"] else { continue }
            if width >= display.frame.width * 0.9 && height >= display.frame.height * 0.9 { return true }
        }
        return false
    }

    private var missionControlOpen = false
    private var revealed = false

    private func updateOverlayVisibility() {
        guard let overlay = overlay, let engine = engine, !engine.isWindingDown else { return }
        let mc = isMissionControlOpen(engine.display)
        if mc != missionControlOpen {
            missionControlOpen = mc
            engine.systemUIActive = mc
            if mc { cursor.setHidden(false) }
            Log.debug(mc ? "Mission Control open: stepping aside" : "Mission Control closed")
        }
        overlay.alphaValue = (revealed && !mc) ? 1 : 0
        if !mc { overlay.orderFrontRegardless() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        cursor.setHidden(false)
        engine?.frames.stop()
        sensor.stopListening()
    }

    // MARK: - Wiring

    private func togglePanel() { panel.toggle(anchor: icon.buttonFrame) }

    private func settingChanged(_ name: String) {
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
        overlay?.metalView.isPaused = true
        overlay?.orderOut(nil)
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
        self.engine = engine
        self.overlay = overlay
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
            overlay.alphaValue = 0                    // shown only once a fresh frame is drawn
            engine.onFirstDraw = { [weak self] in self?.revealed = true; self?.updateOverlayVisibility() }
            overlay.orderFrontRegardless()
            overlay.metalView.isPaused = false
            // Keep the jelly above everything, and step aside for Mission Control.
            keepOnTop?.invalidate()
            keepOnTop = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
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
                overlay.metalView.isPaused = true
                overlay.orderOut(nil)
                engine.frames.stop()
                self.cursor.setHidden(false)
            }
            // Switching off by hand gets the implosion; sleep/lock just stops.
            if wasEnabled && !on && overlay.isVisible { windDown(engine, overlay, done: stop) } else { stop() }
        }
        icon.setOn(on, animated: on && !wasEnabled)
        wasEnabled = on
    }

    /// The menu-bar icon's centre in uv (top-right corner if it's hidden).
    private func iconOrigin(_ engine: JellyEngine) -> SIMD2<Float> {
        guard let f = icon?.buttonFrame else { return SIMD2(0.92, 0.01) }
        return engine.display.uv(NSPoint(x: f.midX, y: f.midY))
    }

    /// Windows hidden from the capture: only the overlay itself. Everything else — the menu bar,
    /// our icon, the settings popup — is captured and jellied.
    private func excludedWindowIDs() -> [CGWindowID] {
        overlay.map { [CGWindowID($0.windowNumber)] } ?? []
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
