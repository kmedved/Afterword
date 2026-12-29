import Foundation
import Testing
@testable import AfterwordCore

@Suite("Library search inside transcripts: the segment, its moment, and moving between matches")
struct TranscriptSearchTests {
    private static let id = UUID()

    private static func transcript(_ engine: String, _ lines: [String], completedAt: TimeInterval = 0) -> Transcript {
        Transcript(
            recordingId: id, engine: engine, localeIdentifier: "en_US", completedAt: Date(timeIntervalSince1970: completedAt),
            segments: lines.enumerated().map { TranscriptSegment(startMs: $0.offset * 5_000, endMs: ($0.offset + 1) * 5_000, text: $0.element) }
        )
    }

    /// Saved and read back, the way the app gets its recordings.
    private static func recording(_ transcripts: Transcript...) async throws -> StoredRecording {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TranscriptSearch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = FileRecordingRepository(rootURL: root)
        try await repository.saveManifestOnly(RecordingManifest(
            id: id, createdAt: Date(timeIntervalSince1970: 0), sourceDevice: .mac, audioFilename: "audio.aac", durationMs: 60_000,
            audioByteCount: 1, audioSHA256: String(repeating: "a", count: 64)
        ))
        for transcript in transcripts { _ = try await repository.saveTranscript(transcript) }
        return try #require(try await repository.loadRecording(id: id))
    }

    @Test("Only free text is looked for in transcripts", arguments: ["", "   ", "tag:work", "source:jpr is:testing"])
    func nothingToLookFor(query: String) {
        #expect(TranscriptSearch(query: query) == nil)
    }

    @Test("A match is the first segment with the words, whatever their case or accents' encoding, and its moment")
    func firstSegment() async throws {
        let recording = try await Self.recording(Self.transcript("whisper", ["Hello there", "The Quarterly BUDGET at the cafe\u{301}", "budget again"]))
        let match = try #require(TranscriptSearch(query: "tag:work quarterly budget")?.firstMatch(in: recording))
        #expect(match.engine == "whisper")
        #expect(match.segment.index == 1)
        #expect(match.segment.startMs == 5_000)
        #expect(TranscriptSearch(query: "Café")?.firstMatch(in: recording)?.segment.index == 1)
        #expect(TranscriptSearch(query: "offsite")?.firstMatch(in: recording) == nil)
    }

    @Test("Another engine's transcript is used only when the one shown by default lacks the words")
    func otherEngine() async throws {
        let recording = try await Self.recording(
            Self.transcript("apple-speech", ["Meet Conor", "about the budget"], completedAt: 1),
            Self.transcript("whisper", ["Meet Konnor about the budget"], completedAt: 2)
        )
        func engine(_ query: String, preferred: String) -> String? {
            TranscriptSearch(query: query)?.firstMatch(in: recording, preferredEngineID: preferred)?.engine
        }
        #expect(engine("budget", preferred: "apple-speech") == "apple-speech")
        #expect(engine("budget", preferred: "whisper") == "whisper")
        #expect(engine("konnor", preferred: "apple-speech") == "whisper")
        #expect(engine("conor", preferred: "whisper") == "apple-speech")
    }

    @Test("What the library list finds in a transcript, a segment search finds too")
    func agreesWithTheList() async throws {
        let recording = try await Self.recording(Self.transcript("whisper", ["Straße in München", "МОСКВА встреча", "会议 记录 10:30"]))
        for query in ["strasse", "straße", "MÜNCHEN", "москва", "会议", "10:30", "zz"] {
            let found = TranscriptSearch(query: query)?.firstMatch(in: recording) != nil
            #expect(found == recording.contentContains(SearchText(query)), "\(query)")
        }
    }

    @Test("Moving goes through every match in order and round at the ends")
    func moving() throws {
        let transcript = Self.transcript("whisper", ["budget", "other", "Budget, budget", "none", "the budget"])
        let search = try #require(TranscriptSearch(query: "budget"))
        var matches = try #require(TranscriptMatches(search, in: transcript))
        #expect(matches.segments.map(\.index) == [0, 2, 4])
        #expect(matches.current.index == 0)
        matches.move(by: 1)
        #expect(matches.current.startMs == 10_000)
        matches.move(by: 1)
        matches.move(by: 1)
        #expect(matches.current.index == 0)
        matches.move(by: -1)
        #expect(matches.current.index == 4)
        let absent = try #require(TranscriptSearch(query: "offsite"))
        #expect(TranscriptMatches(absent, in: transcript) == nil)
    }

    @Test("Typing on stays at the same match while it still fits, else starts at the first")
    func keepingPlace() throws {
        let transcript = Self.transcript("whisper", ["plan", "planning", "a plan", "planned"])
        func matches(_ query: String) throws -> TranscriptMatches {
            let search = try #require(TranscriptSearch(query: query))
            return try #require(TranscriptMatches(search, in: transcript))
        }
        var plan = try matches("plan")
        plan.move(by: 1)
        let planning = try matches("plann").keepingPlace(of: plan)
        #expect(planning.current.index == 1)
        #expect(planning.segments.map(\.index) == [1, 3])
        #expect(try matches("planned").keepingPlace(of: planning).current.index == 3)
        #expect(try matches("a plan").keepingPlace(of: nil).current.index == 2)
    }

    @Test("Ranges cover every occurrence; an excerpt starts early for a match near the start and close to one further in")
    func rangesAndExcerpt() throws {
        let search = try #require(TranscriptSearch(query: "budget"))
        let line = "Budget? The budget."
        #expect(search.ranges(in: line).map { String(line[$0]) } == ["Budget", "budget"])
        #expect(search.ranges(in: "nothing here").isEmpty)

        let near = TranscriptSegment(startMs: 0, endMs: 1, text: "\nThe budget\nreview ")
        #expect(search.excerpt(of: near) == "The budget review")
        let far = TranscriptSegment(startMs: 0, endMs: 1, text: String(repeating: "word ", count: 100) + "then the budget went up")
        #expect(search.excerpt(of: far, before: 12) == "…then the budget went up")
        #expect(search.excerpt(of: far, before: 12, limit: 15) == "…then the budget")
    }
}
