import Foundation

public enum TranscriptionEngineKind: String, Codable, Sendable, Equatable, Hashable {
    /// Apple's native on-device SpeechAnalyzer / SpeechTranscriber framework.
    case appleSpeech
    /// Built-in in-process CoreML/Swift model (e.g., WhisperKit, Parakeet).
    case inProcessModel
    /// Optional local or remote OpenAI-compatible HTTP transcription endpoint.
    case httpEndpoint
}

public struct TranscriptionEngineDescriptor: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let kind: TranscriptionEngineKind
    public let supportsOffline: Bool
    public let supportsAutomaticLanguageDetection: Bool

    public init(
        id: String,
        displayName: String,
        kind: TranscriptionEngineKind,
        supportsOffline: Bool,
        supportsAutomaticLanguageDetection: Bool
    ) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.supportsOffline = supportsOffline
        self.supportsAutomaticLanguageDetection = supportsAutomaticLanguageDetection
    }
}

public enum TranscriptionError: Error, Sendable, Equatable {
    case engineUnavailable(reason: String)
    case unsupportedLocale(String)
    case modelNotInstalled(localeIdentifier: String)
    case unreadableAudio(reason: String)
    case externalProcessFailed(exitCode: Int32, stderr: String)
    case externalOutputInvalid(reason: String)
    case cancelled
    case failed(reason: String)
}

public protocol TranscriptionEngine: Sendable {
    var descriptor: TranscriptionEngineDescriptor { get }

    func isAvailable() async -> Bool

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?
    ) async throws -> Transcript
}

/// Registry holding configured native and third-party transcription engines.
/// Explicit lookups (`engine(for:)`) NEVER silently fall back to the default engine.
public actor TranscriptionEngineRegistry {
    private var enginesByID: [String: any TranscriptionEngine] = [:]
    private var orderedIDs: [String] = []
    public private(set) var defaultEngineID: String?

    public init(
        engines: [any TranscriptionEngine] = [],
        defaultEngineID: String? = nil
    ) {
        for engine in engines {
            let id = engine.descriptor.id
            if enginesByID[id] == nil {
                orderedIDs.append(id)
            }
            enginesByID[id] = engine
        }
        if let defaultEngineID, enginesByID[defaultEngineID] != nil {
            self.defaultEngineID = defaultEngineID
        } else {
            self.defaultEngineID = orderedIDs.first
        }
    }

    public func register(_ engine: any TranscriptionEngine, makeDefault: Bool = false) {
        let id = engine.descriptor.id
        if enginesByID[id] == nil {
            orderedIDs.append(id)
        }
        enginesByID[id] = engine
        if makeDefault || defaultEngineID == nil {
            defaultEngineID = id
        }
    }

    public func setDefaultEngine(id: String) -> Bool {
        guard enginesByID[id] != nil else { return false }
        defaultEngineID = id
        return true
    }

    /// Returns the engine with an exact matching `id`, or `nil` if not registered (no silent fallback).
    public func engine(for id: String) -> (any TranscriptionEngine)? {
        enginesByID[id]
    }

    /// Returns the configured default engine, if any.
    public func defaultEngine() -> (any TranscriptionEngine)? {
        guard let defaultEngineID else { return nil }
        return enginesByID[defaultEngineID]
    }

    /// Resolves an optional explicit engine ID: returns `defaultEngine()` only when `requestedID == nil`.
    /// Throws `engineUnavailable` if a non-nil `requestedID` is not registered.
    public func resolveEngine(requestedID: String?) throws -> any TranscriptionEngine {
        if let requestedID {
            guard let match = enginesByID[requestedID] else {
                throw TranscriptionError.engineUnavailable(
                    reason: "Requested transcription engine '\(requestedID)' is not registered."
                )
            }
            return match
        }
        guard let fallback = defaultEngine() else {
            throw TranscriptionError.engineUnavailable(
                reason: "No transcription engines are registered."
            )
        }
        return fallback
    }

    public func availableDescriptors() -> [TranscriptionEngineDescriptor] {
        orderedIDs.compactMap { enginesByID[$0]?.descriptor }
    }
}

public struct TimedTextPiece: Sendable, Equatable {
    public let startMs: Int
    public let endMs: Int
    public let text: String
    public let speaker: String?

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
        let cleaned = pieces
            .map { piece in
                TimedTextPiece(
                    startMs: piece.startMs,
                    endMs: piece.endMs,
                    text: piece.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    speaker: piece.speaker
                )
            }
            .filter { !$0.text.isEmpty }

        guard !cleaned.isEmpty else { return [] }

        var result: [TranscriptSegment] = []
        var currentStartMs = cleaned[0].startMs
        var currentEndMs = cleaned[0].endMs
        var currentSpeaker = cleaned[0].speaker
        var currentParts: [String] = [cleaned[0].text]
        var currentLength = cleaned[0].text.count

        func flush() {
            let text = joinParts(currentParts)
            if !text.isEmpty {
                result.append(
                    TranscriptSegment(
                        index: result.count,
                        startMs: currentStartMs,
                        endMs: currentEndMs,
                        text: text,
                        speaker: currentSpeaker
                    )
                )
            }
        }

        for piece in cleaned.dropFirst() {
            let pauseMs = piece.startMs - currentEndMs
            let speakerChanged = piece.speaker != currentSpeaker
            let durationAfter = piece.endMs - currentStartMs
            let lengthAfter = currentLength + 1 + piece.text.count
            let previousEndedSentence = currentParts.last.map(endsSentence) ?? false

            let shouldSplit = speakerChanged
                || pauseMs >= pauseThresholdMs
                || (previousEndedSentence && (durationAfter > maxSegmentDurationMs / 2 || lengthAfter > maxSegmentCharacters / 2))
                || durationAfter > maxSegmentDurationMs
                || lengthAfter > maxSegmentCharacters

            if shouldSplit {
                flush()
                currentStartMs = piece.startMs
                currentEndMs = piece.endMs
                currentSpeaker = piece.speaker
                currentParts = [piece.text]
                currentLength = piece.text.count
            } else {
                currentEndMs = max(currentEndMs, piece.endMs)
                currentParts.append(piece.text)
                currentLength = lengthAfter
            }
        }

        flush()
        return result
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
