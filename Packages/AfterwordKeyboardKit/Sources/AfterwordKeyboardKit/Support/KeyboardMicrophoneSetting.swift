import Foundation

/// Settings › Keyboard: record keyboard dictation with the iPhone's own microphone even while
/// AirPods or other Bluetooth headphones are connected (CBT-71). Their Bluetooth call mic runs
/// at 24 kHz and sounds muffled (CBT-65). Off by default while the home comparison runs.
public enum KeyboardMicrophoneSetting {
    public static let key = "dictation.iPhoneMicWithBluetooth"

    public static var prefersIPhoneMic: Bool {
        get { KeyboardKitStorage.defaults?.bool(forKey: key) ?? false }
        set { KeyboardKitStorage.defaults?.set(newValue, forKey: key) }
    }
}
