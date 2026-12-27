import CryptoKit
import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

public struct AudioCaptureConfiguration: Sendable, Equatable, Hashable {
    /// Primary crash-safe streaming capture format (ADTS AAC), confirmed in Spike 0.
    public static let adtsAACFilename = "audio.aac"
    /// Constant-bitrate fallback container (e.g., IMA4 or LPCM in CAF) if ADTS is unsupported.
    public static let constantBitrateCAFFilename = "audio.caf"
    public static let allowedExtensions: Set<String> = ["aac", "caf", "m4a"]
    /// Extra containers a bulk import may keep byte-for-byte (original AIFF, opt-in MP3) instead of transcoding.
    /// Kept apart from `allowedExtensions` so single-file imports still transcode these to ADTS `.aac`. Builds
    /// older than manifest v3 refuse these filenames, so approve uploads only after every device is updated.
    public static let archivalImportExtensions: Set<String> = ["aiff", "aif", "mp3", "wav"]

    public var sampleRateHz: Double = 24_000
    public var bitRateBps = 48_000
    public var channelCount = 1

    public static let voiceDefault = AudioCaptureConfiguration()
    /// A call on a Mac (`RecordingAudioLayout.stereoMeOthers`): the same crash-safe ADTS AAC with two channels, each at
    /// `voiceDefault`'s bit rate. About 43 MB an hour.
    public static let callStereo = AudioCaptureConfiguration(bitRateBps: 96_000, channelCount: 2)

    #if canImport(AVFoundation)
    public func avAudioRecorderAACSettings() -> [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: sampleRateHz,
            AVNumberOfChannelsKey: channelCount,
            AVEncoderBitRateKey: bitRateBps,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
    }

    /// A new ADTS `.aac` at `url`, written as non-interleaved `Float`.
    public func makeADTSFile(at url: URL) throws -> AVAudioFile {
        try AVAudioFile(forWriting: url, settings: avAudioRecorderAACSettings(), commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    /// Fixed 16 kHz mono signed 16-bit PCM preset for the CAF fallback.
    public func avAudioRecorderConstantBitrateCAFSettings() -> [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }
    #endif
}

public enum AudioDigest {
    public static func sha256Hex(data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(fileURL: URL, chunkSize: Int = 1024 * 1024) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        // `read` autoreleases its buffers: without a pool per chunk the whole file stays in memory until the end.
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func isValidSHA256Hex(_ string: String) -> Bool {
        guard string.count == 64 else { return false }
        return string.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102) || (byte >= 65 && byte <= 70)
        }
    }
}
