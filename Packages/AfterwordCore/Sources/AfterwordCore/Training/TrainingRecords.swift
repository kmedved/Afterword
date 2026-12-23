#if !AFTERWORD_DISTRIBUTION
import Foundation

/// Retention and limits for personal-build Training Capture (`docs/TRAINING_CAPTURE.md`).
public enum TrainingCapture {
    public static let defaultRetentionDays = 21
    public static let retentionDayOptions = [7, 14, 21, 30, 60, 90]
    public static let retentionDayRange = 1...90
    /// Approved text-only test cases kept past the window (Mac). 0 keeps none.
    public static let defaultFixtureCap = 500
    public static let fixtureCapOptions = [0, 100, 250, 500, 1_000, 2_000]
    public static let fixtureCapRange = 0...5_000
    /// The iPhone's storage cap: oldest audio goes first, then oldest days.
    public static let defaultStorageCapBytes: Int64 = 500 * 1_024 * 1_024
    public static let tombstoneRetentionDays = 90
    /// A device the hub hasn't collected for longer than this is flagged (Settings, reports).
    public static let staleCollectionSeconds: Double = 48 * 3_600
    /// Share of ordinary typed words kept as word decisions. Every word: owner builds keep
    /// everything typed (DEC-22), so this stays at 1 unless a test lowers it.
    public static let typingSampleRate = 1.0
    /// Characters of the field's text kept before the cursor with each word decision.
    public static let typingContextLimit = 400

    public static func clampedRetentionDays(_ days: Int) -> Int {
        min(max(days, retentionDayRange.lowerBound), retentionDayRange.upperBound)
    }

    public static func clampedFixtureCap(_ cap: Int) -> Int {
        min(max(cap, fixtureCapRange.lowerBound), fixtureCapRange.upperBound)
    }

    /// Anything captured before this moment has expired.
    public static func cutoff(now: Date, retentionDays: Int) -> Date {
        now.addingTimeInterval(-Double(clampedRetentionDays(retentionDays)) * 86_400)
    }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// The capture-day folder name: the UTC date, `YYYY-MM-DD`.
    public static func dayFolderName(for date: Date) -> String {
        let parts = utc.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// The start of a day folder's UTC day, or nil for any other name.
    public static func dayStart(forFolderName name: String) -> Date? {
        let parts = name.split(separator: "-")
        guard name.count == 10, parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        let date = utc.date(from: DateComponents(year: year, month: month, day: day))
        return date.flatMap { dayFolderName(for: $0) == name ? $0 : nil }
    }

    /// Record ids are UUID-like (letters, digits, `-`), so they are safe as file names.
    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}

/// Where a dictation came from.
public enum TrainingSource: String, Codable, Sendable {
    case iosKeyboard = "ios-keyboard"
    /// Dictated in the app's Warm Session and inserted by the keyboard (DEC-44).
    case iosWarmSession = "ios-warm-session"
    case macPushToTalk = "mac-ptt"
    /// Dictated in T3 Tabs on the iPhone and handed over through the shared-speech training inbox
    /// (`SharedSpeechTrainingInbox`, DEC-72).
    case iosT3 = "ios-t3"
}

/// What happened to a dictation after it went into the field. Ambiguous cases are `unknown`.
public enum TrainingOutcome: String, Codable, Sendable, CaseIterable {
    case unchanged, edited, undone, redictated, unknown
}

/// `device.json`: one capturing device's enrollment and settings.
public struct TrainingDeviceInfo: Codable, Equatable, Sendable {
    public var schema = "afterword.training.device"
    public var v = 1
    public var deviceID: String
    public var platform: String
    public var name: String
    /// Increases on every Delete Everything; older generations are erased everywhere.
    public var generation: Int
    public var retentionDays: Int
    public var enrolled: Bool
    public var paused: Bool
    public var includeTyping: Bool
    public var consentedAt: Double?
    public var updatedAt: Double

    public init(
        deviceID: String = UUID().uuidString,
        platform: String,
        name: String,
        generation: Int = 1,
        retentionDays: Int = TrainingCapture.defaultRetentionDays,
        enrolled: Bool = false,
        paused: Bool = false,
        includeTyping: Bool = true,
        consentedAt: Double? = nil,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.deviceID = deviceID
        self.platform = platform
        self.name = name
        self.generation = generation
        self.retentionDays = TrainingCapture.clampedRetentionDays(retentionDays)
        self.enrolled = enrolled
        self.paused = paused
        self.includeTyping = includeTyping
        self.consentedAt = consentedAt
        self.updatedAt = updatedAt
    }

    /// Enrolled and not paused.
    public var isCapturing: Bool { enrolled && !paused }
}

/// Peak and loudness of a kept clip (dBFS).
public struct TrainingAudioLevels: Codable, Equatable, Sendable {
    public var peakDBFS: Double
    public var rmsDBFS: Double
    public var activeP90DBFS: Double?
    public var noiseFloorDBFS: Double?

    public init(peakDBFS: Double, rmsDBFS: Double, activeP90DBFS: Double? = nil, noiseFloorDBFS: Double? = nil) {
        self.peakDBFS = peakDBFS
        self.rmsDBFS = rmsDBFS
        self.activeP90DBFS = activeP90DBFS
        self.noiseFloorDBFS = noiseFloorDBFS
    }

    /// Speech (active P90) over the noise floor, in dB; nil when either wasn't measured.
    public var snrDB: Double? {
        guard let activeP90DBFS, let noiseFloorDBFS else { return nil }
        return activeP90DBFS - noiseFloorDBFS
    }
}

/// One line of `dictations.jsonl`.
public struct TrainingDictationRecord: Codable, Equatable, Sendable {
    public var schema = "afterword.training.dictation"
    public var v = 1
    public var id: String
    public var capturedAt: Double
    /// Stamped by `TrainingStore` when the record is kept.
    public var generation: Int
    public var source: TrainingSource
    public var selectedEngine: String?
    public var actualEngine: String?
    public var fallbackReason: String?
    public var promptMode: String?
    public var style: String?
    public var audioSeconds: Double?
    public var sampleRate: Int?
    public var chunks: Int?
    public var droppedChunks: Int?
    public var captureComplete: Bool?
    /// Audio lost while the microphone was interrupted, measured by the capture itself (nil when
    /// it didn't measure): seconds of exact-zero samples written inside the clip (runs of 100 ms
    /// or more), and seconds of capture time that never reached the file (estimated from the
    /// clock against the audio written). Either above zero makes `captureComplete` false.
    public var zeroSeconds: Double?
    public var missingSeconds: Double?
    /// The part of `missingSeconds` still open at Stop: audio that stopped coming before the end
    /// (often after the speaker had finished), not mid-clip. Nil when the capture didn't say (older
    /// builds): then all of `missingSeconds` reads as mid-clip.
    public var missingAtStopSeconds: Double?
    public var levels: TrainingAudioLevels?
    public var rawText: String
    public var formattedText: String?
    public var cleanedText: String?
    /// What actually went into the field (after contextual spacing and casing); nil when held.
    public var insertedText: String?
    public var cleanupTier: String?
    public var cleanupEngine: String?
    public var cleanupStatus: String?
    public var cleanupMs: Int?
    public var cleanupReason: String?
    public var delivery: String?
    /// Non-PII field traits (keyboard type, return key, autocorrection, capitals, content type).
    public var fieldTraits: String?
    public var appBundleID: String?
    public var typingModelState: String?
    public var totalMs: Int?
    /// `audio/<id>.wav` in the record's day folder, when audio was kept.
    public var audioFile: String?
    /// Set only on Mic Calibration dictations (CBT-75): which run, round, microphone setup and
    /// sentence it was, so the hub scores it against the known words. Optional and additive:
    /// records without it read as before, and readers that don't know it ignore it.
    public var calibration: TrainingCalibrationTag?
    /// Passive microphone telemetry from the keyboard (CBT-103), optional and additive: the clip's
    /// 10.7 kHz cliff (11–11.9 kHz against 9.3–10.3 kHz, dB; a headset's call link sits far
    /// below zero), why the microphone was chosen at touch-down (`headset`, `noisy-headset`, …),
    /// whether voice processing was requested for a headset press, and whether WebKit's track
    /// reported it applied (echo cancellation or noise suppression on).
    public var callBandDropDB: Double?
    public var micReason: String?
    public var voiceProcessingRequested: Bool?
    public var voiceProcessingApplied: Bool?

    public init(
        id: String = UUID().uuidString,
        capturedAt: Double,
        source: TrainingSource,
        rawText: String
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.generation = 0
        self.source = source
        self.rawText = rawText
    }

    /// The `actualEngine` of a Mac dictation. Cohere 2.0 (2B) and Nano run under one engine ID, so
    /// for them it is the model: the nightly has to know 2B's own text from Nano's.
    public static func macActualEngine(engineID: String, model: String?) -> String {
        engineID == CohereModelCatalog.engineID ? model ?? engineID : engineID
    }
}

/// A Mic Calibration dictation's place in its run (`TrainingDictationRecord.calibration`).
public struct TrainingCalibrationTag: Codable, Equatable, Sendable {
    public var run: String
    /// `home` or `outdoors`.
    public var place: String
    /// 1-based round within the run.
    public var round: Int
    /// `airpods`, `iphone-mic` or the historical `whisper` round.
    public var mode: String
    /// 0-based sentence within the round.
    public var sentence: Int
    /// The sentence shown to read.
    public var reference: String
    /// Dictate press to the first audio.
    public var startDelayMs: Int?
    /// 80–150 Hz over 300–3,000 Hz, in dB: the AirPods' call mic sits well above the iPhone's.
    public var lowBandDB: Double?
    /// `airpods` or `iphone`, judged from the sound.
    public var micBySound: String?
    /// Historical third round. Whether the high-quality Bluetooth link was on.
    public var hqBluetooth: Bool?

    public init(run: String, place: String, round: Int, mode: String, sentence: Int, reference: String) {
        self.run = run
        self.place = place
        self.round = round
        self.mode = mode
        self.sentence = sentence
        self.reference = reference
    }
}

/// One line of `outcomes.jsonl`, written into the dictation's capture-day folder.
public struct TrainingOutcomeRecord: Codable, Equatable, Sendable {
    public var schema = "afterword.training.outcome"
    public var v = 1
    /// The dictation's id.
    public var id: String
    /// The dictation's capture time (so the line expires with it).
    public var capturedAt: Double
    public var observedAt: Double
    public var outcome: TrainingOutcome
    /// The dictation's span as it now reads; set only for `edited`.
    public var finalText: String?
    /// `undo` (the Undo dictation chip) or `deleted` (the span was erased).
    public var method: String?
    /// What ended tracking: `next-dictation`, `return`, `document`, `hide`.
    public var trigger: String?
    public var keyboardEdits: Int?
    public var redictatedBy: String?

    public init(id: String, capturedAt: Double, observedAt: Double, outcome: TrainingOutcome) {
        self.id = id
        self.capturedAt = capturedAt
        self.observedAt = observedAt
        self.outcome = outcome
    }
}

/// A reading the typing decoder weighed for a word.
public struct TrainingTypingReading: Codable, Equatable, Sendable {
    public var text: String
    public var cost: Double

    public init(text: String, cost: Double) {
        self.text = text
        self.cost = cost
    }
}

/// One line of `typing.jsonl`: one word's decision, or one correction, with the word before it
/// and the text the typing model read. The full keystroke stream is `keystrokes.jsonl`
/// (`TrainingKeystrokeRecord`). Owner builds only (DEC-22).
public struct TrainingTypingRecord: Codable, Equatable, Sendable {
    public var schema = "afterword.training.typing"
    public var v = 1
    public var id: String
    public var capturedAt: Double
    public var generation: Int
    /// `decision` or `correction`.
    public var kind: String
    /// Decisions: `autocorrect`, `close`, `nearMiss`, or `plain` (`sample` in older records).
    public var reason: String?
    /// Corrections: `autocorrect`, `autocorrect_undo`, `autocorrect_kept` (still in the field
    /// when it was sent, left or hidden), `autocorrect_handfix` (erased and typed as another
    /// word), `retyped` (a word erased and typed again differently), `kept_typed` (the typed
    /// word picked from the strip over its autocorrection) or `suggestion`.
    public var op: String?
    public var typed: String?
    public var replacement: String?
    public var taps: [[Double]]?
    public var literalCost: Double?
    public var readings: [TrainingTypingReading]?
    public var nearMisses: [TrainingTypingReading]?
    public var neuralDelta: Double?
    public var source: String?
    public var typingLM: String?
    public var from: String?
    public var to: String?
    public var slot: Int?
    public var candidates: [String]?
    public var textReplacement: Bool?
    public var split: Bool?
    public var lenDiff: Int?
    public var lmDelta: Double?
    public var posture: String?
    public var isSplit: Bool?
    /// The keyboard's size, posture, split, layer and orientation when the word was typed.
    public var layout: String?
    /// Decisions: the word before this one.
    public var previous: String?
    /// The field's text before the cursor when the word was finished (what the typing model
    /// reads), at most `TrainingCapture.typingContextLimit` characters.
    public var context: String?
    /// What the suggestion strip showed just before the word was finished.
    public var strip: [String]?
    /// `autocorrect_handfix` and `retyped`: what was typed before the autocorrection that was
    /// erased, when the erased word was one.
    public var original: String?
    /// The keyboard build (`CFBundleShortVersionString (CFBundleVersion)`); nil in records from
    /// before this field existed, whose autocorrections have no `autocorrect_kept`.
    public var build: String?
    /// The keystroke stretch (`TrainingKeystrokeRecord.id`) this was typed in.
    public var segment: String?

    public init(id: String = UUID().uuidString, capturedAt: Double, kind: String) {
        self.id = id
        self.capturedAt = capturedAt
        self.generation = 0
        self.kind = kind
    }
}

/// Any JSON value: one keystroke event in a `TrainingKeystrokeRecord`.
public enum TrainingJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([TrainingJSONValue])
    case object([String: TrainingJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([TrainingJSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: TrainingJSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): if value.isFinite { try container.encode(value) } else { try container.encodeNil() }
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// A value built by `JSONSerialization` or a Swift literal (`[String: Any]`, numbers,
    /// strings, bools, arrays, `NSNull`); anything else is `null`.
    public init(any value: Any?) {
        switch value {
        case nil, is NSNull: self = .null
        case let value as String: self = .string(value)
        // Swift numbers and bools bridge to NSNumber too; only a CFBoolean is a bool, so
        // `JSONSerialization`'s 0 and 1 stay numbers.
        case let value as NSNumber where CFGetTypeID(value) == CFBooleanGetTypeID(): self = .bool(value.boolValue)
        case let value as NSNumber: self = .number(value.doubleValue)
        case let value as Bool: self = .bool(value)
        case let value as Int: self = .number(Double(value))
        case let value as Double: self = .number(value)
        case let value as Float: self = .number(Double(value))
        case let value as CGFloat: self = .number(Double(value))
        case let value as [Any]: self = .array(value.map { TrainingJSONValue(any: $0) })
        case let value as [String: Any]: self = .object(value.mapValues { TrainingJSONValue(any: $0) })
        default: self = .null
        }
    }

    public subscript(key: String) -> TrainingJSONValue? {
        if case .object(let fields) = self { return fields[key] }
        return nil
    }

    public var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var number: Double? {
        if case .number(let value) = self { return value }
        return nil
    }
}

/// The field's text around the cursor at one moment.
public struct TrainingFieldText: Codable, Equatable, Sendable {
    public var before: String?
    public var after: String?
    public var selected: String?

    public init(before: String? = nil, after: String? = nil, selected: String? = nil) {
        self.before = before
        self.after = after
        self.selected = selected
    }

    public var isEmpty: Bool { (before ?? "").isEmpty && (after ?? "").isEmpty && (selected ?? "").isEmpty }
}

/// One line of `keystrokes.jsonl`: one stretch of typing in one field, every event the keys
/// logged (the key map, each touch with its position and time, every edit, what the strip
/// showed, each word's decision) with the field's text when it began and as it was left, so the
/// keyboard can be replayed on it. A stretch ends at Return, another field, the keyboard hiding,
/// a long pause, or its size limit. Owner builds only (DEC-22): every field the keys type in,
/// nothing filtered.
public struct TrainingKeystrokeRecord: Codable, Equatable, Sendable {
    public var schema = "afterword.training.keystrokes"
    public var v = 1
    public var id: String
    /// Wall-clock time of the first event.
    public var capturedAt: Double
    public var endedAt: Double
    public var generation: Int
    /// One keyboard session (from when the keys were set up) and this stretch's place in it.
    public var session: String
    public var segment: Int
    /// `return`, `field`, `hide`, `idle`, or `length`.
    public var endedBy: String
    public var build: String?
    /// The field: keyboard type, content type, return key, autocorrection, capitals, secure.
    public var field: [String: TrainingJSONValue]?
    public var document: String?
    /// The field's text when the stretch began, and as it was last seen in this field.
    public var start: TrainingFieldText?
    public var end: TrainingFieldText?
    /// The system uptime (seconds, the clock touch times use) of the first event; each event's
    /// `dt` is milliseconds after it.
    public var uptime: Double?
    public var events: [TrainingJSONValue]

    public init(
        id: String = UUID().uuidString,
        capturedAt: Double,
        endedAt: Double,
        session: String,
        segment: Int,
        endedBy: String,
        events: [TrainingJSONValue]
    ) {
        self.id = id
        self.capturedAt = capturedAt
        self.endedAt = endedAt
        self.generation = 0
        self.session = session
        self.segment = segment
        self.endedBy = endedBy
        self.events = events
    }
}

/// One line of `tombstones.jsonl`: forget one dictation, or everything of a generation.
public struct TrainingTombstone: Codable, Equatable, Sendable {
    public var schema = "afterword.training.tombstone"
    public var v = 1
    public var at: Double
    public var id: String?
    public var all: Bool?
    public var generation: Int

    public init(at: Double, id: String? = nil, all: Bool? = nil, generation: Int) {
        self.at = at
        self.id = id
        self.all = all
        self.generation = generation
    }
}

/// `collected.json`: written only by the hub's pull or handoff (`scripts/training-pull.py`);
/// read-only on the phone and on a Mac that hands off.
public struct TrainingCollectionReceipt: Codable, Equatable, Sendable {
    public var schema = "afterword.training.receipt"
    public var v = 1
    public var collectedAt: Double
    public var deviceID: String
    public var generation: Int
    public var audioIDs: [String]
    public var studioRetentionDays: Int?
    public var purgeBefore: Double?
    /// The hub that collected it: its own device id (its vault's `localDeviceID`) and name.
    public var collectorID: String?
    public var collectorName: String?

    public init(
        collectedAt: Double,
        deviceID: String,
        generation: Int,
        audioIDs: [String],
        studioRetentionDays: Int? = nil,
        purgeBefore: Double? = nil,
        collectorID: String? = nil,
        collectorName: String? = nil
    ) {
        self.collectedAt = collectedAt
        self.deviceID = deviceID
        self.generation = generation
        self.audioIDs = audioIDs
        self.studioRetentionDays = studioRetentionDays
        self.purgeBefore = purgeBefore
        self.collectorID = collectorID
        self.collectorName = collectorName
    }
}
#endif
