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

    @Test("Custom prompt executes directly on short transcripts and map-reduces long transcripts")
    func customPromptMapReduce() async throws {
        let calls = Calls()
        let generator = SummaryGenerator(chunkTokenBudget: 2_500) { system, user, _ in
            await calls.add(system, user)
            return "- Q3 budget is $42k (Alex)"
        }

        let short = transcript(turns: 3, wordsPerTurn: 10)
        let answer = try await generator.ask(short, prompt: "  What budget numbers were mentioned?  ")
        #expect(answer == "- Q3 budget is $42k (Alex)")
        var all = await calls.all
        #expect(all.count == 1)
        #expect(all[0].user.contains("User request:\nWhat budget numbers were mentioned?"))
        #expect(all[0].user.contains("Transcript:\n[00:00] Speaker 1:"))

        let long = transcript(turns: 40, wordsPerTurn: 100)
        let parts = SummaryChunker.chunks(SummaryInput.lines(of: long), tokenBudget: 2_500).count
        let longAnswer = try await generator.ask(long, prompt: "List every commitment.")
        #expect(longAnswer == "- Q3 budget is $42k (Alex)")
        all = await calls.all
        #expect(all.count == 1 + parts + 1)
        #expect(all[1].system.contains("part 1 of \(parts)"))
        #expect(all[1].user.contains("User request:\nList every commitment."))
        #expect(all.last?.user.contains("Notes:\n- Q3 budget is $42k (Alex)") == true)

        await #expect(throws: SummaryError.emptyPrompt) {
            _ = try await generator.ask(short, prompt: "   \n ")
        }
        let empty = Transcript(recordingId: UUID(), engine: "parakeet", localeIdentifier: "en_US", completedAt: Date(), segments: [])
        await #expect(throws: SummaryError.emptyTranscript) {
            _ = try await generator.ask(empty, prompt: "What happened?")
        }
    }

    @Test("Title generation uses one opening pass and sanitizes quotes, Markdown, and prefixes")
    func titleGenerationAndSanitization() async throws {
        #expect(SummaryTitle.sanitize("  Title: \"Q3 Hiring Roadmap Review.\" \nSecond line ignored ") == "Q3 Hiring Roadmap Review")
        #expect(SummaryTitle.sanitize("### **Quarterly Budget Sync:**") == "Quarterly Budget Sync")
        #expect(SummaryTitle.sanitize("“Launch Checklist for iOS”") == "Launch Checklist for iOS")
        #expect(SummaryTitle.sanitize("- `Audio Sync Architecture`") == "Audio Sync Architecture")
        #expect(SummaryTitle.sanitize("   ...  ") == nil)

        let calls = Calls()
        let generator = SummaryGenerator(chunkTokenBudget: 2_500) { system, user, _ in
            await calls.add(system, user)
            return "Title: \"Weekly Engineering Standup Notes.\""
        }
        let long = transcript(turns: 40, wordsPerTurn: 100)
        let generated = try await generator.generateTitle(long)
        #expect(generated == "Weekly Engineering Standup Notes")
        let all = await calls.all
        #expect(all.count == 1)
        #expect(all[0].user.hasPrefix("Transcript (opening):\n"))

        let blankGenerator = SummaryGenerator(chunkTokenBudget: 2_500) { _, _, _ in "   " }
        await #expect(throws: SummaryError.emptyTitle) {
            _ = try await blankGenerator.generateTitle(transcript(turns: 2, wordsPerTurn: 5))
        }
        let empty = Transcript(recordingId: UUID(), engine: "parakeet", localeIdentifier: "en_US", completedAt: Date(), segments: [])
        await #expect(throws: SummaryError.emptyTranscript) {
            _ = try await generator.generateTitle(empty)
        }
    }
}

@Suite("Auto-title gating, Markdown export, summary search, and speaker name memory")
struct LibraryPolishTests {
    private let folder = TemporaryFolder()
    private let baseTime = Date(timeIntervalSince1970: 1_796_200_000)

    private func sampleTranscript(recordingID: UUID = UUID(), text: String = "We agreed to ship the release Friday.") -> Transcript {
        Transcript(
            recordingId: recordingID,
            engine: "parakeet",
            model: "v3",
            localeIdentifier: "en_US",
            completedAt: baseTime,
            segments: [
                TranscriptSegment(startMs: 0, endMs: 2_000, text: text, speaker: "Speaker 1"),
                TranscriptSegment(startMs: 2_000, endMs: 4_000, text: "Sounds good to me.", speaker: "Speaker 2"),
            ]
        )
    }

    @Test("AutoTitlePolicy gates newly finished recordings, blocks historical/imported clips, and preserves manual titles")
    func autoTitlePolicyGating() {
        let enabledSince = baseTime
        let now = baseTime.addingTimeInterval(300)
        let freshID = UUID()
        let tx = sampleTranscript(recordingID: freshID)

        let fresh = RecordingManifest.sample(of: Data([1, 2, 3]), id: freshID, at: baseTime.addingTimeInterval(60))
        #expect(AutoTitlePolicy.shouldAutoTitle(manifest: fresh, transcript: tx, enabled: true, enabledSince: enabledSince))

        // Disabled toggle blocks auto-titling.
        #expect(!AutoTitlePolicy.shouldAutoTitle(manifest: fresh, transcript: tx, enabled: false, enabledSince: enabledSince))

        // Historical recording created before auto-title was enabled is NEVER bulk-titled.
        let historical = RecordingManifest.sample(of: Data([1, 2, 3]), id: freshID, at: enabledSince.addingTimeInterval(-1))
        #expect(!AutoTitlePolicy.shouldAutoTitle(manifest: historical, transcript: tx, enabled: true, enabledSince: enabledSince))

        // Bulk imports and single-file imports are NEVER auto-titled.
        let bulkImport = RecordingManifest(
            id: freshID, createdAt: baseTime.addingTimeInterval(60), sourceDevice: .mac,
            audioFilename: "audio.aac", durationMs: 4_000, audioByteCount: 3, audioSHA256: String(repeating: "a", count: 64),
            origin: RecordingOrigin(app: .voiceMemos, importBatchID: "batch-1", captureDevice: .iPhone)
        )
        let singleImport = RecordingManifest(
            id: freshID, createdAt: baseTime.addingTimeInterval(60), sourceDevice: .mac,
            audioFilename: "audio.aac", durationMs: 4_000, audioByteCount: 3, audioSHA256: String(repeating: "a", count: 64),
            origin: RecordingOrigin(app: .file, importedAt: now, captureDevice: .unknown)
        )
        #expect(!AutoTitlePolicy.shouldAutoTitle(manifest: bulkImport, transcript: tx, enabled: true, enabledSince: enabledSince))
        #expect(!AutoTitlePolicy.shouldAutoTitle(manifest: singleImport, transcript: tx, enabled: true, enabledSince: enabledSince))

        // Manual user titles AND explicitly cleared titles (titleModifiedAt != nil) are preserved.
        let manualTitled = fresh.withTitle("My Manual Title", modifiedAt: now)
        let manuallyCleared = manualTitled.withTitle(nil, modifiedAt: now.addingTimeInterval(5))
        #expect(!AutoTitlePolicy.shouldAutoTitle(manifest: manualTitled, transcript: tx, enabled: true, enabledSince: enabledSince))
        #expect(!AutoTitlePolicy.shouldAutoTitle(manifest: manuallyCleared, transcript: tx, enabled: true, enabledSince: enabledSince))

        // Trashed and tombstoned recordings are blocked (Invariant 4).
        let trashed = fresh.withTrashedAt(now, modifiedAt: now)
        let tombstoned = fresh.strippedTombstone(deletedAt: now)
        #expect(!AutoTitlePolicy.shouldAutoTitle(manifest: trashed, transcript: tx, enabled: true, enabledSince: enabledSince))
        #expect(!AutoTitlePolicy.shouldAutoTitle(manifest: tombstoned, transcript: tx, enabled: true, enabledSince: enabledSince))

        // Empty transcript is blocked.
        let emptyTx = Transcript(recordingId: freshID, engine: "parakeet", localeIdentifier: "en_US", completedAt: now, segments: [])
        #expect(!AutoTitlePolicy.shouldAutoTitle(manifest: fresh, transcript: emptyTx, enabled: true, enabledSince: enabledSince))
    }

    @Test("Repository setAutoTitleIfUnset preserves manual titles and enforces Invariant 4 on trash/purge")
    func repositoryAutoTitleSafety() async throws {
        let repo = FileRecordingRepository(rootURL: folder.url)
        let audio = Data(repeating: 0x33, count: 128)
        let source = folder.url.appendingPathComponent("clip.aac")
        try audio.write(to: source)

        // Untitled live recording accepts auto-title once.
        let id1 = UUID()
        let original = RecordingManifest.sample(of: audio, id: id1, at: baseTime)
        _ = try await repo.saveRecording(manifest: original, audioSourceURL: source)
        let transcript = sampleTranscript(recordingID: id1)
        #expect(try await repo.saveTranscript(transcript))
        #expect(try await !repo.saveTranscript(transcript))
        let applied = try #require(try await repo.setAutoTitleIfUnset(id: id1, title: "Sprint Planning Notes"))
        #expect(applied.title == "Sprint Planning Notes")
        #expect(try await repo.loadRecording(id: id1)?.manifest.title == "Sprint Planning Notes")

        // A concurrent rename or clear on another device wins in both directions of the sync merge.
        for userTitle in ["My Title", nil] {
            let manual = original.withTitle(userTitle, modifiedAt: baseTime.addingTimeInterval(5))
            #expect(RecordingManifest.merge(local: applied, server: manual).title == userTitle)
            #expect(RecordingManifest.merge(local: manual, server: applied).title == userTitle)
        }

        // Second auto-title attempt does not overwrite existing title.
        let skipped = try await repo.setAutoTitleIfUnset(id: id1, title: "Different Title")
        #expect(skipped == nil)
        #expect(try await repo.loadRecording(id: id1)?.manifest.title == "Sprint Planning Notes")

        // User-cleared title (title == nil, titleModifiedAt != nil) is also never overwritten.
        try await repo.updateTitle(id: id1, title: nil, modifiedAt: baseTime.addingTimeInterval(30))
        #expect(try await repo.setAutoTitleIfUnset(id: id1, title: "Should Not Apply") == nil)
        #expect(try await repo.loadRecording(id: id1)?.manifest.title == nil)

        // Trashed and tombstoned recordings refuse auto-titling.
        let id2 = UUID()
        _ = try await repo.saveRecording(manifest: .sample(of: audio, id: id2, at: baseTime), audioSourceURL: source)
        try await repo.trashRecording(id: id2, at: baseTime.addingTimeInterval(10))
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id2)) {
            _ = try await repo.setAutoTitleIfUnset(id: id2, title: "Trashed Clip")
        }
        try await repo.purgeToTombstone(id: id2, at: baseTime.addingTimeInterval(20))
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id2)) {
            _ = try await repo.setAutoTitleIfUnset(id: id2, title: "Deleted Clip")
        }
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id2)) {
            _ = try await repo.updateTitle(id: id2, title: "Stale Generated Title", requireLive: true)
        }
    }

    @Test("SummaryMarkdown formats title, date, summary, and optional speaker-fixed transcript")
    func summaryMarkdownExport() {
        let tx = sampleTranscript()
            .renamingSpeaker("Speaker 1", to: "Alex", updatedAt: baseTime.addingTimeInterval(1))
            .reassigningSegment(1, to: Transcript.meSpeakerLabel, updatedAt: baseTime.addingTimeInterval(2))

        let full = SummaryMarkdown.format(
            title: "Release Sync",
            createdAt: baseTime,
            deviceName: "Mac",
            summaryTitle: "Concise Summary",
            summaryText: "- Ship the release Friday.",
            summaryMeta: "Apple Intelligence · Parakeet",
            transcript: tx,
            engineDisplayName: "Parakeet",
            includeTranscript: true
        )
        #expect(full.contains("# Release Sync"))
        #expect(full.contains("- **Recorded:**"))
        #expect(full.contains("· Mac"))
        #expect(full.contains("- **Speakers:** Alex, Me"))
        #expect(full.contains("## Concise Summary"))
        #expect(full.contains("- Ship the release Friday."))
        #expect(full.contains("## Transcript"))
        #expect(full.contains("**Alex:** We agreed to ship the release Friday."))
        #expect(full.contains("**Me:** Sounds good to me."))

        let summaryOnly = SummaryMarkdown.format(
            title: "Release Sync",
            createdAt: baseTime,
            summaryTitle: "Action Items",
            summaryText: "- [ ] Alex: Cut the release tag",
            transcript: tx,
            includeTranscript: false
        )
        #expect(summaryOnly.contains("## Action Items"))
        #expect(!summaryOnly.contains("## Transcript"))
        #expect(!summaryOnly.contains("Sounds good to me."))
    }

    @Test("Library search indexes cached/synced summaries, matches summary-only terms in CLI, and purges cleanly")
    func summarySearchAcrossStoreAndCLI() async throws {
        let repo = FileRecordingRepository(rootURL: folder.url)
        let audio = Data(repeating: 0x44, count: 128)
        let source = folder.url.appendingPathComponent("sync.aac")
        try audio.write(to: source)

        let id = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        _ = try await repo.saveRecording(
            manifest: .sample(of: audio, id: id, at: baseTime, title: "Product Review"),
            audioSourceURL: source
        )
        let tx = sampleTranscript(recordingID: id, text: "Let's revisit the timeline next week.")
        try await repo.saveTranscript(tx)

        // Before summary exists, summary-only keyword does not match.
        let before = try #require(try await repo.loadRecording(id: id))
        #expect(!before.contentContains(SearchText("zephyr-roadmap")))

        // Save summary containing wording not present in the transcript.
        let summary = RecordingSummary(
            recordingId: id,
            preset: .concise,
            text: "Key theme: **zephyr-roadmap** milestone deferred to Q2.\n- Follow up next week.",
            generatedAt: baseTime.addingTimeInterval(60),
            provider: "apple-intelligence",
            providerName: "Apple Intelligence",
            sourceEngine: tx.engine,
            sourceHash: SummaryInput.hash(of: tx)
        )
        try await repo.saveSummary(summary)

        let after = try #require(try await repo.loadRecording(id: id))
        #expect(after.contentContains(SearchText("ZEPHYR-ROADMAP")))
        #expect(after.summariesContain(SearchText("milestone deferred")))
        #expect(!after.transcriptsContain(SearchText("zephyr-roadmap")))

        // CLI `search` finds the recording by summary text in plain and JSON output.
        let cliText = await AfterwordCLI.run(arguments: ["search", "zephyr-roadmap", "--root", folder.url.path], now: baseTime.addingTimeInterval(120))
        #expect(cliText.exitCode == 0)
        #expect(cliText.stdout.contains("Product Review"))
        #expect(cliText.stdout.contains("[summary:concise]"))
        #expect(cliText.stdout.contains("zephyr-roadmap"))

        let cliJSON = await AfterwordCLI.run(arguments: ["search", "zephyr-roadmap", "--json", "--root", folder.url.path], now: baseTime.addingTimeInterval(120))
        #expect(cliJSON.exitCode == 0)
        #expect(cliJSON.stdout.contains("\"summarySnippets\""))
        #expect(cliJSON.stdout.contains("zephyr-roadmap"))

        // Invariant 4: purging to tombstone deletes summaries and removes recording from search results.
        let summaryURL = repo.layout.summaryURL(for: id, preset: .concise)
        let cachedBytes = try Data(contentsOf: summaryURL)
        try await repo.purgeToTombstone(id: id, at: baseTime.addingTimeInterval(180))
        #expect(!FileManager.default.fileExists(atPath: summaryURL.path))
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            _ = try await repo.mergeRemoteSummary(summary)
        }
        // A tombstone must hide leftover child files even if cleanup was interrupted.
        try FileManager.default.createDirectory(at: summaryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try cachedBytes.write(to: summaryURL)
        let purged = try #require(try await repo.loadRecording(id: id))
        #expect(purged.summaries.isEmpty)
        #expect(!purged.contentContains(SearchText("zephyr-roadmap")))
        let afterPurgeCLI = await AfterwordCLI.run(arguments: ["search", "zephyr-roadmap", "--include-trash", "--root", folder.url.path], now: baseTime.addingTimeInterval(200))
        #expect(afterPurgeCLI.exitCode == 0)
        #expect(!afterPurgeCLI.stdout.contains("Product Review"))
    }

    @Test("SpeakerNameHistory remembers speakerFixups & names in recency order, excludes generic labels, persists, and ignores trashed/purged clips")
    func speakerNameHistoryPersistenceAndFiltering() async throws {
        // Generic filtering
        for generic in ["", "   ", "Speaker 1", "speaker 2", "SPEAKER_00", "Speaker-12", "Speaker3", "Speaker", "Unknown", "Unassigned"] {
            #expect(SpeakerNameMemory.isGenericSpeakerLabel(generic), "Expected generic: \(generic)")
        }
        for real in ["Me", "me", "Alex", "Dr. Maya Chen", "Speaker of the House"] {
            #expect(!SpeakerNameMemory.isGenericSpeakerLabel(real), "Expected real name: \(real)")
        }

        // Extracts from speakerNames AND speakerFixups (reassignments & merges), preserving recency order.
        let t1 = sampleTranscript()
            .renamingSpeaker("Speaker 1", to: "Alex", updatedAt: baseTime.addingTimeInterval(10))
            .reassigningSegment(1, to: "me", updatedAt: baseTime.addingTimeInterval(20))
        let t2 = sampleTranscript()
            .reassigningSegment(0, to: "Jordan", updatedAt: baseTime.addingTimeInterval(30))
            .reassigningSegment(1, to: "Speaker 2", updatedAt: baseTime.addingTimeInterval(40))
        let t3 = sampleTranscript()
            .renamingSpeaker("Speaker 1", to: "alex", updatedAt: baseTime.addingTimeInterval(5)) // older casing shouldn't beat newer

        var history = SpeakerNameHistory()
        history.record(from: t1)
        history.record(from: t2)
        history.record(from: t3)
        #expect(history.entries.map(\.name) == ["Jordan", "Me", "Alex"])

        // Prefix matches sort before substring matches, preserving recency.
        history.record("Priya", at: baseTime.addingTimeInterval(50))
        history.record("Andrea", at: baseTime.addingTimeInterval(60))
        #expect(history.suggestions(matching: "a") == ["Andrea", "Alex", "Priya", "Jordan"])
        #expect(history.suggestions(excluding: ["Andrea"]).first == "Priya")

        // Round-trip persistence to disk.
        let storeURL = folder.url.appendingPathComponent("SpeakerNameHistory.json")
        try history.save(to: storeURL)
        let reloaded = SpeakerNameHistory.load(from: storeURL)
        #expect(reloaded == history)

        // Corrupt file falls back cleanly to empty history.
        try Data("{corrupt".utf8).write(to: storeURL)
        #expect(SpeakerNameHistory.load(from: storeURL).entries.isEmpty)

        // Recording-level absorption only reads LIVE recordings (never trashed or tombstoned — Invariant 4).
        let repo = FileRecordingRepository(rootURL: folder.url)
        let audio = Data(repeating: 0x55, count: 64)
        let source = folder.url.appendingPathComponent("spk.aac")
        try audio.write(to: source)
        let liveID = UUID()
        let trashedID = UUID()
        let purgedID = UUID()
        _ = try await repo.saveRecording(manifest: .sample(of: audio, id: liveID, at: baseTime), audioSourceURL: source)
        _ = try await repo.saveRecording(manifest: .sample(of: audio, id: trashedID, at: baseTime), audioSourceURL: source)
        _ = try await repo.saveRecording(manifest: .sample(of: audio, id: purgedID, at: baseTime), audioSourceURL: source)
        try await repo.saveTranscript(sampleTranscript(recordingID: liveID).reassigningSegment(0, to: "Taylor", updatedAt: baseTime.addingTimeInterval(100)))
        try await repo.saveTranscript(sampleTranscript(recordingID: trashedID).reassigningSegment(0, to: "TrashedPerson", updatedAt: baseTime.addingTimeInterval(110)))
        try await repo.saveTranscript(sampleTranscript(recordingID: purgedID).reassigningSegment(0, to: "PurgedPerson", updatedAt: baseTime.addingTimeInterval(120)))
        try await repo.trashRecording(id: trashedID, at: baseTime.addingTimeInterval(130))
        try await repo.purgeToTombstone(id: purgedID, at: baseTime.addingTimeInterval(140))

        let all = try await repo.listRecordings(includeTrashed: true, includeTombstones: true)
        var liveOnlyHistory = SpeakerNameHistory()
        liveOnlyHistory.record(from: all)
        #expect(liveOnlyHistory.entries.map(\.name) == ["Taylor"])
        #expect(liveOnlyHistory.suggestions() == ["Taylor", "Me"])
    }
}
