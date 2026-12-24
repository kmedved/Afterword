import Foundation
import Testing
@testable import AfterwordCore

@Suite("Speaker fix-ups")
struct SpeakerFixupTests {
    private let start = Date(timeIntervalSince1970: 1_796_060_000)

    private func meeting() -> Transcript {
        Transcript(
            recordingId: UUID(), engine: "parakeet", model: "v3", localeIdentifier: "en_US", completedAt: start,
            segments: [
                TranscriptSegment(startMs: 0, endMs: 1_000, text: "Hi all.", speaker: "Speaker 1"),
                TranscriptSegment(startMs: 1_000, endMs: 2_000, text: "Hello.", speaker: "Speaker 2"),
                TranscriptSegment(startMs: 2_000, endMs: 3_000, text: "Let's start.", speaker: "Speaker 3"),
                TranscriptSegment(startMs: 3_000, endMs: 4_000, text: "Agreed.", speaker: "Speaker 2"),
            ]
        )
    }

    @Test("Reassigning a segment changes only what is shown, and resets back to the diarized speaker")
    func reassign() throws {
        let original = meeting()
        let mine = original.reassigningSegment(1, to: Transcript.meSpeakerLabel, updatedAt: start)
        #expect(mine.segments == original.segments)
        #expect(mine.speaker(of: mine.segments[1]) == "Me")
        #expect(mine.speaker(of: mine.segments[3]) == "Speaker 2")
        #expect(mine.orderedSpeakers == ["Speaker 1", "Me", "Speaker 3", "Speaker 2"])
        #expect(mine.isReassigned(mine.segments[1]))
        #expect(mine.completedAt > original.completedAt)
        #expect(mine.timestampedText.contains("[00:01] Me: Hello."))
        #expect(try mine.exportedJSON().contains("\"speakerId\" : \"Me\""))

        let reset = mine.reassigningSegment(1, to: nil)
        #expect(reset.speaker(of: reset.segments[1]) == "Speaker 2")
        #expect(!reset.isReassigned(reset.segments[1]))
        // The reset is kept with its time, so an older copy can't bring the fix-up back.
        #expect(reset.speakerFixups?.segments?["1"]?.speaker == nil)
        #expect(reset.speakerFixups?.segments?["1"] != nil)
        #expect(reset.mergingSpeakerNames(from: mine).speaker(of: reset.segments[1]) == "Speaker 2")
    }

    @Test("Merges follow chains, never loop, and can be undone; names follow the merged label")
    func merge() {
        let named = meeting().renamingSpeaker("Speaker 1", to: "Alex", updatedAt: start)
        let merged = named.mergingSpeaker("Speaker 3", into: "Speaker 2").mergingSpeaker("Speaker 2", into: "Speaker 1")
        #expect(merged.orderedSpeakers == ["Speaker 1"])
        #expect(merged.segments.map { merged.displaySpeakerName(for: merged.speaker(of: $0) ?? "") } == ["Alex", "Alex", "Alex", "Alex"])
        // Merging back into a speaker merged into this one is ignored.
        #expect(merged.mergingSpeaker("Speaker 1", into: "Speaker 3") == merged)
        #expect(merged.mergedSpeakers(into: "Speaker 1") == ["Speaker 2"])

        let separated = merged.unmergingSpeakers(into: "Speaker 1")
        #expect(separated.orderedSpeakers == ["Speaker 1", "Speaker 2"])
        #expect(separated.speaker(of: separated.segments[2]) == "Speaker 2")
    }

    @Test("Opposite merges made on two devices become one speaker, never a swap")
    func oppositeMerges() {
        let base = meeting()
        let phone = base.mergingSpeaker("Speaker 1", into: "Speaker 2", updatedAt: start.addingTimeInterval(10))
        let mac = base.mergingSpeaker("Speaker 2", into: "Speaker 1", updatedAt: start.addingTimeInterval(20))
        for combined in [phone.mergingSpeakerNames(from: mac), mac.mergingSpeakerNames(from: phone)] {
            #expect(combined.orderedSpeakers == ["Speaker 1", "Speaker 3"])
            #expect(combined.segments.map { combined.speaker(of: $0) } == ["Speaker 1", "Speaker 1", "Speaker 3", "Speaker 1"])
        }
    }

    @Test("Fix-ups merge per key across devices, newest first, and re-diarization clears them")
    func syncAndRediarize() throws {
        let base = meeting()
        let phone = base.reassigningSegment(0, to: "Me", updatedAt: start.addingTimeInterval(10))
        let mac = base.reassigningSegment(0, to: "Speaker 2", updatedAt: start.addingTimeInterval(5))
            .mergingSpeaker("Speaker 3", into: "Speaker 2", updatedAt: start.addingTimeInterval(20))

        let merged = mac.mergingSpeakerNames(from: phone)
        #expect(merged.speaker(of: merged.segments[0]) == "Me") // the phone's edit is newer
        #expect(merged.speaker(of: merged.segments[2]) == "Speaker 2") // the Mac's merge is kept
        #expect(phone.mergingSpeakerNames(from: mac).speakerFixups == merged.speakerFixups)

        // Stored in the transcript JSON; older JSON without it still decodes.
        let decoder = AfterwordJSONCoding.makeDecoder()
        let roundTrip = try decoder.decode(Transcript.self, from: AfterwordJSONCoding.makeEncoder().encode(merged))
        #expect(roundTrip == merged)
        let legacy = try decoder.decode(Transcript.self, from: AfterwordJSONCoding.makeEncoder().encode(base))
        #expect(legacy.speakerFixups == nil)

        let rediarized = merged.withSegments(base.segments.map {
            TranscriptSegment(index: $0.index, startMs: $0.startMs, endMs: $0.endMs, text: $0.text, speaker: "Speaker 9")
        })
        #expect(rediarized.speakerFixups == nil)
        #expect(rediarized.orderedSpeakers == ["Speaker 9"])
    }
}

@Suite("Recording summaries")
struct RecordingSummaryTests {
    private let folder = TemporaryFolder()

    private func liveRecording(_ repo: FileRecordingRepository) async throws -> (UUID, Transcript) {
        let audio = Data(repeating: 0x5A, count: 512)
        let source = folder.url.appendingPathComponent("\(UUID().uuidString).aac")
        try audio.write(to: source)
        let id = UUID()
        _ = try await repo.saveRecording(manifest: .sample(of: audio, id: id), audioSourceURL: source)
        let transcript = Transcript(
            recordingId: id, engine: "parakeet", model: "v3", localeIdentifier: "en_US", completedAt: Date(timeIntervalSince1970: 1_796_060_000),
            segments: [
                TranscriptSegment(startMs: 0, endMs: 1_000, text: "Ship it Friday.", speaker: "Speaker 1"),
                TranscriptSegment(startMs: 1_000, endMs: 2_000, text: "I'll write the notes.", speaker: "Speaker 2"),
            ]
        )
        try await repo.saveTranscript(transcript)
        return (id, transcript)
    }

    private func summary(of transcript: Transcript, at seconds: TimeInterval, text: String = "Ship Friday.") -> RecordingSummary {
        RecordingSummary(
            recordingId: transcript.recordingId, preset: .concise, text: text, generatedAt: Date(timeIntervalSince1970: seconds),
            provider: "apple-intelligence", providerName: "Apple Intelligence",
            sourceEngine: transcript.engine, sourceHash: SummaryInput.hash(of: transcript)
        )
    }

    @Test("Saved per preset beside the transcripts; stale after a rename, a fix-up or a new transcript")
    func persistenceAndStaleness() async throws {
        let repo = FileRecordingRepository(rootURL: folder.url)
        let (id, transcript) = try await liveRecording(repo)
        try await repo.saveSummary(summary(of: transcript, at: 100))

        let loaded = try #require(try await repo.loadRecording(id: id))
        let saved = try #require(loaded.summaries[.concise])
        #expect(!saved.isStale(in: loaded))
        #expect(FileManager.default.fileExists(atPath: repo.layout.summaryURL(for: id, preset: .concise).path))

        for edited in [
            transcript.renamingSpeaker("Speaker 2", to: "Sam"),
            transcript.reassigningSegment(1, to: Transcript.meSpeakerLabel),
            transcript.mergingSpeaker("Speaker 2", into: "Speaker 1"),
            transcript.withSegments([TranscriptSegment(startMs: 0, endMs: 2_000, text: "Ship it Monday.")]),
        ] {
            try await repo.saveTranscript(edited)
            #expect(saved.isStale(in: try #require(try await repo.loadRecording(id: id))))
        }
    }

    @Test("Never saved for a recording in Trash or deleted; a purge removes summaries with the rest")
    func tombstones() async throws {
        let repo = FileRecordingRepository(rootURL: folder.url)
        let (id, transcript) = try await liveRecording(repo)
        try await repo.saveSummary(summary(of: transcript, at: 100))

        try await repo.trashRecording(id: id)
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            try await repo.saveSummary(summary(of: transcript, at: 200))
        }
        // Another device's newer summary still applies in Trash (a restore brings it back).
        #expect(try await repo.mergeRemoteSummary(summary(of: transcript, at: 300, text: "Newer.")).stored.text == "Newer.")

        try await repo.purgeToTombstone(id: id)
        #expect(try await repo.loadRecording(id: id)?.summaries.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: repo.layout.summariesDirectoryURL(for: id).path))
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            _ = try await repo.mergeRemoteSummary(summary(of: transcript, at: 400))
        }
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            try await repo.saveSummary(summary(of: transcript, at: 400))
        }
        #expect(!FileManager.default.fileExists(atPath: repo.layout.summariesDirectoryURL(for: id).path))
    }

    @Test("A fetched summary: the newer one wins, both devices agree on a tie")
    func remoteMerge() async throws {
        let repo = FileRecordingRepository(rootURL: folder.url)
        let (_, transcript) = try await liveRecording(repo)
        try await repo.saveSummary(summary(of: transcript, at: 200, text: "Local."))

        let older = try await repo.mergeRemoteSummary(summary(of: transcript, at: 100, text: "Older."))
        #expect(older.stored.text == "Local." && older.needsUpload)
        let newer = try await repo.mergeRemoteSummary(summary(of: transcript, at: 300, text: "Newer."))
        #expect(newer.stored.text == "Newer." && !newer.needsUpload)
        let same = try await repo.mergeRemoteSummary(summary(of: transcript, at: 300, text: "Newer."))
        #expect(!same.needsUpload)
        let tie = try await repo.mergeRemoteSummary(summary(of: transcript, at: 300, text: "Other."))
        #expect(tie.stored.text == "Other.") // "Other." sorts after "Newer." on every device
    }
}

@Suite("Summary map-reduce")
struct SummaryMapReduceTests {
    private actor Calls {
        var all: [(system: String, user: String)] = []
        func add(_ system: String, _ user: String) { all.append((system, user)) }
    }

    private func transcript(turns: Int, wordsPerTurn: Int) -> Transcript {
        Transcript(
            recordingId: UUID(), engine: "parakeet", localeIdentifier: "en_US", completedAt: Date(),
            segments: (0..<turns).map { turn in
                TranscriptSegment(
                    startMs: turn * 10_000, endMs: turn * 10_000 + 9_000,
                    text: (0..<wordsPerTurn).map { "word\($0)" }.joined(separator: " "),
                    speaker: turn.isMultiple(of: 2) ? "Speaker 1" : "Speaker 2"
                )
            }
        )
    }

    @Test("Speaker-labelled turns are chunked whole under the token budget")
    func chunking() {
        let lines = SummaryInput.lines(of: transcript(turns: 40, wordsPerTurn: 100))
        #expect(lines.count == 40)
        #expect(lines[1].hasPrefix("[00:10] Speaker 2: word0"))
        let chunks = SummaryChunker.chunks(lines, tokenBudget: 2_500)
        #expect(chunks.count > 1)
        #expect(chunks.allSatisfy { SummaryChunker.estimatedTokens($0) <= 2_500 })
        #expect(chunks.joined(separator: "\n") == lines.joined(separator: "\n"))

        // A single turn longer than the budget is split at words.
        let long = SummaryChunker.chunks([String(repeating: "abcdef ", count: 3_000)], tokenBudget: 1_000)
        #expect(long.count > 1 && long.allSatisfy { SummaryChunker.estimatedTokens($0) <= 1_000 })
    }

    @Test("Short transcripts take one request; long ones get notes per part, then one summary of the notes")
    func mapReduce() async throws {
        let calls = Calls()
        let generator = SummaryGenerator(chunkTokenBudget: 2_500) { system, user, _ in
            await calls.add(system, user)
            return "- note"
        }
        _ = try await generator.summarize(transcript(turns: 3, wordsPerTurn: 10), preset: .actionItems)
        var all = await calls.all
        #expect(all.count == 1)
        #expect(all[0].system.contains("checklist") && all[0].user.hasPrefix("Transcript:\n[00:00] Speaker 1:"))

        let long = transcript(turns: 40, wordsPerTurn: 100)
        let parts = SummaryChunker.chunks(SummaryInput.lines(of: long), tokenBudget: 2_500).count
        let text = try await generator.summarize(long, preset: .detailed)
        all = await calls.all
        #expect(text == "- note")
        #expect(all.count == 1 + parts + 1)
        #expect(all[1].system.contains("part 1 of \(parts)"))
        #expect(all.last?.system.contains("## Overview") == true && all.last?.user.hasPrefix("Notes:\n- note") == true)

        let empty = Transcript(recordingId: UUID(), engine: "parakeet", localeIdentifier: "en_US", completedAt: Date(), segments: [])
        await #expect(throws: SummaryError.emptyTranscript) { try await generator.summarize(empty, preset: .concise) }
    }

    @Test("A local server's reply cut off at its token limit is an error, not a summary")
    func localTruncation() async throws {
        func reply(_ finish: String) -> CloudTextClient.DataLoader {
            { request in
                let body = #"{"choices":[{"message":{"content":"- Ship Friday"},"finish_reason":"\#(finish)"}]}"#
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let config = DictationCloudCleanupConfig()
        let text = try await LocalLLMText.reply(system: "s", user: "u", maxTokens: 10, config: config, timeout: 5, loader: reply("stop"))
        #expect(text == "- Ship Friday")
        await #expect(throws: CloudTextError.truncated("length")) {
            try await LocalLLMText.reply(system: "s", user: "u", maxTokens: 10, config: config, timeout: 5, loader: reply("length"))
        }
    }
}
