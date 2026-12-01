import Foundation
import Testing
@testable import AfterwordCore
#if canImport(AVFoundation)
import AVFoundation
#endif

@Suite("Models, Digests, and JSON Coding")
struct ModelCodingTests {
    #if canImport(AVFoundation)
    @Test("CAF fallback uses fixed-rate 16 kHz mono signed 16-bit PCM")
    func cafFallbackAudioFormat() throws {
        let settings = AudioCaptureConfiguration.voiceDefault.avAudioRecorderConstantBitrateCAFSettings()
        let format = try #require(AVAudioFormat(settings: settings))
        #expect(format.sampleRate == 16_000)
        #expect(format.channelCount == 1)
        #expect(format.commonFormat == .pcmFormatInt16)
        #expect(format.streamDescription.pointee.mBytesPerPacket == 2)
    }
    #endif

    @Test("RecordingManifest v2 round-trips with SHA-256, endReason, continuation, and trash fields")
    func manifestRoundTrip() throws {
        let id = UUID()
        let parentId = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_796_059_200.125)
        let digest = AudioDigest.sha256Hex(data: Data("sample-audio".utf8))
        let manifest = RecordingManifest(
            id: id,
            createdAt: createdAt,
            sourceDevice: .appleWatch,
            audioFilename: AudioCaptureConfiguration.adtsAACFilename,
            durationMs: 134_500,
            audioByteCount: 812_340,
            audioSHA256: digest,
            localeIdentifier: "en_US",
            endReason: .interrupted,
            continuationOf: parentId,
            title: "Walk thought"
        )

        let data = try AfterwordJSONCoding.makeEncoder().encode(manifest)
        let decoded = try AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: data)

        #expect(decoded == manifest)
        #expect(decoded.hasSafeAudioFilename)
        #expect(decoded.isLive)
        #expect(decoded.preferredLocale?.identifier == "en_US")

        let tombstone = decoded.strippedTombstone(deletedAt: createdAt.addingTimeInterval(3_600))
        #expect(tombstone.isTombstoned)
        #expect(!tombstone.isLive)
        #expect(tombstone.audioFilename.isEmpty)
        #expect(tombstone.audioSHA256.isEmpty)
    }

    @Test("RecordingManifest rejects unsafe paths and disallowed audio extensions")
    func unsafeAudioFilenames() {
        let id = UUID()
        let digest = AudioDigest.sha256Hex(data: Data("x".utf8))
        for badName in ["", "../secret.aac", "sub/audio.aac", "a\\b.aac", ".", "..", "audio.txt", "audio.exe"] {
            let manifest = RecordingManifest(
                id: id,
                createdAt: Date(),
                sourceDevice: .mac,
                audioFilename: badName,
                durationMs: 1_000,
                audioByteCount: 100,
                audioSHA256: digest
            )
            #expect(!manifest.hasSafeAudioFilename)
        }
    }

    @Test("Transcript assigns unique ordinal segment IDs even when timestamps collide")
    func transcriptUniqueSegmentIDsAndFormatting() throws {
        let id = UUID()
        let transcript = Transcript(
            recordingId: id,
            engine: WhisperModelCatalog.engineID,
            model: WhisperModelCatalog.recommendedMacDefault,
            localeIdentifier: "en_US",
            completedAt: Date(timeIntervalSince1970: 1_796_059_300),
            segments: [
                TranscriptSegment(startMs: 5_000, endMs: 9_200, text: "First line."),
                TranscriptSegment(startMs: 5_000, endMs: 9_200, text: "Same timestamp range."),
                TranscriptSegment(startMs: 3_665_000, endMs: 3_670_000, text: "Also schedule dentist.", speaker: "Kyle")
            ]
        )

        #expect(transcript.segments.map(\.id) == [0, 1, 2])

        let data = try AfterwordJSONCoding.makeEncoder().encode(transcript)
        let decoded = try AfterwordJSONCoding.makeDecoder().decode(Transcript.self, from: data)
        #expect(decoded == transcript)
        #expect(decoded.timestampedText == "[00:05] First line.\n[00:05] Same timestamp range.\n[1:01:05] Kyle: Also schedule dentist.")
        #expect(decoded.srtText.contains("00:00:05,000 --> 00:00:09,200\nFirst line."))
        #expect(decoded.srtText.contains("[Kyle]: Also schedule dentist."))
        #expect(decoded.vttText.hasPrefix("WEBVTT\n\n00:00:05.000 --> 00:00:09.200"))
        #expect(decoded.vttText.contains("<v Kyle>Also schedule dentist.</v>"))
        let reparsedSRT = try SubtitleTranscriptParser.parseSRT(decoded.srtText)
        #expect(reparsedSRT.count == 3)
        #expect(reparsedSRT[2].speaker == "Kyle")
        let reparsedVTT = try SubtitleTranscriptParser.parseVTT(decoded.vttText)
        #expect(reparsedVTT.count == 3)
        #expect(reparsedVTT[2].speaker == "Kyle")
        #expect(decoded.matches(searchQuery: "DENTIST"))
        #expect(!decoded.matches(searchQuery: "groceries"))
    }

    @Test("Streaming SHA-256 digest matches in-memory hash")
    func streamingDigestMatchesDataDigest() throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("digest-test-\(UUID().uuidString).aac")
        let payload = Data((0..<150_000).map { UInt8($0 & 0xFF) })
        try payload.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let fileDigest = try AudioDigest.sha256Hex(fileURL: tempFile, chunkSize: 16_384)
        let dataDigest = AudioDigest.sha256Hex(data: payload)
        #expect(fileDigest == dataDigest)
        #expect(AudioDigest.isValidSHA256Hex(fileDigest))
    }

    @Test("RecordingManifest.merge keeps tombstones sticky and merges title/trash last-writer-wins")
    func manifestConflictMergeRules() {
        let t0 = Date(timeIntervalSince1970: 1_796_060_000)
        let digest = AudioDigest.sha256Hex(data: Data("audio".utf8))
        let base = RecordingManifest(
            id: UUID(),
            createdAt: t0,
            sourceDevice: .iPhone,
            audioFilename: "audio.aac",
            durationMs: 5_000,
            audioByteCount: 1_000,
            audioSHA256: digest,
            title: "Original",
            titleModifiedAt: t0
        )

        let localRenamed = base.withTitle("Local Title", modifiedAt: t0.addingTimeInterval(30))
        let serverTrashed = base.withTrashedAt(t0.addingTimeInterval(20), modifiedAt: t0.addingTimeInterval(20))
        let merged = RecordingManifest.merge(local: localRenamed, server: serverTrashed)
        #expect(merged.title == "Local Title")
        #expect(merged.isTrashed)
        #expect(!merged.isTombstoned)

        // Sticky tombstone beats local restore
        let serverTombstone = base.strippedTombstone(deletedAt: t0.addingTimeInterval(40))
        let localRestored = serverTrashed.withTrashedAt(nil, modifiedAt: t0.addingTimeInterval(60))
        let mergedAfterDelete = RecordingManifest.merge(local: localRestored, server: serverTombstone)
        #expect(mergedAfterDelete.isTombstoned)
        #expect(mergedAfterDelete.deletedAt == t0.addingTimeInterval(40))
    }
}
