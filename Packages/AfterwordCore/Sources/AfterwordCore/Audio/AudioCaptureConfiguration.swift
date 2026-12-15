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
    /// Archive container if a downstream reader requires off-Watch passthrough remuxing.
    public static let archivedM4AFilename = "audio.m4a"
    public static let allowedExtensions: Set<String> = ["aac", "caf", "m4a"]
    /// Extra containers a bulk import may keep byte-for-byte (original AIFF, opt-in MP3) instead of transcoding.
    /// Kept apart from `allowedExtensions` so single-file imports still transcode these to ADTS `.aac`. Builds
    /// older than manifest v3 refuse these filenames, so approve uploads only after every device is updated.
    public static let archivalImportExtensions: Set<String> = ["aiff", "aif", "mp3", "wav"]

    public let sampleRateHz: Double
    public let bitRateBps: Int
    public let channelCount: Int

    public init(
        sampleRateHz: Double = 24_000,
        bitRateBps: Int = 48_000,
        channelCount: Int = 1
    ) {
        self.sampleRateHz = sampleRateHz
        self.bitRateBps = bitRateBps
        self.channelCount = channelCount
    }

    public static let voiceDefault = AudioCaptureConfiguration()

    public var estimatedBytesPerMinute: Int {
        (bitRateBps / 8) * 60
    }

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

    public static func sha256Hex(fileURL: URL, chunkSize: Int = 64 * 1024) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty {
                break
            }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func isValidSHA256Hex(_ string: String) -> Bool {
        guard string.count == 64 else { return false }
        return string.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102) || (byte >= 65 && byte <= 70)
        }
    }
}
