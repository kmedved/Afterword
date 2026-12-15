import Foundation

/// The app (or file) a recording's audio originally came from. Manifest v3, optional: recordings captured by
/// Afterword before v3 carry no origin and count as `.afterword`.
///
/// Decoding is tolerant: an unknown future value decodes as `.file` instead of failing the whole manifest, so a
/// newer hub can add sources without breaking older iPhone or Watch builds.
public enum RecordingOriginApp: String, Codable, Sendable, CaseIterable, Hashable, Comparable {
    case afterword
    case justPressRecord
    case voiceMemos
    case macWhisper
    case file

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RecordingOriginApp(rawValue: raw) ?? .file
    }

    public var displayName: String {
        switch self {
        case .afterword: return "Afterword"
        case .justPressRecord: return "Just Press Record"
        case .voiceMemos: return "Voice Memos"
        case .macWhisper: return "MacWhisper"
        case .file: return "Other files"
        }
    }

    /// Short token for engine IDs and structured search (`source:jpr`).
    public var token: String {
        switch self {
        case .afterword: return "afterword"
        case .justPressRecord: return "jpr"
        case .voiceMemos: return "voicememos"
        case .macWhisper: return "macwhisper"
        case .file: return "file"
        }
    }

    /// Dedupe precedence: closest to the microphone wins (higher is closer). Afterword capture > Just Press
    /// Record / Voice Memos original > MacWhisper copy > re-encoded or unknown file.
    public var precedence: Int {
        switch self {
        case .afterword: return 3
        case .justPressRecord, .voiceMemos: return 2
        case .macWhisper: return 1
        case .file: return 0
        }
    }

    public static func < (lhs: RecordingOriginApp, rhs: RecordingOriginApp) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// The device whose microphone made the original capture, when known (`unknown` for imported files).
/// Deliberately separate from `SourceDevice`, which older builds decode strictly and must not grow new cases.
public enum CaptureDevice: String, Codable, Sendable, CaseIterable, Hashable {
    case appleWatch
    case iPhone
    case mac
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CaptureDevice(rawValue: raw) ?? .unknown
    }

    public init(_ device: SourceDevice) {
        switch device {
        case .appleWatch: self = .appleWatch
        case .iPhone: self = .iPhone
        case .mac: self = .mac
        }
    }

    public var displayName: String {
        switch self {
        case .appleWatch: return "Apple Watch"
        case .iPhone: return "iPhone"
        case .mac: return "Mac"
        case .unknown: return "device unknown"
        }
    }
}

/// A title another copy of the same audio carried, kept as an attributed alternative instead of being lost.
public struct AttributedTitle: Codable, Sendable, Equatable, Hashable, Comparable {
    public let source: RecordingOriginApp
    public let title: String

    public init(source: RecordingOriginApp, title: String) {
        self.source = source
        self.title = title
    }

    public static func < (lhs: AttributedTitle, rhs: AttributedTitle) -> Bool {
        if lhs.source != rhs.source { return lhs.source < rhs.source }
        return lhs.title < rhs.title
    }
}

/// Where an imported recording came from. Identity fields are immutable after import; `alsoIn` and
/// `alternateTitles` only ever grow (a merge is their union), so every device converges without timestamps.
public struct RecordingOrigin: Codable, Sendable, Equatable, Hashable {
    public let app: RecordingOriginApp
    /// The app the audio passed through on its way here, e.g. a Voice Memo imported via MacWhisper.
    public let via: RecordingOriginApp?
    /// Stable ID inside the source app (MacWhisper session ID, Voice Memos unique ID, JPR `YYYY-MM-DD/HH-MM-SS`).
    public let sourceID: String?
    public let originalFilename: String?
    /// SHA-256 of the original bytes as found in the source (equal to `audioSHA256` when bytes were kept).
    public let originalSHA256: String?
    /// Set only for bulk imports (`afterword-import commit`); such recordings never enter automatic transcription.
    public let importBatchID: String?
    public let importedAt: Date?
    public let captureDevice: CaptureDevice
    /// Other sources that held the same audio and were merged into this recording.
    public let alsoIn: [RecordingOriginApp]?
    public let alternateTitles: [AttributedTitle]?

    public init(
        app: RecordingOriginApp,
        via: RecordingOriginApp? = nil,
        sourceID: String? = nil,
        originalFilename: String? = nil,
        originalSHA256: String? = nil,
        importBatchID: String? = nil,
        importedAt: Date? = nil,
        captureDevice: CaptureDevice = .unknown,
        alsoIn: [RecordingOriginApp]? = nil,
        alternateTitles: [AttributedTitle]? = nil
    ) {
        self.app = app
        self.via = via
        self.sourceID = sourceID
        self.originalFilename = originalFilename
        self.originalSHA256 = originalSHA256?.lowercased()
        self.importBatchID = importBatchID
        self.importedAt = importedAt.map(AfterwordJSONCoding.millisecondRounded)
        self.captureDevice = captureDevice
        let others = Set(alsoIn ?? []).subtracting([app])
        self.alsoIn = others.isEmpty ? nil : others.sorted()
        let titles = Set((alternateTitles ?? []).filter {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })
        self.alternateTitles = titles.isEmpty ? nil : titles.sorted()
    }

    /// Order-independent merge: identity comes from `primary` (falling back to `secondary` field by field), the
    /// grow-only lists are unioned. `merge(a, b)` and `merge(b, a)` differ only when the identities conflict,
    /// which can't happen for one recording ID (identity is written once, at import).
    public static func merge(_ primary: RecordingOrigin?, _ secondary: RecordingOrigin?) -> RecordingOrigin? {
        guard let primary else { return secondary }
        guard let secondary else { return primary }
        return RecordingOrigin(
            app: primary.app,
            via: primary.via ?? secondary.via,
            sourceID: primary.sourceID ?? secondary.sourceID,
            originalFilename: primary.originalFilename ?? secondary.originalFilename,
            originalSHA256: primary.originalSHA256 ?? secondary.originalSHA256,
            importBatchID: primary.importBatchID ?? secondary.importBatchID,
            importedAt: primary.importedAt ?? secondary.importedAt,
            captureDevice: primary.captureDevice != .unknown ? primary.captureDevice : secondary.captureDevice,
            alsoIn: (primary.alsoIn ?? []) + (secondary.alsoIn ?? []),
            alternateTitles: (primary.alternateTitles ?? []) + (secondary.alternateTitles ?? [])
        )
    }

    public func adding(alsoIn more: [RecordingOriginApp], alternateTitles moreTitles: [AttributedTitle]) -> RecordingOrigin {
        RecordingOrigin(
            app: app,
            via: via,
            sourceID: sourceID,
            originalFilename: originalFilename,
            originalSHA256: originalSHA256,
            importBatchID: importBatchID,
            importedAt: importedAt,
            captureDevice: captureDevice,
            alsoIn: (alsoIn ?? []) + more,
            alternateTitles: (alternateTitles ?? []) + moreTitles
        )
    }

    /// True for recordings created by a bulk import batch (not single ⌘I / Share Sheet imports).
    public var isBulkImport: Bool {
        importBatchID != nil
    }
}

/// How a recording's original capture time was determined.
public enum RecordedAtSource: String, Codable, Sendable, CaseIterable, Hashable {
    /// The MP4/QuickTime `mvhd` creation time (UTC).
    case mvhd
    /// Just Press Record's `YYYY-MM-DD/HH-MM-SS` archive path (device-local time).
    case jprFolder
    /// The Voice Memos library's recording date.
    case voiceMemos
    /// MacWhisper's session date (the import date for imported files; off by up to hours for Voice Memos).
    case macWhisperSession
    /// File-system creation or modification date.
    case fileDate
    /// The moment Afterword itself captured the audio.
    case capture

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RecordedAtSource(rawValue: raw) ?? .fileDate
    }
}

public enum RecordedAtConfidence: String, Codable, Sendable, CaseIterable, Hashable, Comparable {
    case low
    case medium
    case high

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RecordedAtConfidence(rawValue: raw) ?? .low
    }

    private var rank: Int {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        }
    }

    public static func < (lhs: RecordedAtConfidence, rhs: RecordedAtConfidence) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct RecordedAtCandidate: Codable, Sendable, Equatable, Hashable {
    public let date: Date
    public let source: RecordedAtSource
    public let timeZoneIdentifier: String?

    public init(date: Date, source: RecordedAtSource, timeZoneIdentifier: String? = nil) {
        self.date = AfterwordJSONCoding.millisecondRounded(date)
        self.source = source
        self.timeZoneIdentifier = timeZoneIdentifier
    }
}

/// Evidence for the original recording time. For imports, `RecordingManifest.createdAt` equals `date`; the other
/// candidates are kept so a wrong guess (e.g. a time-zone shift) can be reviewed and corrected later.
public struct RecordedAtEvidence: Codable, Sendable, Equatable, Hashable {
    public let date: Date
    public let source: RecordedAtSource
    public let timeZoneIdentifier: String?
    public let confidence: RecordedAtConfidence
    public let alternatives: [RecordedAtCandidate]?

    public init(
        date: Date,
        source: RecordedAtSource,
        timeZoneIdentifier: String? = nil,
        confidence: RecordedAtConfidence,
        alternatives: [RecordedAtCandidate]? = nil
    ) {
        let rounded = AfterwordJSONCoding.millisecondRounded(date)
        self.date = rounded
        self.source = source
        self.timeZoneIdentifier = timeZoneIdentifier
        self.confidence = confidence
        let cleaned = (alternatives ?? []).filter { !($0.source == source && $0.date == rounded) }
        self.alternatives = cleaned.isEmpty ? nil : cleaned
    }
}

/// Where an imported transcript came from. Imported transcripts live under namespaced engine IDs
/// (`imported.<source>.<engine>`), so they never satisfy a native engine slot and never block automatic work.
public enum TranscriptQualityTier: String, Codable, Sendable, CaseIterable, Hashable {
    /// Produced by Afterword's own engines.
    case gold
    /// Produced by another app (MacWhisper, Just Press Record); useful, but not a reference.
    case silver
    case bronze

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TranscriptQualityTier(rawValue: raw) ?? .bronze
    }
}

public struct TranscriptProvenance: Codable, Sendable, Equatable, Hashable {
    public let importedFrom: RecordingOriginApp
    public let originalEngine: String?
    public let originalModel: String?
    public let quality: TranscriptQualityTier
    public let importBatchID: String?
    public let importedAt: Date?
    /// The import source item this transcript came from (e.g. `macwhisper:session:<id>`), so re-running a batch
    /// never attaches the same transcript twice.
    public let sourceKey: String?

    public init(
        importedFrom: RecordingOriginApp,
        originalEngine: String? = nil,
        originalModel: String? = nil,
        quality: TranscriptQualityTier = .silver,
        importBatchID: String? = nil,
        importedAt: Date? = nil,
        sourceKey: String? = nil
    ) {
        self.importedFrom = importedFrom
        self.originalEngine = originalEngine
        self.originalModel = originalModel
        self.quality = quality
        self.importBatchID = importBatchID
        self.importedAt = importedAt.map(AfterwordJSONCoding.millisecondRounded)
        self.sourceKey = sourceKey
    }
}

/// Engine IDs for transcripts imported from other apps. Always prefixed `imported.` so they can never collide
/// with (or be mistaken for) a native engine's transcript.
public enum ImportedTranscriptEngine {
    public static let prefix = "imported."

    public static func engineID(source: RecordingOriginApp, engine: String) -> String {
        let cleaned = engine.lowercased().map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "-" ? ch : "-"
        }
        let collapsed = String(cleaned).split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return "\(prefix)\(source.token).\(collapsed.isEmpty ? "unknown" : collapsed)"
    }

    public static func isImported(_ engineID: String) -> Bool {
        engineID.hasPrefix(prefix) || engineID.hasPrefix("imported_")
    }

    /// "MacWhisper · Parakeet v3 (imported)".
    public static func displayName(engineID: String, provenance: TranscriptProvenance?) -> String? {
        guard isImported(engineID) else { return nil }
        let parts = engineID.dropFirst(prefix.count).split(separator: ".", maxSplits: 1).map(String.init)
        let sourceToken = parts.first ?? ""
        let source = provenance?.importedFrom
            ?? RecordingOriginApp.allCases.first { $0.token == sourceToken }
            ?? .file
        let engine = parts.count > 1 ? parts[1] : "transcript"
        let engineName: String
        switch engine {
        case "parakeet-v3": engineName = "Parakeet v3"
        case "whisper-large-v3": engineName = "Whisper Large v3"
        case "apple-speech": engineName = "Apple Speech"
        default: engineName = engine.replacingOccurrences(of: "-", with: " ")
        }
        return "\(source.displayName) · \(engineName) (imported)"
    }
}
