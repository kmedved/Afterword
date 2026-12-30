import Foundation
import Testing
@testable import AfterwordCore

/// A unit vector whose cosine with `axis(0)`, the owner here, is `similarity`. `other` keeps voices apart.
private func voice(_ similarity: Double, other: Int = 1) -> [Float] {
    var vector = [Float](repeating: 0, count: OwnerVoiceprint.dimension)
    vector[0] = Float(similarity)
    vector[other] = Float((1 - similarity * similarity).squareRoot())
    return vector
}

@Suite("The owner's voiceprint: who is Me among a recording's speakers (CBT-199)")
struct OwnerVoiceprintTests {
    private let owner = OwnerVoiceprint(clips: Array(repeating: voice(1), count: 5))!

    private func speakers(_ similarities: [Double], turns: Int = 5) -> [SpeakerVoice] {
        similarities.enumerated().map { SpeakerVoice(speakerId: "Speaker \($0 + 1)", embedding: voice($1, other: $0 + 1), turnCount: turns) }
    }

    @Test("The best match is Me from a similarity of 0.45 up", arguments: [(0.451, true), (0.449, false), (0.9, true), (-0.5, false)])
    func threshold(similarity: Double, isMe: Bool) {
        #expect(owner.owner(among: speakers([0.1, similarity])) == (isMe ? "Speaker 2" : nil))
    }

    @Test("Among several speakers the best has to lead the next by 0.10", arguments: [(0.55, 0.449, true), (0.55, 0.451, false), (0.8, 0.75, false)])
    func margin(best: Double, next: Double, isMe: Bool) {
        #expect(owner.owner(among: speakers([best, next, -0.2])) == (isMe ? "Speaker 1" : nil))
    }

    @Test("The owner has to be heard in three turns, and the next best never takes their place")
    func turns() {
        let other = SpeakerVoice(speakerId: "Speaker 2", embedding: voice(0.5, other: 2), turnCount: 40)
        func me(_ turns: Int) -> SpeakerVoice { SpeakerVoice(speakerId: "Speaker 1", embedding: voice(0.7), turnCount: turns) }
        #expect(owner.owner(among: [me(3), other]) == "Speaker 1")
        #expect(owner.owner(among: [me(2), other]) == nil)
        // A speaker with few turns still counts as the next best.
        let brief = SpeakerVoice(speakerId: "Speaker 3", embedding: voice(0.65, other: 3), turnCount: 1)
        #expect(owner.owner(among: [me(9), brief]) == nil)
    }

    @Test("A recording of one person needs no margin; one the owner only listens in on has no Me")
    func oneSpeakerAndNone() {
        #expect(owner.owner(among: speakers([0.46], turns: 3)) == "Speaker 1")
        #expect(owner.owner(among: speakers([0.46], turns: 2)) == nil)
        #expect(owner.owner(among: speakers([0.40])) == nil)
        #expect(owner.owner(among: speakers([0.305, 0.1, 0.02], turns: 50)) == nil)
        #expect(owner.owner(among: []) == nil)
    }

    @Test("A speaker without a usable embedding leaves the recording to the user, since the margin is unknown")
    func unusableEmbedding() {
        for bad in [[], [Float](repeating: 0, count: 256), [Float](repeating: .nan, count: 256), [1, 2, 3]] {
            #expect(owner.owner(among: speakers([0.9]) + [SpeakerVoice(speakerId: "Speaker 2", embedding: bad, turnCount: 1)]) == nil)
        }
    }

    @Test("Loudness doesn't matter: embeddings are compared at length 1")
    func normalizes() throws {
        let similarity = try #require(owner.similarity(to: voice(0.6).map { $0 * 37 }))
        #expect(abs(similarity - 0.6) < 1e-5)
        #expect(abs(owner.embedding.reduce(0) { $0 + $1 * $1 } - 1) < 1e-5)
    }

    @Test("Someone else's clips are left out when the voice is learned, and too few or too mixed clips teach nothing")
    func learning() throws {
        let mine = (1...8).map { voice(0.9, other: $0) }
        let strangers = (100...102).map { voice(-0.1, other: $0) }
        let learned = try #require(OwnerVoiceprint(clips: mine + strangers))
        #expect(learned.clipCount == 8)
        #expect(try #require(learned.similarity(to: voice(1))) > 0.95)
        #expect(OwnerVoiceprint(clips: Array(mine.prefix(4))) == nil)
        #expect(OwnerVoiceprint(clips: (1...20).map { voice(0, other: $0) }) == nil)
        #expect(OwnerVoiceprint(clips: []) == nil)
    }

    @Test("It is saved for its owner only and out of backups, and a damaged file is none")
    func file() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("OwnerVoiceprint.json")
        let voiceprint = try #require(OwnerVoiceprint(clips: Array(repeating: voice(0.8), count: 6), learnedAt: Date(timeIntervalSince1970: 1_767_000_000)))
        try voiceprint.save(to: url)
        #expect(OwnerVoiceprint.load(from: url) == voiceprint)
        #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        try Data("{}".utf8).write(to: url)
        #expect(OwnerVoiceprint.load(from: url) == nil)
    }

    @Test("A speaker's voice gets the label their segments get")
    func voicesFollowLabels() {
        let turns = [
            DiarizedTurn(speakerId: "S2", startMs: 0, endMs: 900), DiarizedTurn(speakerId: "S1", startMs: 1_000, endMs: 1_900),
            DiarizedTurn(speakerId: "S2", startMs: 2_000, endMs: 2_900), DiarizedTurn(speakerId: "S9", startMs: 3_000, endMs: 3_900),
        ]
        #expect(SpeakerAlignment.normalizeTurns(turns).map(\.speakerId) == ["Speaker 1", "Speaker 2", "Speaker 1", "Speaker 3"])
        #expect(SpeakerAlignment.voices(of: turns, embeddings: ["S1": [1], "S2": [2]]) == [
            SpeakerVoice(speakerId: "Speaker 1", embedding: [2], turnCount: 2),
            SpeakerVoice(speakerId: "Speaker 2", embedding: [1], turnCount: 1),
            SpeakerVoice(speakerId: "Speaker 3", embedding: [], turnCount: 1),
        ])
    }
}

@Suite("Calling a speaker Me by voice (CBT-199)")
struct AutomaticMeTests {
    private let completed = Date(timeIntervalSince1970: 1_767_000_000)

    private func transcript(speakers: [String?] = ["Speaker 1", "Speaker 2", "Speaker 1"], layout: RecordingAudioLayout? = nil) -> Transcript {
        Transcript(
            recordingId: UUID(uuidString: "B834F2DA-D975-4D8F-9770-DC621717B674")!, engine: "cohere", localeIdentifier: "en_US",
            completedAt: completed,
            segments: speakers.enumerated().map {
                TranscriptSegment(startMs: $0 * 5_000, endMs: $0 * 5_000 + 4_000, text: "Line \($0).", speaker: $1)
            },
            audioLayout: layout
        )
    }

    @Test("It is an ordinary name over the raw label, which can be changed and reset")
    func namesTheSpeaker() {
        let tagged = transcript().taggingMe("Speaker 1")
        #expect(tagged.displaySpeakerName(for: "Speaker 1") == "Me")
        #expect(tagged.isAutomaticName(of: "Speaker 1") && !tagged.hasEditedSpeakers)
        #expect(tagged.segments == transcript().segments && tagged.completedAt == completed)
        #expect(tagged.timestampedText.contains("Me: Line 0."))

        let renamed = tagged.renamingSpeaker("Speaker 1", to: "Alex")
        #expect(renamed.displaySpeakerName(for: "Speaker 1") == "Alex" && renamed.hasEditedSpeakers)
        let reset = tagged.renamingSpeaker("Speaker 1", to: nil)
        #expect(reset.displaySpeakerName(for: "Speaker 1") == "Speaker 1")
        // Corrected once, it isn't called Me again.
        for corrected in [renamed, reset] { #expect(corrected.taggingMe("Speaker 1") == corrected) }
        #expect(transcript().taggingMe(nil) == transcript())
        #expect(transcript().taggingMe("Speaker 7") == transcript())
    }

    @Test("A call's Me is its left channel, whatever the voiceprint says")
    func callsAreLeftAlone() {
        let call = transcript(speakers: ["Me", "Speaker 1", "Speaker 2"], layout: .stereoMeOthers)
        #expect(call.taggingMe("Speaker 1") == call)
        #expect(call.taggingMe("Me") == call)
    }

    @Test("What the user said about the speakers is never overwritten")
    func userEditsStay() {
        let named = transcript().renamingSpeaker("Speaker 1", to: "Alex")
        #expect(named.taggingMe("Speaker 1") == named)
        // Someone else can still be Me, unless the user has said who is.
        #expect(named.taggingMe("Speaker 2").speakerNames == ["Speaker 1": "Alex", "Speaker 2": "Me"])
        for me in ["Me", "me"] {
            let chosen = transcript().renamingSpeaker("Speaker 2", to: me)
            #expect(chosen.taggingMe("Speaker 1") == chosen)
        }
        for fixed in [transcript().reassigningSegment(1, to: "Me"), transcript().mergingSpeaker("Speaker 2", into: "Speaker 1")] {
            #expect(fixed.hasEditedSpeakers && fixed.taggingMe("Speaker 1") == fixed)
        }
    }

    @Test("In a sync merge a user's name or reset wins over the automatic Me, whichever was saved later")
    func mergesBehindEdits() throws {
        let renamed = transcript().renamingSpeaker("Speaker 1", to: "Alex", updatedAt: completed.addingTimeInterval(10))
        let reset = transcript().renamingSpeaker("Speaker 1", to: nil, updatedAt: completed.addingTimeInterval(10))
        // Identified again a day later, on a device that hadn't heard of the edit.
        let base = transcript()
        let tagged = base.withSegments(base.segments, updatedAt: completed.addingTimeInterval(86_400)).taggingMe("Speaker 1")
        for (edited, name) in [(renamed, "Alex"), (reset, "Speaker 1")] {
            #expect(tagged.mergingSpeakerNames(from: edited).displaySpeakerName(for: "Speaker 1") == name)
            #expect(edited.mergingSpeakerNames(from: tagged).displaySpeakerName(for: "Speaker 1") == name)
        }
        // A copy nobody touched gets it, and it survives the trip through JSON.
        #expect(transcript().mergingSpeakerNames(from: tagged).displaySpeakerName(for: "Speaker 1") == "Me")
        let decoded = try AfterwordJSONCoding.makeDecoder().decode(Transcript.self, from: AfterwordJSONCoding.makeEncoder().encode(tagged))
        #expect(decoded.isAutomaticName(of: "Speaker 1"))

        // Re-identifying the same timeline without a match drops the automatic Me and sync never resurrects it.
        let reidentified = tagged.withSegments(tagged.segments, updatedAt: tagged.completedAt.addingTimeInterval(60))
        #expect(reidentified.mergingSpeakerNames(from: tagged).displaySpeakerName(for: "Speaker 1") == "Speaker 1")
        #expect(tagged.mergingSpeakerNames(from: reidentified).displaySpeakerName(for: "Speaker 1") == "Speaker 1")

        // Legacy user speaker names (without timestamps) beat an automatic Me in both directions.
        let legacy = Transcript(
            recordingId: base.recordingId,
            engine: base.engine,
            model: base.model,
            localeIdentifier: base.localeIdentifier,
            completedAt: completed,
            segments: base.segments,
            speakerNames: ["Speaker 1": "Alex"]
        )
        #expect(legacy.mergingSpeakerNames(from: tagged).displaySpeakerName(for: "Speaker 1") == "Alex")
        #expect(tagged.mergingSpeakerNames(from: legacy).displaySpeakerName(for: "Speaker 1") == "Alex")

        // Naming another speaker Me clears any automatic Me locally and across sync so two speakers never become Me.
        let localMe = tagged.renamingSpeaker("Speaker 2", to: "Me", updatedAt: tagged.completedAt.addingTimeInterval(10))
        #expect(localMe.displaySpeakerName(for: "Speaker 1") == "Speaker 1")
        #expect(localMe.displaySpeakerName(for: "Speaker 2") == "Me")
        let remoteMe = transcript().renamingSpeaker("Speaker 2", to: "Me", updatedAt: completed.addingTimeInterval(10))
        for combined in [tagged.mergingSpeakerNames(from: remoteMe), remoteMe.mergingSpeakerNames(from: tagged)] {
            #expect(combined.displaySpeakerName(for: "Speaker 1") == "Speaker 1")
            #expect(combined.displaySpeakerName(for: "Speaker 2") == "Me")
        }
    }

    @Test("Identifying the speakers again drops the automatic Me and keeps the user's names")
    func identifiedAgain() {
        let tagged = transcript().renamingSpeaker("Speaker 2", to: "Alex").taggingMe("Speaker 1")
        let again = tagged.withSegments(transcript(speakers: ["Speaker 2", "Speaker 1", "Speaker 2"]).segments)
        #expect(again.speakerNames == ["Speaker 2": "Alex"])
        #expect(!again.isAutomaticName(of: "Speaker 1"))
    }

    @Test("The owner is known from a call's left channel and from what the user named Me, never from the voiceprint")
    func knownOwner() {
        #expect(transcript().knownOwnerSegments.isEmpty)
        #expect(transcript().taggingMe("Speaker 1").knownOwnerSegments.isEmpty)
        #expect(transcript().renamingSpeaker("Speaker 1", to: "Me").knownOwnerSegments.map(\.index) == [0, 2])
        #expect(transcript().reassigningSegment(1, to: "Me").knownOwnerSegments.map(\.index) == [1])
        let call = transcript(speakers: ["Me", "Others", "Me"], layout: .stereoMeOthers)
        #expect(call.reassigningSegment(1, to: "Me").knownOwnerSegments.map(\.index) == [0, 2])
    }
}

@Suite("What the owner's voice is learned from (CBT-199)")
struct OwnerVoiceClipTests {
    private let folder = TemporaryFolder()

    /// A recording whose owner is known: from its left channel (a call), or because the user named the speaker Me.
    private func record(in repository: FileRecordingRepository, isCall: Bool = false) async throws -> UUID {
        let audio = Data(repeating: 7, count: 2_000)
        let file = folder.url.appendingPathComponent(UUID().uuidString)
        try audio.write(to: file)
        let manifest = RecordingManifest(
            id: UUID(), createdAt: Date(), sourceDevice: .mac, audioFilename: "audio.aac", durationMs: 60_000,
            audioByteCount: Int64(audio.count), audioSHA256: AudioDigest.sha256Hex(data: audio), audioLayout: isCall ? .stereoMeOthers : nil
        )
        _ = try await repository.saveRecording(manifest: manifest, audioSourceURL: file)
        let (me, other) = isCall ? ("Me", "Others") : ("Speaker 1", "Speaker 2")
        let transcript = Transcript(
            recordingId: manifest.id, engine: "cohere", localeIdentifier: "en_US", completedAt: Date(),
            segments: [
                TranscriptSegment(startMs: 0, endMs: 5_000, text: "Mine.", speaker: me),
                TranscriptSegment(startMs: 6_000, endMs: 12_000, text: "Theirs.", speaker: other),
                TranscriptSegment(startMs: 13_000, endMs: 14_000, text: "Yes.", speaker: me),
                TranscriptSegment(startMs: 20_000, endMs: 60_000, text: "Mine, at length.", speaker: me),
            ],
            audioLayout: isCall ? .stereoMeOthers : nil
        )
        try await repository.saveTranscript(isCall ? transcript : transcript.renamingSpeaker(me, to: "Me"))
        return manifest.id
    }

    @Test("From the library: the longest stretches known to be the owner's, from the left channel of a call")
    func library() async throws {
        let library = FileRecordingRepository(rootURL: folder.url.appendingPathComponent("Library"))
        let id = try await record(in: library)
        let clips = try await library.ownerVoiceClips()
        #expect(clips.map(\.startSeconds) == [20, 0])
        #expect(clips.map(\.seconds) == [OwnerVoiceClip.maximumSeconds, 5])
        #expect(clips.allSatisfy { $0.channel == nil })
        _ = try await library.trashRecording(id: id)
        #expect(try await library.ownerVoiceClips().isEmpty)

        _ = try await record(in: library, isCall: true)
        #expect(try await library.ownerVoiceClips().map(\.channel) == [0, 0])
    }

    @Test("Nothing is ever learned from the Private section")
    func privateSection() async throws {
        let library = folder.url.appendingPathComponent("Library")
        let stores = PrivateStores(libraryRoot: library, keys: PrivateKeyRing([PrivateKey()])!)
        let id = try await record(in: stores.recordings)
        // Even with the section open and the owner known there. The library doesn't see the recording at all.
        #expect(try await stores.recordings.loadRecording(id: id)?.preferredTranscript()?.knownOwnerSegments.isEmpty == false)
        #expect(try await stores.recordings.ownerVoiceClips().isEmpty)
        #expect(try await FileRecordingRepository(rootURL: library).ownerVoiceClips().isEmpty)
    }
}
