import AVFAudio
import Foundation

/// The output identifies a connected headset before WebKit has opened the input. Its name
/// stays the same when Bluetooth switches between playback and the hands-free profile.
public enum KeyboardMicrophoneSetting {
    public static var connectedHeadset: String? {
        let route = AVAudioSession.sharedInstance().currentRoute
        let headset = (route.outputs + route.inputs).first {
            [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType)
        }
        guard let name = headset?.portName, !name.isEmpty else { return nil }
        return name
    }

    public struct Choice: Equatable, Sendable {
        public let headset: String?
        public let preferIPhone: Bool
        public let reason: String
        public var usesHeadset: Bool { headset != nil && !preferIPhone }
        public var preference: String { preferIPhone ? "iPhone" : usesHeadset ? "headset" : "default" }

        /// A fresh, clean calibration can restore a headset. A dropout during calibration
        /// also counts, even if the headset later wins on word error rate.
        public func noteDropout(now: Date = Date(), defaults: UserDefaults? = KeyboardKitStorage.defaults) {
            guard !preferIPhone, let headset else { return }
            defaults?.set(now.timeIntervalSince1970, forKey: dropoutKey(headset))
        }
    }

    private static func dropoutKey(_ headset: String) -> String { "dictation.headsetDropout.\(headset)" }

    /// Called once on touch-down, without waiting for audio or a network check.
    public static func choose(
        headset: String?, calibration: MicCalibrationMode? = nil,
        defaults: UserDefaults? = KeyboardKitStorage.defaults
    ) -> Choice {
        func choice(_ phone: Bool, _ reason: String) -> Choice {
            Choice(headset: headset, preferIPhone: phone, reason: reason)
        }
        if let calibration { return choice(calibration == .iPhoneMic, "calibration") }
        guard let headset else { return choice(false, "no-bluetooth") }
        let report = MicCalibrationReport.latest(headset: headset, defaults: defaults)
        if let dropout = defaults?.double(forKey: dropoutKey(headset)), dropout > 0,
           dropout >= (report?.startedAt ?? 0) {
            return choice(true, "headset-dropout")
        }
        guard let winner = report?.winner else { return choice(true, "uncalibrated") }
        return choice(winner == .iPhoneMic, "calibrated")
    }
}

/// Separate from the interruption warning. A single 40 ms run of digital zeros is enough
/// to retire a headset, even across PCM buffers, without adding up unrelated short gaps.
public struct KeyboardHeadsetDropout {
    private var consecutive = 0
    public private(set) var detected = false

    public init() {}

    public mutating func observe<Sample: Numeric>(_ samples: UnsafeBufferPointer<Sample>, sampleRate: Double) {
        guard !detected else { return }
        let limit = Int((sampleRate * 0.040).rounded(.up))
        for sample in samples {
            consecutive = sample == 0 ? consecutive + 1 : 0
            if consecutive >= limit {
                detected = true
                return
            }
        }
    }
}
