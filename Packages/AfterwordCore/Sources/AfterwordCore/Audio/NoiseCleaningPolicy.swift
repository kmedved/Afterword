import Foundation

/// Background Noise Cleaner, automatic (CBT-86): a recording is cleaned before transcription only
/// when it is measurably noisy and its engine is one the cleaner helps.
///
/// Measured on the noisy Watch/cafe mini-suite (6–10 dB SNR, docs/DECISIONS.md, "Real-world
/// Afterword mini-suite"): LocalVQE took Fluid Speech Pro (Parakeet) from 5.26% to 4.39% wrong, left
/// Cohere 2B at 0%, and made Cohere Nano (7.02% → 8.77%) and Whisper Large v3 Turbo
/// (8.77% → 11.40%) worse. So only Parakeet recordings are cleaned, and only noisy ones.
public enum NoiseCleaningPolicy {
    /// Speech this close to the noise floor (dB) counts as noisy. The suite's clips were 6–10 dB.
    public static let noisySNRdB: Double = 12
    /// Seconds read to estimate the noise (from the start of the recording).
    public static let estimateSeconds: Double = 300

    /// Engines the cleaner measurably helps.
    public static func helps(engineID: String) -> Bool {
        engineID == ParakeetModelCatalog.engineID
    }

    /// Whether an automatic job cleans: a helped engine and an estimated SNR under `noisySNRdB`.
    /// No estimate (unreadable audio, silence) never cleans.
    public static func shouldClean(engineID: String, snrDB: Double?) -> Bool {
        guard helps(engineID: engineID), let snrDB else { return false }
        return snrDB < noisySNRdB
    }

    /// Speech level over the noise floor, in dB, from 16-bit-or-float mono samples: 20 ms frames,
    /// the 90th percentile of frame level (speech) less the 10th (noise floor). Nil when there are
    /// too few frames or the audio is digital silence.
    public static func estimateSNR(samples: [Float], sampleRate: Double) -> Double? {
        let frame = max(1, Int(sampleRate * 0.02))
        guard samples.count >= frame * 25 else { return nil }
        var levels: [Double] = []
        levels.reserveCapacity(samples.count / frame)
        var start = 0
        while start + frame <= samples.count {
            var sum: Double = 0
            for index in start..<(start + frame) {
                let value = Double(samples[index])
                sum += value * value
            }
            let meanSquare = sum / Double(frame)
            if meanSquare > 1e-12 { levels.append(10 * log10(meanSquare)) }
            start += frame
        }
        guard levels.count >= 25 else { return nil }
        levels.sort()
        let floor = levels[levels.count / 10]
        let speech = levels[(levels.count * 9) / 10]
        return speech - floor
    }
}
