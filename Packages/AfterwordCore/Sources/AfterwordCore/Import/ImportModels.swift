import CryptoKit
import Foundation

/// Where a batch reads from. Persisted in the plan so the commit step can reopen the same snapshot.
public struct ImportSourceDescriptor: Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable {
        /// Just Press Record archive: a dated-folder `.zip` or an unpacked directory.
        case justPressRecord
        /// A read-only MacWhisper snapshot directory (`main.sqlite` + `ExternalMedia/`).
        case macWhisper
        /// The Voice Memos library (`Recordings/` with `CloudRecordings.db`) or an exported folder of `.m4a` files.
        case voiceMemos
        /// An Afterword library root (read-only), whose recordings take part in dedupe.
        case afterwordLibrary
    }

    public let kind: Kind
    public let path: String

    public init(kind: Kind, path: String) {
        self.kind = kind
        self.path = path
    }
}

public enum ImportSkipReason: String, Codable, Sendable, CaseIterable {
    /// Downloaded podcast episode (ID3 show/episode tags); imported only with `--include-podcasts`.
    case podcastEpisode
    case unreadableAudio
    case unsupportedFormat
    case missingAudio
    /// The source stores the same item twice (e.g. MacWhisper keeps each Voice Memo's audio twice).
    case sourceDuplicateCopy
    /// Deleted or trashed inside the source app.
    case deletedInSource
}

/// A transcript a source can supply for an item (counts only; text is loaded at commit time).
public struct ImportTranscriptRef: Codable, Sendable, Equatable, Hashable {
    public let engineID: String
    public let segmentCount: Int
    public let speakerCount: Int
    public let namedSpeakerCount: Int

    public init(engineID: String, segmentCount: Int, speakerCount: Int = 0, namedSpeakerCount: Int = 0) {
        self.engineID = engineID
        self.segmentCount = segmentCount
        self.speakerCount = speakerCount
        self.namedSpeakerCount = namedSpeakerCount
    }
}

/// One item found in a source. `title` and `originalFilename` are private and only ever written to the private
/// plan file (never to logs or summaries).
public struct ImportCandidate: Codable, Sendable, Equatable, Identifiable {
    public var id: String { sourceKey }

    public let sourceApp: RecordingOriginApp
    public let via: RecordingOriginApp?
    public let sourceID: String
    public let sourceKey: String
    public let descriptor: ImportSourceDescriptor
    public var stagedAudioPath: String?
    public let originalFilename: String?
    public let title: String?
    public let captureDevice: CaptureDevice
    public let dateCandidates: [RecordedAtCandidate]
    public let localeIdentifier: String?
    public let transcripts: [ImportTranscriptRef]
    /// Set for recordings already in the target library (they take part in dedupe but are never re-imported).
    public let existingRecordingID: UUID?
    public var skipReason: ImportSkipReason?
    public var podcastLike: Bool

    // Filled by analysis.
    public var fileSHA256: String?
    public var byteCount: Int64?
    public var durationMs: Int?
    /// MP4 only: the container's playable duration (honors edit lists).
    public var movieDurationMs: Int?
    public var payloadSHA256: String?
    public var pcmSHA256: String?
    public var nearSilent: Bool?
    public var unreadableDetail: String?
    /// Existing library recordings only: the audio file is on this Mac and hashes to the manifest's SHA-256. Only a
    /// verified existing recording can win a duplicate cluster.
    public var audioVerified: Bool?

    public init(
        sourceApp: RecordingOriginApp,
        via: RecordingOriginApp? = nil,
        sourceID: String,
        sourceKey: String? = nil,
        descriptor: ImportSourceDescriptor,
        stagedAudioPath: String?,
        originalFilename: String? = nil,
        title: String? = nil,
        captureDevice: CaptureDevice = .unknown,
        dateCandidates: [RecordedAtCandidate] = [],
        localeIdentifier: String? = nil,
        transcripts: [ImportTranscriptRef] = [],
        existingRecordingID: UUID? = nil,
        skipReason: ImportSkipReason? = nil,
        podcastLike: Bool = false
    ) {
        self.sourceApp = sourceApp
        self.via = via
        self.sourceID = sourceID
        self.sourceKey = sourceKey ?? "\((via ?? sourceApp).token):\(sourceID)"
        self.descriptor = descriptor
        self.stagedAudioPath = stagedAudioPath
        self.originalFilename = originalFilename
        self.title = title
        self.captureDevice = captureDevice
        self.dateCandidates = dateCandidates
        self.localeIdentifier = localeIdentifier
        self.transcripts = transcripts
        self.existingRecordingID = existingRecordingID
        self.skipReason = skipReason
        self.podcastLike = podcastLike
    }

    public var isExistingRecording: Bool { existingRecordingID != nil }

    /// Precedence for picking a cluster's winner: an existing library recording always wins, then closest to the
    /// microphone, then a MacWhisper copy, then a re-encoded file.
    public var precedence: Int {
        if isExistingRecording { return 10 }
        if via == .macWhisper && sourceApp == .voiceMemos { return RecordingOriginApp.macWhisper.precedence }
        return sourceApp.precedence
    }

    public var audioExtension: String {
        ((stagedAudioPath ?? originalFilename ?? "") as NSString).pathExtension.lowercased()
    }

    /// Best recording-time evidence: the first candidate in source-defined priority order.
    public var recordedAt: RecordedAtEvidence? {
        guard let first = dateCandidates.first else { return nil }
        let confidence: RecordedAtConfidence
        switch first.source {
        case .capture, .voiceMemos: confidence = .high
        case .mvhd:
            confidence = (sourceApp == .justPressRecord || sourceApp == .voiceMemos) ? .high : .medium
        case .jprFolder: confidence = .medium
        case .macWhisperSession, .fileDate: confidence = .low
        }
        return RecordedAtEvidence(
            date: first.date,
            source: first.source,
            timeZoneIdentifier: first.timeZoneIdentifier,
            confidence: confidence,
            alternatives: Array(dateCandidates.dropFirst())
        )
    }

    public var bestDate: Date? { dateCandidates.first?.date }
}

/// How a duplicate was recognized.
public enum ImportMergeStep: String, Codable, Sendable, CaseIterable {
    /// The permanent ledger already maps this source item to a recording.
    case ledger
    /// Byte-identical files (same SHA-256).
    case exactBytes
    /// Same coded audio in a different container (`mdat` payload hash).
    case audioPayload
    /// Same decoded audio (PCM hash), e.g. re-muxed with different chunking.
    case decodedAudio
    /// A reviewed fingerprint match the user chose to merge.
    case reviewedFingerprint
}

public struct ImportMergeEvidence: Codable, Sendable, Equatable {
    public let sourceKey: String
    public let step: ImportMergeStep
    public let matchedSourceKey: String
}

public struct ImportAction: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// A new recording from the cluster winner's audio.
        case createRecording
        /// Every member duplicates a recording already in the library: donate transcripts and titles only.
        case mergeIntoExisting
        /// The ledger maps the item to a live recording already (re-run): nothing to do.
        case alreadyImported
        /// The ledger maps the item to a trashed or deleted recording: never imported again.
        case suppressed
        case skip
    }

    public var id: String { members.first ?? recordingID?.uuidString ?? "?" }

    public let kind: Kind
    public let recordingID: UUID?
    /// Source keys, winner first.
    public let members: [String]
    public let evidence: [ImportMergeEvidence]
    public let skipReason: ImportSkipReason?
    public let recordedAt: RecordedAtEvidence?
    public let captureDevice: CaptureDevice
    public let durationMs: Int?
    /// Audio bytes this action adds to the library (and later to the iCloud Audio zone).
    public let newAudioBytes: Int64
    public var captureGroupID: UUID?
    /// `mergeIntoExisting` only: a member whose byte-identical audio restores the existing recording's missing or
    /// damaged local file before anything is merged.
    public var repairAudioFrom: String?
}

/// A fingerprint match that needs a decision (never auto-merged).
public struct ImportReview: Codable, Sendable, Equatable, Identifiable {
    public enum Decision: String, Codable, Sendable {
        case pending
        case merge
        case keepBoth
    }

    public let id: String
    public let a: String
    public let b: String
    public let comparison: AcousticComparison
    public let durationDeltaSeconds: Double
    public let dateDeltaHours: Double?
    public var decision: Decision
}

/// A trim, join, or partial overlap: both are kept, the overlap is recorded.
public struct ImportOverlap: Codable, Sendable, Equatable {
    public let a: String
    public let b: String
    public let comparison: AcousticComparison
}

/// Simultaneous captures of the same event on different devices: both kept, linked by `captureGroupID`.
public struct ImportPair: Codable, Sendable, Equatable {
    public let members: [String]
    public let captureGroupID: UUID
    public let comparison: AcousticComparison?
}

public struct ImportPlanOptions: Codable, Sendable, Equatable {
    public var includePodcasts: Bool

    public init(includePodcasts: Bool = false) {
        self.includePodcasts = includePodcasts
    }
}

public struct ImportPlan: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public let version: Int
    public let batchID: String
    public let createdAt: Date
    public let options: ImportPlanOptions
    public let sources: [ImportSourceDescriptor]
    public var candidates: [ImportCandidate]
    public var actions: [ImportAction]
    public var reviews: [ImportReview]
    public var overlaps: [ImportOverlap]
    public var pairs: [ImportPair]
    /// Source access problems (e.g. Voice Memos needs Full Disk Access) — codes only, no paths.
    public var sourceProblems: [String]
    /// Audio files in the Just Press Record archive that the reader didn't list, so they aren't in `candidates` and
    /// won't be imported. A count only, never names. Nil without such an archive, and in plans made before it was
    /// counted.
    public var unlistedAudioFiles: Int?

    public func candidate(_ key: String) -> ImportCandidate? {
        candidates.first { $0.sourceKey == key }
    }
}

public enum ImportIdentity {
    /// Deterministic recording ID for a new import, derived from the winner's source key, so a re-run from scratch
    /// (even with a lost ledger) proposes the same ID and `saveNewImportedRecording` refuses to revive it.
    public static func recordingID(forSourceKey key: String) -> UUID {
        uuid(from: "afterword.import.recording:" + key)
    }

    public static func captureGroupID(for keys: [String]) -> UUID {
        uuid(from: "afterword.import.pair:" + keys.sorted().joined(separator: "|"))
    }

    static func uuid(from string: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(string.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50   // version 5-style (name-based)
        bytes[8] = (bytes[8] & 0x3F) | 0x80   // RFC 4122 variant
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    public static func newBatchID(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "import-\(formatter.string(from: now))-\(UUID().uuidString.prefix(6).lowercased())"
    }
}
