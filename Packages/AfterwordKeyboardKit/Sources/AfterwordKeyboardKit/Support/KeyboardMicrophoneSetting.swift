import Foundation

/// Settings › Keyboard & Dictation: record keyboard dictation with the iPhone's own microphone
/// even while AirPods or other Bluetooth headphones are connected (CBT-71). Their Bluetooth call
/// mic runs at 24 kHz and sounds muffled (CBT-65). Off by default; Mic Calibration's Apply sets it.
public enum KeyboardMicrophoneSetting {
    public static let key = "dictation.iPhoneMicWithBluetooth.v2"
    /// The CBT-71 test build's key. Its iPhone-mic capture opened the AirPods first and lost the
    /// start of every dictation, so a value left on from that test is dropped, never carried over.
    static let retiredKey = "dictation.iPhoneMicWithBluetooth"

    public static var prefersIPhoneMic: Bool {
        get {
            guard let defaults = KeyboardKitStorage.defaults else { return false }
            if defaults.object(forKey: retiredKey) != nil { defaults.removeObject(forKey: retiredKey) }
            return defaults.bool(forKey: key)
        }
        set { KeyboardKitStorage.defaults?.set(newValue, forKey: key) }
    }
}
