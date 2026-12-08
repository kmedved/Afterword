import Foundation

/// An in-keyboard recording the keyboard hasn't turned into text yet (adapted from
/// anomalyco/hex's `KeyboardInterruptedRecording`, MIT). The keyboard saves one as each dictation
/// starts transcribing and forgets it once the text is delivered. It stays when no engine could
/// transcribe the recording (the chosen model still loading with Apple Speech unavailable, too
/// little memory, a failure) or when iOS ended the keyboard mid-transcription, and the next
/// keyboard transcribes it then. Its WAV stays in the keyboard's own temporary folder, never the
/// App Group or iCloud, and goes once the text is delivered, after `maxAttempts`, or after
/// `keptFor`.
public struct KeyboardPendingRecording: Codable, Equatable, Sendable {
    public let id: String
    /// The WAV's name in the keyboard's temporary folder.
    public let fileName: String
    /// The field it was started in (`UITextDocumentProxy.documentIdentifier`).
    public let document: UUID?
    public let style: DictationStyle
    public let seconds: TimeInterval
    public let recordedAt: TimeInterval
    /// Transcriptions begun for it. Each is counted as it starts, so one that ended the
    /// keyboard counts too.
    public var attempts: Int
    /// A transcription of it finished without text (the keyboard said it couldn't transcribe it).
    public var reported: Bool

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
        document: UUID?,
        style: DictationStyle,
        seconds: TimeInterval,
        recordedAt: TimeInterval = Date().timeIntervalSince1970,
        attempts: Int = 1,
        reported: Bool = false
    ) {
        self.id = id
        self.fileName = fileName
        self.document = document
        self.style = style
        self.seconds = seconds
        self.recordedAt = recordedAt
        self.attempts = attempts
        self.reported = reported
    }

    public enum Disposition: Equatable, Sendable {
        /// Transcribe it again.
        case retry
        /// Delete it unheard: expired, or tried `maxAttempts` times.
        case discard
    }

    /// What a keyboard does with a recording it finds.
    public func disposition(at now: TimeInterval = Date().timeIntervalSince1970) -> Disposition {
        guard attempts < Self.maxAttempts, now - recordedAt <= Self.keptFor else { return .discard }
        return .retry
    }

    /// The field a retried dictation's text may type itself into: its own, and only when it's
    /// fresh and no transcription of it had finished (iOS ended the keyboard mid-way). Nil
    /// otherwise, so the text is offered as Paste dictation: a dictation the keyboard said it
    /// couldn't transcribe may have been said again since, and is never typed twice.
    public func insertDocument(at now: TimeInterval = Date().timeIntervalSince1970) -> UUID? {
        guard !reported, now - recordedAt <= Self.insertsWithin else { return nil }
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
