import Foundation

public struct TranscriptionEngineDescriptor: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let supportsAutomaticLanguageDetection: Bool
}

public enum TranscriptionError: Error, Sendable, Equatable {
    case engineUnavailable(reason: String)
    case unsupportedLocale(String)
    case modelNotInstalled(localeIdentifier: String)
    case unreadableAudio(reason: String)
    case cancelled
    case failed(reason: String)

    /// Any error of a transcription step as this type, with cancellation kept apart from failure.
    public static func wrapping(_ error: Error, _ context: String? = nil) -> TranscriptionError {
        if let error = error as? TranscriptionError { return error }
        if error is CancellationError || Task.isCancelled { return .cancelled }
        return .failed(reason: (context.map { "\($0): " } ?? "") + error.localizedDescription)
    }
}

public protocol TranscriptionEngine: Sendable {
    var descriptor: TranscriptionEngineDescriptor { get }

    /// Whether `transcribe` gives every word the speaker of its `diarizedTurns`, so segments split at each change of
    /// speaker. Without this, speakers are assigned to finished segments.
    var supportsWordSpeakers: Bool { get }

    /// Whether the engine's model knows the language (`nil` = automatic).
    func supportsLocale(_ locale: Locale?) -> Bool

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        diarizedTurns: [DiarizedTurn]?
    ) async throws -> Transcript
}

extension TranscriptionEngine {
    public var supportsWordSpeakers: Bool { false }

    public func supportsLocale(_ locale: Locale?) -> Bool { true }

    public func transcribe(recordingId: UUID, audioURL: URL, locale: Locale?) async throws -> Transcript {
        try await transcribe(recordingId: recordingId, audioURL: audioURL, locale: locale, diarizedTurns: nil)
    }
}

/// A store that downloads, keeps and runs the models of one engine (Cohere, Parakeet, Whisper).
public protocol LocalModelStore: Actor {
    static var catalog: any SpeechModelCatalog.Type { get }
    static var supportsWordSpeakers: Bool { get }
    /// The engine's name with `variant` in use.
    static func engineName(for variant: String) -> String

    /// Downloads `variant` first when it isn't installed. Throws `unsupportedLocale` for a language it doesn't know.
    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        variant: String,
        diarizedTurns: [DiarizedTurn]?,
        downloadProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Transcript
}

/// One model of a `LocalModelStore`, as an engine. Runs in-process on this device.
public struct LocalModelEngine<Store: LocalModelStore>: TranscriptionEngine {
    public let modelVariant: String
    private let modelStore: Store
    private let downloadProgressHandler: (@Sendable (String, Double) -> Void)?

    public init(
        modelVariant: String,
        modelStore: Store,
        downloadProgressHandler: (@Sendable (String, Double) -> Void)? = nil
    ) {
        self.modelVariant = modelVariant
        self.modelStore = modelStore
        self.downloadProgressHandler = downloadProgressHandler
    }

    public var descriptor: TranscriptionEngineDescriptor {
        TranscriptionEngineDescriptor(
            id: Store.catalog.engineID,
            displayName: Store.engineName(for: modelVariant),
            supportsAutomaticLanguageDetection: true
        )
    }

    public var supportsWordSpeakers: Bool { Store.supportsWordSpeakers }
    public func supportsLocale(_ locale: Locale?) -> Bool { Store.catalog.supportsLocale(locale, for: modelVariant) }

    public func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        diarizedTurns: [DiarizedTurn]?
    ) async throws -> Transcript {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw TranscriptionError.unreadableAudio(reason: "Audio file does not exist at \(audioURL.path).")
        }
        return try await modelStore.transcribe(
            recordingId: recordingId, audioURL: audioURL, locale: locale, variant: modelVariant, diarizedTurns: diarizedTurns
        ) { [modelVariant, downloadProgressHandler] in downloadProgressHandler?(modelVariant, $0) }
    }
}

/// Registry holding the configured transcription engines.
/// Explicit lookups NEVER silently fall back to the default engine.
public struct TranscriptionEngineRegistry: Sendable {
    private let engines: [any TranscriptionEngine]
    public let defaultEngineID: String?

    /// The default is `defaultEngineID` when it names one of `engines`, and the first engine otherwise.
    public init(engines: [any TranscriptionEngine] = [], defaultEngineID: String? = nil) {
        self.engines = engines
        self.defaultEngineID = (engines.first { $0.descriptor.id == defaultEngineID } ?? engines.first)?.descriptor.id
    }

    /// The engine with `requestedID`, or the default one when that is nil.
    /// Throws `engineUnavailable` if a non-nil `requestedID` is not registered.
    public func resolveEngine(requestedID: String?) throws -> any TranscriptionEngine {
        guard let id = requestedID ?? defaultEngineID else {
            throw TranscriptionError.engineUnavailable(reason: "No transcription engines are registered.")
        }
        guard let match = engines.first(where: { $0.descriptor.id == id }) else {
            throw TranscriptionError.engineUnavailable(reason: "Requested transcription engine '\(id)' is not registered.")
        }
        return match
    }

    public func availableDescriptors() -> [TranscriptionEngineDescriptor] {
        engines.map(\.descriptor)
    }
}

public struct TimedTextPiece: Sendable, Equatable {
    public let startMs: Int
    public let endMs: Int
    public var text: String
    public var speaker: String?

    public init(startMs: Int, endMs: Int, text: String, speaker: String? = nil) {
        self.startMs = max(0, startMs)
        self.endMs = max(self.startMs, endMs)
        self.text = text
        self.speaker = speaker
    }
}

/// Groups fine-grained (e.g., word- or phrase-level) timed runs into readable utterance segments
/// with stable ordinal indices for transcript display and click-to-seek playback.
public enum TranscriptSegmentBuilder {
    public static func buildSegments(
        from pieces: [TimedTextPiece],
        pauseThresholdMs: Int = 1_200,
        maxSegmentDurationMs: Int = 20_000,
        maxSegmentCharacters: Int = 280
    ) -> [TranscriptSegment] {
        struct Open {
            var startMs: Int, endMs: Int, speaker: String?, parts: [String], length: Int
        }
        var open: [Open] = []
        for piece in pieces {
            let text = piece.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            /// Whether `text` belongs in `last`, whose sentence may be over once it is half full.
            func continues(_ last: Open) -> Bool {
                let share = endsSentence(last.parts.last!) ? 2 : 1
                return piece.speaker == last.speaker && piece.startMs - last.endMs < pauseThresholdMs
                    && piece.endMs - last.startMs <= maxSegmentDurationMs / share
                    && last.length + 1 + text.count <= maxSegmentCharacters / share
            }
            if let last = open.last, continues(last) {
                open[open.count - 1].endMs = max(last.endMs, piece.endMs)
                open[open.count - 1].parts.append(text)
                open[open.count - 1].length += 1 + text.count
            } else {
                open.append(Open(startMs: piece.startMs, endMs: piece.endMs, speaker: piece.speaker, parts: [text], length: text.count))
            }
        }
        return open.enumerated().map { index, segment in
            TranscriptSegment(
                index: index, startMs: segment.startMs, endMs: segment.endMs, text: joinParts(segment.parts), speaker: segment.speaker
            )
        }
    }

    private static func endsSentence(_ text: String) -> Bool {
        text.last.map { ".?!。？！".contains($0) } ?? false
    }

    private static func joinParts(_ parts: [String]) -> String {
        parts.reduce(into: "") { combined, part in
            if let last = combined.last, let first = part.first,
               !",.;:!?)]}".contains(first), !joinsWithoutSpace(last, first) {
                combined += " "
            }
            combined += part
        }
    }

    /// Chinese and Japanese are written without spaces: none between two Han or Kana characters, or beside
    /// full-width punctuation.
    static func joinsWithoutSpace(_ last: Character, _ first: Character) -> Bool {
        (last.isHanOrKana && first.isHanOrKana) || last.isFullWidthPunctuation || first.isFullWidthPunctuation
    }
}

extension Character {
    var isHanOrKana: Bool {
        switch unicodeScalars.first!.value {
        case 0x3040...0x30FF, // Hiragana & Katakana
             0x3400...0x4DBF, // CJK Ext A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF: // CJK Compatibility Ideographs
            return true
        default:
            return false
        }
    }

    fileprivate var isFullWidthPunctuation: Bool {
        "、。〈〉《》「」『』【】〔〕（）！，：；？".contains(self)
    }
}
