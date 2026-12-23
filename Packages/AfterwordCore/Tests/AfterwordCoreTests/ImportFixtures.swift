#if canImport(AVFoundation)
import Accelerate
import AVFoundation
import Foundation
@testable import AfterwordCore

/// Synthetic audio for import tests. Nothing here is real speech or private audio: "speech" is a deterministic
/// sequence of tone clusters with syllable-like envelopes and pauses, so fingerprints have structure to match.
enum ImportFixtures {
    struct Generator {
        var state: UInt64

        init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }

        mutating func next() -> Double {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Double(state % 1_000_000) / 1_000_000
        }
    }

    /// Mono float samples at `sampleRate`: alternating "syllables" and pauses. Each syllable is a harmonic pulse
    /// train (pitch 90–250 Hz) shaped by two random formants plus a little breath noise, so energy spreads across
    /// the speech band like a voice does, from a seeded generator.
    static func speechLike(seconds: Double, seed: UInt64, sampleRate: Double = 16_000) -> [Float] {
        var rng = Generator(seed: seed)
        let total = Int(seconds * sampleRate)
        var samples = [Float](repeating: 0, count: total)
        var position = 0
        while position < total {
            let syllable = Int((0.08 + rng.next() * 0.22) * sampleRate)
            let f0 = 90 + rng.next() * 160
            let f1 = 300 + rng.next() * 600, f2 = 900 + rng.next() * 1_600
            let amp = 0.2 + rng.next() * 0.3
            var harmonics: [(freq: Double, gain: Double)] = []
            var k = 1.0
            while f0 * k < 3_600 {
                let f = f0 * k
                let g = exp(-pow((f - f1) / 180, 2)) + 0.7 * exp(-pow((f - f2) / 260, 2)) + 0.05
                harmonics.append((f, g))
                k += 1
            }
            let norm = harmonics.reduce(0) { $0 + $1.gain }
            // Vectorized: a loop per harmonic and sample takes seconds in an unoptimized test build.
            let audible = min(syllable, total - position)
            let ramp = (0..<audible).map { 2 * .pi * Double($0) }
            var voice = [Double](repeating: 0, count: audible)
            for h in harmonics {
                vDSP.add(multiplication: (vForce.sin(vDSP.multiply(h.freq / sampleRate, ramp)), h.gain), voice, result: &voice)
            }
            let envelope = vForce.cos(vDSP.divide(ramp, Double(syllable)))
            for i in 0..<audible {
                let v = voice[i] / norm + 0.05 * (rng.next() * 2 - 1)
                samples[position + i] = Float(amp * (0.5 - 0.5 * envelope[i]) * v)
            }
            position += syllable
            let pause = rng.next() < 0.15 ? 0.4 + rng.next() * 0.8 : 0.02 + rng.next() * 0.25
            position += Int(pause * sampleRate)
        }
        // Quiet room tone between syllables, as a real microphone would hear.
        var room = Generator(seed: seed ^ 0xABCDEF)
        for i in 0..<total { samples[i] += 0.002 * Float(room.next() * 2 - 1) }
        return samples
    }

    /// The same scene through a different microphone: low-passed, attenuated, with independent noise and a delay.
    static func otherMicrophone(_ source: [Float], delaySamples: Int, seed: UInt64, noise: Float = 0.02, gain: Float = 0.6) -> [Float] {
        var rng = Generator(seed: seed)
        var out = [Float](repeating: 0, count: source.count + delaySamples)
        var lp: Float = 0
        for i in 0..<source.count {
            lp = 0.6 * lp + 0.4 * source[i]
            out[i + delaySamples] = gain * lp
        }
        for i in 0..<out.count { out[i] += noise * Float(rng.next() * 2 - 1) }
        return out
    }

    static func noise(seconds: Double, seed: UInt64, level: Float, sampleRate: Double = 16_000) -> [Float] {
        var rng = Generator(seed: seed)
        return (0..<Int(seconds * sampleRate)).map { _ in level * Float(rng.next() * 2 - 1) }
    }

    /// Writes AAC-in-MP4 (`.m4a`) at `bitRate`.
    @discardableResult
    static func writeM4A(_ samples: [Float], to url: URL, sampleRate: Double = 16_000, bitRate: Int = 32_000) throws -> URL {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate
        ]
        try? FileManager.default.removeItem(at: url)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let chunk = 16_384
            var offset = 0
            while offset < samples.count {
                let count = min(chunk, samples.count - offset)
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
                buffer.frameLength = AVAudioFrameCount(count)
                samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress! + offset, count: count) }
                try file.write(from: buffer)
                offset += count
            }
        }
        return url
    }

    /// Writes 16-bit AIFF (uncompressed).
    @discardableResult
    static func writeAIFF(_ samples: [Float], to url: URL, sampleRate: Double = 16_000) throws -> URL {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: true,
            AVLinearPCMIsFloatKey: false
        ]
        try? FileManager.default.removeItem(at: url)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            try file.write(from: buffer)
        }
        return url
    }

    /// Re-wraps an MP4 without touching the coded audio: rewrites the `mvhd` creation time and appends a
    /// Just Press Record–style `JPR2` user-data box (as JPR's own archive does).
    static func rewrap(_ source: URL, to destination: URL, creationTime: Date, jprJSON: [String: Any]? = nil) throws {
        var data = try Data(contentsOf: source)
        let handle = try FileHandle(forReadingFrom: source)
        let size = try handle.seekToEnd()
        let (boxes, _) = try MediaInspector.topLevelBoxes(handle, fileSize: size)
        try handle.close()
        if let moov = boxes.first(where: { $0.type == "moov" }) {
            let moovPayload = data.subdata(in: Int(moov.payloadOffset)..<Int(moov.offset + moov.size))
            if let range = moovPayload.range(of: Data("mvhd".utf8)) {
                let mvhdStart = Int(moov.payloadOffset) + range.upperBound   // version byte
                let version = data[mvhdStart]
                let seconds = UInt64(creationTime.timeIntervalSince1970 + MediaInspector.quickTimeEpochOffset)
                if version == 0 {
                    var be = UInt32(seconds).bigEndian
                    withUnsafeBytes(of: &be) { data.replaceSubrange((mvhdStart + 4)..<(mvhdStart + 8), with: $0) }
                } else {
                    var be = seconds.bigEndian
                    withUnsafeBytes(of: &be) { data.replaceSubrange((mvhdStart + 4)..<(mvhdStart + 12), with: $0) }
                }
            }
        }
        if let jprJSON {
            let payload = try JSONSerialization.data(withJSONObject: jprJSON)
            var size = UInt32(payload.count + 8).bigEndian
            var box = Data()
            withUnsafeBytes(of: &size) { box.append(contentsOf: $0) }
            box.append(Data("JPR2".utf8))
            box.append(payload)
            data.append(box)
        }
        try data.write(to: destination)
    }

    static func tempDirectory(_ name: String = "AfterwordImportTests") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
#endif
