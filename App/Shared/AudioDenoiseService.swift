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

    let modelsRootURL: URL
    private let log: AppLog
    private var loadedQuality: DenoiseQuality?
    private var loadedManager: LocalVqeManager?
    private var busyQualities: Set<DenoiseQuality> = []
    private var activeDenoiseCount: Int = 0

    init(modelsRootURL: URL, log: AppLog) {
        self.modelsRootURL = modelsRootURL
        self.log = log
        Self.ensureBackupExcludedDirectory(modelsRootURL)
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

    private static func ensureBackupExcludedDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }

    /// 85% neural denoiser + 15% phase-aligned original audio cuts noise power by ~16.5 dB while
    /// preserving delicate consonants/attack transients and avoiding dead digital silence that trips ASR VAD.
    private static let wetMix: Float = 0.85
    private static let dryMix: Float = 0.15

    private static var preferredComputeUnits: MLComputeUnits {
        // Empirical M5 Max benchmark: `.cpuOnly` is bit-identical to `.cpuAndGPU` (-144 dB diff),
        // avoids a ~2.3s Metal GPU shader compilation stall on cold load (0.27s vs 2.58s),
        // preserves full fp32 recurrent precision, and executes safely in iOS background tasks.
        return .cpuOnly
    }

    private func repoDirectory() -> URL {
        modelsRootURL.appendingPathComponent(Repo.localVqe.folderName, isDirectory: true)
    }

    private func modelBundleURL(for quality: DenoiseQuality) -> URL {
        let fileName = ModelNames.LocalVQE.modelFile(variant: quality.variant, chunk: .batch256ms)
        return repoDirectory().appendingPathComponent(fileName, isDirectory: true)
    }

    func isModelInstalled(quality: DenoiseQuality) -> Bool {
        let fm = FileManager.default
        let bundleURL = modelBundleURL(for: quality)
        let coremlData = bundleURL.appendingPathComponent("coremldata.bin")
        guard fm.fileExists(atPath: coremlData.path) else {
            return false
        }
        // Reject incomplete downloads that still contain `.partial` staging files.
        if let enumerator = fm.enumerator(at: bundleURL, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator {
                if fileURL.pathExtension == "partial" || fileURL.lastPathComponent.hasSuffix(".partial.etag") {
                    return false
                }
            }
        }
        return true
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

        Self.ensureBackupExcludedDirectory(modelsRootURL)
        let config = LocalVqeConfig(
            variant: quality.variant,
            chunk: .batch256ms,
            computeUnits: Self.preferredComputeUnits
        )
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

    func removeAllModels() throws {
        guard busyQualities.isEmpty, activeDenoiseCount == 0 else {
            throw DenoiseError.modelUnavailable("Noise cleaner is currently busy.")
        }
        loadedManager = nil
        loadedQuality = nil
        let dir = repoDirectory()
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
            log.info("Removed all LocalVQE noise cleaner models")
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
            let inputFile: AVAudioFile
            do {
                inputFile = try AVAudioFile(forReading: sourceURL)
            } catch {
                throw DenoiseError.unreadableAudio(error.localizedDescription)
            }
            let inputFormat = inputFile.processingFormat
            let totalInputFrames = inputFile.length
            guard totalInputFrames > 0, inputFormat.sampleRate > 0 else {
                throw DenoiseError.emptyAudio
            }

            // 16-bit mono 16 kHz WAV = 32 KB/s (budget 2× for optional peak-safe normalization pass).
            let estimatedOutputBytes = Int64((Double(totalInputFrames) / inputFormat.sampleRate) * Self.targetSampleRate * 2) + 1_048_576
            if let available = Self.availableTemporaryCapacity(), available < (estimatedOutputBytes * 2) + 50 * 1_048_576 {
                throw DenoiseError.insufficientDiskSpace(neededBytes: estimatedOutputBytes * 2)
            }

            guard let mono16kFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Self.targetSampleRate,
                channels: 1,
                interleaved: false
            ) else {
                throw DenoiseError.unreadableAudio("Could not construct 16 kHz mono PCM format.")
            }

            let wavSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Self.targetSampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            var outputFile: AVAudioFile? = try AVAudioFile(
                forWriting: outputURL,
                settings: wavSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )

            let stream = try await manager.makeStream()
            let zeroRefBuffer = [Float](repeating: 0, count: Self.streamChunkSamples)
            var pendingDry: [Float] = []
            pendingDry.reserveCapacity(Self.streamChunkSamples + LocalVqeManager.hopSize * 32)
            var inputSumSq: Double = 0
            var wetSumSq: Double = 0
            var outputSumSq: Double = 0
            var outputPeak: Float = 0
            var totalSamplesIn: Int64 = 0
            var totalSamplesOut: Int64 = 0
            // Track active-speech RMS in 100 ms frames (1,600 samples) so long silences never skew normalization.
            let activeFrameSize = 1_600
            let activeFrameFloor: Double = 0.003 // ~ -50 dBFS
            var currentFrameSumSq: Double = 0
            var currentFrameCount: Int = 0
            var activeSpeechSumSq: Double = 0
            var activeSpeechSamples: Int64 = 0

            func writeEnhancedSamples(_ enhanced: [Float]) throws {
                guard !enhanced.isEmpty, let file = outputFile else { return }
                let count = enhanced.count
                guard let writeBuf = AVAudioPCMBuffer(
                    pcmFormat: mono16kFormat,
                    frameCapacity: AVAudioFrameCount(count)
                ), let channelData = writeBuf.floatChannelData?[0] else {
                    throw DenoiseError.unreadableAudio("Could not allocate WAV write buffer.")
                }
                writeBuf.frameLength = AVAudioFrameCount(count)
                let availableDry = min(count, pendingDry.count)
                for i in 0..<count {
                    let rawWet = enhanced[i]
                    let wet: Float = rawWet.isFinite ? min(max(rawWet, -1.0), 1.0) : 0.0
                    wetSumSq += Double(wet) * Double(wet)
                    let dry: Float = i < availableDry ? pendingDry[i] : 0.0
                    let blended = (wet * Self.wetMix) + (dry * Self.dryMix)
                    let clean: Float = blended.isFinite ? min(max(blended, -1.0), 1.0) : 0.0
                    channelData[i] = clean
                    let absVal = abs(clean)
                    if absVal > outputPeak { outputPeak = absVal }
                    let sq = Double(clean) * Double(clean)
                    outputSumSq += sq
                    currentFrameSumSq += sq
                    currentFrameCount += 1
                    if currentFrameCount == activeFrameSize {
                        if sqrt(currentFrameSumSq / Double(activeFrameSize)) >= activeFrameFloor {
                            activeSpeechSumSq += currentFrameSumSq
                            activeSpeechSamples += Int64(activeFrameSize)
                        }
                        currentFrameSumSq = 0
                        currentFrameCount = 0
                    }
                }
                if availableDry > 0 {
                    pendingDry.removeFirst(availableDry)
                }
                totalSamplesOut += Int64(count)
                try file.write(from: writeBuf)
            }

            let needsConversion = !(
                inputFormat.sampleRate == mono16kFormat.sampleRate &&
                inputFormat.channelCount == 1 &&
                inputFormat.commonFormat == .pcmFormatFloat32 &&
                !inputFormat.isInterleaved
            )

            if !needsConversion {
                let readCap = AVAudioFrameCount(Self.streamChunkSamples)
                guard let readBuf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: readCap) else {
                    throw DenoiseError.unreadableAudio("Could not allocate audio read buffer.")
                }
                while inputFile.framePosition < totalInputFrames {
                    try Task.checkCancellation()
                    readBuf.frameLength = 0
                    try inputFile.read(into: readBuf, frameCount: readCap)
                    let count = Int(readBuf.frameLength)
                    if count == 0 { break }

                    var chunk = [Float](repeating: 0, count: count)
                    if let ptr = readBuf.floatChannelData?[0] {
                        for i in 0..<count {
                            let s = ptr[i]
                            let clean: Float = s.isFinite ? min(max(s, -1.0), 1.0) : 0.0
                            chunk[i] = clean
                            inputSumSq += Double(clean) * Double(clean)
                        }
                    }
                    totalSamplesIn += Int64(count)
                    pendingDry.append(contentsOf: chunk)
                    let ref = count == Self.streamChunkSamples ? zeroRefBuffer : [Float](repeating: 0, count: count)
                    let enhanced = try await stream.enhance(mic: chunk, reference: ref)
                    try writeEnhancedSamples(enhanced)

                    let progress = min(max(Double(inputFile.framePosition) / Double(totalInputFrames), 0), 0.98)
                    processingProgressHandler?(progress)
                }
            } else {
                guard let converter = AVAudioConverter(from: inputFormat, to: mono16kFormat) else {
                    throw DenoiseError.unreadableAudio("Unsupported sample-rate conversion to 16 kHz mono.")
                }
                converter.downmix = true
                let inputReadFrames: AVAudioFrameCount = 16_384
                let outChunkFrames = AVAudioFrameCount(Self.streamChunkSamples)
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: inputReadFrames),
                      let outBuf = AVAudioPCMBuffer(pcmFormat: mono16kFormat, frameCapacity: outChunkFrames) else {
                    throw DenoiseError.unreadableAudio("Could not allocate resampling buffers.")
                }

                var sourceReadError: Error?
                var reachedEOF = false

                while true {
                    try Task.checkCancellation()
                    var convertError: NSError?
                    outBuf.frameLength = 0
                    let status = converter.convert(to: outBuf, error: &convertError) { _, outStatus in
                        if reachedEOF || inputFile.framePosition >= totalInputFrames {
                            reachedEOF = true
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        do {
                            inBuf.frameLength = 0
                            try inputFile.read(into: inBuf, frameCount: inputReadFrames)
                            if inBuf.frameLength == 0 {
                                reachedEOF = true
                                outStatus.pointee = .endOfStream
                                return nil
                            }
                            outStatus.pointee = .haveData
                            return inBuf
                        } catch {
                            sourceReadError = error
                            reachedEOF = true
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                    }

                    if let sourceReadError {
                        throw DenoiseError.unreadableAudio(sourceReadError.localizedDescription)
                    }
                    if let convertError {
                        throw DenoiseError.unreadableAudio(convertError.localizedDescription)
                    }

                    let count = Int(outBuf.frameLength)
                    if count > 0, let ptr = outBuf.floatChannelData?[0] {
                        var chunk = [Float](repeating: 0, count: count)
                        for i in 0..<count {
                            let s = ptr[i]
                            let clean: Float = s.isFinite ? min(max(s, -1.0), 1.0) : 0.0
                            chunk[i] = clean
                            inputSumSq += Double(clean) * Double(clean)
                        }
                        totalSamplesIn += Int64(count)
                        pendingDry.append(contentsOf: chunk)
                        let ref = count == Self.streamChunkSamples ? zeroRefBuffer : [Float](repeating: 0, count: count)
                        let enhanced = try await stream.enhance(mic: chunk, reference: ref)
                        try writeEnhancedSamples(enhanced)

                        let progress = min(max(Double(inputFile.framePosition) / Double(totalInputFrames), 0), 0.98)
                        processingProgressHandler?(progress)
                    }

                    if status == .endOfStream || status == .error {
                        break
                    }
                }
            }

            guard totalSamplesIn > 0 else {
                throw DenoiseError.emptyAudio
            }

            // Flush the exact 16 ms delay tail so total output length == total input length (0 ms timestamp drift).
            let tail = try await stream.flush()
            try writeEnhancedSamples(tail)
            guard totalSamplesOut > 0 else {
                throw DenoiseError.noEnhancedOutput
            }
            if totalSamplesOut != totalSamplesIn {
                // LocalVQE guarantees 1:1 alignment; a mismatch would shift every downstream timestamp.
                log.warning("LocalVQE sample count mismatch (in=\(totalSamplesIn), out=\(totalSamplesOut)); timestamps may drift")
            }
            // Explicitly close and finalize the WAV header on disk before any downstream reader opens `outputURL`.
            outputFile = nil
            processingProgressHandler?(1.0)

            let inputRMS = sqrt(inputSumSq / Double(max(1, totalSamplesIn)))
            let wetRMS = sqrt(wetSumSq / Double(max(1, totalSamplesOut)))
            var outputRMS = sqrt(outputSumSq / Double(max(1, totalSamplesOut)))
            let inputRMSdB = Self.rmsToDecibels(inputRMS)
            let durationSeconds = Double(totalSamplesIn) / Self.targetSampleRate

            // Safety guard: if LocalVQE collapsed non-silent audio by >34 dB (e.g. non-speech tone, severe
            // overload, or quiet distant speech the neural mask suppressed along with noise), preserve the
            // original audio. Applies down to quiet speech (~-50 dBFS), not just loud input.
            var usedFallback = false
            if inputRMS > 1e-4 && (wetRMS < 1e-6 || (inputRMS > 0.003 && wetRMS < inputRMS * 0.02)) {
                let outputRMSdB = Self.rmsToDecibels(wetRMS)
                let elapsed = Date().timeIntervalSince(startWall)
                usedFallback = true
                log.warning("LocalVQE output fell below safety floor (in=\(String(format: "%.1f", inputRMSdB)) dBFS, wet=\(String(format: "%.1f", outputRMSdB)) dBFS); keeping original audio for transcription")
                try? fm.removeItem(at: outputURL)
                // Transcribe the archived original directly (read-only); no extra full-size copy that could
                // exhaust the temporary-space budget checked above. The caller only deletes `tempDir`.
                return DenoiseResult(
                    audioURL: sourceURL,
                    tempDirectoryURL: tempDir,
                    quality: quality,
                    durationSeconds: durationSeconds,
                    processingSeconds: elapsed,
                    inputRMSdB: inputRMSdB,
                    outputRMSdB: outputRMSdB,
                    usedFallbackOriginalPCM: true
                )
            }

            // Peak-safe active-speech normalization: after removing heavy noise, cleaned speech can sit
            // very quiet (e.g. -30 dBFS), which causes ASR mel filterbanks to lose quiet syllables.
            // Gently bring active speech toward -18 dBFS (max +18 dB, hard peak ceiling -1.0 dBFS) in bounded chunks.
            if currentFrameCount > 0,
               sqrt(currentFrameSumSq / Double(currentFrameCount)) >= activeFrameFloor {
                activeSpeechSumSq += currentFrameSumSq
                activeSpeechSamples += Int64(currentFrameCount)
            }
            // No frame above the speech floor means silence or near-silence: never boost its noise floor.
            let activeSpeechRMS = activeSpeechSamples > 0
                ? sqrt(activeSpeechSumSq / Double(activeSpeechSamples))
                : 0
            let targetSpeechRMS: Double = 0.1259 // -18.0 dBFS
            let maxPeakLinear: Double = 0.891    // -1.0 dBFS headroom
            var appliedGainDB: Double = 0
            if activeSpeechSamples > 0, activeSpeechRMS > 1e-5, outputPeak > 1e-4, activeSpeechRMS < 0.11 {
                let desiredGain = targetSpeechRMS / activeSpeechRMS
                let peakSafeGain = maxPeakLinear / Double(outputPeak)
                let gain = min(desiredGain, peakSafeGain, 8.0) // cap at +18 dB
                if gain > 1.15 {
                    let normalizedURL = tempDir.appendingPathComponent("cleaned-normalized.wav")
                    try Self.applyStreamingGain(
                        from: outputURL,
                        to: normalizedURL,
                        gain: Float(gain),
                        format: mono16kFormat,
                        wavSettings: wavSettings
                    )
                    try fm.removeItem(at: outputURL)
                    try fm.moveItem(at: normalizedURL, to: outputURL)
                    outputRMS *= gain
                    appliedGainDB = 20.0 * log10(gain)
                }
            }

            let outputRMSdB = Self.rmsToDecibels(outputRMS)
            let elapsed = Date().timeIntervalSince(startWall)
            let rtf = durationSeconds > 0 ? elapsed / durationSeconds : 0
            let gainNote = appliedGainDB > 0 ? String(format: ", gain=+%.1f dB", appliedGainDB) : ""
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
                usedFallbackOriginalPCM: usedFallback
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

        let config = LocalVqeConfig(
            variant: quality.variant,
            chunk: .batch256ms,
            computeUnits: Self.preferredComputeUnits
        )

        // Offline-first load when already cached on disk.
        if isModelInstalled(quality: quality) {
            do {
                let manager = try LocalVqeManager(config: config, modelDirectory: repoDirectory())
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

    private static func applyStreamingGain(
        from sourceURL: URL,
        to destinationURL: URL,
        gain: Float,
        format: AVAudioFormat,
        wavSettings: [String: Any]
    ) throws {
        let reader = try AVAudioFile(forReading: sourceURL)
        var writer: AVAudioFile? = try AVAudioFile(
            forWriting: destinationURL,
            settings: wavSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let chunkFrames = AVAudioFrameCount(Self.streamChunkSamples)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            writer = nil
            throw DenoiseError.unreadableAudio("Could not allocate normalization buffer.")
        }
        while reader.framePosition < reader.length {
            try Task.checkCancellation()
            buffer.frameLength = 0
            try reader.read(into: buffer, frameCount: chunkFrames)
            let count = Int(buffer.frameLength)
            if count == 0 { break }
            if let data = buffer.floatChannelData?[0] {
                for i in 0..<count {
                    let scaled = data[i] * gain
                    data[i] = scaled.isFinite ? min(max(scaled, -0.98), 0.98) : 0.0
                }
            }
            try writer?.write(from: buffer)
        }
        writer = nil
    }

    private static func rmsToDecibels(_ rms: Double) -> Double {
        let clamped = max(rms, 1e-7)
        return 20.0 * log10(clamped)
    }
}
#endif
