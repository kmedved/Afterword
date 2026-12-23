import Foundation
import Testing
@testable import AfterwordCore

private final class LockedEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [LiveTranscriptionEvent] = []
    private var _decodeCalls: [(samples: Int, includeTiming: Bool)] = []
    private var _commitCount = 0

    func nextCommitIndex() -> Int {
        lock.withLock {
            _commitCount += 1
            return _commitCount
        }
    }

    func recordEvent(_ event: LiveTranscriptionEvent) {
        lock.withLock { _events.append(event) }
    }

    func recordDecode(samples: Int, includeTiming: Bool) {
        lock.withLock { _decodeCalls.append((samples, includeTiming)) }
    }

    var events: [LiveTranscriptionEvent] {
        lock.withLock { _events }
    }

    var decodeCalls: [(samples: Int, includeTiming: Bool)] {
        lock.withLock { _decodeCalls }
    }
}

@Suite("LiveTranscriptionSession State Machine")
struct LiveTranscriptionSessionTests {
    private static func speechChunk(seconds: Double, amplitude: Float = 0.2) -> [Float] {
        let count = Int((seconds * 16_000.0).rounded())
        return (0..<count).map { i in
            amplitude * sin(2.0 * .pi * 440.0 * Float(i) / 16_000.0)
        }
    }

    private static func silenceChunk(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int((seconds * 16_000.0).rounded()))
    }

    @Test("Cold-start guard detects immediate speech, emits non-timestamped partials, and retains trailing silence on pause commit")
    func immediateSpeechPartialsAndPauseCommit() async throws {
        let box = LockedEventBox()
        let session = LiveTranscriptionSession(
            configuration: .cohereNano,
            decoder: { samples, includeTiming in
                box.recordDecode(samples: samples.count, includeTiming: includeTiming)
                let durMs = Int((Double(samples.count) * 1_000.0 / 16_000.0).rounded())
                return LiveTranscriptionDecodeResult(
                    text: includeTiming ? "Hello world." : "Hello wor",
                    words: includeTiming
                        ? [
                            TimedTextPiece(startMs: 100, endMs: 400, text: "Hello"),
                            TimedTextPiece(startMs: 420, endMs: min(durMs, 900), text: "world."),
                        ]
                        : []
                )
            },
            onEvent: { box.recordEvent($0) }
        )

        // Speak immediately from t=0 (cold start — must not get swallowed by noise floor!)
        try await session.append(samples: Self.speechChunk(seconds: 0.45))
        try await session.append(samples: Self.speechChunk(seconds: 0.45))
        // Follow with 1.05 s of silence to trigger pause commit (keeping trailing silence in openPCM).
        try await session.append(samples: Self.silenceChunk(seconds: 1.05))

        let summary = try await session.finish()
        #expect(summary.fullText == "Hello world.")
        #expect(summary.words.count == 2)

        // At least one non-timestamped rolling partial occurred before the timestamped pause commit.
        #expect(box.decodeCalls.contains(where: { !$0.includeTiming }))
        let commitCall = box.decodeCalls.first(where: { $0.includeTiming })
        #expect(commitCall != nil)
        // Commit PCM must include both the ~0.9s speech AND the ~1.0s trailing silence (~1.9s = >28_000 samples).
        #expect((commitCall?.samples ?? 0) >= 28_000)

        let finals = box.events.compactMap { event -> String? in
            if case .final(let text, _, _, _) = event { return text }
            return nil
        }
        #expect(finals == ["Hello world."])
    }

    @Test("Short noise burst below minSpeech (0.25 s) is dropped without decoding")
    func shortNoiseBurstDropped() async throws {
        let box = LockedEventBox()
        let session = LiveTranscriptionSession(
            configuration: .cohereNano,
            decoder: { samples, includeTiming in
                box.recordDecode(samples: samples.count, includeTiming: includeTiming)
                return LiveTranscriptionDecodeResult(text: "spurious", words: [])
            },
            onEvent: { box.recordEvent($0) }
        )

        // 0.12 s click (< 0.25 s minSpeech), followed by 1.2 s silence.
        try await session.append(samples: Self.speechChunk(seconds: 0.12))
        try await session.append(samples: Self.silenceChunk(seconds: 1.2))
        let summary = try await session.finish()
        #expect(summary.fullText.isEmpty)
        #expect(box.decodeCalls.isEmpty)
    }

    @Test("Nonstop speech reaching 15 s Nano cap forces word-boundary commit with 2.0 s holdback and slices raw PCM cleanly")
    func forcedWordBoundaryCommitAtNanoCap() async throws {
        let box = LockedEventBox()
        let session = LiveTranscriptionSession(
            configuration: .cohereNano,
            decoder: { samples, includeTiming in
                box.recordDecode(samples: samples.count, includeTiming: includeTiming)
                if !includeTiming {
                    return LiveTranscriptionDecodeResult(text: "streaming", words: [])
                }
                let idx = box.nextCommitIndex()
                if idx == 1 {
                    // Simulated 15.0 s continuous utterance: words up to 12.8 s are <= 13.0 s cutoff;
                    // "trailing" at 13.4–14.5 s falls in the 2.0 s holdback and must stay in the buffer!
                    return LiveTranscriptionDecodeResult(
                        text: "First part continues trailing",
                        words: [
                            TimedTextPiece(startMs: 200, endMs: 4_000, text: "First"),
                            TimedTextPiece(startMs: 4_100, endMs: 8_500, text: "part"),
                            TimedTextPiece(startMs: 8_600, endMs: 12_800, text: "continues"),
                            TimedTextPiece(startMs: 13_400, endMs: 14_500, text: "trailing"),
                        ]
                    )
                }
                // Second (finish) commit receives the carried tail (~2.2 s = ~35,200 samples)
                return LiveTranscriptionDecodeResult(
                    text: "Trailing finishes cleanly.",
                    words: [
                        TimedTextPiece(startMs: 400, endMs: 1_200, text: "Trailing"),
                        TimedTextPiece(startMs: 1_300, endMs: 2_000, text: "finishes"),
                        TimedTextPiece(startMs: 2_050, endMs: 2_500, text: "cleanly."),
                    ]
                )
            },
            onEvent: { box.recordEvent($0) }
        )

        // Feed 15.1 s nonstop speech in 1.0 s chunks to hit the 15 s Nano cap cleanly.
        for _ in 0..<15 {
            try await session.append(samples: Self.speechChunk(seconds: 1.0))
        }
        try await session.append(samples: Self.speechChunk(seconds: 0.2))
        let summary = try await session.finish()

        // First commit ended with "continues" (no terminal punctuation) -> second commit's "Trailing"
        // is lowercased to "trailing"!
        #expect(summary.fullText == "First part continues trailing finishes cleanly.")
        // Second commit word offsets must start after 12_800 ms (absolute recording timeline!).
        let trailingWord = summary.words.first { $0.text == "trailing" }
        #expect(trailingWord != nil)
        #expect((trailingWord?.startMs ?? 0) >= 13_000)
    }

    @Test("Cross-boundary stitching protects I', acronyms, inner-caps, and joins CJK without spaces")
    func crossBoundaryStitchingRules() {
        #expect(LiveTranscriptionSession.applyContinuation(text: "World continues", words: [], continuing: true).text == "world continues")
        #expect(LiveTranscriptionSession.applyContinuation(text: "World continues", words: [], continuing: false).text == "World continues")
        #expect(LiveTranscriptionSession.applyContinuation(text: "I'm ready", words: [], continuing: true).text == "I'm ready")
        #expect(LiveTranscriptionSession.applyContinuation(text: "API calls", words: [], continuing: true).text == "API calls")
        #expect(LiveTranscriptionSession.applyContinuation(text: "AfterwordCore builds", words: [], continuing: true).text == "AfterwordCore builds")
        #expect(LiveTranscriptionSession.joinSegments(["今日は", "いい天気です。"]) == "今日はいい天気です。")
        #expect(LiveTranscriptionSession.joinSegments(["Hello", "world."]) == "Hello world.")
    }

    @Test("MacLiveRecordingModel supports Metal 4 Cohere 2B, guards against Core ML 2B, and respects preferences and locale")
    func macLiveRecordingModelSelection() {
        let twoB = CohereModelCatalog.cohere2BID
        let nano = CohereModelCatalog.cohereNanoID
        let fsp = ParakeetModelCatalog.fluidSpeechProID
        let v3 = "parakeet-tdt-v3"

        // Fresh Mac: only Metal 4 Cohere 2B installed -> selects Cohere 2.0 (Live) with 20 s general config.
        let freshMac = MacLiveRecordingModel.select(
            preferredEngineID: CohereModelCatalog.engineID,
            parakeetVariant: fsp,
            locale: nil,
            cohereBackends: [twoB: .metal4],
            parakeetInstalled: false
        )
        #expect(freshMac == .cohere2B)
        #expect(freshMac?.engineID == CohereModelCatalog.engineID)
        #expect(freshMac?.modelVariant == twoB)
        #expect(freshMac?.engineLabel == "Cohere 2.0 (Live)")
        #expect(freshMac?.sessionConfiguration == .general)
        #expect(freshMac?.sessionConfiguration.maxSegmentSeconds == 20.0)
        #expect(freshMac?.sessionConfiguration.emitTimingsOnFinalCommit == true)
        // Model-quality rank matches batch Cohere 2B so hub does not redundantly re-transcribe.
        #expect(TranscriptModelQuality.rank(engine: CohereModelCatalog.engineID, model: freshMac?.modelVariant) == 2)
        #expect(!TranscriptModelQuality.isLower(freshMac?.modelVariant, than: twoB, engine: CohereModelCatalog.engineID))

        // Explicit Cohere Nano preference when both Metal 4 2B and Nano are installed.
        let explicitNano = MacLiveRecordingModel.select(
            preferredEngineID: CohereModelCatalog.engineID,
            preferredCohereVariant: nano,
            parakeetVariant: fsp,
            locale: nil,
            cohereBackends: [twoB: .metal4, nano: .metal4],
            parakeetInstalled: true
        )
        #expect(explicitNano == .cohereNano)
        #expect(explicitNano?.engineLabel == "Cohere 2.0 Nano (Live)")
        #expect(explicitNano?.sessionConfiguration == .cohereNano)
        #expect(explicitNano?.sessionConfiguration.maxSegmentSeconds == 15.0)

        // Core ML 2B fallback must never be routed into 0.3 s live partials: falls through to Nano, Parakeet, or nil.
        let coreML2BWithNano = MacLiveRecordingModel.select(
            preferredEngineID: CohereModelCatalog.engineID,
            parakeetVariant: fsp,
            locale: nil,
            cohereBackends: [twoB: .coreML, nano: .coreML],
            parakeetInstalled: true
        )
        #expect(coreML2BWithNano == .cohereNano)

        let coreML2BWithParakeet = MacLiveRecordingModel.select(
            preferredEngineID: CohereModelCatalog.engineID,
            parakeetVariant: fsp,
            locale: nil,
            cohereBackends: [twoB: .coreML],
            parakeetInstalled: true
        )
        #expect(coreML2BWithParakeet == .parakeet(variant: fsp))
        #expect(coreML2BWithParakeet?.sessionConfiguration == .general)

        let coreML2BOnly = MacLiveRecordingModel.select(
            preferredEngineID: CohereModelCatalog.engineID,
            parakeetVariant: fsp,
            locale: nil,
            cohereBackends: [twoB: .coreML],
            parakeetInstalled: false
        )
        #expect(coreML2BOnly == nil)

        // Explicit Parakeet preference wins over Metal 4 2B when Parakeet supports the locale.
        let explicitParakeet = MacLiveRecordingModel.select(
            preferredEngineID: ParakeetModelCatalog.engineID,
            parakeetVariant: fsp,
            locale: Locale(identifier: "en_US"),
            cohereBackends: [twoB: .metal4, nano: .metal4],
            parakeetInstalled: true
        )
        #expect(explicitParakeet == .parakeet(variant: fsp))

        // Non-live default engine (Whisper) falls back to best fast installed model: Metal 4 2B first.
        let whisperFallback = MacLiveRecordingModel.select(
            preferredEngineID: WhisperModelCatalog.engineID,
            parakeetVariant: fsp,
            locale: nil,
            cohereBackends: [twoB: .metal4],
            parakeetInstalled: true
        )
        #expect(whisperFallback == .cohere2B)

        // Locale gating: Swedish (not in Cohere's 14 languages) falls back to Parakeet v3;
        // Japanese (not in Parakeet) falls back to Metal 4 Cohere 2B.
        let swedish = MacLiveRecordingModel.select(
            preferredEngineID: CohereModelCatalog.engineID,
            parakeetVariant: v3,
            locale: Locale(identifier: "sv_SE"),
            cohereBackends: [twoB: .metal4, nano: .metal4],
            parakeetInstalled: true
        )
        #expect(swedish == .parakeet(variant: v3))

        let japanese = MacLiveRecordingModel.select(
            preferredEngineID: ParakeetModelCatalog.engineID,
            parakeetVariant: fsp,
            locale: Locale(identifier: "ja_JP"),
            cohereBackends: [twoB: .metal4],
            parakeetInstalled: true
        )
        #expect(japanese == .cohere2B)
    }
}

@Suite("Word-Level Multi-Engine Transcript Diff")
struct TranscriptDiffTests {
    @Test("Identical transcripts report zero changes")
    func identicalTranscripts() {
        let diff = TranscriptDiff.compare(baseText: "Check the CloudKit sync.", otherText: "Check the CloudKit sync.")
        #expect(diff.isIdentical)
        #expect(diff.unchangedWords == 4)
        #expect(diff.removedWords == 0)
        #expect(diff.addedWords == 0)
        #expect(diff.spans.count == 1)
        #expect(diff.spans[0].kind == .equal)
    }

    @Test("Pinpoints word substitutions, insertions, and deletions accurately")
    func substitutionsAndInsertions() {
        let base = "Check the Cloud Kib Library Zone Sync tomorrow morning."
        let other = "Check the CloudKit library zone sync tomorrow morning please."
        let diff = TranscriptDiff.compare(baseText: base, otherText: other)
        #expect(!diff.isIdentical)
        #expect(diff.unchangedWords >= 3)
        #expect(diff.removedWords > 0)
        #expect(diff.addedWords > 0)

        let reconstructedBase = diff.spans
            .filter { $0.kind != .added }
            .map(\.text)
            .joined(separator: " ")
        let reconstructedOther = diff.spans
            .filter { $0.kind != .removed }
            .map(\.text)
            .joined(separator: " ")
        #expect(reconstructedBase == base)
        #expect(reconstructedOther == other)

        let md = diff.markdownSummary(baseLabel: "Parakeet", compareLabel: "Cohere")
        #expect(md.contains("Parakeet → Cohere"))
        #expect(md.contains("~~"))
        #expect(md.contains("**"))
    }

    @Test("Handles long transcripts quickly without blowing up")
    func longTranscriptDiff() {
        // An hour in which every fifth word differs: more edits than one stretch holds.
        let base = (0..<9_000).map { "word\($0 % 700)" }
        let other = base.enumerated().map { $0.offset % 5 == 2 ? $0.element + "x" : $0.element }
        let hour = TranscriptDiff.compare(baseText: base.joined(separator: " "), otherText: other.joined(separator: " "))
        #expect(hour.changePercentage < 25)
        func words(without kind: TranscriptDiffSpan.Kind) -> String {
            hour.spans.filter { $0.kind != kind }.map(\.text).joined(separator: " ")
        }
        #expect(words(without: .added) == base.joined(separator: " "))
        #expect(words(without: .removed) == other.joined(separator: " "))

        let wordsA = (0..<2_000).map { "word\($0)" }
        var wordsB = wordsA
        wordsB[500] = "CloudKit"
        wordsB.insert("inserted", at: 1_200)
        wordsB.remove(at: 1_750)
        let diff = TranscriptDiff.compare(
            baseText: wordsA.joined(separator: " "),
            otherText: wordsB.joined(separator: " ")
        )
        #expect(diff.unchangedWords == 1_998)
        #expect(diff.removedWords == 2)
        #expect(diff.addedWords == 2)
    }
}
