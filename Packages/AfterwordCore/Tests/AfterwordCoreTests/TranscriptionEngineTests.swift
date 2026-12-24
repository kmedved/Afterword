import Foundation
import Testing
@testable import AfterwordCore

private struct StubTranscriptionEngine: TranscriptionEngine {
    let descriptor: TranscriptionEngineDescriptor

    func transcribe(recordingId: UUID, audioURL: URL, locale: Locale?, diarizedTurns: [DiarizedTurn]?) async throws -> Transcript {
        Transcript(
            recordingId: recordingId,
            engine: descriptor.id,
            localeIdentifier: locale?.identifier ?? "en_US",
            completedAt: Date(),
            segments: [TranscriptSegment(startMs: 0, endMs: 1_000, text: "Stub")]
        )
    }
}

@Suite("Transcription Engines, Segment Grouping, and Model Catalogs")
struct TranscriptionEngineTests {
    @Test("TranscriptSegmentBuilder groups runs, splits on pauses/speakers, and assigns ordinal indices")
    func segmentBuilderGrouping() {
        let pieces: [TimedTextPiece] = [
            TimedTextPiece(startMs: 0, endMs: 400, text: "Hello", speaker: "A"),
            TimedTextPiece(startMs: 450, endMs: 900, text: "world.", speaker: "A"),
            TimedTextPiece(startMs: 2_400, endMs: 2_900, text: "Next", speaker: "A"),
            TimedTextPiece(startMs: 2_950, endMs: 3_400, text: "sentence.", speaker: "A"),
            TimedTextPiece(startMs: 3_500, endMs: 4_100, text: "Got it!", speaker: "B")
        ]

        let segments = TranscriptSegmentBuilder.buildSegments(from: pieces)
        #expect(segments.count == 3)
        #expect(segments[0] == TranscriptSegment(index: 0, startMs: 0, endMs: 900, text: "Hello world.", speaker: "A"))
        #expect(segments[1] == TranscriptSegment(index: 1, startMs: 2_400, endMs: 3_400, text: "Next sentence.", speaker: "A"))
        #expect(segments[2] == TranscriptSegment(index: 2, startMs: 3_500, endMs: 4_100, text: "Got it!", speaker: "B"))
    }

    @Test("TranscriptionEngineRegistry refuses silent fallback when an explicit engine ID is unknown")
    func engineRegistryNoSilentFallback() throws {
        let apple = StubTranscriptionEngine(
            descriptor: TranscriptionEngineDescriptor(
                id: "apple-speech",
                displayName: "Apple Speech",
                supportsAutomaticLanguageDetection: false
            )
        )
        let whisper = StubTranscriptionEngine(
            descriptor: TranscriptionEngineDescriptor(
                id: WhisperModelCatalog.engineID,
                displayName: "Whisper (Built-in)",
                supportsAutomaticLanguageDetection: true
            )
        )

        let registry = TranscriptionEngineRegistry(engines: [apple, whisper], defaultEngineID: "apple-speech")
        #expect(try registry.resolveEngine(requestedID: nil).descriptor.id == "apple-speech")
        #expect(try registry.resolveEngine(requestedID: WhisperModelCatalog.engineID).descriptor.id == WhisperModelCatalog.engineID)
        #expect(throws: TranscriptionError.self) { try registry.resolveEngine(requestedID: "nonexistent") }
    }

    @Test("WhisperModelCatalog exposes recommended presets, cleans control tokens, and maps locales")
    func whisperCatalogHelpers() {
        #expect(WhisperModelCatalog.preset(for: WhisperModelCatalog.recommendedMacDefault)?.displayName == "Large v3 Turbo")
        #expect(WhisperModelCatalog.preset(for: WhisperModelCatalog.recommendedCompactDefault)?.displayName == "Large v3 Turbo (Compact)")
        #expect(WhisperModelCatalog.presets.allSatisfy { !$0.repository.isEmpty }) // where its folder and download are
        let theWhisper = WhisperModelCatalog.preset(for: WhisperModelCatalog.theWhisperTurboID)
        #expect(theWhisper?.displayName == "TheWhisper Large v3 Turbo")
        #expect(theWhisper?.repository == WhisperModelCatalog.theWhisperTurboRepository)
        #expect(theWhisper?.revision == WhisperModelCatalog.theWhisperTurboRevision)
        #expect(theWhisper?.isRootLayout == true)
        #expect(TranscriptModelQuality.rank(engine: WhisperModelCatalog.engineID, model: WhisperModelCatalog.theWhisperTurboID) == 4)
        #expect(WhisperModelCatalog.displayName(for: "custom-model") == "custom-model")

        let raw = "<|startoftranscript|><|en|><|0.00|>  Hello   world.  <|2.50|><|endoftext|>"
        #expect(WhisperModelCatalog.cleanSegmentText(raw) == "Hello world.")
        #expect(WhisperModelCatalog.cleanSegmentText("<|nospeech|>") == "")

        #expect(WhisperModelCatalog.whisperLanguageCode(for: Locale(identifier: "en_US")) == "en")
        #expect(WhisperModelCatalog.whisperLanguageCode(for: Locale(identifier: "ja_JP")) == "ja")
        #expect(WhisperModelCatalog.whisperLanguageCode(for: nil) == nil)
        #expect(WhisperModelCatalog.supportsLocale(Locale(identifier: "ja_JP"), for: "large-v3-v20240930_turbo"))
        #expect(!WhisperModelCatalog.supportsLocale(Locale(identifier: "es_ES"), for: "base.en"))
        #expect(WhisperModelCatalog.supportsLocale(Locale(identifier: "en_US"), for: "base.en"))
    }

    @Test("ParakeetModelCatalog exposes recommended Mac and compact iPhone presets and validates language support")
    func parakeetCatalogHelpers() {
        #expect(ParakeetModelCatalog.engineID == "parakeet")
        #expect(ParakeetModelCatalog.recommendedMacDefault == ParakeetModelCatalog.fluidSpeechProID)
        #expect(ParakeetModelCatalog.preset(for: ParakeetModelCatalog.recommendedMacDefault)?.displayName == "Fluid Speech Pro (Multilingual)")
        #expect(ParakeetModelCatalog.preset(for: ParakeetModelCatalog.recommendedCompactDefault)?.displayName == "Parakeet Ultra (Multilingual)")
        #expect(ParakeetModelCatalog.preset(for: ParakeetModelCatalog.legacyCompactDefault)?.displayName == "Parakeet Redux (Compact)")
        #expect(ParakeetModelCatalog.shortName(for: "parakeet-redux") == "Redux")
        #expect(ParakeetModelCatalog.presets.count == 5)
        #expect(ParakeetModelCatalog.displayName(for: "unknown-parakeet") == "unknown-parakeet")

        #expect(ParakeetModelCatalog.supportsLocale(nil, for: "parakeet-tdt-v3"))
        #expect(ParakeetModelCatalog.supportsLocale(Locale(identifier: "es_ES"), for: "parakeet-tdt-v3"))
        #expect(!ParakeetModelCatalog.supportsLocale(Locale(identifier: "ja_JP"), for: "parakeet-tdt-v3"))
        #expect(ParakeetModelCatalog.supportsLocale(Locale(identifier: "en_US"), for: "parakeet-tdt-v2"))
        #expect(!ParakeetModelCatalog.supportsLocale(Locale(identifier: "es_ES"), for: "parakeet-tdt-v2"))
    }

    @Test("SpeakerAlignment normalizes IDs by first appearance, aligns by overlap, and handles boundary fallback")
    func speakerAlignmentAndExports() throws {
        let turns = [
            DiarizedTurn(speakerId: "S2", startMs: 0, endMs: 2_500),
            DiarizedTurn(speakerId: "S0", startMs: 2_600, endMs: 5_200),
            DiarizedTurn(speakerId: "S2", startMs: 5_400, endMs: 7_000)
        ]
        let normalized = SpeakerAlignment.normalizeTurns(turns)
        #expect(normalized.map(\.speakerId) == ["Speaker 1", "Speaker 2", "Speaker 1"])

        let segments = [
            TranscriptSegment(index: 0, startMs: 100, endMs: 2_200, text: "Welcome everyone."),
            TranscriptSegment(index: 1, startMs: 2_520, endMs: 2_580, text: "Yeah."), // tiny boundary gap -> nearest
            TranscriptSegment(index: 2, startMs: 2_700, endMs: 5_000, text: "Thanks for having me."),
            TranscriptSegment(index: 3, startMs: 5_500, endMs: 6_800, text: "Let's dive in.")
        ]
        let labeled = SpeakerAlignment.assignSpeakers(to: segments, turns: turns)
        #expect(labeled.map(\.speaker) == ["Speaker 1", "Speaker 1", "Speaker 2", "Speaker 1"])

        let tx = Transcript(
            recordingId: UUID(),
            engine: ParakeetModelCatalog.engineID,
            model: "parakeet-tdt-v3",
            localeIdentifier: "en_US",
            completedAt: Date(timeIntervalSince1970: 1_796_060_000),
            segments: labeled
        ).renamingSpeaker("Speaker 1", to: "Konstantin")
         .renamingSpeaker("Speaker 2", to: "Alex")

        #expect(tx.orderedSpeakers == ["Speaker 1", "Speaker 2"])
        #expect(tx.displaySpeakerName(for: "Speaker 1") == "Konstantin")
        #expect(tx.displaySpeakerName(for: "Speaker 2") == "Alex")
        #expect(SearchText([tx]).contains(SearchText("alex")))
        #expect(tx.timestampedText.contains("[00:00] Konstantin: Welcome everyone."))
        #expect(tx.srtText.contains("[Alex]: Thanks for having me."))
        #expect(tx.vttText.contains("<v Alex>Thanks for having me.</v>"))

        let md = tx.markdownText(title: "Product Sync", deviceName: "Mac", engineDisplayName: "Parakeet")
        #expect(md.contains("# Product Sync"))
        #expect(md.contains("**Speakers:** Konstantin, Alex"))
        #expect(md.contains("**Konstantin:** Welcome everyone."))

        let jsonString = try tx.exportedJSON(title: "Product Sync", deviceName: "Mac", engineDisplayName: "Parakeet")
        let decoded = try AfterwordJSONCoding.makeDecoder().decode(
            Transcript.ExportedJSONDocument.self,
            from: Data(jsonString.utf8)
        )
        #expect(decoded.schemaVersion == Transcript.currentSchemaVersion)
        #expect(decoded.speakers["Speaker 1"] == "Konstantin")
        #expect(decoded.segments[2].speakerId == "Speaker 2")
        #expect(decoded.segments[2].speaker == "Alex")
    }
}
