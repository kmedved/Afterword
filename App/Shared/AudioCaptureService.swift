import AfterwordCore
import AVFAudio
import Combine
import Foundation

/// A finalized audio capture ready to commit to the local repository (Mac/iPhone) or WatchOutbox (Watch).
struct CapturedClip: Sendable {
    let manifest: RecordingManifest
    let audioURL: URL
    let draftDirectoryURL: URL
}

/// App-scoped crash-safe audio capture service.
/// Capture format priority (per SPEC.md & docs/DECISIONS.md):
///   1. AVAudioRecorder -> ADTS `.aac` (24 kHz / 48 kbps mono AAC)
///   2. AVAudioRecorder -> constant-bitrate `.caf` (16 kHz mono 16-bit LPCM)
///   3. AVAudioEngine input tap -> ADTS `.aac` via AVAudioFile
@MainActor
final class AudioCaptureService: NSObject, ObservableObject, AVAudioRecorderDelegate {
    enum CaptureBackend: String, Sendable {
        case avAudioRecorderADTS
        case avAudioRecorderCBRCAF
        case avAudioEngineADTS
    }

    private struct DraftMetadata: Codable, Sendable {
        let id: UUID
        let createdAt: Date
        let audioFilename: String
        let localeIdentifier: String?
        let continuationOf: UUID?
        let backend: String
    }

    @Published private(set) var isRecording = false
    @Published private(set) var activeRecordingID: UUID?
    @Published private(set) var activeBackend: CaptureBackend?
    @Published private(set) var startedAt: Date?
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var normalizedLevel: Float = 0
    @Published private(set) var lastInterruptedRecordingID: UUID?
    @Published private(set) var lastError: String?

    let device: SourceDevice
    private let draftsDirectory: URL
    private let quarantineDirectory: URL
    private let log: AppLog
    private let fileManager = FileManager.default
    private let interruptedKey = "afterword.capture.lastInterruptedRecordingID"

    private var recorder: AVAudioRecorder?
    private var audioEngine: AVAudioEngine?
    private var engineFile: AVAudioFile?
    private var activeDraftDirectory: URL?
    private var activeDraftMetadata: DraftMetadata?
    private var meterTask: Task<Void, Never>?
    private var isStopping = false
    nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?
    nonisolated(unsafe) private var resetObserver: NSObjectProtocol?

    var onClipFinalized: ((CapturedClip) async throws -> Void)?

    init(device: SourceDevice, rootURL: URL, log: AppLog) {
        self.device = device
        self.draftsDirectory = rootURL.appendingPathComponent("InProgress", isDirectory: true)
        self.quarantineDirectory = rootURL.appendingPathComponent("QuarantinedDrafts", isDirectory: true)
        self.log = log
        super.init()
        if let savedID = UserDefaults.standard.string(forKey: interruptedKey),
           let uuid = UUID(uuidString: savedID) {
            self.lastInterruptedRecordingID = uuid
        }
        installAudioSessionObservers()
    }

    deinit {
        meterTask?.cancel()
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let resetObserver {
            NotificationCenter.default.removeObserver(resetObserver)
        }
    }

    /// Scans `InProgress/` for any drafts left behind by a crash or OS termination and finalizes them.
    func recoverLeftoverDrafts() async -> [CapturedClip] {
        do {
            try fileManager.createDirectory(at: draftsDirectory, withIntermediateDirectories: true)
            let entries = try fileManager.contentsOfDirectory(
                at: draftsDirectory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            var recovered: [CapturedClip] = []
            for directory in entries {
                guard let id = UUID(uuidString: directory.lastPathComponent) else { continue }
                if id == activeRecordingID { continue }
                do {
                    if let clip = try finalizeDraft(in: directory, id: id, reason: .recovered) {
                        recovered.append(clip)
                        log.info("Recovered interrupted draft \(id) (\(clip.manifest.durationMs) ms)")
                    } else {
                        try? fileManager.removeItem(at: directory)
                    }
                } catch {
                    log.warning("Could not recover draft \(id); quarantining so launch won't loop: \(error.localizedDescription)")
                    quarantineDraft(directory, id: id)
                }
            }
            return recovered
        } catch {
            log.error("Failed scanning drafts directory: \(error)")
            return []
        }
    }

    func startRecording(continuationOf: UUID? = nil) async -> Bool {
        guard !isRecording, !isStopping else { return false }
        lastError = nil

        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            lastError = "Microphone permission is required to record."
            log.warning("Microphone permission denied on \(device.displayName)")
            return false
        }

        let id = UUID()
        let directory = draftsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            #if !os(macOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            #endif

            let started = try startWithFallback(in: directory)
            let metadata = DraftMetadata(
                id: id,
                createdAt: Date(),
                audioFilename: started.filename,
                localeIdentifier: Locale.current.identifier,
                continuationOf: continuationOf,
                backend: started.backend.rawValue
            )
            let metaData = try AfterwordJSONCoding.makeEncoder().encode(metadata)
            try metaData.write(to: directory.appendingPathComponent("draft-meta.json"), options: .atomic)

            activeDraftDirectory = directory
            activeDraftMetadata = metadata
            activeRecordingID = id
            activeBackend = started.backend
            startedAt = metadata.createdAt
            elapsedSeconds = 0
            normalizedLevel = 0
            isRecording = true
            if continuationOf != nil {
                lastInterruptedRecordingID = nil
                UserDefaults.standard.removeObject(forKey: interruptedKey)
            }
            startMetering()
            log.info("Started \(started.backend.rawValue) recording \(id) (\(started.filename))")
            return true
        } catch {
            cleanupFailedStart(directory: directory)
            lastError = "Could not start recording: \(error.localizedDescription)"
            log.error("Capture start failed: \(error)")
            return false
        }
    }

    @discardableResult
    func stopRecording(reason: RecordingEndReason = .userStopped) async -> CapturedClip? {
        guard isRecording, !isStopping, let directory = activeDraftDirectory, let id = activeRecordingID else {
            return nil
        }
        isStopping = true
        defer { isStopping = false }

        stopMetering()

        if let recorder {
            recorder.stop()
            self.recorder = nil
        }
        if let audioEngine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            self.audioEngine = nil
        }
        engineFile = nil

        deactivateAudioSession()

        isRecording = false
        activeRecordingID = nil
        activeBackend = nil
        activeDraftDirectory = nil
        let savedMetadata = activeDraftMetadata
        activeDraftMetadata = nil
        startedAt = nil
        elapsedSeconds = 0
        normalizedLevel = 0

        if reason == .interrupted {
            lastInterruptedRecordingID = id
            UserDefaults.standard.set(id.uuidString, forKey: interruptedKey)
        } else {
            lastInterruptedRecordingID = nil
            UserDefaults.standard.removeObject(forKey: interruptedKey)
        }

        do {
            guard let clip = try finalizeDraft(in: directory, id: id, reason: reason, knownMetadata: savedMetadata) else {
                try? fileManager.removeItem(at: directory)
                lastError = "Recording contained no audio frames."
                return nil
            }
            if let onClipFinalized {
                try await onClipFinalized(clip)
            }
            return clip
        } catch {
            lastError = "Failed finalizing recording: \(error.localizedDescription)"
            log.error("Finalization failed for \(id): \(error)")
            return nil
        }
    }

    func dismissInterruptionBanner() {
        lastInterruptedRecordingID = nil
        UserDefaults.standard.removeObject(forKey: interruptedKey)
    }

    private func quarantineDraft(_ directory: URL, id: UUID) {
        try? fileManager.createDirectory(at: quarantineDirectory, withIntermediateDirectories: true)
        let destination = quarantineDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try? fileManager.removeItem(at: destination)
        do {
            try fileManager.moveItem(at: directory, to: destination)
        } catch {
            try? fileManager.removeItem(at: directory)
        }
    }

    func cleanupDraftDirectory(_ url: URL) {
        try? fileManager.removeItem(at: url)
    }

    // MARK: - Private Capture Backends

    private func startWithFallback(in directory: URL) throws -> (backend: CaptureBackend, filename: String) {
        // Priority 1: AVAudioRecorder writing ADTS `.aac`
        let adtsURL = directory.appendingPathComponent(AudioCaptureConfiguration.adtsAACFilename)
        do {
            let rec = try AVAudioRecorder(
                url: adtsURL,
                settings: AudioCaptureConfiguration.voiceDefault.avAudioRecorderAACSettings()
            )
            rec.delegate = self
            rec.isMeteringEnabled = true
            if rec.prepareToRecord(), rec.record() {
                self.recorder = rec
                return (.avAudioRecorderADTS, AudioCaptureConfiguration.adtsAACFilename)
            }
            rec.stop()
        } catch {
            log.warning("ADTS AVAudioRecorder unavailable, trying CBR CAF fallback: \(error.localizedDescription)")
        }
        try? fileManager.removeItem(at: adtsURL)

        // Priority 2: AVAudioRecorder writing constant-bitrate LPCM `.caf`
        let cafURL = directory.appendingPathComponent(AudioCaptureConfiguration.constantBitrateCAFFilename)
        do {
            let cbrSettings = AudioCaptureConfiguration.voiceDefault.avAudioRecorderConstantBitrateCAFSettings()
            let rec = try AVAudioRecorder(url: cafURL, settings: cbrSettings)
            rec.delegate = self
            rec.isMeteringEnabled = true
            if rec.prepareToRecord(), rec.record() {
                self.recorder = rec
                return (.avAudioRecorderCBRCAF, AudioCaptureConfiguration.constantBitrateCAFFilename)
            }
            rec.stop()
        } catch {
            log.warning("CBR CAF AVAudioRecorder unavailable, trying AVAudioEngine ADTS fallback: \(error.localizedDescription)")
        }
        try? fileManager.removeItem(at: cafURL)

        // Priority 3: AVAudioEngine input tap -> converted to file.processingFormat -> ADTS `.aac`
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureServiceError.noAudioInputAvailable
        }
        let file = try AVAudioFile(
            forWriting: adtsURL,
            settings: AudioCaptureConfiguration.voiceDefault.avAudioRecorderAACSettings(),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let targetFormat = file.processingFormat
        let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        let tapLog = self.log
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            do {
                if inputFormat.sampleRate == targetFormat.sampleRate,
                   inputFormat.channelCount == targetFormat.channelCount,
                   inputFormat.commonFormat == targetFormat.commonFormat,
                   inputFormat.isInterleaved == targetFormat.isInterleaved {
                    try file.write(from: buffer)
                } else if let converter {
                    let ratio = targetFormat.sampleRate / inputFormat.sampleRate
                    let capacity = max(1, AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64)
                    guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
                    var didProvide = false
                    var convertError: NSError?
                    let status = converter.convert(to: converted, error: &convertError) { _, outStatus in
                        if didProvide {
                            outStatus.pointee = .noDataNow
                            return nil
                        }
                        didProvide = true
                        outStatus.pointee = .haveData
                        return buffer
                    }
                    if let convertError {
                        tapLog.error("AVAudioEngine conversion error: \(convertError.localizedDescription)")
                        return
                    }
                    if status != .error, converted.frameLength > 0 {
                        try file.write(from: converted)
                    }
                }
            } catch {
                tapLog.error("AVAudioEngine tap write error: \(error.localizedDescription)")
            }
        }
        engine.prepare()
        try engine.start()
        self.audioEngine = engine
        self.engineFile = file
        return (.avAudioEngineADTS, AudioCaptureConfiguration.adtsAACFilename)
    }

    private func finalizeDraft(
        in directory: URL,
        id: UUID,
        reason: RecordingEndReason,
        knownMetadata: DraftMetadata? = nil
    ) throws -> CapturedClip? {
        let metadata: DraftMetadata? = knownMetadata ?? loadDraftMetadata(in: directory)
        let candidateFilenames: [String]
        if let filename = metadata?.audioFilename {
            candidateFilenames = [filename, AudioCaptureConfiguration.adtsAACFilename, AudioCaptureConfiguration.constantBitrateCAFFilename]
        } else {
            candidateFilenames = [AudioCaptureConfiguration.adtsAACFilename, AudioCaptureConfiguration.constantBitrateCAFFilename]
        }

        guard let audioFilename = candidateFilenames.first(where: {
            fileManager.fileExists(atPath: directory.appendingPathComponent($0).path)
        }) else {
            return nil
        }

        let audioURL = directory.appendingPathComponent(audioFilename)
        let values = try audioURL.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
        let byteCount = Int64(values.fileSize ?? 0)
        guard byteCount > 0 else { return nil }

        // Always compute duration from AVAudioFile.length, never container header estimates.
        let audioFile = try AVAudioFile(forReading: audioURL)
        guard audioFile.length > 0, audioFile.processingFormat.sampleRate > 0 else {
            return nil
        }
        let durationMs = Int((Double(audioFile.length) / audioFile.processingFormat.sampleRate * 1_000.0).rounded())
        let digest = try AudioDigest.sha256Hex(fileURL: audioURL)

        let manifest = RecordingManifest(
            id: id,
            createdAt: metadata?.createdAt ?? values.creationDate ?? Date(),
            sourceDevice: device,
            audioFilename: audioFilename,
            durationMs: durationMs,
            audioByteCount: byteCount,
            audioSHA256: digest,
            localeIdentifier: metadata?.localeIdentifier ?? Locale.current.identifier,
            endReason: reason,
            continuationOf: metadata?.continuationOf
        )

        return CapturedClip(manifest: manifest, audioURL: audioURL, draftDirectoryURL: directory)
    }

    private func loadDraftMetadata(in directory: URL) -> DraftMetadata? {
        let metaURL = directory.appendingPathComponent("draft-meta.json")
        guard let data = try? Data(contentsOf: metaURL) else { return nil }
        return try? AfterwordJSONCoding.makeDecoder().decode(DraftMetadata.self, from: data)
    }

    private func startMetering() {
        stopMetering()
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isRecording else { break }
                if let startedAt = self.startedAt {
                    self.elapsedSeconds = max(0, Date().timeIntervalSince(startedAt))
                }
                if let recorder = self.recorder {
                    recorder.updateMeters()
                    let db = recorder.averagePower(forChannel: 0)
                    let linear = max(0, min(1, (db + 50) / 50))
                    self.normalizedLevel = linear
                }
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    private func stopMetering() {
        meterTask?.cancel()
        meterTask = nil
    }

    private func cleanupFailedStart(directory: URL) {
        recorder?.stop()
        recorder = nil
        if let audioEngine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            self.audioEngine = nil
        }
        engineFile = nil
        deactivateAudioSession()
        try? fileManager.removeItem(at: directory)
    }

    private func deactivateAudioSession() {
        #if !os(macOS)
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            log.warning("Could not deactivate audio session: \(error.localizedDescription)")
        }
        #endif
    }

    private func installAudioSessionObservers() {
        #if !os(macOS)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                rawType == AVAudioSession.InterruptionType.began.rawValue
            else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                self.log.warning("Audio session interrupted; finalizing recording safely")
                _ = await self.stopRecording(reason: .interrupted)
            }
        }

        resetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                self.log.warning("Media services reset; finalizing active recording")
                _ = await self.stopRecording(reason: .interrupted)
            }
        }
        #endif
    }

    // MARK: - AVAudioRecorderDelegate

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        guard !flag else { return }
        Task { @MainActor [weak self] in
            guard let self, self.isRecording else { return }
            self.log.warning("AVAudioRecorder stopped unexpectedly; finalizing captured audio")
            _ = await self.stopRecording(reason: .interrupted)
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let desc = error?.localizedDescription ?? "Unknown encode error"
        Task { @MainActor [weak self] in
            guard let self, self.isRecording else { return }
            self.log.error("AVAudioRecorder encode error: \(desc)")
            self.lastError = "Audio encoding error: \(desc)"
            _ = await self.stopRecording(reason: .interrupted)
        }
    }
}

private enum CaptureServiceError: LocalizedError {
    case noAudioInputAvailable

    var errorDescription: String? {
        switch self {
        case .noAudioInputAvailable:
            return "No audio input channel is currently available."
        }
    }
}
