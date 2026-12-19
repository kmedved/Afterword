import AVFAudio
import Foundation

/// The output identifies a connected headset before WebKit has opened the input. Its name
/// stays the same when Bluetooth switches between playback and the hands-free profile.
///
/// A connected headset records with its own mic. The iPhone mic takes over only on evidence for
/// that headset: its audio cut out (`KeyboardHeadsetDropout`) since its last calibration, or the
/// iPhone mic won its latest complete Mic Calibration.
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
        guard let winner = report?.winner else { return choice(false, "uncalibrated") }
        return choice(winner == .iPhoneMic, "calibrated")
    }
}

/// Separate from the interruption warning. A single 40 ms run of digital zeros is enough
/// to retire a headset, even across PCM buffers, without adding up unrelated short gaps.
/// Runs that start in the first 250 ms are the microphone starting up, not a dropout: every
/// 24 kHz Bluetooth recording in the hub's vault opens with 40–110 ms of zeros, intact or not,
/// while the one real dropout (1.7 s) started 779 ms in.
public struct KeyboardHeadsetDropout {
    public static let startupSeconds = 0.25
    private var seen = 0
    private var runStart = 0
    private var consecutive = 0
    public private(set) var detected = false

    public init() {}

    public mutating func observe<Sample: Numeric>(_ samples: UnsafeBufferPointer<Sample>, sampleRate: Double) {
        guard !detected else { return }
        let limit = Int((sampleRate * 0.040).rounded(.up))
        let startup = Int(sampleRate * Self.startupSeconds)
        for sample in samples {
            if sample == 0 {
                if consecutive == 0 { runStart = seen }
                consecutive += 1
                if consecutive >= limit, runStart >= startup {
                    detected = true
                    return
                }
            } else {
                consecutive = 0
            }
            seen += 1
        }
    }
}
