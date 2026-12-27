import AVFoundation

/// The two sides of a recorded call (`RecordingAudioLayout.stereoMeOthers`) as 16 kHz mono files, because a speech
/// engine reads one voice track. Both start where the recording starts, so their times are its times.
public struct CallChannels: Sendable {
    public struct Channel: Sendable {
        public let url: URL
        /// Nothing in it was as loud as -60 dBFS: an engine given silence can make up words.
        public let isSilent: Bool
    }

    public let me: Channel
    public let others: Channel
    private let folder: URL

    /// Writes both into `folder`, a new one, about 115 MB each per hour. The recording is only read. Stops when the task is
    /// cancelled.
    public static func split(_ recording: URL, into folder: URL) throws -> CallChannels {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            return CallChannels(
                me: try extract(0, of: recording, to: folder.appendingPathComponent("me.wav")),
                others: try extract(1, of: recording, to: folder.appendingPathComponent("others.wav")),
                folder: folder
            )
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    public func delete() {
        try? FileManager.default.removeItem(at: folder)
    }

    private static func extract(_ channel: Int, of recording: URL, to url: URL) throws -> Channel {
        let chunkFrames = 16_384
        let reader = try Audio16kReader(recording, chunkFrames: chunkFrames, channel: channel)
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: Audio16kReader.sampleRate, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunkFrames)),
              let output = buffer.floatChannelData?[0] else {
            throw TranscriptionError.unreadableAudio(reason: "Can't split this call into its two sides.")
        }
        var peak: Float = 0
        while let samples = try reader.next(), let start = samples.baseAddress {
            try Task.checkCancellation()
            output.update(from: start, count: samples.count)
            buffer.frameLength = AVAudioFrameCount(samples.count)
            peak = samples.reduce(peak) { max($0, abs($1)) }
            try file.write(from: buffer)
        }
        file.close()
        return Channel(url: url, isSilent: peak < 0.001)
    }
}
