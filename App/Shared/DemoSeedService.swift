#if !os(watchOS)
import AfterwordCore
import AVFAudio
import Foundation

/// Seeds realistic demo recordings with genuine playable ADTS `.aac` audio files and
/// multi-engine timestamped transcripts when launched with `--seed-demo`.
/// Never runs during normal launches.
enum DemoSeedService {
    static var shouldSeedOnLaunch: Bool {
        ProcessInfo.processInfo.arguments.contains("--seed-demo")
    }

    static func seedIfEmpty(repository: FileRecordingRepository, device: SourceDevice, log: AppLog) async {
        do {
            let existing = try await repository.listRecordings(includeTrashed: true, includeTombstones: true)
            guard existing.isEmpty else { return }

            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordDemo-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let now = Date()

            // 1. Watch recording with BOTH Apple Speech and built-in WhisperKit transcripts + real playable audio
            let watchID = UUID()
            let watchAudio = try generatePlayableADTS(at: tempDir.appendingPathComponent("watch.aac"), durationSeconds: 18, baseFrequency: 330)
            let watchManifest = RecordingManifest(
                id: watchID,
                createdAt: now.addingTimeInterval(-1_800),
                sourceDevice: .appleWatch,
                audioFilename: AudioCaptureConfiguration.adtsAACFilename,
                durationMs: watchAudio.durationMs,
                audioByteCount: watchAudio.byteCount,
                audioSHA256: watchAudio.sha256,
                localeIdentifier: "en_US",
                endReason: .userStopped,
                title: "Morning Walk Architecture Note"
            )
            _ = try await repository.saveRecording(manifest: watchManifest, audioSourceURL: watchAudio.url)

            let appleTranscript = Transcript(
                recordingId: watchID,
                engine: "apple-speech",
                model: "SpeechTranscriber",
                localeIdentifier: "en_US",
                completedAt: now.addingTimeInterval(-1_740),
                segments: [
                    TranscriptSegment(index: 0, startMs: 0, endMs: 5_400, text: "Quick note while walking the dog: keeping audio in a separate CloudKit zone keeps iPhone sync instant."),
                    TranscriptSegment(index: 1, startMs: 5_600, endMs: 11_800, text: "When I tap a sentence in the transcript, playback should jump straight to that timestamp without waiting."),
                    TranscriptSegment(index: 2, startMs: 12_000, endMs: 17_800, text: "Also remember to keep auto-transcribe enabled on the Mac Studio and off on the laptops.")
                ]
            )
            try await repository.saveTranscript(appleTranscript)

            let whisperTranscript = Transcript(
                recordingId: watchID,
                engine: WhisperModelCatalog.engineID,
                model: WhisperModelCatalog.recommendedMacDefault,
                localeIdentifier: "en_US",
                completedAt: now.addingTimeInterval(-1_680),
                segments: [
                    TranscriptSegment(index: 0, startMs: 0, endMs: 5_500, text: "Quick note while walking the dog: keeping audio in a separate CloudKit zone keeps iPhone sync instantaneous."),
                    TranscriptSegment(index: 1, startMs: 5_650, endMs: 11_900, text: "When I tap a passage in the transcript, playback should jump straight to that exact timestamp."),
                    TranscriptSegment(index: 2, startMs: 12_050, endMs: 17_900, text: "Also remember to keep Auto-transcribe enabled on the Mac Studio and turned off on the laptops.")
                ]
            )
            try await repository.saveTranscript(whisperTranscript)

            // 2. iPhone recording (interrupted & recovered example) with Apple Speech transcript
            let phoneID = UUID()
            let phoneAudio = try generatePlayableADTS(at: tempDir.appendingPathComponent("phone.aac"), durationSeconds: 12, baseFrequency: 392)
            let phoneManifest = RecordingManifest(
                id: phoneID,
                createdAt: now.addingTimeInterval(-7_200),
                sourceDevice: .iPhone,
                audioFilename: AudioCaptureConfiguration.adtsAACFilename,
                durationMs: phoneAudio.durationMs,
                audioByteCount: phoneAudio.byteCount,
                audioSHA256: phoneAudio.sha256,
                localeIdentifier: "en_US",
                endReason: .interrupted,
                title: "Design Review Takeaways"
            )
            _ = try await repository.saveRecording(manifest: phoneManifest, audioSourceURL: phoneAudio.url)
            try await repository.saveTranscript(
                Transcript(
                    recordingId: phoneID,
                    engine: "apple-speech",
                    model: "SpeechTranscriber",
                    localeIdentifier: "en_US",
                    completedAt: now.addingTimeInterval(-7_080),
                    segments: [
                        TranscriptSegment(index: 0, startMs: 0, endMs: 6_100, text: "ADTS AAC survived the force-kill test with almost every frame intact, unlike m4a or AAC in CAF."),
                        TranscriptSegment(index: 1, startMs: 6_300, endMs: 11_800, text: "Recording was cut short by an incoming call, so everything up to the interruption was saved automatically.")
                    ]
                )
            )
            // Diarized Parakeet transcript with one custom speaker name, to exercise speaker pills and renames.
            try await repository.saveTranscript(
                Transcript(
                    recordingId: phoneID,
                    engine: ParakeetModelCatalog.engineID,
                    model: ParakeetModelCatalog.recommendedCompactDefault,
                    localeIdentifier: "en_US",
                    completedAt: now.addingTimeInterval(-7_020),
                    segments: [
                        TranscriptSegment(index: 0, startMs: 0, endMs: 3_000, text: "ADTS AAC survived the force-kill test.", speaker: "Speaker 1"),
                        TranscriptSegment(index: 1, startMs: 3_100, endMs: 6_100, text: "Almost every frame was intact, unlike m4a.", speaker: "Speaker 2"),
                        TranscriptSegment(index: 2, startMs: 6_300, endMs: 11_800, text: "Then an incoming call cut the recording short.", speaker: "Speaker 1")
                    ],
                    speakerNames: ["Speaker 1": "Alex"]
                )
            )

            // 2b. Follow-up recorded right after the interruption, linked to the clip above.
            let followUpID = UUID()
            let followUpAudio = try generatePlayableADTS(at: tempDir.appendingPathComponent("followup.aac"), durationSeconds: 8, baseFrequency: 349)
            let followUpManifest = RecordingManifest(
                id: followUpID,
                createdAt: now.addingTimeInterval(-7_000),
                sourceDevice: .iPhone,
                audioFilename: AudioCaptureConfiguration.adtsAACFilename,
                durationMs: followUpAudio.durationMs,
                audioByteCount: followUpAudio.byteCount,
                audioSHA256: followUpAudio.sha256,
                localeIdentifier: "en_US",
                endReason: .userStopped,
                continuationOf: phoneID,
                title: "Design Review Takeaways (continued)"
            )
            _ = try await repository.saveRecording(manifest: followUpManifest, audioSourceURL: followUpAudio.url)

            // 3. Mac recording (on iPhone saved metadata-only so the on-demand download badge/button is visible!)
            let macID = UUID()
            let macAudio = try generatePlayableADTS(at: tempDir.appendingPathComponent("mac.aac"), durationSeconds: 14, baseFrequency: 440)
            let macManifest = RecordingManifest(
                id: macID,
                createdAt: now.addingTimeInterval(-21_600),
                sourceDevice: .mac,
                audioFilename: AudioCaptureConfiguration.adtsAACFilename,
                durationMs: macAudio.durationMs,
                audioByteCount: macAudio.byteCount,
                audioSHA256: macAudio.sha256,
                localeIdentifier: "en_US",
                endReason: .userStopped,
                title: "Weekly Planning & Follow-Ups"
            )
            if device == .iPhone {
                try await repository.saveManifestOnly(macManifest)
            } else {
                _ = try await repository.saveRecording(manifest: macManifest, audioSourceURL: macAudio.url)
            }
            try await repository.saveTranscript(
                Transcript(
                    recordingId: macID,
                    engine: "apple-speech",
                    model: "SpeechTranscriber",
                    localeIdentifier: "en_US",
                    completedAt: now.addingTimeInterval(-21_500),
                    segments: [
                        TranscriptSegment(index: 0, startMs: 0, endMs: 6_800, text: "First priority this week is finishing the multi-device library UI and testing playback seeking."),
                        TranscriptSegment(index: 1, startMs: 7_000, endMs: 13_800, text: "Once paired with physical devices, run the detached Watch-to-locked-iPhone handoff test.")
                    ]
                )
            )

            // 4. Trashed clip in Recently Deleted (to verify soft-delete / Restore / Delete Now UI)
            let trashedID = UUID()
            let trashedAudio = try generatePlayableADTS(at: tempDir.appendingPathComponent("trashed.aac"), durationSeconds: 6, baseFrequency: 294)
            let trashedManifest = RecordingManifest(
                id: trashedID,
                createdAt: now.addingTimeInterval(-86_400),
                sourceDevice: .appleWatch,
                audioFilename: AudioCaptureConfiguration.adtsAACFilename,
                durationMs: trashedAudio.durationMs,
                audioByteCount: trashedAudio.byteCount,
                audioSHA256: trashedAudio.sha256,
                localeIdentifier: "en_US",
                endReason: .userStopped,
                title: "Pocket Dial Test Clip",
                trashedAt: now.addingTimeInterval(-43_200)
            )
            _ = try await repository.saveRecording(manifest: trashedManifest, audioSourceURL: trashedAudio.url)

            log.info("Seeded 5 demo recordings (4 live, 1 trashed) for \(device.displayName)")
        } catch {
            log.error("Demo seeding failed: \(error)")
        }
    }

    private struct GeneratedAudio {
        let url: URL
        let durationMs: Int
        let byteCount: Int64
        let sha256: String
    }

    private static func generatePlayableADTS(at url: URL, durationSeconds: Int, baseFrequency: Double) throws -> GeneratedAudio {
        let sampleRate: Double = 24_000
        let totalFrames = AVAudioFrameCount(durationSeconds * Int(sampleRate))
        guard let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw NSError(domain: "DemoSeedService", code: 1)
        }

        let settings = AudioCaptureConfiguration.voiceDefault.avAudioRecorderAACSettings()
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let chunkSize: AVAudioFrameCount = 4_096
            var remaining = totalFrames
            var frameOffset: Double = 0
            while remaining > 0 {
                let count = min(chunkSize, remaining)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: count) else { break }
                buffer.frameLength = count
                if let channel = buffer.floatChannelData?[0] {
                    for i in 0..<Int(count) {
                        let t = (frameOffset + Double(i)) / sampleRate
                        let envelope = 0.08 * (0.5 + 0.5 * sin(2 * .pi * 0.5 * t))
                        channel[i] = Float(envelope * sin(2 * .pi * baseFrequency * t))
                    }
                }
                try file.write(from: buffer)
                frameOffset += Double(count)
                remaining -= count
            }
        }

        let readFile = try AVAudioFile(forReading: url)
        let durationMs = Int((Double(readFile.length) / readFile.processingFormat.sampleRate * 1_000.0).rounded())
        let size = Int64((try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let sha256 = try AudioDigest.sha256Hex(fileURL: url)
        return GeneratedAudio(url: url, durationMs: durationMs, byteCount: size, sha256: sha256)
    }
}
#endif
