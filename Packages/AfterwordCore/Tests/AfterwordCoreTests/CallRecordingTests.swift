@testable import AfterwordCore
import AVFoundation
import Foundation
import Testing

@Suite("Recording calls")
struct CallRecordingTests {
    private let zoom = CallSource.of(bundleID: "us.zoom.xos")!
    private let chrome = CallSource.of(bundleID: "com.google.Chrome")!

    // MARK: Apps

    @Test("A helper process counts as its app", arguments: [
        ("us.zoom.xos", CallApp.zoom, "Zoom"),
        ("us.zoom.CptHost", .zoom, "Zoom"),
        ("com.microsoft.teams2.helper", .teams, "Teams"),
        ("com.google.Chrome.helper", .browser, "Chrome"),
        ("com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan", .browser, "Chrome"),
        ("com.apple.WebKit.GPU", .browser, "Safari"),
        ("com.apple.avconferenced", .faceTime, "FaceTime or iPhone"),
        ("com.apple.mobilephone", .faceTime, "FaceTime or iPhone"),
    ] as [(String, CallApp, String)])
    func helperProcesses(bundleID: String, app: CallApp, name: String) throws {
        let source = try #require(CallSource.of(bundleID: bundleID))
        #expect(source.app == app)
        #expect(source.name == name)
    }

    @Test("No other process is a call app: the system's own open the microphone whenever something plays", arguments: [
        "com.apple.CoreSpeech", "com.apple.replayd", "com.kmedved.afterword", "com.google.ChromeRemoteDesktop", "com.spotify.client",
    ])
    func otherProcesses(bundleID: String) {
        #expect(CallSource.of(bundleID: bundleID) == nil)
    }

    // MARK: Beginning and ending

    /// Feeds `activity` in once a second from `start` to `end`.
    private func run(
        _ detector: inout CallDetector, _ activity: [CallDetector.Activity], from start: Int, through end: Int
    ) -> [Int: [CallDetector.Event]] {
        var events: [Int: [CallDetector.Event]] = [:]
        for second in start...end {
            let new = detector.update(activity, at: TimeInterval(second))
            if !new.isEmpty { events[second] = new }
        }
        return events
    }

    @Test("A call begins after five seconds of microphone and ends after thirty quiet ones")
    func beginsAndEnds() {
        var detector = CallDetector()
        let talking = [CallDetector.Activity(source: zoom, usesMicrophone: true, plays: true)]
        #expect(run(&detector, talking, from: 0, through: 60) == [5: [.began(zoom)]])
        // Muted in an app that lets go of the microphone: the others still play.
        let muted = [CallDetector.Activity(source: zoom, usesMicrophone: false, plays: true)]
        #expect(run(&detector, muted, from: 61, through: 200).isEmpty)
        // A short drop is a reconnect.
        #expect(run(&detector, [], from: 201, through: 220).isEmpty)
        #expect(run(&detector, talking, from: 221, through: 230).isEmpty)
        #expect(detector.calls == [zoom])
        // The app quit: its processes are gone, and it still ends.
        #expect(run(&detector, [], from: 231, through: 300) == [260: [.ended(zoom)]])
        #expect(!detector.isWatching)
    }

    @Test("A microphone test is no call, and playing alone never starts one")
    func shortUse() {
        var detector = CallDetector()
        #expect(run(&detector, [.init(source: zoom, usesMicrophone: true, plays: false)], from: 0, through: 4).isEmpty)
        #expect(run(&detector, [.init(source: zoom, usesMicrophone: false, plays: true)], from: 5, through: 100).isEmpty)
        #expect(!detector.isWatching)
    }

    @Test("A browser that goes on playing after the call has left it; several helpers are one app")
    func browser() {
        var detector = CallDetector()
        let helpers = [
            CallDetector.Activity(source: chrome, usesMicrophone: false, plays: true),
            CallDetector.Activity(source: chrome, usesMicrophone: true, plays: false),
        ]
        #expect(run(&detector, helpers, from: 0, through: 10) == [5: [.began(chrome)]])
        let video = [CallDetector.Activity(source: chrome, usesMicrophone: false, plays: true)]
        #expect(run(&detector, video, from: 11, through: 60) == [40: [.ended(chrome)]])
    }

    // MARK: The two channels

    /// Three seconds of 440 Hz on the left and 660 Hz on the right, or nothing there, in the format calls are recorded in.
    private func recording(in folder: TemporaryFolder, othersSpeak: Bool = true) throws -> URL {
        let url = folder.url.appendingPathComponent("audio.aac")
        let file = try AudioCaptureConfiguration.callStereo.makeADTSFile(at: url)
        #expect(file.processingFormat.channelCount == 2)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 3 * 24_000))
        buffer.frameLength = buffer.frameCapacity
        for (channel, frequency) in [(0, Float(440)), (1, 660)] {
            for frame in 0..<Int(buffer.frameLength) {
                let sample = 0.3 * sin(2 * .pi * frequency * Float(frame) / 24_000)
                buffer.floatChannelData![channel][frame] = channel == 1 && !othersSpeak ? 0 : sample
            }
        }
        try file.write(from: buffer)
        file.close()
        return url
    }

    /// How much of `frequency` is in `samples`.
    private func strength(of frequency: Float, in samples: [Float]) -> Float {
        var (real, imaginary) = (Float(0), Float(0))
        for (index, sample) in samples.enumerated() {
            let angle = 2 * .pi * frequency * Float(index) / Float(Audio16kReader.sampleRate)
            real += sample * cos(angle)
            imaginary += sample * sin(angle)
        }
        return 2 * (real * real + imaginary * imaginary).squareRoot() / Float(samples.count)
    }

    @Test("Each side comes out alone, as long as the recording, also when a crash cut its last packet in half")
    func splitsChannels() throws {
        let folder = TemporaryFolder()
        let url = try recording(in: folder)
        let whole = try Data(contentsOf: url)
        for bytes in [whole, whole.dropLast(40)] {
            try bytes.write(to: url)
            let output = folder.url.appendingPathComponent("split")
            let channels = try CallChannels.split(url, into: output)
            let (me, others) = (try Audio16kReader.load(channels.me.url), try Audio16kReader.load(channels.others.url))
            #expect(abs(me.count - 3 * 16_000) < 3_000)
            #expect(me.count == others.count)
            #expect(strength(of: 440, in: me) > 0.2 && strength(of: 660, in: me) < 0.01)
            #expect(strength(of: 660, in: others) > 0.2 && strength(of: 440, in: others) < 0.01)
            #expect(!channels.me.isSilent && !channels.others.isSilent)
            channels.delete()
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
    }

    @Test("A side nobody spoke on is silent; a recording with one channel can't be split")
    func silentAndMono() throws {
        let folder = TemporaryFolder()
        let channels = try CallChannels.split(recording(in: folder, othersSpeak: false), into: folder.url.appendingPathComponent("split"))
        #expect(!channels.me.isSilent && channels.others.isSilent)

        let mono = folder.url.appendingPathComponent("mono.aac")
        let file = try AudioCaptureConfiguration.voiceDefault.makeADTSFile(at: mono)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 24_000))
        buffer.frameLength = buffer.frameCapacity
        try file.write(from: buffer)
        file.close()
        #expect(throws: TranscriptionError.self) { try CallChannels.split(mono, into: folder.url.appendingPathComponent("mono")) }
    }

    // MARK: The transcript

    private func segment(_ startMs: Int, _ endMs: Int, _ text: String, _ speaker: String? = nil) -> TranscriptSegment {
        TranscriptSegment(startMs: startMs, endMs: endMs, text: text, speaker: speaker)
    }

    private func transcript(_ segments: [TranscriptSegment], model: String = CohereModelCatalog.cohere2BID) -> Transcript {
        Transcript(
            recordingId: UUID(), engine: CohereModelCatalog.engineID, model: model, localeIdentifier: "en_US",
            completedAt: Date(timeIntervalSince1970: 1_796_060_000), segments: segments
        )
    }

    private func combine(_ me: [TranscriptSegment], _ others: [TranscriptSegment]) -> Transcript {
        CallTranscript.combining(
            me: transcript(me), others: transcript(others), recordingId: UUID(), engine: CohereModelCatalog.engineID
        )
    }

    @Test("Both sides in one timeline, named for exports, summaries and fix-ups")
    func combines() {
        let call = combine(
            [segment(0, 2_000, "Hi, can you hear me?"), segment(6_000, 8_000, "Great, let's start.")],
            [segment(3_000, 5_000, "Loud and clear.", "Speaker 1")]
        )
        #expect(call.audioLayout == .stereoMeOthers)
        #expect(call.model == CohereModelCatalog.cohere2BID)
        #expect(call.segments.map(\.index) == [0, 1, 2])
        #expect(call.orderedSpeakers == ["Me", "Others"])
        #expect(SummaryInput.lines(of: call) == ["[00:00] Me: Hi, can you hear me?", "[00:03] Others: Loud and clear.", "[00:06] Me: Great, let's start."])

        let named = call.renamingSpeaker("Others", to: "Dana").reassigningSegment(2, to: "Others")
        #expect(named.audioLayout == .stereoMeOthers)
        #expect(named.timestampedText.hasSuffix("[00:06] Dana: Great, let's start."))
    }

    @Test("Several voices on the other side keep their labels, and can be told apart later without touching Me")
    func severalOthers() {
        let several = combine([segment(0, 1_000, "Hello all")], [
            segment(2_000, 3_000, "Hi", "Speaker 1"), segment(4_000, 5_000, "Hey", "Speaker 2"), segment(9_000, 9_500, "Bye"),
        ])
        #expect(several.segments.map(\.speaker) == ["Me", "Speaker 1", "Speaker 2", "Others"])

        let turns = [DiarizedTurn(speakerId: "S7", startMs: 1_900, endMs: 3_100), DiarizedTurn(speakerId: "S2", startMs: 3_900, endMs: 9_600)]
        let again = CallTranscript.identifyingOthers(in: several.segments, turns: turns)
        #expect(again.map(\.speaker) == ["Me", "Speaker 1", "Speaker 2", "Speaker 2"])
        #expect(again.map(\.text) == several.segments.map(\.text))
    }

    @Test("A call nobody spoke on is transcribed, once")
    func silentCall() {
        let call = CallTranscript.combining(me: nil, others: nil, recordingId: UUID(), engine: "cohere")
        #expect(call.segments.isEmpty)
        #expect(call.audioLayout == .stereoMeOthers)
    }

    @Test("What the microphone heard of the others is left out; what Me said stays")
    func echo() {
        let others = [segment(10_000, 16_000, "So the launch moves to Friday because the vendor needs two more days for testing.")]
        func kept(_ start: Int, _ end: Int, _ text: String) -> [String] {
            CallTranscript.removingEcho(from: [segment(start, end, text)], of: others).map(\.text)
        }
        // The same words a moment later, one misheard.
        #expect(kept(10_200, 16_300, "So the lunch moves to Friday because the vendor needs two more days for testing.").isEmpty)
        // The echo's end and then my own words, in one segment.
        #expect(kept(13_500, 18_500, "needs two more days for testing. Okay, I'll tell the sales team today then.") == ["Okay, I'll tell the sales team today then."])
        // An answer right after the question, in the question's segment, and one before it.
        let question = [segment(0, 2_000, "Can you sign today?")]
        for (heard, mine) in [("Can you sign today? No.", "No."), ("Yes. Can you sign today?", "Yes.")] {
            #expect(CallTranscript.removingEcho(from: [segment(100, 2_600, heard)], of: question).map(\.text) == [mine])
        }
        // An answer in the middle of what they were saying.
        let longer = [segment(0, 6_000, "Can you sign today because the vendor is waiting for it?")]
        let interrupted = [segment(100, 6_300, "Can you sign today? No. because the vendor is waiting for it?")]
        #expect(CallTranscript.removingEcho(from: interrupted, of: longer).map(\.text) == ["No."])
        // Said over them, in other words.
        #expect(kept(12_000, 14_000, "Wait, which vendor is that?") == ["Wait, which vendor is that?"])
        // A short answer, even with a word of theirs.
        #expect(kept(12_000, 12_500, "Friday.") == ["Friday."])
        // Repeated back once they had finished.
        #expect(kept(16_400, 19_000, "The launch moves to Friday.") == ["The launch moves to Friday."])
        // Nobody else was speaking.
        #expect(kept(30_000, 36_000, "So the launch moves to Friday.") == ["So the launch moves to Friday."])

        // Meaning-reversing substitutions, added/dropped negations, or differing numbers (including at span boundaries)
        // are objections, never echo.
        let proposal = [segment(0, 4_000, "We can sign the deal today.")]
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "We can't sign the deal today.")],
            of: proposal
        ).map(\.text) == ["We can't sign the deal today."])
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "We will not sign the deal today.")],
            of: [segment(0, 4_000, "We will sign the deal today.")]
        ).map(\.text) == ["We will not sign the deal today."])
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "We never agreed to pay that amount.")],
            of: [segment(0, 4_000, "We agreed to pay that amount.")]
        ).map(\.text) == ["We never agreed to pay that amount."])
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "We will sign the deal today.")],
            of: [segment(0, 4_000, "We will not sign the deal today.")]
        ).map(\.text) == ["We will sign the deal today."])
        let count = [segment(0, 4_000, "We need 10 days for testing.")]
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "We need 20 days for testing.")],
            of: count
        ).map(\.text) == ["We need 20 days for testing."])
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "The total price is 20.")],
            of: [segment(0, 4_000, "The total price is 10.")]
        ).map(\.text) == ["The total price is 20."])
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "We need 35 days for testing.")],
            of: [segment(0, 4_000, "We need twenty five days for testing.")]
        ).map(\.text) == ["We need 35 days for testing."])

        // Real echoes that only differ in number formatting, ASR homophones, or a dropped pronoun "one" are still removed.
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "We need two more days for testing.")],
            of: [segment(0, 4_000, "We need 2 more days for testing.")]
        ).isEmpty)
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "We need 25 days for testing.")],
            of: [segment(0, 4_000, "We need twenty five days for testing.")]
        ).isEmpty)
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "We need one hundred days for testing.")],
            of: [segment(0, 4_000, "We need 100 days for testing.")]
        ).isEmpty)
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "We are going two the office tomorrow.")],
            of: [segment(0, 4_000, "We are going to the office tomorrow.")]
        ).isEmpty)
        #expect(CallTranscript.removingEcho(
            from: [segment(100, 4_100, "That is the thing we talked about.")],
            of: [segment(0, 4_000, "That is the one thing we talked about.")]
        ).isEmpty)
    }

    // MARK: The live preview is provisional

    private func manifest(isCall: Bool, app: String? = "us.zoom.xos") -> RecordingManifest {
        RecordingManifest(
            id: UUID(), createdAt: Date(timeIntervalSince1970: 1_796_060_000), sourceDevice: .mac, audioFilename: "audio.aac",
            durationMs: 1_000, audioByteCount: 5, audioSHA256: AudioDigest.sha256Hex(data: Data("audio".utf8)),
            audioLayout: isCall ? .stereoMeOthers : nil, callApp: isCall ? app : nil
        )
    }

    private func perChannel(of id: UUID, model: String, at seconds: TimeInterval) -> Transcript {
        Transcript(
            recordingId: id, engine: CohereModelCatalog.engineID, model: model, localeIdentifier: "en_US",
            completedAt: Date(timeIntervalSince1970: seconds), segments: [segment(0, 1_000, "Hello", "Me")], audioLayout: .stereoMeOthers
        )
    }

    private func preview(of id: UUID, model: String = CohereModelCatalog.cohere2BID, at seconds: TimeInterval) -> Transcript {
        .sample("Hello", of: id, engine: CohereModelCatalog.engineID, model: model, at: Date(timeIntervalSince1970: seconds))
    }

    @Test("A call's mixed preview never keeps the hub from transcribing its channels, whichever model made it")
    func previewIsProvisional() throws {
        let engine = CohereModelCatalog.engineID
        func isReady(_ manifest: RecordingManifest, with transcript: Transcript, preferring model: String?) -> Bool {
            StoredRecording(manifest: manifest, audioURL: URL(fileURLWithPath: "/tmp/audio.aac"), transcriptsByEngine: [engine: transcript])
                .isReadyForTranscription(engineID: engine, preferredModel: model)
        }
        let call = manifest(isCall: true)
        for model in [CohereModelCatalog.cohere2BID, CohereModelCatalog.cohereNanoID, nil] {
            #expect(isReady(call, with: preview(of: call.id, at: 100), preferring: model))
            #expect(!isReady(call, with: perChannel(of: call.id, model: CohereModelCatalog.cohere2BID, at: 200), preferring: model))
        }
        // Any other recording keeps a transcript not marked as a live preview.
        let voice = manifest(isCall: false)
        #expect(!isReady(voice, with: preview(of: voice.id, at: 100), preferring: CohereModelCatalog.cohere2BID))
    }

    @Test("The channels' transcript replaces a preview from a stronger model, here and from the hub, and never the other way")
    func perChannelWins() async throws {
        let folder = TemporaryFolder()
        let repository = FileRecordingRepository(rootURL: folder.url)
        let manifest = self.manifest(isCall: true)
        try await repository.saveManifestOnly(manifest)
        try await repository.saveTranscript(preview(of: manifest.id, at: 300))

        // As the queue saves it. Refused, the call would be picked again forever.
        let better = perChannel(of: manifest.id, model: CohereModelCatalog.cohereNanoID, at: 200)
        try await repository.saveTranscript(better, rejectLowerQualityModel: true)
        #expect(try await repository.loadRecording(id: manifest.id)?.preferredTranscript() == better)
        await #expect(throws: RecordingRepositoryError.self) {
            try await repository.saveTranscript(preview(of: manifest.id, at: 400), rejectLowerQualityModel: true)
        }

        let (kept, needsUpload) = try await repository.mergeRemoteTranscript(preview(of: manifest.id, at: 500))
        #expect(kept == better && needsUpload)
        let upgraded = perChannel(of: manifest.id, model: CohereModelCatalog.cohere2BID, at: 100)
        #expect(try await repository.mergeRemoteTranscript(upgraded).stored == upgraded)
    }

    @Test("What CloudKit's record says is enough to compare: engines without a model too")
    func grades() {
        let mixed = TranscriptModelQuality.grade(model: nil, audioLayout: nil)
        let channels = TranscriptModelQuality.grade(model: nil, audioLayout: .stereoMeOthers)
        #expect(mixed == nil)
        #expect(TranscriptModelQuality.isLower(mixed, than: channels, engine: "apple-speech"))
        #expect(TranscriptModelQuality.isLower("", than: channels, engine: "apple-speech"))
        #expect(!TranscriptModelQuality.isLower(channels, than: mixed, engine: "apple-speech"))
        let nano = TranscriptModelQuality.grade(model: CohereModelCatalog.cohereNanoID, audioLayout: .stereoMeOthers)
        #expect(TranscriptModelQuality.isLower(nano, than: perChannel(of: UUID(), model: CohereModelCatalog.cohere2BID, at: 0).grade, engine: "cohere"))
        #expect(!TranscriptModelQuality.isLower(nano, than: CohereModelCatalog.cohere2BID, engine: "cohere"))
    }

    @Test("A call's transcript that tells who spoke is shown before a preview from another engine")
    func preferred() {
        let manifest = self.manifest(isCall: true)
        let hub = perChannel(of: manifest.id, model: CohereModelCatalog.cohere2BID, at: 100)
        let preview = Transcript.sample("Hello", of: manifest.id, engine: "parakeet", at: Date(timeIntervalSince1970: 200))
        let call = StoredRecording(manifest: manifest, transcriptsByEngine: ["parakeet": preview, hub.engine: hub])
        #expect(call.preferredTranscript(preferredEngineID: "parakeet") == hub)
    }

    // MARK: The manifest

    @Test("A call stays a call across builds and devices, and is named after its app")
    func manifestFields() throws {
        let call = manifest(isCall: true)
        #expect(call.isCall && call.callLabel == "Zoom call")
        #expect(manifest(isCall: true, app: nil).callLabel == "Call")
        #expect(manifest(isCall: false).callLabel == nil)
        #expect(LibraryOriginDescription.line(for: call) == "Zoom call · Mac")

        let json = try AfterwordJSONCoding.makeEncoder().encode(call)
        #expect(String(decoding: json, as: UTF8.self).contains("\"stereo-me-others-v1\""))
        #expect(try AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: json) == call)

        // An older build saved it without the fields: a merge brings them back, and nothing clears them in iCloud.
        let old = RecordingManifest(
            id: call.id, createdAt: call.createdAt, sourceDevice: .mac, audioFilename: call.audioFilename, durationMs: 1_000,
            audioByteCount: 5, audioSHA256: call.audioSHA256
        )
        #expect(RecordingManifest.merge(local: call, server: old).isCall)
        #expect(RecordingManifest.merge(local: old, server: call).callApp == "us.zoom.xos")
        #expect(ManifestV3CloudUpdates.updates(for: old, storedTagsModifiedAt: nil).audioLayout == .keep)
        #expect(ManifestV3CloudUpdates.updates(for: call, storedTagsModifiedAt: nil).audioLayout == .set(.stereoMeOthers))

        // Deleted, it says nothing about the call.
        let tombstone = call.strippedTombstone(deletedAt: Date())
        #expect(tombstone.audioLayout == nil && tombstone.callApp == nil)
        #expect(ManifestV3CloudUpdates.updates(for: tombstone, storedTagsModifiedAt: nil).callApp == .clear)
    }
}
