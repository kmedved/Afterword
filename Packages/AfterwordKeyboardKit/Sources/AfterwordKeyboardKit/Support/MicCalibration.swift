import Accelerate
import AfterwordCore
import AVFoundation
import Foundation

/// Mic Calibration (CBT-75): Settings › Keyboard & Dictation runs the real Afterword keyboard
/// through three rounds of the same sentences, one microphone setup each, and scores them.
/// The app sets each round up here in the App Group; the keyboard (and the app's warm session
/// for Whisper Mode) reads it at every Dictate press and reports back what it measured.
public enum MicCalibrationMode: String, Codable, CaseIterable, Sendable {
    /// Today's default: with AirPods connected, their Bluetooth call mic.
    case airPods = "airpods"
    /// "Use iPhone Mic with AirPods": the iPhone's own microphone, asked for by device.
    case iPhoneMic = "iphone-mic"
    /// Whisper Mode: the app's warm session with high-quality Bluetooth recording.
    case whisperMode = "whisper"

    public var title: String {
        switch self {
        case .airPods: "AirPods mic"
        case .iPhoneMic: "iPhone mic"
        case .whisperMode: "Whisper Mode"
        }
    }

    public var detail: String {
        switch self {
        case .airPods: "As now: the AirPods' call mic."
        case .iPhoneMic: "The iPhone's own microphone, with AirPods still connected."
        case .whisperMode: "AirPods in high quality, through Afterword. Speak normally."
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
    public static let rounds: [MicCalibrationMode] = [.airPods, .iPhoneMic, .whisperMode]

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

    /// Whether the keyboard asks WebKit for the iPhone's own microphone: the round's mode while a
    /// calibration runs, otherwise the everyday setting.
    public static func prefersIPhoneMic(session: MicCalibrationSession?, everyday: Bool) -> Bool {
        guard let session else { return everyday }
        return session.mode == .iPhoneMic
    }

    /// The preferences the keyboard and the warm session use while a calibration round runs:
    /// Whisper Mode exactly when the round is Whisper Mode, rules-only cleanup (the words are
    /// scored as heard), and the warm session kept open through the Whisper Mode round.
    public static func effective(_ preferences: KeyboardPreferences, session: MicCalibrationSession?) -> KeyboardPreferences {
        guard let session else { return preferences }
        var effective = preferences
        effective.whisperMode = session.mode == .whisperMode
        // Rounds 1-2 test the keyboard's own capture, even where the everyday mode is Warm Session.
        effective.captureMode = .automatic
        effective.hostCleanupTier = .rulesOnly
        if session.mode == .whisperMode, effective.warmDuration.seconds == nil {
            effective.warmDuration = .fifteenMinutes
        }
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
    /// Whether the warm session's AirPods link was in high quality (Whisper Mode round only).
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

    public var hqBluetooth: Bool? {
        let flags = clips.compactMap { $0.result?.hqBluetooth }
        return flags.isEmpty ? nil : flags.allSatisfy { $0 }
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }
}

/// A finished (or stopped) run, kept per place.
public struct MicCalibrationReport: Codable, Equatable, Sendable {
    public var run: String
    public var place: MicCalibrationPlace
    public var startedAt: Double
    public var finishedAt: Double?
    public var rounds: [MicCalibrationRound]

    public init(run: String, place: MicCalibrationPlace, startedAt: Double, rounds: [MicCalibrationRound]) {
        self.run = run
        self.place = place
        self.startedAt = startedAt
        self.rounds = rounds
    }

    /// The lowest word error rate among rounds that weren't capture problems and scored at least
    /// half the sentences; within 2 points, the quicker start.
    public var winner: MicCalibrationMode? {
        Self.best(of: rounds)
    }

    /// What the keyboard uses here by itself (CBT-86): the better of the AirPods-mic and iPhone-mic
    /// rounds, by the same rule. Whisper Mode's round is left out: Whisper Mode is its own choice.
    public var automaticMode: MicCalibrationMode? {
        Self.best(of: rounds.filter { $0.mode != .whisperMode })
    }

    static func best(of rounds: [MicCalibrationRound]) -> MicCalibrationMode? {
        let eligible = rounds.filter { !$0.captureProblem && $0.scored.count * 2 >= MicCalibration.sentences.count && $0.wordErrorRate != nil }
        guard let best = eligible.compactMap(\.wordErrorRate).min() else { return nil }
        return eligible
            .filter { ($0.wordErrorRate ?? 1) <= best + 0.02 }
            .min { ($0.medianStartDelayMs ?? .max) < ($1.medianStartDelayMs ?? .max) }?
            .mode
    }

    static func key(_ place: MicCalibrationPlace) -> String { "calibration.report.\(place.rawValue)" }

    public static func latest(_ place: MicCalibrationPlace, defaults: UserDefaults? = KeyboardKitStorage.defaults) -> MicCalibrationReport? {
        defaults?.data(forKey: key(place)).flatMap { try? JSONDecoder().decode(MicCalibrationReport.self, from: $0) }
    }

    public func save(defaults: UserDefaults? = KeyboardKitStorage.defaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults?.set(data, forKey: Self.key(place))
    }
}

// MARK: - Which mic it sounds like

/// The AirPods' call mic boosts the low end: 80–150 Hz sits 12–21 dB over the voice band
/// (300–3,000 Hz), against 5–8 dB on the iPhone's own microphone (measured on the Duo, Dec 17–18).
public enum MicCalibrationSoundProfile {
    public static func lowBandDB(audioURL: URL, maxSeconds: Double = 30) -> Double? {
        guard let file = try? AVAudioFile(forReading: audioURL) else { return nil }
        let rate = file.processingFormat.sampleRate
        let total = min(Int(file.length), Int(rate * maxSeconds))
        guard total > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(total)) else { return nil }
        do { try file.read(into: buffer, frameCount: AVAudioFrameCount(total)) } catch { return nil }
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        return lowBandDB(samples: Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))), sampleRate: rate)
    }

    public static func lowBandDB(samples: [Float], sampleRate: Double) -> Double? {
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
        return 10 * log10(max(band(80, 150), 1e-20) / voice)
    }

    public static func micBySound(lowBandDB: Double?) -> String? {
        lowBandDB.map { $0 >= MicCalibration.airPodsLowBandDB ? "airpods" : "iphone" }
    }
}
