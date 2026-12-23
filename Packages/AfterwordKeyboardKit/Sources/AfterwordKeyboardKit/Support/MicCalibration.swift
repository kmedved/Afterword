import Accelerate
import AfterwordCore
import AVFoundation
import Foundation

/// Mic Calibration (CBT-75): Settings › Keyboard & Dictation runs the real Afterword keyboard
/// through a headset and the iPhone microphone. The keyboard reads each round's setup at touch-down.
public enum MicCalibrationMode: String, Codable, CaseIterable, Sendable {
    /// The connected headset’s microphone.
    case airPods = "airpods"
    /// The iPhone microphone, requested by device.
    case iPhoneMic = "iphone-mic"

    public var title: String {
        switch self {
        case .airPods: "Headset mic"
        case .iPhoneMic: "iPhone mic"
        }
    }

    public var detail: String {
        switch self {
        case .airPods: "Use the connected headset’s microphone."
        case .iPhoneMic: "The iPhone's own microphone, with the headset still connected."
        }
    }
}

public enum MicCalibrationPlace: String, Codable, CaseIterable, Sendable, Identifiable {
    case home
    case outdoors

    public var id: String { rawValue }
    public var title: String { self == .home ? "Home" : "Outdoors" }
}

public enum MicCalibration {
    public static let rounds: [MicCalibrationMode] = [.airPods, .iPhoneMic]

    /// Read the same in every round, so every mode is scored against the same words.
    public static let sentences = [
        "Can you send me the notes from this morning's meeting?",
        "I'm running a little late, so please start without me.",
        "The elevator in our building is broken again.",
        "Please pick up milk, eggs, and a loaf of bread.",
        "Let's move the call to Thursday afternoon.",
        "Remind me to renew my passport before the trip.",
        "She said the package should arrive by Friday.",
        "We should walk the dog before it gets dark.",
    ]

    /// A round stops after this many broken clips: the capture failed, not the microphone.
    public static let brokenClipsToStop = 2
    /// Audio later than this after the press is a capture problem.
    public static let lateStartMs = 1_500
    /// Low-band (80–150 Hz) lift over the voice band (300–3,000 Hz) at or above which the audio
    /// sounds like the AirPods' call mic (CBT-65/71: AirPods +12 to +21 dB, iPhone +5 to +8 dB).
    public static let airPodsLowBandDB = 10.5

    /// Compare the microphones using the same keyboard capture and unedited words.
    public static func effective(_ preferences: KeyboardPreferences, session: MicCalibrationSession?) -> KeyboardPreferences {
        guard session != nil else { return preferences }
        var effective = preferences
        // Rounds 1-2 test the keyboard's own capture, even where the everyday mode is Warm Session.
        effective.captureMode = .automatic
        effective.hostCleanupTier = .rulesOnly
        return effective
    }
}

// MARK: - The run, shared with the keyboard

/// The sentence being read now. Written by the app before every sentence; read by the keyboard
/// at the Dictate press, and refreshed every 30 s while the run goes on. The app clears it whenever
/// it leaves the front; a run left behind by a crash stops counting after 2 minutes.
public struct MicCalibrationSession: Codable, Equatable, Sendable {
    public var run: String
    public var place: MicCalibrationPlace
    public var round: Int
    public var mode: MicCalibrationMode
    public var sentence: Int
    public var reference: String
    public var updatedAt: Double

    public static let key = "calibration.session"
    public static let staleAfter: TimeInterval = 2 * 60

    public init(run: String, place: MicCalibrationPlace, round: Int, mode: MicCalibrationMode, sentence: Int, reference: String, updatedAt: Double = Date().timeIntervalSince1970) {
        self.run = run
        self.place = place
        self.round = round
        self.mode = mode
        self.sentence = sentence
        self.reference = reference
        self.updatedAt = updatedAt
    }

    public static func current(now: Date = Date(), defaults: UserDefaults? = KeyboardKitStorage.defaults) -> MicCalibrationSession? {
        guard let data = defaults?.data(forKey: key),
              let session = try? JSONDecoder().decode(MicCalibrationSession.self, from: data),
              now.timeIntervalSince1970 - session.updatedAt < staleAfter else { return nil }
        return session
    }

    public func save(defaults: UserDefaults? = KeyboardKitStorage.defaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults?.set(data, forKey: Self.key)
    }

    public static func clear(defaults: UserDefaults? = KeyboardKitStorage.defaults) {
        defaults?.removeObject(forKey: key)
    }

    public func matches(_ other: MicCalibrationClipID) -> Bool {
        other.run == run && other.round == round && other.sentence == sentence
    }

    public var clipID: MicCalibrationClipID { MicCalibrationClipID(run: run, round: round, sentence: sentence) }

    #if !AFTERWORD_DISTRIBUTION
    /// What Training Capture keeps with the clip, so the hub can score it per round and mode.
    public func trainingTag(_ result: MicCalibrationResult?) -> TrainingCalibrationTag {
        var tag = TrainingCalibrationTag(run: run, place: place.rawValue, round: round, mode: mode.rawValue, sentence: sentence, reference: reference)
        tag.startDelayMs = result?.startDelayMs
        tag.lowBandDB = result?.lowBandDB
        tag.micBySound = result?.micBySound
        tag.hqBluetooth = result?.hqBluetooth
        return tag
    }
    #endif
}

public struct MicCalibrationClipID: Codable, Equatable, Sendable {
    public var run: String
    public var round: Int
    public var sentence: Int

    public init(run: String, round: Int, sentence: Int) {
        self.run = run
        self.round = round
        self.sentence = sentence
    }
}

/// The keyboard's (or warm session's) notes on one calibration dictation, for the app's screen.
public struct MicCalibrationResult: Codable, Equatable, Sendable {
    public var clip: MicCalibrationClipID
    /// What went into the field ("" when nothing was heard).
    public var text: String
    /// Dictate key's touch-down to the first audio heard (nil when no audio arrived).
    public var startDelayMs: Int?
    public var audioSeconds: Double?
    public var p90DBFS: Double?
    public var lowBandDB: Double?
    /// "airpods" or "iphone", from the sound (`MicCalibrationSoundProfile`), never WebKit's label.
    public var micBySound: String?
    /// High-quality Bluetooth status reported by a native warm session.
    public var hqBluetooth: Bool?
    public var engine: String?
    public var at: Double

    public init(clip: MicCalibrationClipID, text: String, startDelayMs: Int? = nil, audioSeconds: Double? = nil, p90DBFS: Double? = nil,
                lowBandDB: Double? = nil, micBySound: String? = nil, hqBluetooth: Bool? = nil, engine: String? = nil,
                at: Double = Date().timeIntervalSince1970) {
        self.clip = clip
        self.text = text
        self.startDelayMs = startDelayMs
        self.audioSeconds = audioSeconds
        self.p90DBFS = p90DBFS
        self.lowBandDB = lowBandDB
        self.micBySound = micBySound
        self.hqBluetooth = hqBluetooth
        self.engine = engine
        self.at = at
    }

    public static let key = "calibration.result"

    public static func latest(defaults: UserDefaults? = KeyboardKitStorage.defaults) -> MicCalibrationResult? {
        defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode(MicCalibrationResult.self, from: $0) }
    }

    public func save(defaults: UserDefaults? = KeyboardKitStorage.defaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults?.set(data, forKey: Self.key)
    }
}

/// The mark the keyboard leaves for the app's screen: the keyboard being up (otherwise the screen
/// asks for the globe key). Nothing waits for a cue: he speaks as he taps (CBT-78).
public enum MicCalibrationMarks {
    static let shownKey = "calibration.keyboardShownAt"
    static let hiddenKey = "calibration.keyboardHiddenAt"
    /// "Speak now"'s mark, from the build that waited for it.
    static let retiredAudioKey = "calibration.audio"

    public static func keyboard(shown: Bool, defaults: UserDefaults? = KeyboardKitStorage.defaults) {
        defaults?.set(Date().timeIntervalSince1970, forKey: shown ? shownKey : hiddenKey)
    }

    /// Whether the Afterword keyboard is up now (it came up after `since` and hasn't hidden since).
    public static func keyboardIsUp(since: Double, defaults: UserDefaults? = KeyboardKitStorage.defaults) -> Bool {
        let shown = defaults?.double(forKey: shownKey) ?? 0
        let hidden = defaults?.double(forKey: hiddenKey) ?? 0
        return shown >= since && shown >= hidden
    }

    public static func clear(defaults: UserDefaults? = KeyboardKitStorage.defaults) {
        for key in [retiredAudioKey, MicCalibrationResult.key] { defaults?.removeObject(forKey: key) }
    }
}

// MARK: - Scoring

public enum MicCalibrationScoring {
    /// Lowercase words, apostrophes kept, punctuation dropped.
    public static func words(_ text: String) -> [String] {
        let lowered = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let kept = lowered.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "'" ? Character(scalar) : " "
        }
        return String(kept).split(separator: " ").map(String.init)
    }

    /// Word-level edit distance against the reference, and the reference's word count.
    public static func wordErrors(reference: String, hypothesis: String) -> (errors: Int, words: Int) {
        let ref = words(reference)
        let hyp = words(hypothesis)
        var row = Array(0...hyp.count)
        for i in 1...max(ref.count, 1) where !ref.isEmpty {
            var previous = row[0]
            row[0] = i
            for j in stride(from: 1, through: hyp.count, by: 1) {
                let current = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (ref[i - 1] == hyp[j - 1] ? 0 : 1))
                previous = current
            }
        }
        return (ref.isEmpty ? hyp.count : row[hyp.count], ref.count)
    }

    /// Why a clip says nothing about the microphone: nothing came back, the audio started late, or
    /// it's far too short for the sentence (the start or end was never recorded). Nil: usable.
    public static func brokenReason(_ result: MicCalibrationResult?, reference: String) -> String? {
        guard let result, !words(result.text).isEmpty else { return "nothing came back" }
        if let delay = result.startDelayMs, delay > MicCalibration.lateStartMs {
            return String(format: "audio started %.1f s late", Double(delay) / 1_000)
        }
        let minimum = max(0.9, Double(words(reference).count) * 0.15)
        if let seconds = result.audioSeconds, seconds < minimum {
            return String(format: "only %.1f s recorded", seconds)
        }
        return nil
    }
}

/// One sentence's outcome on the screen.
public struct MicCalibrationClip: Codable, Equatable, Sendable {
    public var sentence: Int
    public var text: String
    public var errors: Int
    public var words: Int
    public var broken: String?
    public var result: MicCalibrationResult?

    public init(sentence: Int, text: String, errors: Int, words: Int, broken: String?, result: MicCalibrationResult?) {
        self.sentence = sentence
        self.text = text
        self.errors = errors
        self.words = words
        self.broken = broken
        self.result = result
    }
}

public struct MicCalibrationRound: Codable, Equatable, Sendable {
    public var mode: MicCalibrationMode
    public var clips: [MicCalibrationClip] = []
    /// Stopped early after `brokenClipsToStop` broken clips.
    public var captureProblem = false

    public init(mode: MicCalibrationMode) {
        self.mode = mode
    }

    public var scored: [MicCalibrationClip] { clips.filter { $0.broken == nil } }
    public var brokenCount: Int { clips.count - scored.count }
    public var wordErrorRate: Double? {
        let words = scored.reduce(0) { $0 + $1.words }
        return words > 0 ? Double(scored.reduce(0) { $0 + $1.errors }) / Double(words) : nil
    }

    public var medianStartDelayMs: Int? { Self.median(clips.compactMap { $0.result?.startDelayMs }.map(Double.init)).map { Int($0) } }
    public var medianP90DBFS: Double? { Self.median(clips.compactMap { $0.result?.p90DBFS }) }

    /// The mic most clips sounded like.
    public var micBySound: String? {
        let votes = clips.compactMap { $0.result?.micBySound }
        guard !votes.isEmpty else { return nil }
        return Dictionary(grouping: votes, by: { $0 }).max { $0.value.count < $1.value.count }?.key
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }
}

/// The last comparison for one headset. Place describes the recording for training only.
public struct MicCalibrationReport: Codable, Equatable, Sendable {
    public var run: String
    public var place: MicCalibrationPlace
    public var headset: String
    public var startedAt: Double
    public var finishedAt: Double?
    public var rounds: [MicCalibrationRound]

    public init(run: String, place: MicCalibrationPlace, headset: String, startedAt: Double, rounds: [MicCalibrationRound]) {
        self.run = run
        self.headset = headset
        self.place = place
        self.startedAt = startedAt
        self.rounds = rounds
    }

    /// A faster link is no reason to move the mic away from the speaker. Compare only
    /// complete, matched sentences where the two recordings really used different inputs.
    public var winner: MicCalibrationMode? {
        guard let phone = rounds.first(where: { $0.mode == .iPhoneMic }),
              let headset = rounds.first(where: { $0.mode == .airPods }),
              [phone, headset].allSatisfy({ !$0.captureProblem && $0.scored.count == MicCalibration.sentences.count }),
              phone.scored.allSatisfy({ $0.result?.micBySound == "iphone" }),
              headset.scored.allSatisfy({ $0.result?.micBySound == "airpods" }),
              let a = phone.wordErrorRate, let b = headset.wordErrorRate else { return nil }
        return b > a + 0.02 ? .iPhoneMic : .airPods
    }

    static func key(_ headset: String) -> String { "calibration.headset.\(headset)" }

    public static func latest(headset: String, defaults: UserDefaults? = KeyboardKitStorage.defaults) -> MicCalibrationReport? {
        defaults?.data(forKey: key(headset)).flatMap { try? JSONDecoder().decode(MicCalibrationReport.self, from: $0) }
    }

    public func save(defaults: UserDefaults? = KeyboardKitStorage.defaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults?.set(data, forKey: Self.key(headset))
    }
}

// MARK: - Which mic it sounds like

/// The AirPods' call mic boosts the low end: 80–150 Hz sits 12–21 dB over the voice band
/// (300–3,000 Hz), against 5–8 dB on the iPhone's own microphone (measured on the Duo, Dec 17–18).
public enum MicCalibrationSoundProfile {
    /// Sustained background under speech counts as noisy above this floor (dBFS), when the
    /// speech sits no more than `noisyMaxSNRDB` over it (CBT-103: 20 dB missed garbled HFP walks).
    public static let noisyFloorDBFS: Double = -50
    public static let noisyMaxSNRDB: Double = 22

    public struct Measurement: Sendable {
        public let lowBandDB: Double
        /// A sharp cutoff at 10.7 kHz is consistent with the AirPods call link, even
        /// when WebKit resampled it to 48 kHz. Wideband alone cannot identify a mic.
        public let callBandDropDB: Double?
        // Use a stricter cutoff for routing than for an offline report. The Duo's clean
        // call links measured −27…−53 dB. Ambiguous 48 kHz clips reached −20 dB.
        public var isCallLink: Bool { (callBandDropDB ?? 0) <= -24 }
        public var isWideband: Bool { (callBandDropDB ?? -.infinity) > -15 }
        public let noisy: Bool
        /// Speech (active P90) over the noise floor, in dB, for the logs; nil when unmeasured.
        public let snrDB: Double?
    }

    public static func lowBandDB(audioURL: URL, maxSeconds: Double = 30) -> Double? {
        measure(audioURL: audioURL, maxSeconds: maxSeconds)?.lowBandDB
    }

    public static func measure(audioURL: URL, maxSeconds: Double = 6) -> Measurement? {
        guard let file = try? AVAudioFile(forReading: audioURL) else { return nil }
        let rate = file.processingFormat.sampleRate
        let total = min(Int(file.length), Int(rate * maxSeconds))
        guard total > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(total)) else { return nil }
        do { try file.read(into: buffer, frameCount: AVAudioFrameCount(total)) } catch { return nil }
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        return measure(samples: Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))), sampleRate: rate)
    }

    public static func lowBandDB(samples: [Float], sampleRate: Double) -> Double? {
        measure(samples: samples, sampleRate: sampleRate)?.lowBandDB
    }

    public static func measure(samples: [Float], sampleRate: Double) -> Measurement? {
        let log2n = vDSP_Length(sampleRate > 30_000 ? 12 : 11)
        let size = 1 << Int(log2n)
        guard samples.count >= size, let fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else { return nil }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        var power = [Float](repeating: 0, count: size / 2)
        var frames = 0
        var real = [Float](repeating: 0, count: size / 2)
        var imag = [Float](repeating: 0, count: size / 2)
        var start = 0
        while start + size <= samples.count {
            let frame = vDSP.multiply(Array(samples[start..<(start + size)]), window)
            // An exact-zero frame (a dropout) says nothing about the microphone.
            if vDSP.maximumMagnitude(frame) > 0 {
                real.withUnsafeMutableBufferPointer { r in
                    imag.withUnsafeMutableBufferPointer { i in
                        var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                        frame.withUnsafeBufferPointer { f in
                            f.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) {
                                vDSP_ctoz($0, 2, &split, 1, vDSP_Length(size / 2))
                            }
                        }
                        let input = split
                        fft.forward(input: input, output: &split)
                        var magnitudes = [Float](repeating: 0, count: size / 2)
                        vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(size / 2))
                        power = vDSP.add(power, magnitudes)
                    }
                }
                frames += 1
            }
            start += size / 4
        }
        guard frames > 0 else { return nil }
        let binHz = sampleRate / Double(size)
        func band(_ low: Double, _ high: Double) -> Double {
            let lo = max(1, Int(low / binHz)), hi = min(power.count - 1, Int(high / binHz))
            guard hi > lo else { return 0 }
            return Double(power[lo...hi].reduce(0, +)) / Double(hi - lo + 1)
        }
        let voice = band(300, 3_000)
        guard voice > 0 else { return nil }
        let below = band(9_300, 10_300)
        let cliff = sampleRate >= 24_000 && frames >= 20 && below > 0
            ? 10 * log10(max(band(11_000, 11_900), 1e-20) / below) : nil
        // Sustained background under speech, not the speaker's absolute loudness.
        let levels = DictationAudioLevels.measure(samples: samples, sampleRate: sampleRate)
        let snr = levels.map { $0.activeP90DBFS - $0.noiseFloorDBFS }
        let noisy = samples.count >= Int(sampleRate) && (levels.map {
            $0.noiseFloorDBFS > noisyFloorDBFS && $0.activeP90DBFS - $0.noiseFloorDBFS <= noisyMaxSNRDB
        } ?? false)
        return Measurement(lowBandDB: 10 * log10(max(band(80, 150), 1e-20) / voice),
                           callBandDropDB: cliff, noisy: noisy, snrDB: snr)
    }

    public static func micBySound(lowBandDB: Double?) -> String? {
        lowBandDB.map { $0 >= MicCalibration.airPodsLowBandDB ? "airpods" : "iphone" }
    }
}
