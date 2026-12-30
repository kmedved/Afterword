import Foundation

/// A stretch of audio in which only the owner is known to speak, to learn their voice from.
public struct OwnerVoiceClip: Sendable, Equatable {
    /// Longer stretches are cut here.
    static let maximumSeconds = 20.0

    public let audioURL: URL
    /// The channel they are on (0 is the left), or nil for all of them.
    public let channel: Int?
    public let startSeconds: Double
    public let seconds: Double

    public init(audioURL: URL, channel: Int? = nil, startSeconds: Double = 0, seconds: Double) {
        self.audioURL = audioURL
        self.channel = channel
        self.startSeconds = startSeconds
        self.seconds = min(seconds, Self.maximumSeconds)
    }

    /// Its sound, as 16 kHz mono.
    public func samples() throws -> [Float] {
        let reader = try Audio16kReader(audioURL, channel: channel, startSeconds: startSeconds)
        let count = Int(seconds * Double(Audio16kReader.sampleRate))
        var samples: [Float] = []
        while samples.count < count, let chunk = try reader.next() { samples.append(contentsOf: chunk) }
        return Array(samples.prefix(count))
    }
}

extension Transcript {
    /// What the owner is known to have said: their own channel of a call, or in any other recording what the user marked
    /// as Me. Never what a voiceprint called Me, or it would learn from its own guesses.
    public var knownOwnerSegments: [TranscriptSegment] {
        segments.filter { segment in
            guard let speaker = speaker(of: segment), displaySpeakerName(for: speaker) == Self.meSpeakerLabel else { return false }
            // A line of a call moved to Me by hand is on the others' channel.
            if audioLayout == .stereoMeOthers { return segment.speaker == Self.meSpeakerLabel && !isReassigned(segment) }
            return !isAutomaticName(of: speaker)
        }
    }
}

extension FileRecordingRepository {
    /// Samples of the owner's voice from the newest recordings where it is known and the audio is on this device. None from
    /// the Private section's store: what is in it stays there.
    public func ownerVoiceClips(limit: Int = 24, perRecording: Int = 4) throws -> [OwnerVoiceClip] {
        guard !isSealed else { return [] }
        var clips: [OwnerVoiceClip] = []
        for recording in try listRecordings() where clips.count < limit {
            guard let audioURL = recording.audioURL, let transcript = recording.preferredTranscript(),
                  transcript.audioLayout == recording.manifest.audioLayout else { continue }
            let longest = transcript.knownOwnerSegments
                .filter { $0.endMs - $0.startMs >= 3_000 }
                .sorted { ($1.endMs - $1.startMs, $0.startMs) < ($0.endMs - $0.startMs, $1.startMs) }
            clips += longest.prefix(perRecording).map { segment in
                OwnerVoiceClip(
                    audioURL: audioURL, channel: recording.manifest.isCall ? 0 : nil,
                    startSeconds: Double(segment.startMs) / 1_000, seconds: Double(segment.endMs - segment.startMs) / 1_000
                )
            }
        }
        return Array(clips.prefix(limit))
    }
}
