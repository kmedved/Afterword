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
        var sampleRate = 16_000
        var frameSize = 480
        var prerollFrames = 17
        var partialCadenceSeconds = 0.3
        var minSpeechSeconds = 0.25
        var endSilenceSeconds = 1.0
        var commitHoldbackSeconds = 2.0
        var maxSegmentSeconds: Double
        var speechFloorRMS: Float = 0.006
        var noiseMultiplier: Float = 3.0
        /// Upper cap on noise-floor adaptation during initial frames so speaking immediately on
        /// Record / hotkey press does not pull the threshold up into speech energy.
        var initialNoiseFloorCap: Float = 0.008
        /// Number of frames covered by the cold-start noise floor guard (~1.5 s at 30 ms/frame).
        var coldStartGuardFrames = 50

        /// Tuned for Cohere Transcribe 2.0 Nano live library recording (`5 s / 15 s` ANE shapes + word timings).
        public static let cohereNano = Configuration(maxSegmentSeconds: 15)
        /// Tuned for Fluid Speech Pro / Parakeet, Metal 4 Cohere Transcribe 2 (2B), and general engines.
        public static let general = Configuration(maxSegmentSeconds: 20)
        /// Parakeet's push-to-talk preview: fewer decodes, inside its 15 s window.
        public static let parakeetDictation = Configuration(partialCadenceSeconds: 0.8, maxSegmentSeconds: 15)

        func samples(_ seconds: Double) -> Int { Int((seconds * Double(sampleRate)).rounded()) }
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
    /// The frames appended since the last partial call for another one.
    private var isPartialDue = false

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
        isPartialDue = false
        var cursor = 0
        // Frames the loop processed are consumed even when a commit decode throws; otherwise the next
        // append (or `finish()`) would process them again and the transcript would repeat speech.
        defer { frameRemainder.removeFirst(cursor) }
        while cursor + config.frameSize <= frameRemainder.count {
            let frame = Array(frameRemainder[cursor..<(cursor + config.frameSize)])
            cursor += config.frameSize
            totalProcessedSamples += config.frameSize
            try await process(frame)
        }
        // Consumed before the partial decode suspends this actor (the `defer` covers a commit that throws above).
        frameRemainder.removeFirst(cursor)
        cursor = 0

        // Coalesce rolling partial decodes to at most one decode per batch at the latest audio edge.
        if emitPartial, isPartialDue, inSpeech, !openPCM.isEmpty {
            samplesSinceLastPartial = 0
            let decoded = try await decoder(openPCM, false)
            let stitched = Self.applyContinuation(text: decoded.text, words: [], continuing: continuing).text
            if !stitched.isEmpty {
                onEvent(.partial(text: stitched, startMs: samplesToMs(segmentStartSample)))
            }
        }
    }

    /// Takes in one frame, and commits the segment it ends.
    private func process(_ frame: [Float]) async throws {
        framesSeen += 1
        let isColdStart = framesSeen <= config.coldStartGuardFrames
        let rms = Self.rms(of: frame)
        let threshold = speechThreshold(noise: isColdStart ? min(noiseEMA, config.initialNoiseFloorCap) : noiseEMA)
        let isSpeech = rms > threshold

        guard inSpeech else {
            if isSpeech {
                openSegment(with: frame, at: totalProcessedSamples - frame.count)
            } else {
                // Only adapt the noise floor on non-speech frames (capped during cold start).
                noiseEMA = noiseEMA * 0.92 + (isColdStart ? min(rms, config.initialNoiseFloorCap) : rms) * 0.08
                preroll.append(frame)
                if preroll.count > config.prerollFrames { preroll.removeFirst() }
            }
            return
        }

        // Keep trailing silent frames inside openPCM so quiet final syllables are not clipped.
        openPCM.append(contentsOf: frame)
        samplesSinceLastPartial += frame.count
        if isSpeech {
            speechSamples += frame.count
            silenceSamples = 0
        } else {
            silenceSamples += frame.count
            // Slowly track rising ambient noise during pauses without distorting cold start.
            if !isColdStart { noiseEMA = noiseEMA * 0.98 + min(rms, threshold) * 0.02 }
        }

        if openPCM.count >= config.samples(config.maxSegmentSeconds) {
            try await performForcedWordBoundaryCommit()
        } else if silenceSamples >= config.samples(config.endSilenceSeconds) {
            // A burst too short to be speech (< 0.25 s) is dropped.
            if hasEnoughSpeech { try await performPauseCommit() } else { resetOpenSegment() }
        } else if hasEnoughSpeech, samplesSinceLastPartial >= config.samples(config.partialCadenceSeconds) {
            isPartialDue = true
        }
    }

    private var hasEnoughSpeech: Bool { speechSamples >= config.samples(config.minSpeechSeconds) }

    private func speechThreshold(noise: Float) -> Float { max(config.speechFloorRMS, noise * config.noiseMultiplier) }

    /// Starts a segment with the audio just before it and `samples`, which began at `start`.
    private func openSegment(with samples: [Float], at start: Int) {
        openPCM = preroll.flatMap { $0 }
        segmentStartSample = max(0, start - openPCM.count)
        openPCM += samples
        preroll.removeAll(keepingCapacity: true)
        inSpeech = true
        speechSamples = samples.count
        silenceSamples = 0
        samplesSinceLastPartial = samples.count
    }

    /// Commits any remaining open speech (including buffered sub-frame tail) and returns the full
    /// accumulated transcript and segments.
    public func finish() async throws -> LiveTranscriptionSummary {
        guard !finished else { return buildSummary() }
        finished = true
        if inSpeech {
            openPCM += frameRemainder
        } else if !frameRemainder.isEmpty, Self.rms(of: frameRemainder) > speechThreshold(noise: noiseEMA) {
            openSegment(with: frameRemainder, at: totalProcessedSamples)
        }
        frameRemainder.removeAll()

        if inSpeech, !openPCM.isEmpty, hasEnoughSpeech {
            try await performPauseCommit()
        } else {
            resetOpenSegment()
        }
        return buildSummary()
    }

    // MARK: - Commits & Stitching

    /// Commits what was heard from `startMs` to `endMs`; `words` are timed from `startMs`.
    private func commit(_ heard: String, _ heardWords: [TimedTextPiece], startMs: Int, endMs: Int) {
        let (text, relative) = Self.applyContinuation(text: heard, words: heardWords, continuing: continuing)
        guard !text.isEmpty else { return }
        let words = relative.isEmpty ? [TimedTextPiece(startMs: startMs, endMs: endMs, text: text)] : relative.map {
            TimedTextPiece(startMs: startMs + $0.startMs, endMs: startMs + $0.endMs, text: $0.text, speaker: $0.speaker)
        }
        committedTexts.append(text)
        committedWords += words
        continuing = !Self.endsWithTerminalPunctuation(text)
        onEvent(.final(text: text, words: words, startMs: startMs, endMs: endMs))
    }

    private func performPauseCommit() async throws {
        let startMs = samplesToMs(segmentStartSample)
        let endMs = startMs + samplesToMs(openPCM.count)
        let decoded = try await decoder(openPCM, true)
        commit(decoded.text, decoded.words, startMs: startMs, endMs: endMs)
        onEvent(.partial(text: "", startMs: endMs))
        resetOpenSegment()
    }

    private func performForcedWordBoundaryCommit() async throws {
        let pcm = openPCM
        let startMs = samplesToMs(segmentStartSample)
        let holdbackMs = Int((config.commitHoldbackSeconds * 1_000.0).rounded())
        let decoded = try await decoder(pcm, true)
        let kept = decoded.words.filter { $0.endMs <= max(0, samplesToMs(pcm.count) - holdbackMs) }

        // Carry only the audio after the last kept word into the next segment, or the trailing holdback when no word
        // ended before the cutoff.
        let cut: Int
        if let last = kept.last {
            commit(Self.joinSegments(kept.map(\.text)), kept, startMs: startMs, endMs: startMs + last.endMs)
            cut = max(config.frameSize, min(pcm.count, (last.endMs * config.sampleRate) / 1_000))
        } else {
            cut = max(0, pcm.count - (holdbackMs * config.sampleRate) / 1_000)
        }
        openPCM = Array(pcm[cut...])
        segmentStartSample += cut
        silenceSamples = 0
        speechSamples = kept.isEmpty ? min(speechSamples, openPCM.count) : openPCM.count
        samplesSinceLastPartial = 0
        isPartialDue = false
    }

    private func resetOpenSegment() {
        openPCM.removeAll(keepingCapacity: true)
        preroll.removeAll(keepingCapacity: true)
        inSpeech = false
        speechSamples = 0
        silenceSamples = 0
        samplesSinceLastPartial = 0
        isPartialDue = false
    }

    private func buildSummary() -> LiveTranscriptionSummary {
        LiveTranscriptionSummary(
            fullText: Self.joinSegments(committedTexts),
            words: committedWords,
            segments: TranscriptSegmentBuilder.buildSegments(from: committedWords)
        )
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

        var words = words
        if !words.isEmpty { words[0].text = lowercaseLeadingWordIfAppropriate(words[0].text) }
        return (lowercaseLeadingWordIfAppropriate(trimmed), words)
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
        return text.prefix(1).lowercased() + text.dropFirst()
    }

    /// Joins committed segments or words with spaces, except where Chinese, Japanese or Korean needs none.
    public static func joinSegments(_ segments: [String]) -> String {
        segments.reduce(into: "") { result, raw in
            let piece = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let next = piece.first else { return }
            if let last = result.last, !TranscriptSegmentBuilder.joinsWithoutSpace(result, next), !(isCJK(last) && isCJK(next)) {
                result += " "
            }
            result += piece
        }
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.isHanOrKana || (0xAC00...0xD7AF).contains(character.unicodeScalars.first!.value) // Hangul
    }
}

/// Pure model-selection decision for Mac live recording transcription.
///
/// Picks an already-installed local engine without downloading mid-recording: `Cohere 2.0 (2B)` (`20.0 s` cap),
/// `Cohere 2.0 Nano` (`15.0 s` cap), or Parakeet (`20.0 s` cap).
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

    /// Selects the best already-installed local model for Mac live recording, or `nil` when none is installed for
    /// the requested locale.
    public static func select(
        preferredEngineID: String,
        preferredCohereVariant: String = CohereModelCatalog.recommendedMacDefault,
        parakeetVariant: String,
        locale: Locale?,
        cohereInstalled: Set<String>,
        parakeetInstalled: Bool
    ) -> MacLiveRecordingModel? {
        let cohereModels: [MacLiveRecordingModel] = preferredCohereVariant == CohereModelCatalog.cohereNanoID
            ? [.cohereNano, .cohere2B]
            : [.cohere2B, .cohereNano]
        let cohere = CohereModelCatalog.supportsLocale(locale)
            ? cohereModels.first { cohereInstalled.contains($0.modelVariant) }
            : nil
        let parakeet = parakeetInstalled && ParakeetModelCatalog.supportsLocale(locale, for: parakeetVariant)
            ? MacLiveRecordingModel.parakeet(variant: parakeetVariant)
            : nil
        return preferredEngineID == ParakeetModelCatalog.engineID ? parakeet ?? cohere : cohere ?? parakeet
    }
}
