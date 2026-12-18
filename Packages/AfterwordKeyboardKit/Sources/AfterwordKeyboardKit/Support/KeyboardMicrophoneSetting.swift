import Foundation
import Network

/// Which microphone keyboard dictation records with while AirPods or other Bluetooth headphones are
/// connected: their call mic, or the iPhone's own (CBT-71). Automatic (CBT-86): Mic Calibration's
/// latest result for where the iPhone is now decides, with no switch to remember.
///
/// - Place: on Wi-Fi counts as Home, anywhere else (cellular, no network) as Outdoors
///   (`KeyboardPlace`). Each place uses its own calibration run.
/// - Mic: the better of the calibration's AirPods-mic and iPhone-mic rounds
///   (`MicCalibrationReport.automaticMode`). Whisper Mode's round never decides it: Whisper Mode is
///   its own choice (DEC-74).
/// - No calibration for the place: the AirPods' mic, as before.
public enum KeyboardMicrophoneSetting {
    /// The CBT-71 test toggle and its successor, from builds that had a switch: never read now.
    static let retiredKeys = ["dictation.iPhoneMicWithBluetooth", "dictation.iPhoneMicWithBluetooth.v2"]

    public static var prefersIPhoneMic: Bool {
        prefersIPhoneMic(place: KeyboardPlace.current)
    }

    public static func prefersIPhoneMic(place: MicCalibrationPlace?, defaults: UserDefaults? = KeyboardKitStorage.defaults) -> Bool {
        if let defaults { for key in retiredKeys where defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) } }
        guard let place, let report = MicCalibrationReport.latest(place, defaults: defaults) else { return false }
        return report.automaticMode == .iPhoneMic
    }
}

/// Where the iPhone is, as far as the keyboard can tell without asking for location: on Wi-Fi is
/// Home, otherwise Outdoors. `start()` as the keyboard appears; nil until the first path arrives.
public enum KeyboardPlace {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var monitor: NWPathMonitor?
    nonisolated(unsafe) private static var latest: MicCalibrationPlace?

    public static var current: MicCalibrationPlace? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    public static func start() {
        lock.lock()
        defer { lock.unlock() }
        guard monitor == nil else { return }
        let path = NWPathMonitor()
        path.pathUpdateHandler = { update in
            let place: MicCalibrationPlace = update.status == .satisfied && update.usesInterfaceType(.wifi) ? .home : .outdoors
            lock.lock()
            latest = place
            lock.unlock()
        }
        path.start(queue: DispatchQueue(label: "Afterword.KeyboardPlace", qos: .utility))
        monitor = path
    }
}
