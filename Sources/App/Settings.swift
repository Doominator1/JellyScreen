import Foundation

/// A typed user setting with its default.
struct Pref<Value> {
    let name: String
    let defaultValue: Value
    init(_ name: String, _ defaultValue: Value) { self.name = name; self.defaultValue = defaultValue }
}

/// Every user setting (DESIGN.md rule 3). Strength sliders run 0…2 with 1 = the tuned default;
/// Jellyness, Haptics, Shine and Fringe run 0…1.
enum Prefs {
    static let enabled       = Pref("enabled", true)
    static let jellyness     = Pref("jellyness", 0.5)

    static let mouseOn       = Pref("mouseOn", true)
    static let mouse         = Pref("mouse", 1.0)
    static let motionOn      = Pref("motionOn", true)
    static let motion        = Pref("motion", 1.0)
    static let typingOn      = Pref("typingOn", true)
    static let typing        = Pref("typing", 1.0)
    static let sensorOn      = Pref("sensorOn", false)    // off: turning it on asks for an admin password
    static let sensor        = Pref("sensor", 1.0)
    static let invertTilt    = Pref("invertTilt", false)
    static let hapticsOn     = Pref("hapticsOn", false)
    static let haptics       = Pref("haptics", 0.6)

    static let shineOn       = Pref("shineOn", true)
    static let shine         = Pref("shine", 0.5)
    static let fringeOn      = Pref("fringeOn", true)
    static let fringe        = Pref("fringe", 0.5)
    static let cursorInJelly = Pref("cursorInJelly", false)

    /// Everything Reset restores. Keep in sync with the list above.
    static let resettable = [enabled.name, jellyness.name, mouseOn.name, mouse.name, motionOn.name, motion.name,
                             typingOn.name, typing.name, sensorOn.name, sensor.name, invertTilt.name,
                             hapticsOn.name, haptics.name, shineOn.name, shine.name, fringeOn.name, fringe.name,
                             cursorInJelly.name]

    /// App state that is not a user setting (not reset).
    static let hasShownPanel = Pref("hasShownPanel", false)
}

/// Reads and writes settings. Main thread only.
final class Settings {
    static let shared = Settings()
    private let store = UserDefaults.standard

    /// Called after any change with the setting's name, or "*" after Reset.
    var onChange: ((String) -> Void)?

    subscript(p: Pref<Bool>) -> Bool {
        get { store.object(forKey: p.name) as? Bool ?? p.defaultValue }
        set { store.set(newValue, forKey: p.name); onChange?(p.name) }
    }

    subscript(p: Pref<Double>) -> Double {
        get { store.object(forKey: p.name) as? Double ?? p.defaultValue }
        set { store.set(newValue, forKey: p.name); onChange?(p.name) }
    }

    /// A strength as Float, or 0 when its toggle is off.
    func strength(_ on: Pref<Bool>, _ value: Pref<Double>) -> Float {
        self[on] ? Float(self[value]) : 0
    }

    func reset() {
        for name in Prefs.resettable { store.removeObject(forKey: name) }
        onChange?("*")
    }
}
