import Cocoa

/// The menu-bar popup. Built from a declarative list of rows bound straight to `Prefs`, so adding
/// a setting is one line. It sits UNDER the jelly overlay, so it's captured and wobbles with
/// everything else; clicks pass through the overlay to it. It takes focus when it opens, closes
/// on Esc or any click outside it, and never shows keyboard focus rings.
final class SettingsPanel: NSPanel, NSWindowDelegate {
    var onVisibilityChange: ((Bool) -> Void)?
    var onQuit: (() -> Void)?

    private let settings: Settings
    private var rows: [BoundRow] = []
    private var previousApp: NSRunningApplication?
    private var lastClosed = 0.0
    private var outsideClickMonitor: Any?
    private static let width: CGFloat = 300

    init(settings: Settings) {
        self.settings = settings
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 100),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        level = .popUpMenu                       // below the overlay: the popup is in the jelly too
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        autorecalculatesKeyViewLoop = false
        delegate = self
        buildContent()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // MARK: - Show / hide

    func toggle(anchor: NSRect?) {
        if isVisible { dismiss(restoreFocus: true) }
        else if CACurrentMediaTime() - lastClosed > 0.3 { present(anchor: anchor) }   // ignore the click that just closed it
    }

    private var anchor: NSRect?

    func present(anchor: NSRect?) {
        self.anchor = anchor
        sync()
        let size = frame.size
        let screen = NSScreen.screens.first?.frame ?? .zero
        var origin: NSPoint
        if let a = anchor {
            let x = min(max(a.midX - size.width / 2, screen.minX + 6), screen.maxX - size.width - 6)
            origin = NSPoint(x: x, y: a.minY - size.height - 4)
        } else {                       // icon hidden (e.g. behind the notch): top-right corner
            let v = NSScreen.screens.first?.visibleFrame ?? .zero
            origin = NSPoint(x: v.maxX - size.width - 10, y: v.maxY - size.height - 6)
        }
        setFrameOrigin(origin)
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == getpid() ? nil : front
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(nil)
        // Activation from a status-item click can land a beat late; make sure we end up key.
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isVisible else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.makeKeyAndOrderFront(nil)
        }
        // Clicks in other apps (or the desktop) close it, like any menu-bar popup.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            guard let self = self else { return }
            let p = NSEvent.mouseLocation
            if self.frame.contains(p) || (self.anchor?.contains(p) ?? false) { return }
            self.dismiss(restoreFocus: false)
        }
        onVisibilityChange?(true)
    }

    func dismiss(restoreFocus: Bool) {
        guard isVisible else { return }
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m); outsideClickMonitor = nil }
        orderOut(nil)
        lastClosed = CACurrentMediaTime()
        if restoreFocus { previousApp?.activate(options: []) }
        previousApp = nil
        onVisibilityChange?(false)
    }

    func windowDidResignKey(_ notification: Notification) { dismiss(restoreFocus: false) }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { dismiss(restoreFocus: true) } else { super.keyDown(with: event) }   // Esc
    }

    override func cancelOperation(_ sender: Any?) { dismiss(restoreFocus: true) }

    /// Refresh every control from the stored settings.
    func sync() { rows.forEach { $0.sync() } }

    // MARK: - Layout

    private func buildContent() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false

        func add(_ v: NSView, height: CGFloat) {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
            v.heightAnchor.constraint(equalToConstant: height).isActive = true
            stack.addArrangedSubview(v)
        }
        func bound(_ r: BoundRow) { rows.append(r); add(r, height: 26) }
        func separator() { add(SeparatorRow(), height: 11) }

        bound(BoundRow(settings, "JellyScreen", toggle: Prefs.enabled, bold: true))
        bound(BoundRow(settings, "Jellyness", slider: Prefs.jellyness, range: 0...1))
        separator()
        bound(BoundRow(settings, "Mouse & trackpad", toggle: Prefs.mouseOn, slider: Prefs.mouse, range: 0...2))
        bound(BoundRow(settings, "Screen motion", toggle: Prefs.motionOn, slider: Prefs.motion, range: 0...2))
        bound(BoundRow(settings, "Typing", toggle: Prefs.typingOn, slider: Prefs.typing, range: 0...2))
        bound(BoundRow(settings, "Motion sensor", toggle: Prefs.sensorOn, slider: Prefs.sensor, range: 0...2))
        bound(BoundRow(settings, "Haptics", toggle: Prefs.hapticsOn, slider: Prefs.haptics, range: 0...1))
        separator()
        bound(BoundRow(settings, "Shine", toggle: Prefs.shineOn, slider: Prefs.shine, range: 0...1))
        bound(BoundRow(settings, "Colour fringe", toggle: Prefs.fringeOn, slider: Prefs.fringe, range: 0...1))
        bound(BoundRow(settings, "Cursor in the jelly", toggle: Prefs.cursorInJelly))
        separator()
        add(HintRow("⌃⌥J opens this panel"), height: 18)
        add(ButtonRow(reset: { [weak self] in self?.settings.reset() },
                      quit: { [weak self] in self?.onQuit?() }), height: 30)

        let fx = NSVisualEffectView()
        fx.material = .menu
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 12
        fx.layer?.masksToBounds = true
        fx.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: fx.topAnchor),
            stack.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: fx.bottomAnchor),
        ])
        contentView = fx
        stack.layoutSubtreeIfNeeded()
        setContentSize(NSSize(width: Self.width, height: stack.fittingSize.height))
        sync()
    }
}

// MARK: - Rows

/// Controls never take keyboard focus, so no focus rings appear.
private func unfocusable<T: NSControl>(_ c: T) -> T {
    c.refusesFirstResponder = true
    c.focusRingType = .none
    return c
}

/// A row with an optional checkbox (or label) and an optional slider, bound to settings.
final class BoundRow: NSView {
    private let settings: Settings
    private let togglePref: Pref<Bool>?
    private let sliderPref: Pref<Double>?
    private var check: NSButton?
    private var slider: NSSlider?

    init(_ settings: Settings, _ title: String, toggle: Pref<Bool>? = nil, slider: Pref<Double>? = nil,
         range: ClosedRange<Double> = 0...1, bold: Bool = false, indent: Bool = false) {
        self.settings = settings
        togglePref = toggle
        sliderPref = slider
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        let font = bold ? NSFont.boldSystemFont(ofSize: 13) : NSFont.systemFont(ofSize: 13)
        let x: CGFloat = indent ? 34 : 14
        let titleWidth: CGFloat = slider == nil ? 300 - x - 14 : 140 - (x - 14)

        if toggle != nil {
            let c = unfocusable(NSButton(checkboxWithTitle: title, target: self, action: #selector(toggled)))
            c.font = indent ? .systemFont(ofSize: 12) : font
            c.frame = NSRect(x: x, y: 3, width: titleWidth, height: 20)
            addSubview(c)
            check = c
        } else {
            let l = NSTextField(labelWithString: title)
            l.font = font
            l.frame = NSRect(x: x + 4, y: 4, width: titleWidth, height: 18)
            addSubview(l)
        }
        if slider != nil {
            let s = unfocusable(NSSlider(value: 0, minValue: range.lowerBound, maxValue: range.upperBound,
                                         target: self, action: #selector(slid)))
            s.isContinuous = true
            s.controlSize = .small
            s.frame = NSRect(x: 156, y: 4, width: 130, height: 18)
            addSubview(s)
            self.slider = s
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func sync() {
        if let p = togglePref { check?.state = settings[p] ? .on : .off }
        if let p = sliderPref {
            slider?.doubleValue = settings[p]
            slider?.isEnabled = togglePref.map { settings[$0] } ?? true
        }
    }

    @objc private func toggled() {
        guard let p = togglePref, let c = check else { return }
        settings[p] = c.state == .on
        slider?.isEnabled = c.state == .on
    }

    @objc private func slid() {
        guard let p = sliderPref, let s = slider else { return }
        settings[p] = s.doubleValue
    }
}

private final class SeparatorRow: NSView {
    init() {
        super.init(frame: .zero)
        let b = NSBox(frame: NSRect(x: 14, y: 5, width: 272, height: 1))
        b.boxType = .separator
        addSubview(b)
    }
    required init?(coder: NSCoder) { fatalError() }
}

private final class HintRow: NSView {
    init(_ text: String) {
        super.init(frame: .zero)
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        l.frame = NSRect(x: 18, y: 1, width: 268, height: 16)
        addSubview(l)
    }
    required init?(coder: NSCoder) { fatalError() }
}

private final class ButtonRow: NSView {
    private let reset: () -> Void
    private let quit: () -> Void

    init(reset: @escaping () -> Void, quit: @escaping () -> Void) {
        self.reset = reset
        self.quit = quit
        super.init(frame: .zero)
        let r = unfocusable(NSButton(title: "Reset", target: self, action: #selector(resetClicked)))
        let q = unfocusable(NSButton(title: "Quit JellyScreen", target: self, action: #selector(quitClicked)))
        for b in [r, q] { b.bezelStyle = .rounded; b.controlSize = .regular }
        r.frame = NSRect(x: 12, y: 2, width: 90, height: 26)
        q.frame = NSRect(x: 106, y: 2, width: 182, height: 26)
        addSubview(r)
        addSubview(q)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func resetClicked() { reset() }
    @objc private func quitClicked() { quit() }
}
