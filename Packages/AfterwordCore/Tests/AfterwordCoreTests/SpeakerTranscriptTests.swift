import Foundation
import Testing
import AfterwordCore

@Suite("Speaker Labels and Transcript Exports")
struct SpeakerTranscriptTests {
    private func makeTranscript() -> Transcript {
        Transcript(
            recordingId: UUID(),
            engine: "parakeet",
            model: "parakeet-tdt-v3",
            localeIdentifier: "en_US",
            completedAt: Date(timeIntervalSince1970: 1_796_060_000),
            segments: [
                TranscriptSegment(startMs: 1_000, endMs: 4_000, text: "Welcome aboard.", speaker: "Speaker 2"),
                TranscriptSegment(startMs: 5_000, endMs: 8_000, text: "Glad to be here.", speaker: "Speaker 1"),
                TranscriptSegment(startMs: 9_000, endMs: 12_000, text: "First item.", speaker: " Speaker 2 "),
                TranscriptSegment(startMs: 13_000, endMs: 15_000, text: "Background note.")
            ]
        )
    }

    @Test("Renames advance the persisted timestamp for successive edits within the same millisecond")
    func speakerRenameAdvancesTimestamp() throws {
        let original = makeTranscript()
        let first = original.renamingSpeaker(" Speaker 2 ", to: " Morgan ", updatedAt: original.completedAt)
        let second = first.renamingSpeaker("Speaker 1", to: "Alex", updatedAt: original.completedAt.addingTimeInterval(0.0005))
        #expect(first.completedAt == original.completedAt.addingTimeInterval(0.001))
        #expect(second.completedAt == first.completedAt.addingTimeInterval(0.001))
        #expect(second.segments == original.segments)
        #expect(second.speakerNames == ["Speaker 2": "Morgan", "Speaker 1": "Alex"])

        let encoder = AfterwordJSONCoding.makeEncoder()
        let decoder = AfterwordJSONCoding.makeDecoder()
        let storedFirst = try decoder.decode(Transcript.self, from: encoder.encode(first))
        let storedSecond = try decoder.decode(Transcript.self, from: encoder.encode(second))
        #expect(storedFirst.completedAt > original.completedAt)
        #expect(storedSecond.completedAt > storedFirst.completedAt)

        let later = second.completedAt.addingTimeInterval(5)
        #expect(second.renamingSpeaker("Speaker 2", to: "Casey", updatedAt: later).completedAt == later)
    }

    @Test("Empty, nil, and raw speaker names reset custom names", arguments: [nil, "", "  ", "Speaker 2"] as [String?])
    func speakerRenameReset(resetName: String?) {
        let original = makeTranscript()
        let renamed = original.renamingSpeaker("Speaker 2", to: "Morgan", updatedAt: original.completedAt)
        let reset = renamed.renamingSpeaker("Speaker 2", to: resetName, updatedAt: renamed.completedAt)

        #expect(reset.speakerNames == nil)
        #expect(reset.displaySpeakerName(for: " Speaker 2 ") == "Speaker 2")
        #expect(reset.segments == original.segments)
        #expect(reset.completedAt > renamed.completedAt)
    }

    @Test("Speaker ordering and search retain the raw identity after a rename")
    func speakerOrderAndSearch() {
        let original = makeTranscript()
        let named = original.renamingSpeaker("Speaker 2", to: "Morgan", updatedAt: original.completedAt)
        #expect(original.orderedSpeakers == ["Speaker 2", "Speaker 1"])
        #expect(named.orderedSpeakers == original.orderedSpeakers)
        let text = SearchText([named])
        #expect(text.contains(SearchText("morgan")))
        #expect(text.contains(SearchText("SPEAKER 2")))
        #expect(!text.contains(SearchText("Casey")))
    }

    @Test("An excerpt is the start of the plain text on one line")
    func excerpt() {
        let transcript = makeTranscript()
        let line = transcript.plainText.replacingOccurrences(of: "\n", with: " ")
        for limit in [0, 5, line.count, 500] { #expect(transcript.excerpt(limit) == String(line.prefix(limit))) }
    }

    @Test("Version 1 transcript JSON decodes without a speaker name map")
    func legacyTranscriptDecoding() throws {
        let json = """
        {
          "schemaVersion": 1,
          "recordingId": "B834F2DA-D975-4D8F-9770-DC621717B674",
          "engine": "apple-speech",
          "localeIdentifier": "en_US",
          "completedAt": "2026-12-01T12:00:00Z",
          "segments": [
            { "index": 0, "startMs": 1000, "endMs": 2000, "text": "Hello.", "speaker": "Speaker 1" }
          ]
        }
        """
        let decoded = try AfterwordJSONCoding.makeDecoder().decode(Transcript.self, from: Data(json.utf8))
        #expect(decoded.schemaVersion == 1)
        #expect(decoded.speakerNames == nil)
        #expect(decoded.orderedSpeakers == ["Speaker 1"])
        #expect(decoded.displaySpeakerName(for: "Speaker 1") == "Speaker 1")
    }

    @Test("Markdown includes recording metadata and timestamps with and without speaker labels")
    func markdownExport() {
        let original = makeTranscript()
        let named = original.renamingSpeaker("Speaker 2", to: "Morgan", updatedAt: original.completedAt)
        let recorded = original.completedAt.addingTimeInterval(-300)
        let dateLabel = recorded.formatted(date: .abbreviated, time: .shortened)
        let markdown = named.markdownText(
            title: "  Project Notes ", createdAt: recorded, deviceName: "iPhone", engineDisplayName: "Parakeet"
        )

        #expect(markdown.hasPrefix("# Project Notes\n\n"))
        #expect(markdown.contains("- **Recorded:** \(dateLabel) · iPhone\n"))
        #expect(markdown.contains("- **Engine:** Parakeet (`parakeet-tdt-v3`) · `en_US`\n"))
        #expect(markdown.contains("- **Speakers:** Morgan, Speaker 1\n"))
        #expect(markdown.contains("- **`00:01`** **Morgan:** Welcome aboard.\n"))
        #expect(markdown.contains("- **`00:05`** **Speaker 1:** Glad to be here.\n"))
        #expect(markdown.contains("- **`00:13`** Background note.\n"))
    }

    @Test("Structured JSON round-trips metadata and resolves names while preserving speaker IDs")
    func structuredJSONExport() throws {
        let original = makeTranscript()
        let named = original.renamingSpeaker("Speaker 2", to: "Morgan", updatedAt: original.completedAt.addingTimeInterval(1))
        let recorded = original.completedAt.addingTimeInterval(-300)
        let json = try named.exportedJSON(
            title: "Project Notes", createdAt: recorded, deviceName: "Mac", engineDisplayName: "Parakeet"
        )
        let document = try AfterwordJSONCoding.makeDecoder().decode(
            Transcript.ExportedJSONDocument.self, from: Data(json.utf8)
        )
        #expect(document.schemaVersion == 2)
        #expect(document.recordingId == named.recordingId)
        #expect(document.title == "Project Notes")
        #expect(document.recordedAt == recorded)
        #expect(document.sourceDevice == "Mac")
        #expect(document.engine == named.engine)
        #expect(document.engineDisplayName == "Parakeet")
        #expect(document.model == named.model)
        #expect(document.localeIdentifier == named.localeIdentifier)
        #expect(document.completedAt == named.completedAt)
        #expect(document.plainText == named.plainText)
        #expect(document.speakers == ["Speaker 2": "Morgan", "Speaker 1": "Speaker 1"])
        #expect(document.segments.map(\.speakerId) == ["Speaker 2", "Speaker 1", "Speaker 2", nil])
        #expect(document.segments.map(\.speaker) == ["Morgan", "Speaker 1", "Morgan", nil])
        let first = try #require(document.segments.first)
        #expect(first.index == 0)
        #expect(first.startMs == 1_000)
        #expect(first.endMs == 4_000)
        #expect(first.timestamp == "00:01")
        #expect(first.text == "Welcome aboard.")
    }

    @Test("Unsorted turns get stable numbers by first appearance and discard invalid turns")
    func normalizeSpeakerTurns() {
        let turns = [
            DiarizedTurn(speakerId: "voice-z", startMs: 1_400, endMs: 1_800),
            DiarizedTurn(speakerId: "voice-a", startMs: 600, endMs: 1_000),
            DiarizedTurn(speakerId: "voice-z", startMs: 100, endMs: 500),
            DiarizedTurn(speakerId: " ", startMs: 0, endMs: 100),
            DiarizedTurn(speakerId: "empty", startMs: 50, endMs: 50)
        ]
        let expected = [
            DiarizedTurn(speakerId: "Speaker 1", startMs: 100, endMs: 500),
            DiarizedTurn(speakerId: "Speaker 2", startMs: 600, endMs: 1_000),
            DiarizedTurn(speakerId: "Speaker 1", startMs: 1_400, endMs: 1_800)
        ]
        #expect(SpeakerAlignment.normalizeTurns(turns) == expected)
        #expect(SpeakerAlignment.normalizeTurns(Array(turns.reversed())) == expected)
        #expect(SpeakerAlignment.normalizeTurns([]).isEmpty)
    }

    @Test("Segment alignment favors greater overlap and only fills nearby gaps")
    func alignSegments() {
        let turns = [
            DiarizedTurn(speakerId: "voice-z", startMs: 0, endMs: 900),
            DiarizedTurn(speakerId: "voice-a", startMs: 600, endMs: 1_800)
        ]
        let segments = [
            TranscriptSegment(startMs: 700, endMs: 1_200, text: "Longer overlap."),
            TranscriptSegment(startMs: 1_800, endMs: 1_840, text: "At the tolerance."),
            TranscriptSegment(startMs: 1_801, endMs: 1_841, text: "Beyond the tolerance.")
        ]
        let aligned = SpeakerAlignment.assignSpeakers(to: segments, turns: turns, nearestToleranceMs: 20)
        #expect(aligned.map(\.speaker) == ["Speaker 2", "Speaker 2", nil])
        #expect(aligned.map(\.index) == [0, 1, 2])
        #expect(aligned.map(\.text) == segments.map(\.text))
        #expect(SpeakerAlignment.assignSpeakers(to: segments, turns: []) == segments)
    }

    @Test("Aligned words split at speaker changes when grouped into transcript segments")
    func alignWordsBeforeGrouping() {
        let words = [
            TimedTextPiece(startMs: 100, endMs: 300, text: "Hello"),
            TimedTextPiece(startMs: 350, endMs: 500, text: "there."),
            TimedTextPiece(startMs: 700, endMs: 1_000, text: "Hi.")
        ]
        let turns = [
            DiarizedTurn(speakerId: "voice-a", startMs: 600, endMs: 1_200),
            DiarizedTurn(speakerId: "voice-z", startMs: 0, endMs: 900)
        ]
        let aligned = SpeakerAlignment.assignSpeakers(to: words, turns: turns)
        #expect(aligned.map(\.speaker) == ["Speaker 1", "Speaker 1", "Speaker 2"])
        #expect(SpeakerAlignment.assignSpeakers(to: words, turns: []) == words)
        #expect(TranscriptSegmentBuilder.buildSegments(from: aligned) == [
            TranscriptSegment(index: 0, startMs: 100, endMs: 500, text: "Hello there.", speaker: "Speaker 1"),
            TranscriptSegment(index: 1, startMs: 700, endMs: 1_000, text: "Hi.", speaker: "Speaker 2")
        ])
    }
}
