import Cocoa
import ApplicationServices

/// Event taps that see other apps' keys and trackpad pressure need EITHER Input Monitoring OR
/// Accessibility. (The original single-file version worked from Terminal because Terminal has
/// Accessibility.) A tap created without either is silently limited to JellyScreen's own events,
/// so taps are only created once one of them is granted.
enum InputPermission {
    static var isGranted: Bool { CGPreflightListenEventAccess() || AXIsProcessTrusted() }

    private static var asked = false

    /// Shows the system prompts once per launch; each adds JellyScreen to the matching list in
    /// System Settings › Privacy & Security, so turning it on is a single switch.
    static func requestIfNeeded() {
        guard !isGranted, !asked else { return }
        asked = true
        _ = CGRequestListenEventAccess()
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        Log.info("Typing positions and Force Touch need Accessibility (or Input Monitoring) for JellyScreen: "
                 + "System Settings › Privacy & Security › Accessibility. It starts working as soon as it's on.")
    }
}
