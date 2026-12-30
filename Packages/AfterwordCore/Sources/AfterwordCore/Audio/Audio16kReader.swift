import AVFoundation

/// Reads any recording `AVAudioFile` can open as 16 kHz mono `Float` samples, a chunk at a time.
///
/// A read error in the last half second counts as the end: `AVAudioFile` reports one for a file whose header or last
/// packet promises frames it doesn't have, such as a recording cut off by a crash. An error before that is thrown, so
/// damaged audio never passes for a shorter recording.
public final class Audio16kReader {
    public static let sampleRate = 16_000

    private let file: AVAudioFile
    private let input: AVAudioPCMBuffer
    /// Nil when the file already is 16 kHz mono.
    private let converter: AVAudioConverter?
    private let output: AVAudioPCMBuffer
    private var isAtEnd = false

    /// Reads the mix of every channel, or only `channel` (0 is the left), from `startSeconds` on.
    public init(_ url: URL, chunkFrames: Int = 16_384, channel: Int? = nil, startSeconds: Double = 0) throws {
        file = try AVAudioFile(forReading: url)
        let source = file.processingFormat // always deinterleaved Float
        if startSeconds > 0 { file.framePosition = min(file.length, AVAudioFramePosition(startSeconds * source.sampleRate)) }
        if let channel, channel >= source.channelCount {
            throw TranscriptionError.unreadableAudio(reason: "This audio has no channel \(channel + 1).")
        }
        let target = AVAudioFormat(standardFormatWithSampleRate: Double(Self.sampleRate), channels: 1)!
        let isTarget = source.sampleRate == target.sampleRate && source.channelCount == 1
        converter = isTarget ? nil : AVAudioConverter(from: source, to: target)
        if let channel {
            converter?.channelMap = [NSNumber(value: channel)]
        } else {
            converter?.downmix = true
        }
        guard isTarget || converter != nil,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: isTarget ? AVAudioFrameCount(chunkFrames) : 16_384),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(chunkFrames)) else {
            throw TranscriptionError.unreadableAudio(reason: "Can't convert this audio to 16 kHz mono.")
        }
        self.input = input
        self.output = output
    }

    /// The file's length in seconds.
    public var duration: Double { Double(file.length) / file.processingFormat.sampleRate }

    /// How much of the file has been read, 0 to 1.
    public var progress: Double {
        file.length > 0 ? min(1, Double(file.framePosition) / Double(file.length)) : 1
    }

    /// The next samples, valid until the following call; nil at the end.
    public func next() throws -> UnsafeBufferPointer<Float>? {
        guard let converter else {
            return try readInput() ? samples(of: input) : nil
        }
        var readError: Error?
        while true {
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { [self] _, status in
                do {
                    if try readInput() {
                        status.pointee = .haveData
                        return input
                    }
                } catch {
                    readError = error
                }
                status.pointee = .endOfStream
                return nil
            }
            if let error = readError ?? conversionError { throw error }
            if output.frameLength > 0 { return samples(of: output) }
            if status != .haveData { return nil }
        }
    }

    /// Everything in `url`.
    public static func load(_ url: URL) throws -> [Float] {
        let reader = try Audio16kReader(url)
        var samples: [Float] = []
        samples.reserveCapacity(Int(reader.duration * Double(sampleRate)) + 4_096)
        while let chunk = try reader.next() { samples.append(contentsOf: chunk) }
        return samples
    }

    private func samples(of buffer: AVAudioPCMBuffer) -> UnsafeBufferPointer<Float> {
        UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
    }

    /// Fills `input`; false at the end.
    private func readInput() throws -> Bool {
        guard !isAtEnd else { return false }
        do {
            try file.read(into: input)
        } catch {
            isAtEnd = true
            let halfSecond = AVAudioFramePosition(file.processingFormat.sampleRate / 2)
            guard file.framePosition + halfSecond >= file.length else { throw error }
        }
        isAtEnd = isAtEnd || input.frameLength == 0
        return input.frameLength > 0
    }
}
