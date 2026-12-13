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
    /// Share of ordinary typed words kept as a sample (no surrounding words).
    public static let typingSampleRate = 0.05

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
    case macPushToTalk = "mac-ptt"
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

/// One line of `typing.jsonl`: one word's decision, or one correction. Never the previous
/// word, the surrounding text, or a keystroke stream.
public struct TrainingTypingRecord: Codable, Equatable, Sendable {
    public var schema = "afterword.training.typing"
    public var v = 1
    public var id: String
    public var capturedAt: Double
    public var generation: Int
    /// `decision` or `correction`.
    public var kind: String
    /// Decisions: `autocorrect`, `close`, `nearMiss`, or `sample`.
    public var reason: String?
    /// Corrections: `autocorrect`, `autocorrect_undo`, or `suggestion`.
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

    public init(id: String = UUID().uuidString, capturedAt: Double, kind: String) {
        self.id = id
        self.capturedAt = capturedAt
        self.generation = 0
        self.kind = kind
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
