import Foundation
import Testing
@testable import AfterwordCore

/// A Mac's live transcript only stands in until the whole recording is transcribed (DEC-129).
@Suite struct LivePreviewTests {
    private let engine = CohereModelCatalog.engineID
    private let twoB = CohereModelCatalog.cohere2BID
    private let nano = CohereModelCatalog.cohereNanoID
    private let audio = Data("audio".utf8)

    private func transcript(
        of id: UUID = UUID(), engine: String = CohereModelCatalog.engineID, model: String?, at seconds: TimeInterval = 100,
        layout: RecordingAudioLayout? = nil, isPreview: Bool? = nil
    ) -> Transcript {
        Transcript(
            recordingId: id, engine: engine, model: model, localeIdentifier: "en_US",
            completedAt: Date(timeIntervalSince1970: seconds),
            segments: [TranscriptSegment(startMs: 0, endMs: 1_000, text: isPreview == true ? "Hello" : "Hello, quietly")],
            audioLayout: layout, isLivePreview: isPreview
        )
    }

    private func recording(_ transcripts: Transcript...) -> StoredRecording {
        StoredRecording(
            manifest: .sample(of: audio), audioURL: URL(fileURLWithPath: "/tmp/audio.aac"),
            transcriptsByEngine: Dictionary(uniqueKeysWithValues: transcripts.map { ($0.engine, $0) })
        )
    }

    @Test("The mark survives JSON, and only a preview's JSON has it")
    func json() throws {
        func json(_ transcript: Transcript) throws -> Data { try AfterwordJSONCoding.makeEncoder().encode(transcript) }
        func decode(_ data: Data) throws -> Transcript { try AfterwordJSONCoding.makeDecoder().decode(Transcript.self, from: data) }

        let preview = transcript(model: twoB, isPreview: true)
        #expect(try decode(json(preview)) == preview)
        #expect(try decode(json(preview)).isLivePreview == true)
        #expect(preview.withSegments([]).isLivePreview == true)

        // A full transcript's JSON is what older builds write, and reads back unmarked.
        let full = try json(transcript(model: twoB, isPreview: false))
        #expect(!String(decoding: full, as: UTF8.self).contains("isLivePreview"))
        #expect(try decode(full).isLivePreview == nil)
    }

    @Test("Any full transcript outranks any preview of the same engine, and a call's channels outrank both")
    func ranking() throws {
        for (engine, best, worst) in [
            (engine, twoB, nano), (ParakeetModelCatalog.engineID, "fluid-speech-pro", "parakeet-redux"), (engine, twoB, "unknown"),
        ] {
            let preview = transcript(engine: engine, model: best, at: 900, isPreview: true).grade
            for full in [worst, best, nil] {
                #expect(TranscriptModelQuality.isLower(preview, than: full, engine: engine))
                #expect(!TranscriptModelQuality.isLower(full, than: preview, engine: engine))
            }
            #expect(!TranscriptModelQuality.prefersLocal(
                localModel: preview, localCompletedAt: .distantFuture, remoteModel: worst, remoteCompletedAt: .distantPast, engine: engine
            ))
            #expect(TranscriptModelQuality.prefersLocal(
                localModel: worst, localCompletedAt: .distantPast, remoteModel: preview, remoteCompletedAt: .distantFuture, engine: engine
            ))
        }

        let previews = [twoB, nano].map { transcript(model: $0, isPreview: true).grade }
        let previewRank = try #require(TranscriptModelQuality.rank(engine: engine, model: previews[0]))
        #expect(previewRank < TranscriptModelQuality.rank(engine: engine, model: nano)!)
        #expect(TranscriptModelQuality.isLower(previews[1], than: previews[0], engine: engine))

        let channels = transcript(model: nano, layout: .stereoMeOthers).grade
        #expect(TranscriptModelQuality.isLower(previews[0], than: channels, engine: engine))
        #expect(TranscriptModelQuality.isLower(twoB, than: channels, engine: engine))
        #expect(!TranscriptModelQuality.isLower(channels, than: previews[0], engine: engine))

        // CloudKit's `model` field holds a preview's grade, and is graded again as it is read.
        #expect(TranscriptModelQuality.grade(model: previews[0], audioLayout: nil) == previews[0])
    }

    @Test("A full transcript replaces a stronger model's preview, and a preview never replaces it, here or from the hub")
    func storage() async throws {
        let folder = TemporaryFolder()
        let repository = FileRecordingRepository(rootURL: folder.url)
        let manifest = RecordingManifest.sample(of: audio)
        try await repository.saveManifestOnly(manifest)
        let preview = transcript(of: manifest.id, model: twoB, at: 300, isPreview: true)
        let full = transcript(of: manifest.id, model: nano, at: 200)

        try await repository.saveTranscript(preview, rejectLowerQualityModel: true)
        try await repository.saveTranscript(full, rejectLowerQualityModel: true)
        await #expect(throws: RecordingRepositoryError.lowerQualityTranscript(existingModel: nano, newModel: twoB)) {
            try await repository.saveTranscript(preview, rejectLowerQualityModel: true)
        }
        #expect(try await repository.loadRecording(id: manifest.id)?.transcriptsByEngine[engine] == full)

        // Whichever of the two a device has, both end up with the full one.
        let (kept, needsUpload) = try await repository.mergeRemoteTranscript(preview)
        #expect(kept == full && needsUpload)
        try await repository.saveTranscript(preview)
        let (replaced, uploadsAgain) = try await repository.mergeRemoteTranscript(full)
        #expect(replaced == full && !uploadsAgain)
    }

    @Test("The automatic queue transcribes a recording that has only a preview, once")
    func queue() async throws {
        let preview = recording(transcript(model: twoB, isPreview: true))
        let full = recording(transcript(model: twoB))
        for model in [twoB, nano, nil] {
            #expect(preview.isReadyForTranscription(engineID: engine, preferredModel: model))
            #expect(!full.isReadyForTranscription(engineID: engine, preferredModel: model))
        }

        let planner = try TranscriptionQueuePlanner()
        #expect(try await planner.nextAttempt(from: [full], defaultEngineID: engine, preferredModel: twoB) == nil)
        let attempt = try await planner.nextAttempt(from: [full, preview], defaultEngineID: engine, preferredModel: twoB)
        #expect(attempt?.key == TranscriptionJobKey(recordingId: preview.id, engineId: engine))
    }

    @Test("A preview is shown only while there is no full transcript, even from another engine")
    func preferred() {
        let preview = transcript(model: twoB, at: 300, isPreview: true)
        let full = transcript(engine: "parakeet", model: "parakeet-redux", at: 100)
        #expect(recording(preview).preferredTranscript(preferredEngineID: engine) == preview)
        #expect(recording(preview, full).preferredTranscript(preferredEngineID: engine) == full)
        #expect(recording(preview, full).preferredTranscript() == full)
    }
}
