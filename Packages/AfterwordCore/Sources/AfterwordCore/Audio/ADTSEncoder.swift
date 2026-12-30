#if canImport(AVFoundation)
import AVFoundation

/// The AAC that `AudioCaptureConfiguration.makeADTSFile` writes to a file, as bytes in memory, for audio that is never on the
/// disk in the clear. Every packet has an ADTS header of its own, so any number of them play (Invariant 1).
public final class ADTSEncoder {
    public enum Problem: Error { case unsupportedFormat, encoderFailed }

    /// How much sound is in one packet.
    static let framesPerPacket = 1_024

    /// What `encode` takes: non-interleaved `Float`.
    public let processingFormat: AVAudioFormat
    private let converter: AVAudioConverter
    /// The third and fourth byte of a packet's header: AAC-LC, the sample rate and the channels.
    private let format: (UInt8, UInt8)

    public init(_ configuration: AudioCaptureConfiguration) throws {
        let channels = AVAudioChannelCount(configuration.channelCount)
        guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: configuration.sampleRateHz, channels: channels, interleaved: false),
              let output = AVAudioFormat(settings: configuration.avAudioRecorderAACSettings()),
              let converter = AVAudioConverter(from: input, to: output),
              let rate = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000]
                  .firstIndex(of: Int(configuration.sampleRateHz)) else { throw Problem.unsupportedFormat }
        converter.bitRate = configuration.bitRateBps
        (processingFormat, self.converter) = (input, converter)
        format = (1 << 6 | UInt8(rate) << 2, UInt8(channels) << 6)
    }

    /// The packets that are complete by now. The rest of `buffer` comes with the next one.
    public func encode(_ buffer: AVAudioPCMBuffer) throws -> Data { try convert(buffer) }

    /// What the encoder still holds. Nothing can be encoded after this.
    public func finish() throws -> Data { try convert(nil) }

    private func convert(_ buffer: AVAudioPCMBuffer?) throws -> Data {
        var packets = Data()
        var isTaken = false
        let output = AVAudioCompressedBuffer(format: converter.outputFormat, packetCapacity: 16, maximumPacketSize: converter.maximumOutputPacketSize)
        while true {
            var problem: NSError?
            let status = converter.convert(to: output, error: &problem) { _, status in
                guard let buffer else {
                    status.pointee = .endOfStream
                    return nil
                }
                status.pointee = isTaken ? .noDataNow : .haveData
                defer { isTaken = true }
                return isTaken ? nil : buffer
            }
            if status == .error { throw problem ?? Problem.encoderFailed }
            if output.packetCount > 0, let descriptions = output.packetDescriptions {
                for description in UnsafeBufferPointer(start: descriptions, count: Int(output.packetCount)) {
                    let size = Int(description.mDataByteSize)
                    packets.append(header(size: size))
                    packets.append(Data(bytes: output.data + Int(description.mStartOffset), count: size))
                }
            }
            if status != .haveData || output.packetCount == 0 { return packets }
        }
    }

    private func header(size: Int) -> Data {
        let length = size + Self.headerSize
        return Data([
            0xFF, 0xF1, format.0, format.1 | UInt8(length >> 11 & 0x3), UInt8(length >> 3 & 0xFF), UInt8(length & 0x7) << 5 | 0x1F, 0xFC,
        ])
    }

    private static let headerSize = 7

    /// How many packets this is. Nil when it isn't whole packets.
    static func packetCount(in data: Data) -> Int? {
        var (count, rest) = (0, data[...])
        while !rest.isEmpty {
            guard rest.count >= headerSize, rest[rest.startIndex] == 0xFF, rest[rest.startIndex + 1] & 0xF6 == 0xF0 else { return nil }
            let bytes = [3, 4, 5].map { Int(rest[rest.startIndex + $0]) }
            let length = (bytes[0] & 0x3) << 11 | bytes[1] << 3 | bytes[2] >> 5
            guard length >= headerSize, length <= rest.count else { return nil }
            rest = rest.dropFirst(length)
            count += 1
        }
        return count
    }
}
#endif
