#if !os(watchOS)
import AfterwordCore
import AVFAudio
@preconcurrency import CoreML
import FluidAudio
import Foundation

/// Quality preset for Afterword's built-in neural voice denoiser (LocalVQE).
enum DenoiseQuality: String, CaseIterable, Identifiable, Sendable {
    /// LocalVQE v1.3 (4.8M params) — strongest wind, fan, café chatter, and room-echo removal.
    case best = "v1.3"
    /// LocalVQE v1.2 (1.3M params) — ~4× lighter compute for battery-conscious iPhone runs.
    case fast = "v1.2"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .best: return "Best Quality (v1.3)"
        case .fast: return "Fast & Light (v1.2)"
        }
    }

    var shortLabel: String {
        switch self {
        case .best: return "Best Quality"
        case .fast: return "Fast & Light"
        }
    }

    var approximateSizeLabel: String {
        switch self {
        case .best: return "~20 MB"
        case .fast: return "~6 MB"
        }
    }

    var variant: LocalVqeVariant {
        switch self {
        case .best: return .v13
        case .fast: return .v12
        }
    }

    static var recommendedDefault: DenoiseQuality {
        #if os(iOS)
        return .fast
        #else
        return .best
        #endif
    }

    static func resolve(_ raw: String) -> DenoiseQuality {
        DenoiseQuality(rawValue: raw) ?? recommendedDefault
    }
}

/// Output of a non-destructive background noise cleaning pass.
/// Callers must delete `tempDirectoryURL` once transcription (and optional diarization) completes.
struct DenoiseResult: Sendable {
    let audioURL: URL
    let tempDirectoryURL: URL
    let quality: DenoiseQuality
    let durationSeconds: Double
    let processingSeconds: Double
    let inputRMSdB: Double
    let outputRMSdB: Double
    let usedFallbackOriginalPCM: Bool
}

/// Non-destructive, bounded-memory neural speech enhancement service powered by FluidAudio's LocalVQE.
///
/// Design guarantees:
/// - **Never modifies archived audio:** writes a temporary 16 kHz mono 16-bit PCM WAV file for ASR/diarization.
/// - **Bounded RAM on multi-hour recordings:** streams 4-second chunks through `LocalVqeStream`, never
///   loading an entire recording into memory.
/// - **Zero timestamp drift:** `LocalVqeStream` compensates for its 16 ms algorithmic delay and `flush()`
///   drains the exact tail so output sample count matches input sample count 1:1.
/// - **Offline-first after download:** once downloaded under `Application Support/Afterword/Models/Denoiser`
///   (excluded from iCloud backups), loads directly from disk without touching the network.
actor AudioDenoiseService {
    enum DenoiseError: LocalizedError {
        case unreadableAudio(String)
        case emptyAudio
        case modelUnavailable(String)
        case insufficientDiskSpace(neededBytes: Int64)
        case noEnhancedOutput

        var errorDescription: String? {
            switch self {
            case .unreadableAudio(let detail):
                return "Could not decode audio for noise cleaning: \(detail)"
            case .emptyAudio:
                return "Audio file contains no samples to clean."
            case .noEnhancedOutput:
                return "The noise cleaner produced no audio."
            case .modelUnavailable(let detail):
                return "Noise cleaner model is unavailable: \(detail)"
            case .insufficientDiskSpace(let needed):
                let formatted = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
                return "Not enough free storage to clean background noise (needs about \(formatted))."
            }
        }
    }

    static let targetSampleRate: Double = Double(LocalVqeManager.sampleRate) // 16,000 Hz
    static let temporaryDirectoryPrefix = "AfterwordDenoise-"
    /// 4 seconds per streaming chunk (250 × 256-sample hops; <2 MB live buffer footprint).
    private static let streamChunkSamples: Int = 64_000

    private let modelsRootURL: URL
    private let log: AppLog
    private var loadedQuality: DenoiseQuality?
    private var loadedManager: LocalVqeManager?
    private var busyQualities: Set<DenoiseQuality> = []
    private var activeDenoiseCount: Int = 0

    init(modelsRootURL: URL, log: AppLog) {
        self.modelsRootURL = modelsRootURL
        self.log = log
        try? modelsRootURL.createBackupExcludedDirectory()
        Self.sweepStaleTemporaryOutputs()
    }

    /// Removes cleaned WAVs left behind by a crash/kill mid-transcription (~115 MB per hour of audio).
    /// Runs once per process at service creation, before any denoise pass can have started.
    private static func sweepStaleTemporaryOutputs() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix(temporaryDirectoryPrefix) {
            try? fm.removeItem(at: entry)
        }
    }

    private static func availableTemporaryCapacity() -> Int64? {
        let values = try? FileManager.default.temporaryDirectory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        )
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// 85% neural denoiser + 15% phase-aligned original audio cuts noise power by ~16.5 dB while
    /// preserving delicate consonants/attack transients and avoiding dead digital silence that trips ASR VAD.
    private static let wetMix: Float = 0.85
    private static let dryMix: Float = 0.15

    /// Empirical M5 Max benchmark: `.cpuOnly` is bit-identical to `.cpuAndGPU` (-144 dB diff),
    /// avoids a ~2.3s Metal GPU shader compilation stall on cold load (0.27s vs 2.58s),
    /// preserves full fp32 recurrent precision, and executes safely in iOS background tasks.
    private static func config(for quality: DenoiseQuality) -> LocalVqeConfig {
        LocalVqeConfig(variant: quality.variant, chunk: .batch256ms, computeUnits: .cpuOnly)
    }

    private func repoDirectory() -> URL {
        modelsRootURL.appendingPathComponent(Repo.localVqe.folderName, isDirectory: true)
    }

    private func modelBundleURL(for quality: DenoiseQuality) -> URL {
        let fileName = ModelNames.LocalVQE.modelFile(variant: quality.variant, chunk: .batch256ms)
        return repoDirectory().appendingPathComponent(fileName, isDirectory: true)
    }

    func isModelInstalled(quality: DenoiseQuality) -> Bool {
        let bundle = modelBundleURL(for: quality)
        return FileManager.default.fileExists(atPath: bundle.appendingPathComponent("coremldata.bin").path)
            && !bundle.containsPartialDownload
    }

    func installedQualities() -> Set<DenoiseQuality> {
        Set(DenoiseQuality.allCases.filter { isModelInstalled(quality: $0) })
    }

    /// Downloads (if needed) and compiles the LocalVQE model for `quality` into `modelsRootURL`.
    func downloadModel(
        quality: DenoiseQuality,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard !busyQualities.contains(quality) else {
            throw DenoiseError.modelUnavailable("Noise cleaner model '\(quality.shortLabel)' is already being updated.")
        }
        busyQualities.insert(quality)
        defer { busyQualities.remove(quality) }

        try? modelsRootURL.createBackupExcludedDirectory()
        let config = Self.config(for: quality)
        let fileName = ModelNames.LocalVQE.modelFile(variant: quality.variant, chunk: .batch256ms)
        let variantKey = ModelNames.LocalVQE.variantKey(variant: quality.variant, chunk: .batch256ms)

        log.info("Downloading LocalVQE noise cleaner model '\(quality.rawValue)' (\(fileName))")
        let models = try await ModelHub.loadModels(
            .localVqe,
            modelNames: [fileName],
            directory: modelsRootURL,
            computeUnits: config.computeUnits,
            variant: variantKey,
            progressHandler: { progress in
                let fraction = min(max(progress.fractionCompleted.isFinite ? progress.fractionCompleted : 0, 0), 0.99)
                progressHandler(fraction)
            }
        )
        guard let mlModel = models[fileName] else {
            throw DenoiseError.modelUnavailable("\(fileName) missing after download.")
        }
        loadedManager = LocalVqeManager(config: config, model: mlModel)
        loadedQuality = quality
        progressHandler(1.0)
        log.info("Loaded LocalVQE noise cleaner model '\(quality.rawValue)'")
    }

    func removeModel(quality: DenoiseQuality) throws {
        guard !busyQualities.contains(quality), activeDenoiseCount == 0 else {
            throw DenoiseError.modelUnavailable("Noise cleaner model '\(quality.shortLabel)' is currently in use.")
        }
        if loadedQuality == quality {
            loadedManager = nil
            loadedQuality = nil
        }
        let bundleURL = modelBundleURL(for: quality)
        if FileManager.default.fileExists(atPath: bundleURL.path) {
            try FileManager.default.removeItem(at: bundleURL)
            log.info("Removed LocalVQE noise cleaner model '\(quality.rawValue)'")
        }
    }

    func unloadCachedManager() {
        guard activeDenoiseCount == 0 else { return }
        loadedManager = nil
        loadedQuality = nil
    }

    /// Streams `sourceURL` through LocalVQE noise suppression + dereverberation and writes a temporary
    /// sample-aligned 16 kHz mono 16-bit PCM WAV file without modifying the original audio.
    /// `temporaryRoot` puts that file under another folder than the system temp folder (the ASR bench's private
    /// gold set keeps excerpt-derived audio inside its vault); nil keeps the system temp folder.
    func denoiseToTemporaryWAV(
        from sourceURL: URL,
        quality: DenoiseQuality,
        temporaryRoot: URL? = nil,
        downloadProgressHandler: (@Sendable (Double) -> Void)? = nil,
        processingProgressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> DenoiseResult {
        try Task.checkCancellation()
        activeDenoiseCount += 1
        defer { activeDenoiseCount = max(0, activeDenoiseCount - 1) }
        let startWall = Date()
        let manager = try await loadManager(quality: quality, downloadProgressHandler: downloadProgressHandler)
        try Task.checkCancellation()

        let fm = FileManager.default
        let tempDir = (temporaryRoot ?? fm.temporaryDirectory)
            .appendingPathComponent("\(Self.temporaryDirectoryPrefix)\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let outputURL = tempDir.appendingPathComponent("cleaned.wav")

        do {
            let reader: Audio16kReader
            do {
                reader = try Audio16kReader(sourceURL, chunkFrames: Self.streamChunkSamples)
            } catch {
                throw DenoiseError.unreadableAudio(error.localizedDescription)
            }
            guard reader.duration > 0 else { throw DenoiseError.emptyAudio }

            // 16-bit mono 16 kHz WAV = 32 KB/s (budget 2× for optional peak-safe normalization pass).
            let estimatedOutputBytes = Int64(reader.duration * Self.targetSampleRate * 2) + 1_048_576
            if let available = Self.availableTemporaryCapacity(), available < (estimatedOutputBytes * 2) + 50 * 1_048_576 {
                throw DenoiseError.insufficientDiskSpace(neededBytes: estimatedOutputBytes * 2)
            }

            let outputFile = try Self.makeWAV(at: outputURL)
            let stream = try await manager.makeStream()
            /// Input not yet blended with its enhanced samples, which lag by the model's 16 ms delay.
            var pendingDry: [Float] = []
            var inputSumSq: Double = 0
            var wetSumSq: Double = 0
            var totalSamplesIn = 0
            var totalSamplesOut = 0
            var levels = SpeechLevels()

            func writeEnhancedSamples(_ enhanced: [Float]) throws {
                let blended = enhanced.indices.map { i -> Float in
                    let wet = Self.clamped(enhanced[i])
                    wetSumSq += Double(wet) * Double(wet)
                    let dry = i < pendingDry.count ? pendingDry[i] : 0
                    let sample = Self.clamped(wet * Self.wetMix + dry * Self.dryMix)
                    levels.add(sample)
                    return sample
                }
                pendingDry.removeFirst(min(enhanced.count, pendingDry.count))
                totalSamplesOut += enhanced.count
                try Self.append(blended, to: outputFile)
            }

            while let chunk = try Self.nextChunk(of: reader) {
                try Task.checkCancellation()
                for sample in chunk { inputSumSq += Double(sample) * Double(sample) }
                totalSamplesIn += chunk.count
                pendingDry += chunk
                try writeEnhancedSamples(await stream.enhance(mic: chunk, reference: [Float](repeating: 0, count: chunk.count)))
                processingProgressHandler?(min(reader.progress, 0.98))
            }
            guard totalSamplesIn > 0 else {
                throw DenoiseError.emptyAudio
            }

            // Flush the exact 16 ms delay tail so total output length == total input length (0 ms timestamp drift).
            try writeEnhancedSamples(await stream.flush())
            guard totalSamplesOut > 0 else {
                throw DenoiseError.noEnhancedOutput
            }
            if totalSamplesOut != totalSamplesIn {
                // LocalVQE guarantees 1:1 alignment; a mismatch would shift every downstream timestamp.
                log.warning("LocalVQE sample count mismatch (in=\(totalSamplesIn), out=\(totalSamplesOut)); timestamps may drift")
            }
            // Finalizes the WAV header on disk before any downstream reader opens `outputURL`.
            outputFile.close()
            processingProgressHandler?(1.0)

            let inputRMS = sqrt(inputSumSq / Double(totalSamplesIn))
            let wetRMS = sqrt(wetSumSq / Double(totalSamplesOut))
            var outputRMS = sqrt(levels.sumSquares / Double(totalSamplesOut))
            let inputRMSdB = Self.rmsToDecibels(inputRMS)
            let durationSeconds = Double(totalSamplesIn) / Self.targetSampleRate

            // Safety guard: if LocalVQE collapsed non-silent audio by >34 dB (e.g. non-speech tone, severe
            // overload, or quiet distant speech the neural mask suppressed along with noise), preserve the
            // original audio. Applies down to quiet speech (~-50 dBFS), not just loud input.
            if inputRMS > 1e-4 && (wetRMS < 1e-6 || (inputRMS > 0.003 && wetRMS < inputRMS * 0.02)) {
                let outputRMSdB = Self.rmsToDecibels(wetRMS)
                log.warning("LocalVQE output fell below safety floor (in=\(String(format: "%.1f", inputRMSdB)) dBFS, wet=\(String(format: "%.1f", outputRMSdB)) dBFS); keeping original audio for transcription")
                try? fm.removeItem(at: outputURL)
                // Transcribe the archived original directly (read-only); no extra full-size copy that could
                // exhaust the temporary-space budget checked above. The caller only deletes `tempDir`.
                return DenoiseResult(
                    audioURL: sourceURL,
                    tempDirectoryURL: tempDir,
                    quality: quality,
                    durationSeconds: durationSeconds,
                    processingSeconds: Date().timeIntervalSince(startWall),
                    inputRMSdB: inputRMSdB,
                    outputRMSdB: outputRMSdB,
                    usedFallbackOriginalPCM: true
                )
            }

            let gain = levels.normalizingGain
            if let gain {
                let normalizedURL = tempDir.appendingPathComponent("cleaned-normalized.wav")
                try Self.applyGain(Float(gain), from: outputURL, to: normalizedURL)
                try fm.removeItem(at: outputURL)
                try fm.moveItem(at: normalizedURL, to: outputURL)
                outputRMS *= gain
            }

            let outputRMSdB = Self.rmsToDecibels(outputRMS)
            let elapsed = Date().timeIntervalSince(startWall)
            let rtf = durationSeconds > 0 ? elapsed / durationSeconds : 0
            let gainNote = gain.map { String(format: ", gain=+%.1f dB", 20 * log10($0)) } ?? ""
            log.info(
                "Denoised \(String(format: "%.1f", durationSeconds))s audio with LocalVQE \(quality.rawValue) in \(String(format: "%.2f", elapsed))s (RTF \(String(format: "%.3f", rtf)), in=\(String(format: "%.1f", inputRMSdB)) dBFS → out=\(String(format: "%.1f", outputRMSdB)) dBFS\(gainNote), samples \(totalSamplesIn)→\(totalSamplesOut))"
            )

            return DenoiseResult(
                audioURL: outputURL,
                tempDirectoryURL: tempDir,
                quality: quality,
                durationSeconds: durationSeconds,
                processingSeconds: elapsed,
                inputRMSdB: inputRMSdB,
                outputRMSdB: outputRMSdB,
                usedFallbackOriginalPCM: false
            )
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    private func loadManager(
        quality: DenoiseQuality,
        downloadProgressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> LocalVqeManager {
        if let loadedManager, loadedQuality == quality {
            return loadedManager
        }

        // A Settings-initiated download of the same model may be in flight (actor reentrancy):
        // wait for it instead of failing this transcription with "already being updated".
        while busyQualities.contains(quality) {
            try await Task.sleep(for: .milliseconds(250))
        }
        if let loadedManager, loadedQuality == quality {
            return loadedManager
        }

        // Offline-first load when already cached on disk.
        if isModelInstalled(quality: quality) {
            do {
                let manager = try LocalVqeManager(config: Self.config(for: quality), modelDirectory: repoDirectory())
                loadedManager = manager
                loadedQuality = quality
                return manager
            } catch {
                log.warning("Cached LocalVQE model failed local load (\(error.localizedDescription)); re-fetching via ModelHub")
            }
        }

        try await downloadModel(quality: quality) { fraction in
            downloadProgressHandler?(fraction)
        }

        guard let loadedManager else {
            throw DenoiseError.modelUnavailable("LocalVQE model did not finish loading.")
        }
        return loadedManager
    }

    // MARK: Samples

    private static func clamped(_ sample: Float) -> Float {
        sample.isFinite ? min(max(sample, -1), 1) : 0
    }

    private static func nextChunk(of reader: Audio16kReader) throws -> [Float]? {
        do {
            return try reader.next()?.map(clamped)
        } catch {
            throw DenoiseError.unreadableAudio(error.localizedDescription)
        }
    }

    /// Level of the cleaned audio as a whole, and of its speech alone: 100 ms frames above about -50 dBFS, so long
    /// silences never skew the gain.
    private struct SpeechLevels {
        private static let frameSize = 1_600
        private static let speechFloor = 0.003

        private(set) var sumSquares = 0.0
        private var peak: Float = 0
        private var frameSum = 0.0
        private var frameCount = 0
        private var speechSum = 0.0
        private var speechCount = 0

        mutating func add(_ sample: Float) {
            peak = max(peak, abs(sample))
            let square = Double(sample) * Double(sample)
            sumSquares += square
            frameSum += square
            frameCount += 1
            if frameCount == Self.frameSize { endFrame() }
        }

        private mutating func endFrame() {
            if frameCount > 0, sqrt(frameSum / Double(frameCount)) >= Self.speechFloor {
                speechSum += frameSum
                speechCount += frameCount
            }
            frameSum = 0
            frameCount = 0
        }

        /// Peak-safe gain for the audio so far, or nil when none is needed. After removing heavy noise, cleaned speech
        /// can sit very quiet (e.g. -30 dBFS), which causes ASR mel filterbanks to lose quiet syllables: this brings
        /// speech toward -18 dBFS (at most +18 dB, peaks at most -1 dBFS). Without any speech frame there is only
        /// silence or its noise floor, which is never boosted.
        var normalizingGain: Double? {
            var levels = self
            levels.endFrame()
            guard levels.speechCount > 0, peak > 1e-4 else { return nil }
            let speechRMS = sqrt(levels.speechSum / Double(levels.speechCount))
            guard speechRMS > 1e-5, speechRMS < 0.11 else { return nil }
            let gain = min(0.1259 / speechRMS, 0.891 / Double(peak), 8)
            return gain > 1.15 ? gain : nil
        }
    }

    // MARK: WAV files

    /// A new 16 kHz mono 16-bit WAV, written as `Float`.
    private static func makeWAV(at url: URL) throws -> AVAudioFile {
        try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: targetSampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    private static func append(_ samples: [Float], to file: AVAudioFile) throws {
        guard !samples.isEmpty else { return }
        let count = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
            throw DenoiseError.unreadableAudio("Could not allocate WAV write buffer.")
        }
        buffer.frameLength = count
        buffer.floatChannelData![0].update(from: samples, count: samples.count)
        try file.write(from: buffer)
    }

    private static func applyGain(_ gain: Float, from source: URL, to destination: URL) throws {
        let reader = try Audio16kReader(source, chunkFrames: streamChunkSamples)
        let output = try makeWAV(at: destination)
        while let chunk = try reader.next() {
            try Task.checkCancellation()
            try append(chunk.map { sample in
                let scaled = sample * gain
                return scaled.isFinite ? min(max(scaled, -0.98), 0.98) : 0
            }, to: output)
        }
        output.close()
    }

    private static func rmsToDecibels(_ rms: Double) -> Double {
        let clamped = max(rms, 1e-7)
        return 20.0 * log10(clamped)
    }
}
#endif
