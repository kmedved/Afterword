#if canImport(AVFoundation) && !os(watchOS)
import AVFoundation
import CryptoKit
import Foundation

/// Everything the importer learns by fully decoding a file once: decoded duration, a hash of the decoded PCM, and
/// acoustic features. A successful analysis doubles as the "full decode" integrity check before commit.
public struct AudioAnalysis: Codable, Sendable, Equatable {
    /// 2: adds `movieDurationMs` (the container's playable duration, which honors edit lists).
    public static let currentVersion = 2

    public let version: Int
    public let fileSHA256: String
    public let byteCount: Int64
    public let durationMs: Int
    public let sampleRate: Double
    public let channelCount: Int
    public let frameCount: Int64
    /// SHA-256 of the decoded samples quantized to 16-bit, in file order; equal for re-wrapped copies of the same
    /// coded audio. Not trusted for near-silent audio.
    public let pcmSHA256: String
    /// SHA-256 of the MP4 `mdat` payload, when the file is MP4/QuickTime.
    public let payloadSHA256: String?
    public let mvhdCreationTime: Date?
    /// The MP4 movie duration from `mvhd`: what a player plays, edit lists included.
    public let movieDurationMs: Int?
    public let features: AudioFeatures

    public var isNearSilent: Bool { features.isNearSilent }
}

public enum AudioAnalyzerError: Error, Equatable, LocalizedError {
    case unreadable(String)
    case empty
    case truncated(decoded: Int64, expected: Int64)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let detail): return "unreadable audio (\(detail))"
        case .empty: return "no audio frames"
        case .truncated(let decoded, let expected): return "truncated audio (\(decoded) of \(expected) frames)"
        }
    }
}

public enum AudioAnalyzer {
    /// Decodes the whole file once. Throws when any part fails to decode, so a file that passes is fully readable.
    public static func analyze(_ url: URL, knownSHA256: String? = nil) throws -> AudioAnalysis {
        let sha = try knownSHA256 ?? AudioDigest.sha256Hex(fileURL: url)
        let byteCount = Int64((try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw AudioAnalyzerError.unreadable((error as NSError).domain + " \((error as NSError).code)")
        }
        let format = file.processingFormat
        guard file.length > 0, format.sampleRate > 0 else { throw AudioAnalyzerError.empty }

        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioFeatures.sampleRate, channels: 1, interleaved: false),
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: mono, to: target) else {
            throw AudioAnalyzerError.unreadable("converter")
        }

        let extractor = AudioFeatureExtractor()
        var hasher = SHA256()
        let chunk: AVAudioFrameCount = 1 << 16
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
              let monoBuffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: chunk) else {
            throw AudioAnalyzerError.unreadable("buffer")
        }
        let channels = Int(format.channelCount)
        var decoded: Int64 = 0
        var quantized = [Int16](repeating: 0, count: Int(chunk) * max(1, channels))
        let ratio = AudioFeatures.sampleRate / format.sampleRate
        let outCapacity = AVAudioFrameCount(Double(chunk) * ratio) + 1_024
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCapacity) else {
            throw AudioAnalyzerError.unreadable("buffer")
        }

        while file.framePosition < file.length {
            let request = AVAudioFrameCount(min(Int64(chunk), file.length - file.framePosition))
            do {
                try file.read(into: buffer, frameCount: request)
            } catch {
                // eofErr on a file whose header promised more frames: a damaged file, not the normal end.
                if decoded + Int64(format.sampleRate / 2) >= file.length { break }
                throw AudioAnalyzerError.unreadable((error as NSError).domain + " \((error as NSError).code)")
            }
            let frames = Int(buffer.frameLength)
            if frames == 0 { break }
            decoded += Int64(frames)
            guard let data = buffer.floatChannelData else { throw AudioAnalyzerError.unreadable("format") }

            // PCM hash: interleaved, 16-bit quantized (stable across re-wrapping, independent of float noise).
            for f in 0..<frames {
                for c in 0..<channels {
                    let v = max(-1, min(1, data[c][f]))
                    quantized[f * channels + c] = Int16((v * 32_767).rounded())
                }
            }
            quantized.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw.prefix(frames * channels * 2)))
            }

            // Downmix to mono, resample to 8 kHz, feed the feature extractor.
            monoBuffer.frameLength = AVAudioFrameCount(frames)
            let m = monoBuffer.floatChannelData![0]
            for f in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += data[c][f] }
                m[f] = sum / Float(channels)
            }
            var fed = false
            outBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
                if fed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                outStatus.pointee = .haveData
                return monoBuffer
            }
            if status == .error { throw AudioAnalyzerError.unreadable("resample") }
            if outBuffer.frameLength > 0 {
                extractor.append(UnsafeBufferPointer(start: outBuffer.floatChannelData![0], count: Int(outBuffer.frameLength)))
            }
        }
        guard decoded > 0 else { throw AudioAnalyzerError.empty }
        // AAC priming/remainder can shave a few frames; anything more means a damaged file.
        if decoded + Int64(format.sampleRate / 2) < file.length {
            throw AudioAnalyzerError.truncated(decoded: decoded, expected: file.length)
        }

        var mp4: MediaInspector.MP4Summary?
        if MediaInspector.isMP4Family(url) {
            mp4 = try? MediaInspector.inspectMP4(url)
        }
        return AudioAnalysis(
            version: AudioAnalysis.currentVersion,
            fileSHA256: sha,
            byteCount: byteCount,
            durationMs: Int((Double(decoded) / format.sampleRate * 1_000).rounded()),
            sampleRate: format.sampleRate,
            channelCount: channels,
            frameCount: decoded,
            pcmSHA256: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
            payloadSHA256: mp4?.mdatPayloadSHA256,
            mvhdCreationTime: mp4?.creationTime,
            movieDurationMs: mp4?.movieDurationSeconds.map { Int(($0 * 1_000).rounded()) },
            features: extractor.finish()
        )
    }

    /// Cached analysis keyed by file SHA-256 under `cacheDirectory` (private; contains no audio or text).
    public static func analyze(_ url: URL, sha256: String, cacheDirectory: URL?) throws -> AudioAnalysis {
        if let cacheDirectory {
            let cacheURL = cacheDirectory.appendingPathComponent("\(sha256).analysis.json")
            if let data = try? Data(contentsOf: cacheURL),
               let cached = try? AfterwordJSONCoding.makeDecoder().decode(AudioAnalysis.self, from: data),
               cached.version == AudioAnalysis.currentVersion, cached.fileSHA256 == sha256 {
                return cached
            }
            let analysis = try analyze(url, knownSHA256: sha256)
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            if let data = try? AfterwordJSONCoding.makeEncoder().encode(analysis) {
                try? data.write(to: cacheURL, options: .atomic)
            }
            return analysis
        }
        return try analyze(url, knownSHA256: sha256)
    }
}
#endif
