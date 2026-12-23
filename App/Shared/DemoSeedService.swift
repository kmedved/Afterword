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

    private struct Sample {
        let title: String
        /// How long before now it was made.
        let age: TimeInterval
        let device: SourceDevice
        let seconds: Int
        /// The tone it plays, in hertz.
        let tone: Double
        var endReason = RecordingEndReason.userStopped
        /// Recorded right after the sample before it was interrupted.
        var isFollowUp = false
        var isTrashed = false
        var transcripts: [(engine: String, model: String, speakerNames: [String: String]?, segments: [TranscriptSegment])] = []
    }

    private static func line(_ start: Int, _ end: Int, _ text: String, _ speaker: String? = nil) -> TranscriptSegment {
        TranscriptSegment(startMs: start, endMs: end, text: text, speaker: speaker)
    }

    private static let samples: [Sample] = [
        Sample(
            title: "Morning Walk Architecture Note", age: 1_800, device: .appleWatch, seconds: 18, tone: 330,
            transcripts: [
                ("apple-speech", "SpeechTranscriber", nil, [
                    line(0, 5_400, "Quick note while walking the dog: keeping audio in a separate CloudKit zone keeps iPhone sync instant."),
                    line(5_600, 11_800, "When I tap a sentence in the transcript, playback should jump straight to that timestamp without waiting."),
                    line(12_000, 17_800, "Also remember to keep auto-transcribe enabled on the Mac Studio and off on the laptops."),
                ]),
                (WhisperModelCatalog.engineID, WhisperModelCatalog.recommendedMacDefault, nil, [
                    line(0, 5_500, "Quick note while walking the dog: keeping audio in a separate CloudKit zone keeps iPhone sync instantaneous."),
                    line(5_650, 11_900, "When I tap a passage in the transcript, playback should jump straight to that exact timestamp."),
                    line(12_050, 17_900, "Also remember to keep Auto-transcribe enabled on the Mac Studio and turned off on the laptops."),
                ]),
            ]
        ),
        Sample(
            title: "Design Review Takeaways", age: 7_200, device: .iPhone, seconds: 12, tone: 392, endReason: .interrupted,
            transcripts: [
                ("apple-speech", "SpeechTranscriber", nil, [
                    line(0, 6_100, "ADTS AAC survived the force-kill test with almost every frame intact, unlike m4a or AAC in CAF."),
                    line(6_300, 11_800, "Recording was cut short by an incoming call, so everything up to the interruption was saved automatically."),
                ]),
                // Diarized, with one custom speaker name, to exercise speaker pills and renames.
                (ParakeetModelCatalog.engineID, ParakeetModelCatalog.recommendedCompactDefault, ["Speaker 1": "Alex"], [
                    line(0, 3_000, "ADTS AAC survived the force-kill test.", "Speaker 1"),
                    line(3_100, 6_100, "Almost every frame was intact, unlike m4a.", "Speaker 2"),
                    line(6_300, 11_800, "Then an incoming call cut the recording short.", "Speaker 1"),
                ]),
            ]
        ),
        Sample(
            title: "Design Review Takeaways (continued)", age: 7_000, device: .iPhone, seconds: 8, tone: 349, isFollowUp: true
        ),
        Sample(
            title: "Weekly Planning & Follow-Ups", age: 21_600, device: .mac, seconds: 14, tone: 440,
            transcripts: [
                ("apple-speech", "SpeechTranscriber", nil, [
                    line(0, 6_800, "First priority this week is finishing the multi-device library UI and testing playback seeking."),
                    line(7_000, 13_800, "Once paired with physical devices, run the detached Watch-to-locked-iPhone handoff test."),
                ]),
            ]
        ),
        Sample(title: "Pocket Dial Test Clip", age: 86_400, device: .appleWatch, seconds: 6, tone: 294, isTrashed: true),
    ]

    static func seedIfEmpty(repository: FileRecordingRepository, device: SourceDevice, log: AppLog) async {
        do {
            guard try await repository.listRecordings(includeTrashed: true, includeTombstones: true).isEmpty else { return }
            var previousID: UUID?
            for sample in samples {
                // A new URL for each: a URL remembers the size of the file that was there before.
                let audioURL = FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordDemo-\(UUID().uuidString).aac")
                defer { try? FileManager.default.removeItem(at: audioURL) }
                let createdAt = Date(timeIntervalSinceNow: -sample.age)
                let audio = try generatePlayableADTS(at: audioURL, durationSeconds: sample.seconds, baseFrequency: sample.tone)
                let manifest = RecordingManifest(
                    id: UUID(),
                    createdAt: createdAt,
                    sourceDevice: sample.device,
                    audioFilename: AudioCaptureConfiguration.adtsAACFilename,
                    durationMs: audio.durationMs,
                    audioByteCount: audio.byteCount,
                    audioSHA256: audio.sha256,
                    localeIdentifier: "en_US",
                    endReason: sample.endReason,
                    continuationOf: sample.isFollowUp ? previousID : nil,
                    title: sample.title,
                    trashedAt: sample.isTrashed ? Date(timeIntervalSinceNow: -sample.age / 2) : nil
                )
                previousID = manifest.id
                if device == .iPhone, sample.device == .mac {
                    // Metadata only, so the on-demand download badge and button show.
                    try await repository.saveManifestOnly(manifest)
                } else {
                    _ = try await repository.saveRecording(manifest: manifest, audioSourceURL: audio.url)
                }
                for (engine, model, speakerNames, segments) in sample.transcripts {
                    try await repository.saveTranscript(Transcript(
                        recordingId: manifest.id, engine: engine, model: model, localeIdentifier: "en_US",
                        completedAt: createdAt.addingTimeInterval(60), segments: segments, speakerNames: speakerNames
                    ))
                }
            }
            log.info("Seeded \(samples.count) demo recordings for \(device.displayName)")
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
