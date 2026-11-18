import Cocoa

/// Sleep / wake, screen lock / unlock, user switching and display changes, boiled down to:
/// "pause", "resume" and "the display changed". Resume only fires once the Mac is both awake and
/// unlocked, and is debounced so a wake + unlock pair restarts the capture once.
final class SystemEvents {
    private let onPause: () -> Void
    private let onResume: () -> Void
    private let onDisplayChange: () -> Void
    private var asleep = false
    private var locked = false
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var resumeWork: DispatchWorkItem?
    private var displayWork: DispatchWorkItem?

    init(onPause: @escaping () -> Void, onResume: @escaping () -> Void, onDisplayChange: @escaping () -> Void) {
        self.onPause = onPause
        self.onResume = onResume
        self.onDisplayChange = onDisplayChange

        let ws = NSWorkspace.shared.notificationCenter
        observe(ws, NSWorkspace.willSleepNotification) { $0.asleep = true; $0.pause() }
        observe(ws, NSWorkspace.screensDidSleepNotification) { $0.asleep = true; $0.pause() }
        observe(ws, NSWorkspace.sessionDidResignActiveNotification) { $0.locked = true; $0.pause() }
        observe(ws, NSWorkspace.didWakeNotification) { $0.asleep = false; $0.scheduleResume() }
        observe(ws, NSWorkspace.screensDidWakeNotification) { $0.asleep = false; $0.scheduleResume() }
        observe(ws, NSWorkspace.sessionDidBecomeActiveNotification) { $0.locked = false; $0.scheduleResume() }

        let dist = DistributedNotificationCenter.default()
        observe(dist, Notification.Name("com.apple.screenIsLocked")) { $0.locked = true; $0.pause() }
        observe(dist, Notification.Name("com.apple.screenIsUnlocked")) { $0.locked = false; $0.scheduleResume() }

        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification) { me in
            me.displayWork?.cancel()
            let w = DispatchWorkItem { [weak me] in me?.onDisplayChange() }
            me.displayWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
        }
    }

    deinit { for (c, t) in tokens { c.removeObserver(t) } }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping (SystemEvents) -> Void) {
        let t = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            if let self = self { body(self) }
        }
        tokens.append((center, t))
    }

    private func pause() {
        resumeWork?.cancel()
        onPause()
    }

    private func scheduleResume() {
        guard !asleep, !locked else { return }
        resumeWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, !self.asleep, !self.locked else { return }
            self.onResume()
        }
        resumeWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
    }
}
