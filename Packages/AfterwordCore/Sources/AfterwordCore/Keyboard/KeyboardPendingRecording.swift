import Foundation

/// A keyboard recording that hasn't been turned into text yet (adapted from anomalyco/hex's
/// `KeyboardInterruptedRecording`, MIT). The keyboard saves one as each dictation starts
/// recording and forgets it once the text is delivered. It stays when no engine could
/// transcribe the recording (the chosen model still loading with Apple Speech unavailable, too
/// little memory, a failure) or when iOS ended the keyboard first, and the next
/// keyboard transcribes it then. Afterword's warm session saves one too, and hands it to the
/// keyboard when it can't transcribe a dictation (`Place.appGroup`). Its WAV never reaches
/// iCloud, and goes once the text is delivered, after `maxAttempts`, or after `keptFor`.
public struct KeyboardPendingRecording: Codable, Equatable, Sendable {
    /// Where its WAV is.
    public enum Place: String, Codable, Sendable {
        /// The keyboard's own temporary folder, which only the keyboard can read.
        case keyboard
        /// The App Group (`KeyboardBridge.pendingAudioDirectory`): the warm session recorded it.
        /// Its WAV moves there only once the warm session couldn't transcribe it, so until then
        /// it's missing.
        case appGroup
    }

    public let id: String
    /// The WAV's name in the folder `place` says.
    public let fileName: String
    public let place: Place
    /// The field it was started in (`UITextDocumentProxy.documentIdentifier`).
    public let document: UUID?
    public let style: DictationStyle
    /// That field keeps dictation as heard (`KeyboardCommand.blocksCleanup`).
    public let blocksCleanup: Bool
    /// Captured in Voice Edit Mode with selected text. Because the selection is not persisted with
    /// the pending record, a retry must never hold or auto-insert the spoken instruction as plain text.
    public let isEdit: Bool
    /// It was said in the Private section (`KeyboardCommand.isPrivate`): tried again only on this device, and only
    /// while that section is open.
    public let isPrivate: Bool
    /// How long it is: 0 until the keyboard hides or it's transcribed, so a retry reads the WAV's.
    public var seconds: TimeInterval
    public var recordedAt: TimeInterval
    /// Transcriptions keyboards began for it. Each is counted as it starts, so one that ended the
    /// keyboard counts too.
    public var attempts: Int
    /// A transcription of it finished without text (the keyboard said it couldn't transcribe it).
    public var reported: Bool
    #if !AFTERWORD_DISTRIBUTION
    /// Its field let it be kept for training as it started, and the tray wasn't tapped: a retry may
    /// keep it too. A record that doesn't say is never kept.
    public var keepsForTraining: Bool?
    #endif

    /// How long a later keyboard still transcribes it; after that it is deleted unheard.
    public static let keptFor: TimeInterval = 24 * 60 * 60
    /// After this many attempts it is deleted unheard: a recording that ends the keyboard every
    /// time can't end every keyboard after it.
    public static let maxAttempts = 3
    /// How soon after recording a retried dictation may still type itself into its own field.
    public static let insertsWithin: TimeInterval = 60

    public init(
        id: String = UUID().uuidString,
        fileName: String,
        place: Place = .keyboard,
        document: UUID?,
        style: DictationStyle,
        blocksCleanup: Bool = false,
        isEdit: Bool = false,
        isPrivate: Bool = false,
        seconds: TimeInterval,
        recordedAt: TimeInterval = Date().timeIntervalSince1970,
        attempts: Int = 1,
        reported: Bool = false
    ) {
        self.id = id
        self.fileName = fileName
        self.place = place
        self.document = document
        self.style = style
        self.blocksCleanup = blocksCleanup
        self.isEdit = isEdit
        self.isPrivate = isPrivate
        self.seconds = seconds
        self.recordedAt = recordedAt
        self.attempts = attempts
        self.reported = reported
    }

    /// Tolerant: one saved before `place` existed is in the keyboard's folder, and one that
    /// doesn't say what its field allows is left as heard.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        fileName = try container.decode(String.self, forKey: .fileName)
        place = try container.decodeIfPresent(Place.self, forKey: .place) ?? .keyboard
        document = try container.decodeIfPresent(UUID.self, forKey: .document)
        style = try container.decode(DictationStyle.self, forKey: .style)
        blocksCleanup = try container.decodeIfPresent(Bool.self, forKey: .blocksCleanup) ?? true
        isEdit = try container.decodeIfPresent(Bool.self, forKey: .isEdit) ?? false
        isPrivate = try container.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? false
        seconds = try container.decode(TimeInterval.self, forKey: .seconds)
        recordedAt = try container.decode(TimeInterval.self, forKey: .recordedAt)
        attempts = try container.decode(Int.self, forKey: .attempts)
        reported = try container.decode(Bool.self, forKey: .reported)
        #if !AFTERWORD_DISTRIBUTION
        keepsForTraining = try container.decodeIfPresent(Bool.self, forKey: .keepsForTraining)
        #endif
    }

    public enum Disposition: Equatable, Sendable {
        /// Transcribe it again.
        case retry
        /// Delete it unheard: expired, or tried `maxAttempts` times.
        case discard
    }

    /// What a keyboard does with a recording it finds.
    public func disposition(at now: TimeInterval = Date().timeIntervalSince1970) -> Disposition {
        guard attempts < Self.maxAttempts, !isExpired(at: now) else { return .discard }
        return .retry
    }

    /// Kept longer than `keptFor`.
    public func isExpired(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        now - recordedAt > Self.keptFor
    }

    /// The field a retried dictation's text may type itself into: its own, and only when it's
    /// fresh and no transcription of it had finished (iOS ended the keyboard mid-way). Nil
    /// otherwise, so the text is offered as Paste dictation: a dictation the keyboard said it
    /// couldn't transcribe may have been said again since, and is never typed twice.
    public func insertDocument(at now: TimeInterval = Date().timeIntervalSince1970) -> UUID? {
        guard !isEdit, !reported, now - recordedAt <= Self.insertsWithin else { return nil }
        return document
    }
}

/// One line of the keyboard's diagnostics log as `prefix key=value key=value`, for automated
/// checks to parse: fields come in the order given, a nil value is left out, and a value with a
/// space is quoted. Never given dictated or typed text.
public enum KeyboardDiagnosticsLine {
    public static func render(_ prefix: String, _ fields: KeyValuePairs<String, String?>) -> String {
        render(prefix, fields.map { ($0.key, $0.value) })
    }

    public static func render(_ prefix: String, _ fields: [(String, String?)]) -> String {
        var line = prefix
        for (key, value) in fields {
            guard let value else { continue }
            let safe = value.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
            line += " \(key)=" + (safe.contains(" ") || safe.isEmpty ? "\"\(safe)\"" : safe)
        }
        return line
    }

    /// Seconds with `places` decimals and an `s`: "2.31s".
    public static func seconds(_ value: Double, places: Int = 2) -> String {
        String(format: "%.\(places)fs", value)
    }

    /// Megabytes with one decimal: "79.4".
    public static func megabytes(_ bytes: Int) -> String {
        String(format: "%.1f", Double(bytes) / 1_048_576)
    }
}
