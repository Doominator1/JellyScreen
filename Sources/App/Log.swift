import Foundation

/// Console logging. The UI never shows status text (DESIGN.md rule 6); diagnostics go here.
/// Verbose output: `JELLYSCREEN_DEBUG=1 build/JellyScreen.app/Contents/MacOS/JellyScreen`
enum Log {
    static let verbose = ProcessInfo.processInfo.environment["JELLYSCREEN_DEBUG"] != nil

    static func info(_ message: @autoclosure () -> String) {
        print("[JellyScreen] \(message())")
        fflush(stdout)
    }

    static func debug(_ message: @autoclosure () -> String) {
        if verbose { info(message()) }
    }
}
