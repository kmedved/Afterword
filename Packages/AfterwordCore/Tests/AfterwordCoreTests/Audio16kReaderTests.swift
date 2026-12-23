@testable import AfterwordCore
import AVFoundation
import Testing

@Suite("Reading recordings as 16 kHz mono")
struct Audio16kReaderTests {
    /// 5 s of a quiet stereo tone at 48 kHz, as an ADTS `.aac` like the app's own recordings.
    private static func recording() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reader-\(UUID().uuidString).aac")
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 96_000,
        ])
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 5 * 48_000))
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<2 {
            for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![channel][i] = 0.2 * sin(Float(i) * 0.05) }
        }
        try file.write(from: buffer)
        file.close()
        return url
    }

    @Test("A damaged last packet ends the recording instead of failing it; every sample before it is kept")
    func damagedEnd() throws {
        let url = try Self.recording()
        defer { try? FileManager.default.removeItem(at: url) }
        let whole = try Audio16kReader.load(url)
        #expect(abs(whole.count - 5 * 16_000) < 2_000)

        var bytes = try Data(contentsOf: url)
        for i in (bytes.count - 900)..<bytes.count { bytes[i] = UInt8(truncatingIfNeeded: i &* 97 &+ 13) }
        try bytes.write(to: url)
        // `AVAudioFile` itself reports an error at the end of this file.
        #expect(throws: (any Error).self) {
            let file = try AVAudioFile(forReading: url)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1_024))
            while file.framePosition < file.length { try file.read(into: buffer) }
        }
        let damaged = try Audio16kReader.load(url)
        #expect(damaged.count > whole.count - 4_000 && damaged.count <= whole.count)
    }
}
