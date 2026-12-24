import AVFAudio
import Foundation

/// Select before capture. A Bluetooth output identifies the headset before WebKit opens an
/// input. Never infer mouth-to-phone distance from a network, a place or a loud background.
public enum KeyboardMicrophoneSetting {
    public static var connectedHeadset: String? {
        let route = AVAudioSession.sharedInstance().currentRoute
        let headset = (route.outputs + route.inputs).first {
            [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType)
        }
        guard let name = headset?.portName, !name.isEmpty else { return nil }
        return name
    }

    /// The warm app owns its audio session. The extension can only express a preference
    /// on its own inactive session. WebKit decides what it actually opens.
    /// A2DP keeps the headset's listening link alongside its microphone; once the category is
    /// set, the headset's own input is preferred (`preferHeadsetInput`).
    public static func configureBluetooth(_ session: AVAudioSession) throws {
        let options: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP, .allowBluetoothHFP]
        if #available(iOS 26.0, *) {
            do {
                try session.setCategory(.playAndRecord, mode: .default, options: options.union(.bluetoothHighQualityRecording))
                preferHeadsetInput(session)
                return
            } catch {
                // Some routes reject full-bandwidth recording. Keep the headset's call mic.
            }
        }
        try session.setCategory(.playAndRecord, mode: .default, options: options)
        preferHeadsetInput(session)
    }

    /// The connected headset's microphone among the session's inputs: its exact name, else the
    /// only Bluetooth input whose name differs from it only by case.
    public static func headsetInput(_ session: AVAudioSession, headsetName: String? = connectedHeadset) -> AVAudioSessionPortDescription? {
        guard let name = headsetName else { return nil }
        let bluetooth = (session.availableInputs ?? []).filter { [.bluetoothHFP, .bluetoothLE].contains($0.portType) }
        if let exact = bluetooth.first(where: { $0.portName == name }) { return exact }
        let similar = bluetooth.filter { $0.portName.caseInsensitiveCompare(name) == .orderedSame }
        return similar.count == 1 ? similar[0] : nil
    }

    /// Prefer the headset's microphone, never while speaking. Nothing changes when it's already
    /// the route's input or the preferred one.
    public static func preferHeadsetInput(_ session: AVAudioSession, headsetName: String? = connectedHeadset) {
        guard let mic = headsetInput(session, headsetName: headsetName),
              session.currentRoute.inputs.first?.uid != mic.uid, session.preferredInput?.uid != mic.uid else { return }
        try? session.setPreferredInput(mic)
    }

    /// Drop a Bluetooth input preference left from an earlier headset (none connected now, or
    /// this press goes to the iPhone mic), so it never fights the choice made at touch-down.
    public static func clearHeadsetPreference(_ session: AVAudioSession) {
        guard let preferred = session.preferredInput, [.bluetoothHFP, .bluetoothLE].contains(preferred.portType) else { return }
        try? session.setPreferredInput(nil)
    }

    // Ignore the old unbounded headsetDropout flag. It counted Bluetooth startup padding.
    private static func key(_ headset: String) -> String { "dictation.headsetHealth.v2.\(headset)" }
    private static let lifetime: TimeInterval = 5 * 60

    public struct Choice: Equatable, Sendable {
        public let headset: String?
        public let preferIPhone: Bool
        public let reason: String
        public var usesHeadset: Bool { headset != nil && !preferIPhone }
        public var preference: String { preferIPhone ? "iPhone" : usesHeadset ? "headset" : "default" }
        public var voiceProcessing: Bool { reason == "noisy-headset" }

        /// A rescue is one attempt. A processing trial must not keep renewing itself
        /// from its own processed audio. Reading the choice in Settings consumes neither.
        public func didStart(defaults: UserDefaults? = KeyboardKitStorage.defaults) {
            guard let headset, reason == "repeated-dropout" || voiceProcessing else { return }
            defaults?.removeObject(forKey: key(headset))
        }

        /// Only a *second* independent gap on the same headset warrants a one-shot phone
        /// rescue. A high noise floor can change processing on the headset, never the mic.
        public func record(
            headsetConfirmed: Bool, interrupted: Bool, dropout: Bool, noisy: Bool,
            now: Date = Date(), defaults: UserDefaults? = KeyboardKitStorage.defaults
        ) {
            guard let headset, usesHeadset, reason != "calibration", headsetConfirmed, !interrupted,
                  let defaults else { return }
            let key = KeyboardMicrophoneSetting.key(headset)
            let tryProcessing = noisy && !dropout && !voiceProcessing
            if !dropout && !tryProcessing {
                defaults.removeObject(forKey: key)
                return
            }
            let prior = recent(headset, now: now, defaults: defaults)
            let gaps = dropout ? (prior?["gaps"] ?? 0) + 1 : 0
            defaults.set(["at": now.timeIntervalSince1970, "gaps": gaps, "noisy": tryProcessing ? 1.0 : 0.0], forKey: key)
        }
    }

    private static func recent(_ headset: String, now: Date, defaults: UserDefaults?) -> [String: Double]? {
        guard let state = defaults?.dictionary(forKey: key(headset)) as? [String: Double],
              let at = state["at"], (0..<lifetime).contains(now.timeIntervalSince1970 - at) else { return nil }
        return state
    }

    /// Called once on touch-down, without waiting for audio or a network check.
    public static func choose(
        headset: String?, calibration: MicCalibrationMode? = nil,
        now: Date = Date(), defaults: UserDefaults? = KeyboardKitStorage.defaults
    ) -> Choice {
        func choice(_ phone: Bool, _ reason: String) -> Choice {
            Choice(headset: headset, preferIPhone: phone, reason: reason)
        }
        if let calibration { return choice(calibration == .iPhoneMic, "calibration") }
        guard let headset else { return choice(false, "no-bluetooth") }
        let state = recent(headset, now: now, defaults: defaults)
        // A valid comparison describes the conditions when it ran, not every future walk.
        if let report = MicCalibrationReport.latest(headset: headset, defaults: defaults),
           let end = report.finishedAt, (0..<lifetime).contains(now.timeIntervalSince1970 - end),
           end >= (state?["at"] ?? 0), let winner = report.winner {
            return choice(winner == .iPhoneMic, "calibrated")
        }
        if (state?["gaps"] ?? 0) >= 2 { return choice(true, "repeated-dropout") }
        if state?["noisy"] == 1 { return choice(false, "noisy-headset") }
        return choice(false, "headset")
    }
}

/// Measure the leading pad separately. Only count a contiguous 40 ms hole *between* sounds
/// after the link has settled, even across buffers. Neither startup nor a silent tail counts.
public struct KeyboardHeadsetDropout {
    public private(set) var firstSignalFrame: Int?
    public private(set) var detected = false
    private var seen = 0
    private var consecutive = 0

    public init() {}

    public mutating func observe<Sample: Numeric>(_ samples: UnsafeBufferPointer<Sample>, sampleRate: Double) {
        guard !detected else { return }
        let limit = Int((sampleRate * 0.040).rounded(.up))
        let settling = Int(sampleRate * 0.150)
        for sample in samples {
            if sample == 0 {
                consecutive += 1
            } else {
                if let firstSignalFrame {
                    if consecutive >= limit, seen - consecutive >= firstSignalFrame + settling {
                        detected = true
                        return
                    }
                } else {
                    firstSignalFrame = seen
                }
                consecutive = 0
            }
            seen += 1
        }
    }
}
