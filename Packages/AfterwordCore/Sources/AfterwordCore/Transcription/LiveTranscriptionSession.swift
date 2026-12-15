import Foundation

/// Single-window decode output supplied to `LiveTranscriptionSession` by any on-device ASR engine.
public struct LiveTranscriptionDecodeResult: Sendable, Equatable {
    public let text: String
    /// Window-relative timed words (`startMs` / `endMs` relative to the start of the decoded slice).
    public let words: [TimedTextPiece]

    public init(text: String, words: [TimedTextPiece] = []) {
        self.text = text
        self.words = words
    }
}

/// Real-time incremental event emitted by `LiveTranscriptionSession`.
public enum LiveTranscriptionEvent: Sendable, Equatable {
    /// Replaces the uncommitted live preview text for the currently open utterance.
    case partial(text: String, startMs: Int)
    /// Immutable committed utterance (or holdback-sliced prefix of continuous speech) with absolute
    /// recording offsets in milliseconds.
    case final(text: String, words: [TimedTextPiece], startMs: Int, endMs: Int)
}

/// Final accumulated output when `LiveTranscriptionSession.finish()` completes.
public struct LiveTranscriptionSummary: Sendable, Equatable {
    public let fullText: String
    public let words: [TimedTextPiece]
    public let segments: [TranscriptSegment]

    public init(fullText: String, words: [TimedTextPiece], segments: [TranscriptSegment]) {
        self.fullText = fullText
        self.words = words
        self.segments = segments
    }
}

/// Engine-agnostic live transcription state machine (`16 kHz` mono Float32 PCM).
///
/// Implements adaptive-RMS energy VAD with a cold-start noise floor guard, a 500 ms pre-roll ring
/// buffer, 0.3 s rolling non-timestamped partials, 1.0 s pause commits with trailing-silence
/// retention, forced word-boundary commits with 2.0 s holdback on nonstop speech (defaulting to
/// `15.0 s` for Cohere 2.0 Nano so every live pass stays inside Nano's fast 5 s / 15 s ANE shapes,
/// or `20.0 s` for general/Parakeet), and punctuation-aware cross-boundary stitching.
public actor LiveTranscriptionSession {
    public struct Configuration: Sendable, Equatable {
        public var sampleRate: Int
        public var frameSize: Int
        public var prerollFrames: Int
        public var partialCadenceSeconds: Double
        public var minSpeechSeconds: Double
        public var endSilenceSeconds: Double
        public var commitHoldbackSeconds: Double
        public var maxSegmentSeconds: Double
        public var speechFloorRMS: Float
        public var noiseMultiplier: Float
        /// Upper cap on noise-floor adaptation during initial frames so speaking immediately on
        /// Record / hotkey press does not pull the threshold up into speech energy.
        public var initialNoiseFloorCap: Float
        /// Number of frames covered by the cold-start noise floor guard (~1.5 s at 30 ms/frame).
        public var coldStartGuardFrames: Int
        /// Whether pause / `finish()` commits request word timestamps (`true` for library live
        /// recording segments; `false` for push-to-talk dictation where timestamps are only needed
        /// on forced holdback splits).
        public var emitTimingsOnFinalCommit: Bool

        public init(
            sampleRate: Int = 16_000,
            frameSize: Int = 480,
            prerollFrames: Int = 17,
            partialCadenceSeconds: Double = 0.3,
            minSpeechSeconds: Double = 0.25,
            endSilenceSeconds: Double = 1.0,
            commitHoldbackSeconds: Double = 2.0,
            maxSegmentSeconds: Double = 15.0,
            speechFloorRMS: Float = 0.006,
            noiseMultiplier: Float = 3.0,
            initialNoiseFloorCap: Float = 0.008,
            coldStartGuardFrames: Int = 50,
            emitTimingsOnFinalCommit: Bool = true
        ) {
            self.sampleRate = max(8_000, sampleRate)
            self.frameSize = max(160, frameSize)
            self.prerollFrames = max(0, prerollFrames)
            self.partialCadenceSeconds = max(0.05, partialCadenceSeconds)
            self.minSpeechSeconds = max(0.05, minSpeechSeconds)
            self.endSilenceSeconds = max(0.2, endSilenceSeconds)
            self.commitHoldbackSeconds = max(0.5, commitHoldbackSeconds)
            self.maxSegmentSeconds = max(self.commitHoldbackSeconds + 1.0, maxSegmentSeconds)
            self.speechFloorRMS = max(0.0005, speechFloorRMS)
            self.noiseMultiplier = max(1.5, noiseMultiplier)
            self.initialNoiseFloorCap = max(0.001, initialNoiseFloorCap)
            self.coldStartGuardFrames = max(0, coldStartGuardFrames)
            self.emitTimingsOnFinalCommit = emitTimingsOnFinalCommit
        }

        /// Tuned for Cohere Transcribe 2.0 Nano live library recording (`5 s / 15 s` ANE shapes + word timings).
        public static let cohereNano = Configuration(maxSegmentSeconds: 15.0, emitTimingsOnFinalCommit: true)
        /// Tuned for Cohere Transcribe 2.0 Nano push-to-talk dictation (skips timing heads except on 15 s holdback splits).
        public static let cohereNanoDictation = Configuration(maxSegmentSeconds: 15.0, emitTimingsOnFinalCommit: false)
        /// Tuned for Cohere Transcribe 2 (2B) push-to-talk dictation on Metal 4 GPU.
        public static let cohere2BDictation = Configuration(maxSegmentSeconds: 20.0, emitTimingsOnFinalCommit: false)
        /// Tuned for Fluid Speech Pro / Parakeet, Metal 4 Cohere Transcribe 2 (2B), and general engines.
        public static let general = Configuration(maxSegmentSeconds: 20.0, emitTimingsOnFinalCommit: true)
    }

    public typealias Decoder = @Sendable (_ samples: [Float], _ includeTiming: Bool) async throws -> LiveTranscriptionDecodeResult
    public typealias EventHandler = @Sendable (LiveTranscriptionEvent) -> Void

    private let config: Configuration
    private let decoder: Decoder
    private let onEvent: EventHandler

    private var frameRemainder: [Float] = []
    private var preroll: [[Float]] = []
    private var openPCM: [Float] = []
    private var totalProcessedSamples: Int = 0
    private var framesSeen: Int = 0

    private var noiseEMA: Float = 0.0015
    private var inSpeech = false
    private var segmentStartSample: Int = 0
    private var speechSamples: Int = 0
    private var silenceSamples: Int = 0
    private var samplesSinceLastPartial: Int = 0

    private var continuing = false
    private var committedTexts: [String] = []
    private var committedWords: [TimedTextPiece] = []
    private var finished = false

    public init(
        configuration: Configuration = .cohereNano,
        decoder: @escaping Decoder,
        onEvent: @escaping EventHandler
    ) {
        self.config = configuration
        self.decoder = decoder
        self.onEvent = onEvent
    }

    /// Feeds raw 16 kHz mono Float32 PCM samples into the session.
    ///
    /// Runs serially inside the actor; backpressure is natural when callers drain queued audio in
    /// batches (each batch processes frames up to the latest audio before running at most one
    /// rolling partial decode).
    /// `emitPartial: false` processes the audio (and any commits it triggers) without a rolling partial
    /// decode, for the last batch before `finish()`, whose final decode supersedes any partial.
    public func append(samples: [Float], emitPartial: Bool = true) async throws {
        guard !finished, !samples.isEmpty else { return }
        frameRemainder.append(contentsOf: samples)

        let frameSize = config.frameSize
        let minSpeechSamples = Int((config.minSpeechSeconds * Double(config.sampleRate)).rounded())
        let endSilenceSamples = Int((config.endSilenceSeconds * Double(config.sampleRate)).rounded())
        let maxSegmentSamples = Int((config.maxSegmentSeconds * Double(config.sampleRate)).rounded())
        let partialCadenceSamples = Int((config.partialCadenceSeconds * Double(config.sampleRate)).rounded())

        var cursor = 0
        // Frames the loop processed are consumed even when a commit decode throws; otherwise the next
        // append (or `finish()`) would process them again and the transcript would repeat speech.
        defer {
            if cursor > 0 {
                frameRemainder.removeFirst(cursor)
            }
        }
        var shouldEmitPartialAtBatchEnd = false

        while cursor + frameSize <= frameRemainder.count {
            let frame = Array(frameRemainder[cursor..<(cursor + frameSize)])
            let frameStartSample = totalProcessedSamples
            cursor += frameSize
            totalProcessedSamples += frameSize
            framesSeen += 1

            let rms = Self.rms(of: frame)
            let effectiveNoise = (framesSeen <= config.coldStartGuardFrames)
                ? min(noiseEMA, config.initialNoiseFloorCap)
                : noiseEMA
            let speechThreshold = max(config.speechFloorRMS, effectiveNoise * config.noiseMultiplier)
            let isSpeechFrame = rms > speechThreshold

            if !inSpeech {
                // Only adapt noise floor on non-speech frames (or capped during cold start).
                if !isSpeechFrame {
                    let target = (framesSeen <= config.coldStartGuardFrames)
                        ? min(rms, config.initialNoiseFloorCap)
                        : rms
                    noiseEMA = noiseEMA * 0.92 + target * 0.08
                }
                if isSpeechFrame {
                    inSpeech = true
                    let prerollCount = preroll.reduce(0) { $0 + $1.count }
                    segmentStartSample = max(0, frameStartSample - prerollCount)
                    openPCM.removeAll(keepingCapacity: true)
                    for prev in preroll {
                        openPCM.append(contentsOf: prev)
                    }
                    preroll.removeAll(keepingCapacity: true)
                    openPCM.append(contentsOf: frame)
                    speechSamples = frameSize
                    silenceSamples = 0
                    samplesSinceLastPartial = frameSize
                } else if config.prerollFrames > 0 {
                    preroll.append(frame)
                    if preroll.count > config.prerollFrames {
                        preroll.removeFirst()
                    }
                }
            } else {
                // Keep trailing silent frames inside openPCM so quiet final syllables are not clipped.
                openPCM.append(contentsOf: frame)
                samplesSinceLastPartial += frameSize
                if isSpeechFrame {
                    speechSamples += frameSize
                    silenceSamples = 0
                } else {
                    silenceSamples += frameSize
                    // Slowly track rising ambient noise during pauses without distorting cold start.
                    if framesSeen > config.coldStartGuardFrames {
                        noiseEMA = noiseEMA * 0.98 + min(rms, speechThreshold) * 0.02
                    }
                }

                if openPCM.count >= maxSegmentSamples {
                    try await performForcedWordBoundaryCommit()
                    shouldEmitPartialAtBatchEnd = false
                } else if silenceSamples >= endSilenceSamples {
                    if speechSamples >= minSpeechSamples {
                        try await performPauseCommit()
                    } else {
                        // Drop short non-speech burst (< 0.25 s).
                        resetOpenSegment()
                    }
                    shouldEmitPartialAtBatchEnd = false
                } else if speechSamples >= minSpeechSamples && samplesSinceLastPartial >= partialCadenceSamples {
                    shouldEmitPartialAtBatchEnd = true
                }
            }
        }

        // Consume the processed frames before the partial decode suspends this actor (the `defer` above
        // covers a commit that throws inside the loop).
        if cursor > 0 {
            frameRemainder.removeFirst(cursor)
            cursor = 0
        }

        // Coalesce rolling partial decodes to at most one decode per batch at the latest audio edge.
        if emitPartial, shouldEmitPartialAtBatchEnd, inSpeech, !openPCM.isEmpty {
            samplesSinceLastPartial = 0
            let decoded = try await decoder(openPCM, false)
            let stitched = Self.applyContinuation(text: decoded.text, words: [], continuing: continuing).text
            if !stitched.isEmpty {
                onEvent(.partial(text: stitched, startMs: samplesToMs(segmentStartSample)))
            }
        }
    }

    /// Commits any remaining open speech (including buffered sub-frame tail) and returns the full
    /// accumulated transcript and segments.
    public func finish() async throws -> LiveTranscriptionSummary {
        guard !finished else {
            return buildSummary()
        }
        finished = true
        if !frameRemainder.isEmpty {
            if inSpeech {
                openPCM.append(contentsOf: frameRemainder)
            } else {
                let rms = Self.rms(of: frameRemainder)
                let threshold = max(config.speechFloorRMS, noiseEMA * config.noiseMultiplier)
                if rms > threshold {
                    inSpeech = true
                    let prerollCount = preroll.reduce(0) { $0 + $1.count }
                    segmentStartSample = max(0, totalProcessedSamples - prerollCount)
                    for prev in preroll { openPCM.append(contentsOf: prev) }
                    openPCM.append(contentsOf: frameRemainder)
                    speechSamples = frameRemainder.count
                }
            }
            totalProcessedSamples += frameRemainder.count
            frameRemainder.removeAll()
        }

        let minSpeechSamples = Int((config.minSpeechSeconds * Double(config.sampleRate)).rounded())
        if inSpeech, !openPCM.isEmpty, speechSamples >= minSpeechSamples {
            try await performPauseCommit()
        } else {
            resetOpenSegment()
        }
        return buildSummary()
    }

    // MARK: - Commits & Stitching

    private func performPauseCommit() async throws {
        let pcm = openPCM
        let startMs = samplesToMs(segmentStartSample)
        let endMs = startMs + samplesToMs(pcm.count)
        let decoded = try await decoder(pcm, config.emitTimingsOnFinalCommit)
        let stitched = Self.applyContinuation(text: decoded.text, words: decoded.words, continuing: continuing)
        if !stitched.text.isEmpty {
            let absoluteWords = Self.offsetWords(
                stitched.words,
                fallbackText: stitched.text,
                offsetMs: startMs,
                fallbackEndMs: endMs
            )
            committedTexts.append(stitched.text)
            committedWords.append(contentsOf: absoluteWords)
            continuing = !Self.endsWithTerminalPunctuation(stitched.text)
            onEvent(.final(text: stitched.text, words: absoluteWords, startMs: startMs, endMs: endMs))
        }
        onEvent(.partial(text: "", startMs: endMs))
        resetOpenSegment()
    }

    private func performForcedWordBoundaryCommit() async throws {
        let pcm = openPCM
        let startMs = samplesToMs(segmentStartSample)
        let durationMs = samplesToMs(pcm.count)
        let holdbackMs = Int((config.commitHoldbackSeconds * 1_000.0).rounded())
        let cutoffMs = max(0, durationMs - holdbackMs)

        let decoded = try await decoder(pcm, true)
        let keptWords = decoded.words.filter { $0.endMs <= cutoffMs }

        if let lastKept = keptWords.last {
            let rawKeptText = Self.joinPieces(keptWords.map(\.text))
            let stitched = Self.applyContinuation(text: rawKeptText, words: keptWords, continuing: continuing)
            let cutSample = max(config.frameSize, min(pcm.count, (lastKept.endMs * config.sampleRate) / 1_000))
            let absoluteWords = Self.offsetWords(
                stitched.words,
                fallbackText: stitched.text,
                offsetMs: startMs,
                fallbackEndMs: startMs + lastKept.endMs
            )
            if !stitched.text.isEmpty {
                committedTexts.append(stitched.text)
                committedWords.append(contentsOf: absoluteWords)
                continuing = !Self.endsWithTerminalPunctuation(stitched.text)
                onEvent(.final(
                    text: stitched.text,
                    words: absoluteWords,
                    startMs: startMs,
                    endMs: startMs + lastKept.endMs
                ))
            }
            // Carry only the trailing audio after `lastKept.endMs` into the next open segment.
            openPCM = Array(pcm[cutSample...])
            segmentStartSample += cutSample
            silenceSamples = 0
            speechSamples = openPCM.count
            samplesSinceLastPartial = 0
        } else {
            // No recognizable word ended before the holdback cutoff: drop all but the trailing holdback.
            let keepSamples = min(pcm.count, (holdbackMs * config.sampleRate) / 1_000)
            let dropSamples = max(0, pcm.count - keepSamples)
            openPCM = Array(pcm[dropSamples...])
            segmentStartSample += dropSamples
            silenceSamples = 0
            speechSamples = min(speechSamples, openPCM.count)
            samplesSinceLastPartial = 0
        }
    }

    private func resetOpenSegment() {
        openPCM.removeAll(keepingCapacity: true)
        preroll.removeAll(keepingCapacity: true)
        inSpeech = false
        speechSamples = 0
        silenceSamples = 0
        samplesSinceLastPartial = 0
    }

    private func buildSummary() -> LiveTranscriptionSummary {
        let fullText = Self.joinSegments(committedTexts)
        let segments = TranscriptSegmentBuilder.buildSegments(from: committedWords)
        return LiveTranscriptionSummary(fullText: fullText, words: committedWords, segments: segments)
    }

    private func samplesToMs(_ samples: Int) -> Int {
        Int((Double(samples) * 1_000.0 / Double(config.sampleRate)).rounded())
    }

    private static func rms(of frame: [Float]) -> Float {
        guard !frame.isEmpty else { return 0 }
        var sumSq: Float = 0
        for s in frame { sumSq += s * s }
        return sqrt(sumSq / Float(frame.count))
    }

    private static func offsetWords(
        _ words: [TimedTextPiece],
        fallbackText: String,
        offsetMs: Int,
        fallbackEndMs: Int
    ) -> [TimedTextPiece] {
        if words.isEmpty {
            return [TimedTextPiece(startMs: offsetMs, endMs: max(offsetMs, fallbackEndMs), text: fallbackText)]
        }
        return words.map { w in
            TimedTextPiece(
                startMs: offsetMs + w.startMs,
                endMs: offsetMs + w.endMs,
                text: w.text,
                speaker: w.speaker
            )
        }
    }

    // MARK: - Cross-Boundary Stitching (Public for Unit Testing)

    public static func endsWithTerminalPunctuation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        return ".!?。？！".contains(last)
    }

    /// Lowercases the leading character when `continuing` is true, preserving `"I"`, `"I'm"`/`"I'..."`,
    /// acronyms (`"API"`), and camel/Pascal identifiers (`"AfterwordCore"`, `"CloudKit"`).
    public static func applyContinuation(
        text: String,
        words: [TimedTextPiece],
        continuing: Bool
    ) -> (text: String, words: [TimedTextPiece]) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard continuing, !trimmed.isEmpty else { return (trimmed, words) }

        let updatedText = lowercaseLeadingWordIfAppropriate(trimmed)
        guard !words.isEmpty else { return (updatedText, words) }
        var updatedWords = words
        let firstWord = updatedWords[0]
        updatedWords[0] = TimedTextPiece(
            startMs: firstWord.startMs,
            endMs: firstWord.endMs,
            text: lowercaseLeadingWordIfAppropriate(firstWord.text),
            speaker: firstWord.speaker
        )
        return (updatedText, updatedWords)
    }

    private static func lowercaseLeadingWordIfAppropriate(_ text: String) -> String {
        let firstWordEnd = text.firstIndex(where: \.isWhitespace) ?? text.endIndex
        let firstWord = String(text[..<firstWordEnd])
        guard firstWord.count > 1 else { return text }
        guard !firstWord.hasPrefix("I'") && !firstWord.hasPrefix("I’") else { return text }
        let chars = Array(firstWord)
        guard chars[0].isUppercase && chars[1].isLowercase else { return text }
        // Preserve CamelCase / PascalCase code identifiers (e.g., AfterwordCore, CloudKit).
        if chars.dropFirst().contains(where: \.isUppercase) { return text }
        var result = text
        let lowered = String(chars[0]).lowercased()
        result.replaceSubrange(result.startIndex..<result.index(after: result.startIndex), with: lowered)
        return result
    }

    /// Joins committed segments cleanly, omitting spaces between adjacent CJK characters.
    public static func joinSegments(_ segments: [String]) -> String {
        joinPieces(segments)
    }

    public static func joinPieces(_ pieces: [String]) -> String {
        var result = ""
        for raw in pieces {
            let piece = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            if result.isEmpty {
                result = piece
            } else if let prev = result.last, let next = piece.first,
                      isCJK(prev) && isCJK(next) {
                result += piece
            } else {
                result += " " + piece
            }
        }
        return result
    }

    private static func isCJK(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040...0x30FF, // Hiragana & Katakana
             0x3400...0x4DBF, // CJK Ext A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xAC00...0xD7AF: // Hangul Syllables
            return true
        default:
            return false
        }
    }
}

/// Pure model-selection decision for Mac live recording transcription.
///
/// Picks an already-installed fast local engine without downloading mid-recording:
/// Metal 4 `Cohere 2.0 (2B)` (`20.0 s` cap), `Cohere 2.0 Nano` (`15.0 s` cap), or Parakeet
/// (`20.0 s` cap). Slow 8-bit Core ML 2B fallback is intentionally skipped for `0.3 s` live partials.
public enum MacLiveRecordingModel: Equatable, Sendable {
    case cohere2B
    case cohereNano
    case parakeet(variant: String)

    public var engineID: String {
        switch self {
        case .cohere2B, .cohereNano: CohereModelCatalog.engineID
        case .parakeet: ParakeetModelCatalog.engineID
        }
    }

    public var modelVariant: String {
        switch self {
        case .cohere2B: CohereModelCatalog.cohere2BID
        case .cohereNano: CohereModelCatalog.cohereNanoID
        case .parakeet(let variant): variant
        }
    }

    public var engineLabel: String {
        switch self {
        case .cohere2B: "Cohere 2.0 (Live)"
        case .cohereNano: "Cohere 2.0 Nano (Live)"
        case .parakeet(let variant): "\(ParakeetModelCatalog.shortName(for: variant)) (Live)"
        }
    }

    public var sessionConfiguration: LiveTranscriptionSession.Configuration {
        switch self {
        case .cohere2B, .parakeet: .general
        case .cohereNano: .cohereNano
        }
    }

    /// Selects the best already-installed fast local model for Mac live recording, or `nil` when
    /// none is installed for the requested locale.
    public static func select(
        preferredEngineID: String,
        preferredCohereVariant: String = CohereModelCatalog.recommendedMacDefault,
        parakeetVariant: String,
        locale: Locale?,
        cohereBackends: [String: CohereRuntimeBackend],
        parakeetInstalled: Bool
    ) -> MacLiveRecordingModel? {
        let cohereLocaleOK = CohereModelCatalog.supportsLocale(locale)
        let canUseCohere2B = cohereLocaleOK && cohereBackends[CohereModelCatalog.cohere2BID] == .metal4
        let canUseCohereNano = cohereLocaleOK && cohereBackends[CohereModelCatalog.cohereNanoID] != nil
        let canUseParakeet = parakeetInstalled && ParakeetModelCatalog.supportsLocale(locale, for: parakeetVariant)

        let preferredCohere: MacLiveRecordingModel? = {
            if preferredCohereVariant == CohereModelCatalog.cohereNanoID {
                if canUseCohereNano { return .cohereNano }
                if canUseCohere2B { return .cohere2B }
                return nil
            } else {
                if canUseCohere2B { return .cohere2B }
                if canUseCohereNano { return .cohereNano }
                return nil
            }
        }()

        switch preferredEngineID {
        case CohereModelCatalog.engineID:
            if let preferredCohere { return preferredCohere }
            if canUseParakeet { return .parakeet(variant: parakeetVariant) }
            return nil
        case ParakeetModelCatalog.engineID:
            if canUseParakeet { return .parakeet(variant: parakeetVariant) }
            return preferredCohere
        default:
            if let preferredCohere { return preferredCohere }
            if canUseParakeet { return .parakeet(variant: parakeetVariant) }
            return nil
        }
    }
}
