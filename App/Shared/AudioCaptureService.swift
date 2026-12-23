import AfterwordCore
import AVFAudio
import Combine
import Foundation
import os
#if os(iOS)
import UIKit
#elseif os(watchOS)
import WatchKit
#endif

/// A finalized audio capture ready to commit to the local repository (Mac/iPhone) or WatchOutbox (Watch).
struct CapturedClip: Sendable {
    let manifest: RecordingManifest
    let audioURL: URL
    let draftDirectoryURL: URL
}

/// App-scoped crash-safe audio capture service.
///
/// Capture format & backend priority:
/// - **iOS / watchOS:**
///   1. `AVAudioEngine` native-rate input tap -> `AVAudioConverter(downmix)` -> `AVAudioFile` ADTS `.aac` (24 kHz / 48 kbps mono)
///   2. `AVAudioRecorder` -> constant-bitrate `.caf` (16 kHz mono 16-bit LPCM)
///   *(On physical iOS hardware, `AVAudioRecorder` writing raw `.aac` ADTS can return `true` from
///   `record()` while silently capturing 0 frames and flushing only 33 empty priming bytes on stop;
///   using `AVAudioEngine` first captures at the mic's native sample rate and streams real ADTS frames.)*
/// - **macOS:**
///   1. `AVAudioRecorder` -> ADTS `.aac` (24 kHz / 48 kbps mono AAC)
///   2. `AVAudioEngine` input tap -> ADTS `.aac` via `AVAudioFile`
///   3. `AVAudioRecorder` -> constant-bitrate `.caf` (16 kHz mono 16-bit LPCM)
///
/// A health monitor checks throughout capture that audio keeps reaching the file. A backend that never
/// delivers audio is replaced in place (foreground only); once audio exists, a stall finalizes the playable
/// prefix as `.interrupted` instead of discarding it. Start, stop, and backend switches are serialized.
///
/// On watchOS a `WKExtendedRuntimeSession` keeps the app running wrist-down for the length of a recording.
@MainActor
final class AudioCaptureService: NSObject, ObservableObject, AVAudioRecorderDelegate {
    enum CaptureBackend: String, Sendable {
        case avAudioRecorderADTS
        case avAudioRecorderCBRCAF
        case avAudioEngineADTS
    }

    fileprivate struct DraftMetadata: Codable, Sendable {
        let id: UUID
        let createdAt: Date
        let audioFilename: String
        let localeIdentifier: String?
        let continuationOf: UUID?
        let backend: String

        func with(filename: String, backend: CaptureBackend) -> DraftMetadata {
            DraftMetadata(
                id: id,
                createdAt: createdAt,
                audioFilename: filename,
                localeIdentifier: localeIdentifier,
                continuationOf: continuationOf,
                backend: backend.rawValue
            )
        }
    }

    @Published private(set) var isRecording = false
    @Published private(set) var activeRecordingID: UUID?
    @Published private(set) var activeBackend: CaptureBackend?
    @Published private(set) var startedAt: Date?
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var normalizedLevel: Float = 0
    @Published private(set) var lastInterruptedRecordingID: UUID?
    @Published private(set) var lastError: String?
    /// True while a recording is starting, stopping, or switching backends; Record/Stop controls should be
    /// disabled so a second tap can't start a parallel recording or race the stop.
    @Published private(set) var isTransitioning = false

    let device: SourceDevice
    private let draftsDirectory: URL
    private let quarantineDirectory: URL
    private let log: AppLog
    private let defaults: UserDefaults
    private let fileManager = FileManager.default
    private let interruptedKey = "afterword.capture.lastInterruptedRecordingID"

    private var recorder: AVAudioRecorder?
    private var audioEngine: AVAudioEngine?
    private var engineWriter: EngineAudioWriter?
    /// A writer being flushed and closed; any later teardown or finalize waits for it.
    private var writerCloseTask: Task<EngineAudioWriter.Metrics?, Never>?
    private var activeDraftDirectory: URL?
    private var activeDraftMetadata: DraftMetadata?
    private var triedBackends: [CaptureBackend] = []
    private var meterTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var isStarting = false { didSet { updateTransitioning() } }
    private var isStopping = false { didSet { updateTransitioning() } }
    private var isSwitchingBackend = false { didSet { updateTransitioning() } }
    nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?
    nonisolated(unsafe) private var resetObserver: NSObjectProtocol?
    nonisolated(unsafe) private var engineConfigObserver: NSObjectProtocol?
    #if os(watchOS)
    private var runtimeSession: WKExtendedRuntimeSession?
    /// Reacquisition attempts after the system ended the session mid-recording (reset when one starts).
    private var runtimeSessionRestarts = 0
    #endif

    var onClipFinalized: ((CapturedClip) async throws -> Void)?
    #if os(iOS)
    /// Opt-in iOS 26+ high-quality Bluetooth recording (AirPods / compatible headsets) with HFP fallback.
    /// Strictly OFF by default so normal native recording behavior is unchanged.
    var prefersHighQualityBluetoothRecording = false
    #endif
    #if os(macOS)
    /// Optional read-only 16 kHz mono Float32 PCM observer for opt-in live transcription while
    /// recording on Mac. When set, capture uses `.avAudioEngineADTS` first (still writing the exact
    /// same crash-safe ADTS `.aac` archive untouched).
    var livePCMObserver: (@Sendable ([Float]) -> Void)?
    /// Held on the draft from its first moment until it is saved, so no copy of the app recovers it meanwhile.
    private var draftLock: ExclusiveFileLock?
    #endif

    private var effectivePreferredBackends: [CaptureBackend] {
        #if os(macOS)
        if livePCMObserver != nil {
            return [.avAudioEngineADTS, .avAudioRecorderADTS, .avAudioRecorderCBRCAF]
        }
        return [.avAudioRecorderADTS, .avAudioEngineADTS, .avAudioRecorderCBRCAF]
        #else
        return [.avAudioEngineADTS, .avAudioRecorderCBRCAF]
        #endif
    }

    init(device: SourceDevice, rootURL: URL, log: AppLog, defaults: UserDefaults = .standard) {
        self.device = device
        self.draftsDirectory = rootURL.appendingPathComponent("InProgress", isDirectory: true)
        self.quarantineDirectory = rootURL.appendingPathComponent("QuarantinedDrafts", isDirectory: true)
        self.log = log
        self.defaults = defaults
        super.init()
        if let savedID = defaults.string(forKey: interruptedKey),
           let uuid = UUID(uuidString: savedID) {
            self.lastInterruptedRecordingID = uuid
        }
        installAudioSessionObservers()
    }

    deinit {
        meterTask?.cancel()
        watchdogTask?.cancel()
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let resetObserver {
            NotificationCenter.default.removeObserver(resetObserver)
        }
        if let engineConfigObserver {
            NotificationCenter.default.removeObserver(engineConfigObserver)
        }
    }

    private func updateTransitioning() {
        let value = isStarting || isStopping || isSwitchingBackend
        if isTransitioning != value {
            isTransitioning = value
        }
    }

    func clearLastError() {
        lastError = nil
    }

    /// Scans `InProgress/` for any drafts left behind by a crash or OS termination and finalizes them.
    func recoverLeftoverDrafts() async -> [CapturedClip] {
        let entries: [URL]
        do {
            try fileManager.createDirectory(at: draftsDirectory, withIntermediateDirectories: true)
            entries = try fileManager.contentsOfDirectory(
                at: draftsDirectory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            log.error("Failed scanning drafts directory: \(error)")
            return []
        }
        var recovered: [CapturedClip] = []
        for directory in entries {
            guard let id = UUID(uuidString: directory.lastPathComponent) else { continue }
            if id == activeRecordingID { continue }
            #if os(macOS)
            // Still being recorded or saved, by this copy or by one that is waiting for the library.
            if case .inUse = ExclusiveFileLock.claim(ExclusiveFileLock.draftLockURL(draftDirectory: directory)) { continue }
            #endif
            do {
                if let clip = try await finalizeDraftOffMain(
                    in: directory, id: id, reason: .recovered, knownMetadata: nil, knownWrittenFrames: nil
                ) {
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
    }

    func startRecording(continuationOf: UUID? = nil) async -> Bool {
        // `isStarting` is set before the permission prompt suspends, so a second tap can't start a parallel draft.
        guard !isRecording, !isStarting, !isStopping, !isSwitchingBackend else { return false }
        isStarting = true
        defer { isStarting = false }
        lastError = nil

        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            lastError = "Microphone permission is required to record."
            log.warning("Microphone permission denied on \(device.displayName)")
            return false
        }
        guard !isRecording, !isStopping else { return false }

        let id = UUID()
        let directory = draftsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            #if os(macOS)
            if case .held(let lock) = ExclusiveFileLock.claim(ExclusiveFileLock.draftLockURL(draftDirectory: directory)) {
                draftLock = lock
            }
            #endif
            // Write draft metadata before audio starts so a crash in the first moments still recovers
            // `continuationOf` and the true start time.
            let firstBackend = effectivePreferredBackends[0]
            var metadata = DraftMetadata(
                id: id,
                createdAt: Date(),
                audioFilename: Self.filename(for: firstBackend),
                localeIdentifier: Locale.current.identifier,
                continuationOf: continuationOf,
                backend: firstBackend.rawValue
            )
            try writeDraftMetadata(metadata, in: directory)

            #if os(watchOS)
            startExtendedRuntimeSession()
            #endif
            try activateAudioSessionForRecording()

            triedBackends = []
            let started = try startNextAvailableBackend(in: directory)
            if started.filename != metadata.audioFilename || started.backend.rawValue != metadata.backend {
                metadata = metadata.with(filename: started.filename, backend: started.backend)
                try writeDraftMetadata(metadata, in: directory)
            }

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
                defaults.removeObject(forKey: interruptedKey)
            }
            startMetering()
            armCaptureWatchdog(recordingID: id, directory: directory, backend: started.backend)
            log.info("Started \(started.backend.rawValue) recording \(id) (\(started.filename))")
            return true
        } catch {
            await cleanupFailedStart(directory: directory)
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
        #if os(macOS)
        defer { draftLock = nil }
        #endif

        stopWatchdog()
        stopMetering()

        let writerMetrics = await teardownActiveBackend()
        deactivateAudioSession()
        #if os(watchOS)
        endExtendedRuntimeSession()
        #endif

        isRecording = false
        activeRecordingID = nil
        activeBackend = nil
        activeDraftDirectory = nil
        let savedMetadata = activeDraftMetadata
        activeDraftMetadata = nil
        triedBackends = []
        startedAt = nil
        elapsedSeconds = 0
        normalizedLevel = 0

        do {
            // The engine writer's own frame count is exact; recorder backends are judged by file size.
            let knownWrittenFrames = savedMetadata?.backend == CaptureBackend.avAudioEngineADTS.rawValue
                ? writerMetrics?.writtenFrames
                : nil
            guard let clip = try await finalizeDraftOffMain(
                in: directory,
                id: id,
                reason: reason,
                knownMetadata: savedMetadata,
                knownWrittenFrames: knownWrittenFrames
            ) else {
                try? fileManager.removeItem(at: directory)
                lastError = "Recording contained no audio frames."
                if reason == .interrupted {
                    // Nothing to follow up on: don't offer a continuation of a recording that doesn't exist.
                    dismissInterruptionBanner()
                }
                return nil
            }
            if reason == .interrupted {
                lastInterruptedRecordingID = id
                defaults.set(id.uuidString, forKey: interruptedKey)
            } else {
                dismissInterruptionBanner()
            }
            log.info(
                "Finalized \(savedMetadata?.backend ?? "unknown") recording \(id): "
                    + "\(clip.manifest.durationMs) ms, \(clip.manifest.audioByteCount) bytes (\(clip.manifest.audioFilename))"
            )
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
        defaults.removeObject(forKey: interruptedKey)
    }

    /// Moves an unrecoverable draft aside under a unique name. If the move fails the draft stays in
    /// `InProgress/` (it may still be recoverable later); it is never deleted here.
    private func quarantineDraft(_ directory: URL, id: UUID) {
        try? fileManager.createDirectory(at: quarantineDirectory, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = quarantineDirectory.appendingPathComponent("\(id.uuidString)-\(stamp)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try fileManager.moveItem(at: directory, to: destination)
        } catch {
            log.error("Could not quarantine draft \(id); leaving it in place: \(error.localizedDescription)")
        }
    }

    func cleanupDraftDirectory(_ url: URL) {
        try? fileManager.removeItem(at: url)
    }

    // MARK: - Audio Session

    private func activateAudioSessionForRecording() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let hqRequested = prefersHighQualityBluetoothRecording
        if hqRequested, #available(iOS 26.0, *) {
            do {
                try session.setCategory(
                    .playAndRecord,
                    mode: .default,
                    options: [.defaultToSpeaker, .bluetoothHighQualityRecording, .allowBluetoothHFP]
                )
            } catch {
                log.warning("iOS HQ Bluetooth recording option failed, falling back to HFP: \(error.localizedDescription)")
                try session.setCategory(
                    .playAndRecord,
                    mode: .default,
                    options: [.defaultToSpeaker, .allowBluetoothHFP]
                )
            }
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        } else {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothHFP]
            )
            try? session.setPrefersNoInterruptionsFromSystemAlerts(hqRequested)
        }
        try session.setActive(true)
        logIOSRouteDiagnostics(session: session, tapFormat: nil, hqRequested: hqRequested)
        #elseif os(watchOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        let inputs = session.currentRoute.inputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        log.info(
            "watchOS AVAudioSession active: sr=\(Int(session.sampleRate)) ch=\(session.inputNumberOfChannels) "
                + "inputAvailable=\(session.isInputAvailable) inputs=[\(inputs)]"
        )
        #endif
    }

    #if os(iOS)
    private func logIOSRouteDiagnostics(
        session: AVAudioSession,
        tapFormat: AVAudioFormat?,
        hqRequested: Bool
    ) {
        let inputPort = session.currentRoute.inputs.first
        var hqSupported: Bool?
        var hqEnabled: Bool?
        if #available(iOS 26.0, *), let btExt = inputPort?.bluetoothMicrophoneExtension {
            hqSupported = btExt.highQualityRecording.isSupported
            hqEnabled = btExt.highQualityRecording.isEnabled
        }
        let diag = AudioRouteDiagnostics(
            surface: "iphone-recorder",
            deviceName: inputPort?.portName,
            transport: inputPort?.portType.rawValue,
            hardwareSampleRate: session.sampleRate,
            tapSampleRate: tapFormat?.sampleRate,
            tapChannels: tapFormat.map { Int($0.channelCount) } ?? session.inputNumberOfChannels,
            inputLatencyMs: session.inputLatency * 1_000,
            ioBufferMs: session.ioBufferDuration * 1_000,
            btHighQualitySupported: hqSupported,
            btHighQualityEnabled: hqEnabled,
            btHighQualityRequested: hqRequested
        )
        log.info(diag.logLine)
    }
    #endif

    // MARK: - Private Capture Backends

    private static func filename(for backend: CaptureBackend) -> String {
        switch backend {
        case .avAudioRecorderADTS, .avAudioEngineADTS: return AudioCaptureConfiguration.adtsAACFilename
        case .avAudioRecorderCBRCAF: return AudioCaptureConfiguration.constantBitrateCAFFilename
        }
    }

    private func startNextAvailableBackend(in directory: URL) throws -> (backend: CaptureBackend, filename: String) {
        let candidates = effectivePreferredBackends.filter { !triedBackends.contains($0) }
        var lastBackendError: Error = CaptureServiceError.noAudioInputAvailable

        for backend in candidates {
            triedBackends.append(backend)
            do {
                switch backend {
                case .avAudioRecorderADTS:
                    let filename = try startAVAudioRecorderADTS(in: directory)
                    return (.avAudioRecorderADTS, filename)
                case .avAudioEngineADTS:
                    let filename = try startAVAudioEngineADTS(in: directory)
                    return (.avAudioEngineADTS, filename)
                case .avAudioRecorderCBRCAF:
                    let filename = try startAVAudioRecorderCBRCAF(in: directory)
                    return (.avAudioRecorderCBRCAF, filename)
                }
            } catch {
                lastBackendError = error
                log.warning("Capture backend \(backend.rawValue) unavailable, trying fallback: \(error.localizedDescription)")
            }
        }
        throw lastBackendError
    }

    private func startAVAudioRecorderADTS(in directory: URL) throws -> String {
        let adtsURL = directory.appendingPathComponent(AudioCaptureConfiguration.adtsAACFilename)
        try? fileManager.removeItem(at: adtsURL)
        let rec = try AVAudioRecorder(
            url: adtsURL,
            settings: AudioCaptureConfiguration.voiceDefault.avAudioRecorderAACSettings()
        )
        rec.delegate = self
        rec.isMeteringEnabled = true
        guard rec.prepareToRecord(), rec.record() else {
            rec.stop()
            try? fileManager.removeItem(at: adtsURL)
            throw CaptureServiceError.recorderStartFailed("AVAudioRecorder ADTS")
        }
        self.recorder = rec
        return AudioCaptureConfiguration.adtsAACFilename
    }

    private func startAVAudioRecorderCBRCAF(in directory: URL) throws -> String {
        let cafURL = directory.appendingPathComponent(AudioCaptureConfiguration.constantBitrateCAFFilename)
        try? fileManager.removeItem(at: cafURL)
        let cbrSettings = AudioCaptureConfiguration.voiceDefault.avAudioRecorderConstantBitrateCAFSettings()
        let rec = try AVAudioRecorder(url: cafURL, settings: cbrSettings)
        rec.delegate = self
        rec.isMeteringEnabled = true
        guard rec.prepareToRecord(), rec.record() else {
            rec.stop()
            try? fileManager.removeItem(at: cafURL)
            throw CaptureServiceError.recorderStartFailed("AVAudioRecorder CBR CAF")
        }
        self.recorder = rec
        return AudioCaptureConfiguration.constantBitrateCAFFilename
    }

    private func startAVAudioEngineADTS(in directory: URL) throws -> String {
        let adtsURL = directory.appendingPathComponent(AudioCaptureConfiguration.adtsAACFilename)
        try? fileManager.removeItem(at: adtsURL)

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
        #if os(macOS)
        let observer = livePCMObserver
        #else
        let observer: (@Sendable ([Float]) -> Void)? = nil
        #endif
        let writer = EngineAudioWriter(file: file, livePCMObserver: observer, log: log)
        writer.installTap(on: inputNode)

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            engine.stop()
            writer.closeSynchronously()
            try? fileManager.removeItem(at: adtsURL)
            throw error
        }

        self.audioEngine = engine
        self.engineWriter = writer
        installEngineConfigurationObserver(for: engine)
        log.info(
            "AVAudioEngine tap active: input=\(Int(inputFormat.sampleRate)) Hz \(inputFormat.channelCount) ch -> "
                + "target=\(Int(file.processingFormat.sampleRate)) Hz \(file.processingFormat.channelCount) ch ADTS AAC"
        )
        #if os(iOS)
        logIOSRouteDiagnostics(
            session: AVAudioSession.sharedInstance(),
            tapFormat: inputFormat,
            hqRequested: prefersHighQualityBluetoothRecording
        )
        #endif
        return AudioCaptureConfiguration.adtsAACFilename
    }

    /// Stops whichever backend is running and waits until its file is fully flushed and closed. Shared state
    /// is cleared before any suspension, so nothing else can pick up a half-torn-down backend. Returns the closed
    /// engine writer's final metrics (nil for recorder backends).
    @discardableResult
    private func teardownActiveBackend() async -> EngineAudioWriter.Metrics? {
        removeEngineConfigurationObserver()
        if let recorder {
            self.recorder = nil
            recorder.stop()
        }
        if let audioEngine {
            self.audioEngine = nil
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        if let writer = engineWriter {
            self.engineWriter = nil
            let log = self.log
            let previous = writerCloseTask
            writerCloseTask = Task {
                _ = await previous?.value
                let metrics = await writer.close()
                if metrics.writeErrorCount > 0 || metrics.droppedFrames > 0 {
                    log.warning(
                        "AVAudioEngine writer finished with \(metrics.writeErrorCount) write error(s), "
                            + "\(metrics.droppedFrames) dropped frame(s): \(metrics.lastWriteError ?? "none")"
                    )
                }
                return metrics
            }
        }
        guard let pending = writerCloseTask else { return nil }
        let metrics = await pending.value
        if writerCloseTask == pending {
            writerCloseTask = nil
        }
        return metrics
    }

    // MARK: - Live Capture Health Monitor

    /// Monitors the active backend for the whole recording: first check after 1.5 s, then every 3 s. Decisions
    /// come from `CaptureHealthPolicy`:
    /// - No audio ever captured by this backend, app in the foreground: switch to the next backend in place.
    /// - Audio was captured but stopped arriving, writes keep overflowing, or the app is in the background:
    ///   finalize what was captured as `.interrupted` (a playable prefix is never deleted).
    private func armCaptureWatchdog(recordingID: UUID, directory: URL, backend: CaptureBackend) {
        stopWatchdog()
        let baseline = currentHealthSample()
        watchdogTask = Task { @MainActor [weak self] in
            var previous = baseline
            var dropWindows = 0
            var interval: Duration = .milliseconds(1_500)
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                interval = .seconds(3)
                guard let self, self.isCurrentCapture(recordingID: recordingID, directory: directory, backend: backend) else {
                    return
                }
                let sample = self.currentHealthSample()
                let alive = self.recorder?.isRecording ?? (self.audioEngine?.isRunning ?? false)
                dropWindows = sample.droppedFrames > previous.droppedFrames ? dropWindows + 1 : 0
                let decision = CaptureHealthPolicy.decide(
                    previous: previous,
                    current: sample,
                    baseline: baseline,
                    alive: alive,
                    isAppInForeground: Self.isAppInForeground,
                    consecutiveDropWindows: dropWindows
                )
                previous = sample
                if decision == .keepRecording { continue }

                let metrics = self.engineWriter?.snapshotMetrics()
                self.log.warning(
                    "Capture backend \(backend.rawValue) unhealthy (\(decision)): alive=\(alive), "
                        + "fileBytes=\(sample.fileBytes) (baseline \(baseline.fileBytes)), "
                        + "capturedFrames=\(metrics?.capturedFrames ?? 0), writtenFrames=\(sample.writtenFrames), "
                        + "droppedFrames=\(sample.droppedFrames), writeErrors=\(metrics?.writeErrorCount ?? 0), "
                        + "lastWriteError=\(metrics?.lastWriteError ?? "none"))"
                )
                switch decision {
                case .keepRecording:
                    continue
                case .finalizePrefix:
                    self.lastError = dropWindows >= 2
                        ? "Recording stopped because audio couldn't be saved fast enough. What was captured has been saved."
                        : "Recording stopped because the microphone stopped delivering audio. What was captured has been saved."
                    _ = await self.stopRecording(reason: .interrupted)
                    return
                case .failOver:
                    await self.failOverStalledBackend(
                        recordingID: recordingID,
                        directory: directory,
                        backend: backend,
                        baseline: baseline
                    )
                    return
                }
            }
        }
    }

    private func failOverStalledBackend(
        recordingID: UUID,
        directory: URL,
        backend: CaptureBackend,
        baseline: CaptureHealthPolicy.Sample
    ) async {
        isSwitchingBackend = true
        defer { isSwitchingBackend = false }

        let finalMetrics = await teardownActiveBackend()
        // Stop may have been tapped (or an interruption arrived) while the old writer was closing.
        guard !Task.isCancelled, isCurrentCapture(recordingID: recordingID, directory: directory, backend: backend) else {
            return
        }
        // Judge the closed writer's final count and the file on disk, not the stalled snapshot: frames flushed
        // during teardown are real audio. Never delete or switch on top of a draft that captured anything.
        // A recorder may only flush its frames when stopped, so also decode the closed file itself.
        let draftURL = activeDraftMetadata.map { directory.appendingPathComponent($0.audioFilename) }
        let closedFileHasAudio = draftURL.map(Self.fileHasDecodableAudio) ?? false
        if (finalMetrics?.writtenFrames ?? 0) > 0 || closedFileHasAudio {
            log.warning("Stalled backend \(backend.rawValue) had already captured audio; saving it instead of switching")
            lastError = "Recording stopped because the microphone stopped delivering audio. What was captured has been saved."
            isSwitchingBackend = false
            _ = await stopRecording(reason: .interrupted)
            return
        }
        // This backend captured nothing at all (e.g. a priming-only file), so its file holds nothing to keep.
        if let oldFilename = activeDraftMetadata?.audioFilename {
            try? fileManager.removeItem(at: directory.appendingPathComponent(oldFilename))
        }

        do {
            let fallback = try startNextAvailableBackend(in: directory)
            if let currentMeta = activeDraftMetadata {
                let updated = currentMeta.with(filename: fallback.filename, backend: fallback.backend)
                try writeDraftMetadata(updated, in: directory)
                activeDraftMetadata = updated
            }
            activeBackend = fallback.backend
            log.info("Switched stalled capture \(recordingID) to fallback backend \(fallback.backend.rawValue) (\(fallback.filename))")
            armCaptureWatchdog(recordingID: recordingID, directory: directory, backend: fallback.backend)
        } catch {
            log.error("All capture backends stalled or failed for \(recordingID): \(error.localizedDescription)")
            await teardownActiveBackend()
            stopMetering()
            deactivateAudioSession()
            #if os(watchOS)
            endExtendedRuntimeSession()
            #endif
            try? fileManager.removeItem(at: directory)
            isRecording = false
            activeRecordingID = nil
            activeBackend = nil
            activeDraftDirectory = nil
            activeDraftMetadata = nil
            triedBackends = []
            startedAt = nil
            elapsedSeconds = 0
            normalizedLevel = 0
            lastError = "No microphone audio was received. Check microphone permissions or connected audio devices and try again."
        }
    }

    /// True when a closed draft file holds decodable audio frames (not just a container header or the empty
    /// ADTS priming flush).
    private nonisolated static func fileHasDecodableAudio(_ url: URL) -> Bool {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        let isADTS = url.lastPathComponent == AudioCaptureConfiguration.adtsAACFilename
        if CaptureHealthPolicy.isEmptyDraft(isADTS: isADTS, byteCount: Int64(size), knownWrittenFrames: nil) {
            return false
        }
        guard let file = try? AVAudioFile(forReading: url) else { return false }
        return file.length > 0
    }

    private func isCurrentCapture(recordingID: UUID, directory: URL, backend: CaptureBackend) -> Bool {
        isRecording && !isStopping
            && activeRecordingID == recordingID
            && activeDraftDirectory == directory
            && activeBackend == backend
    }

    private func currentHealthSample() -> CaptureHealthPolicy.Sample {
        let metrics = engineWriter?.snapshotMetrics()
        return CaptureHealthPolicy.Sample(
            writtenFrames: metrics?.writtenFrames ?? 0,
            fileBytes: currentDraftFileSize(),
            droppedFrames: metrics?.droppedFrames ?? 0
        )
    }

    private static var isAppInForeground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #elseif os(watchOS)
        WKApplication.shared().applicationState == .active
        #else
        true
        #endif
    }

    private func stopWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    private func currentDraftFileSize() -> Int64 {
        guard let directory = activeDraftDirectory,
              let filename = activeDraftMetadata?.audioFilename else {
            return 0
        }
        let url = directory.appendingPathComponent(filename)
        return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private func writeDraftMetadata(_ metadata: DraftMetadata, in directory: URL) throws {
        let metaData = try AfterwordJSONCoding.makeEncoder().encode(metadata)
        try metaData.write(to: directory.appendingPathComponent("draft-meta.json"), options: .atomic)
    }

    /// Reads, measures, and hashes the draft off the main actor (SHA-256 of a long recording takes a while).
    private func finalizeDraftOffMain(
        in directory: URL,
        id: UUID,
        reason: RecordingEndReason,
        knownMetadata: DraftMetadata?,
        knownWrittenFrames: Int64?
    ) async throws -> CapturedClip? {
        if let pending = writerCloseTask {
            _ = await pending.value
        }
        let device = self.device
        return try await Task.detached(priority: .userInitiated) {
            try AudioCaptureService.finalizeDraft(
                in: directory,
                id: id,
                reason: reason,
                knownMetadata: knownMetadata,
                knownWrittenFrames: knownWrittenFrames,
                device: device
            )
        }.value
    }

    private nonisolated static func finalizeDraft(
        in directory: URL,
        id: UUID,
        reason: RecordingEndReason,
        knownMetadata: DraftMetadata?,
        knownWrittenFrames: Int64?,
        device: SourceDevice
    ) throws -> CapturedClip? {
        let fileManager = FileManager.default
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
        // An encoder flush with no captured input (seen on physical iPhones) must not become a "recording", but
        // short real or crash-recovered drafts are kept.
        if CaptureHealthPolicy.isEmptyDraft(
            isADTS: audioFilename == AudioCaptureConfiguration.adtsAACFilename,
            byteCount: byteCount,
            knownWrittenFrames: knownWrittenFrames
        ) {
            return nil
        }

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

    private nonisolated static func loadDraftMetadata(in directory: URL) -> DraftMetadata? {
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
                } else if let engineWriter = self.engineWriter {
                    self.normalizedLevel = engineWriter.snapshotMetrics().normalizedLevel
                }
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    private func stopMetering() {
        meterTask?.cancel()
        meterTask = nil
    }

    private func cleanupFailedStart(directory: URL) async {
        stopWatchdog()
        stopMetering()
        await teardownActiveBackend()
        deactivateAudioSession()
        #if os(watchOS)
        endExtendedRuntimeSession()
        #endif
        triedBackends = []
        try? fileManager.removeItem(at: directory)
    }

    private func deactivateAudioSession() {
        #if !os(macOS)
        do {
            let session = AVAudioSession.sharedInstance()
            #if os(iOS)
            try? session.setPrefersNoInterruptionsFromSystemAlerts(false)
            #endif
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            log.warning("Could not deactivate audio session: \(error.localizedDescription)")
        }
        #endif
    }

    // MARK: - Route / configuration changes

    private func installEngineConfigurationObserver(for engine: AVAudioEngine) {
        removeEngineConfigurationObserver()
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleEngineConfigurationChange()
            }
        }
    }

    /// AirPods connecting, a headset unplugging, or a sample-rate change stops `AVAudioEngine`. Reinstall the
    /// tap at the new input format and restart into the same file; only finalize if that fails.
    private func handleEngineConfigurationChange() async {
        guard isRecording, !isStopping, !isSwitchingBackend,
              let engine = audioEngine, let writer = engineWriter else { return }
        guard !engine.isRunning else { return }

        let inputNode = engine.inputNode
        inputNode.removeTap(onBus: 0)
        let newFormat = inputNode.outputFormat(forBus: 0)
        guard newFormat.sampleRate > 0, newFormat.channelCount > 0 else {
            log.warning("Audio input disappeared after a route change; finalizing captured audio safely")
            _ = await stopRecording(reason: .interrupted)
            return
        }
        writer.installTap(on: inputNode)
        do {
            engine.prepare()
            try engine.start()
            log.info("Restarted AVAudioEngine after a route change: input=\(Int(newFormat.sampleRate)) Hz \(newFormat.channelCount) ch")
        } catch {
            log.warning("AVAudioEngine could not restart after a route change (\(error.localizedDescription)); finalizing captured audio safely")
            _ = await stopRecording(reason: .interrupted)
        }
    }

    private func removeEngineConfigurationObserver() {
        if let engineConfigObserver {
            NotificationCenter.default.removeObserver(engineConfigObserver)
            self.engineConfigObserver = nil
        }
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
        let finished = ObjectIdentifier(recorder)
        Task { @MainActor [weak self] in
            // Ignore late callbacks from a recorder that was already replaced (e.g. after a backend switch).
            guard let self, self.isRecording, let current = self.recorder, ObjectIdentifier(current) == finished else { return }
            self.log.warning("AVAudioRecorder stopped unexpectedly; finalizing captured audio")
            _ = await self.stopRecording(reason: .interrupted)
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let desc = error?.localizedDescription ?? "Unknown encode error"
        let failed = ObjectIdentifier(recorder)
        Task { @MainActor [weak self] in
            guard let self, self.isRecording, let current = self.recorder, ObjectIdentifier(current) == failed else { return }
            self.log.error("AVAudioRecorder encode error: \(desc)")
            self.lastError = "Audio encoding error: \(desc)"
            _ = await self.stopRecording(reason: .interrupted)
        }
    }
}

#if os(watchOS)
// MARK: - watchOS wrist-down runtime

extension AudioCaptureService: WKExtendedRuntimeSessionDelegate {
    /// Started in the foreground with the recording; keeps the app running wrist-down and behind the watch face
    /// for up to 1 hour (Watch-Info.plist declares `WKBackgroundModes: physical-therapy`, a background session
    /// rather than a frontmost-only session like `mindfulness`). Recording continues even if the session can't start.
    @discardableResult
    fileprivate func startExtendedRuntimeSession() -> Bool {
        guard runtimeSession == nil else { return true }
        // A session can only start from the foreground; recording itself still proceeds without one.
        guard WKApplication.shared().applicationState == .active else {
            log.warning("watchOS extended runtime session not started: the app isn't in the foreground")
            return false
        }
        let session = WKExtendedRuntimeSession()
        session.delegate = self
        session.start()
        runtimeSession = session
        return true
    }

    fileprivate func endExtendedRuntimeSession() {
        runtimeSessionRestarts = 0
        guard let session = runtimeSession else { return }
        runtimeSession = nil
        if session.state == .running || session.state == .scheduled {
            session.invalidate()
        }
    }

    nonisolated func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        let remainingSeconds = extendedRuntimeSession.expirationDate.map { Int($0.timeIntervalSinceNow.rounded()) }
        Task { @MainActor [weak self] in
            self?.runtimeSessionRestarts = 0
            if let remainingSeconds {
                self?.log.info("watchOS extended runtime session started for background recording (expires in \(remainingSeconds) s)")
            } else {
                self?.log.info("watchOS extended runtime session started for background recording")
            }
        }
    }

    nonisolated func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        let expiring = ObjectIdentifier(extendedRuntimeSession)
        Task { @MainActor [weak self] in
            guard let self, let current = self.runtimeSession, ObjectIdentifier(current) == expiring,
                  self.isRecording else { return }
            self.log.warning("watchOS extended runtime is about to expire; finalizing the recording safely")
            self.lastError = "Recording reached the Apple Watch background time limit and was saved."
            _ = await self.stopRecording(reason: .interrupted)
        }
    }

    nonisolated func extendedRuntimeSession(
        _ extendedRuntimeSession: WKExtendedRuntimeSession,
        didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason,
        error: Error?
    ) {
        let invalidated = ObjectIdentifier(extendedRuntimeSession)
        let detail = error?.localizedDescription ?? "none"
        let expired = reason == .expired
        let involuntary = reason != .none
        let rawReason = reason.rawValue
        Task { @MainActor [weak self] in
            // Our own `invalidate()` clears `runtimeSession` first, so only system-initiated endings get here.
            guard let self, let current = self.runtimeSession, ObjectIdentifier(current) == invalidated else { return }
            self.runtimeSession = nil
            self.log.warning("watchOS extended runtime session ended (reason \(rawReason), error \(detail))")
            guard self.isRecording else { return }
            if expired {
                self.lastError = "Recording reached the Apple Watch background time limit and was saved."
                _ = await self.stopRecording(reason: .interrupted)
            } else if involuntary {
                // Without a session the app is suspended at the next wrist-down. In the foreground, try once to
                // reacquire one; otherwise (or if that fails) save cleanly rather than record unprotected.
                if Self.isAppInForeground, self.runtimeSessionRestarts < 1 {
                    self.runtimeSessionRestarts += 1
                    if self.startExtendedRuntimeSession() {
                        self.log.info("Reacquiring the watchOS extended runtime session for the active recording")
                        return
                    }
                }
                self.lastError = "Apple Watch ended background recording early; what was captured has been saved."
                _ = await self.stopRecording(reason: .interrupted)
            }
        }
    }
}
#endif

private struct SendablePCMBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

/// Serialized writer that copies incoming real-time `AVAudioEngine` tap buffers off the audio thread,
/// converts from any hardware sample rate / channel layout into `file.processingFormat` (with downmix),
/// streams ADTS AAC frames to disk, and flushes cleanly before closing.
private final class EngineAudioWriter: @unchecked Sendable {
    struct Metrics: Sendable {
        var capturedFrames: Int64 = 0
        var writtenFrames: Int64 = 0
        var droppedFrames: Int64 = 0
        var queuedBuffers: Int = 0
        var normalizedLevel: Float = 0
        var writeErrorCount: Int = 0
        var lastWriteError: String?
    }

    /// Upper bound on buffers waiting for the disk (~64 × 4096 frames ≈ 5 s at 48 kHz). Beyond it new audio is
    /// dropped and counted instead of growing memory without limit; the health monitor then sees no progress.
    private static let maxQueuedBuffers = 64

    private let queue = DispatchQueue(label: "com.kmedved.afterword.capture.writer", qos: .userInitiated)
    private let targetFormat: AVAudioFormat
    private let livePCMObserver: (@Sendable ([Float]) -> Void)?
    private let liveTargetFormat: AVAudioFormat?
    private let log: AppLog
    private let metricsLock = OSAllocatedUnfairLock(initialState: Metrics())

    // Guarded strictly by `queue`.
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var liveConverter: AVAudioConverter?
    private var isClosed = false

    init(file: AVAudioFile, livePCMObserver: (@Sendable ([Float]) -> Void)? = nil, log: AppLog) {
        self.file = file
        self.targetFormat = file.processingFormat
        self.livePCMObserver = livePCMObserver
        self.liveTargetFormat = livePCMObserver == nil
            ? nil
            : AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        self.log = log
    }

    /// Installs the audio tap from a `nonisolated` context so Swift 6 does not inherit `@MainActor`
    /// isolation into the CoreAudio real-time tap callback (which would trap with `_dispatch_assert_queue_fail`).
    /// `format: nil` taps the input bus in whatever format it currently has (it changes with the audio route).
    func installTap(on inputNode: AVAudioInputNode) {
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            self?.enqueue(buffer: buffer)
        }
    }

    func enqueue(buffer: AVAudioPCMBuffer) {
        let frameLength = Int64(buffer.frameLength)
        guard frameLength > 0 else { return }

        let level = Self.computeNormalizedLevel(buffer)
        let accepted: Bool = metricsLock.withLock { state in
            state.capturedFrames += frameLength
            state.normalizedLevel = level
            guard state.queuedBuffers < Self.maxQueuedBuffers else {
                state.droppedFrames += frameLength
                return false
            }
            state.queuedBuffers += 1
            return true
        }
        guard accepted else { return }

        guard let copied = Self.copyPCMBuffer(buffer) else {
            metricsLock.withLock { $0.queuedBuffers -= 1 }
            return
        }
        let transfer = SendablePCMBuffer(buffer: copied)
        queue.async { [self] in
            writeBufferOnQueue(transfer.buffer)
            metricsLock.withLock { $0.queuedBuffers -= 1 }
        }
    }

    func snapshotMetrics() -> Metrics {
        metricsLock.withLock { $0 }
    }

    func close() async -> Metrics {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                finishOnQueue()
                let snapshot = metricsLock.withLock { $0 }
                continuation.resume(returning: snapshot)
            }
        }
    }

    func closeSynchronously() {
        queue.sync {
            finishOnQueue()
        }
    }

    private func writeBufferOnQueue(_ rawBuffer: AVAudioPCMBuffer) {
        guard !isClosed, let file else { return }

        // Pro interfaces can expose >2 channels without a channel layout, which AVAudioConverter can't downmix.
        guard let buffer = Self.averagedToMonoIfNeeded(rawBuffer) else {
            recordWriteError("Could not mix a \(rawBuffer.format.channelCount)-channel input buffer down to mono")
            return
        }
        forwardLivePCMIfNeeded(buffer)

        do {
            let inputFormat = buffer.format
            if inputFormat.sampleRate == targetFormat.sampleRate,
               inputFormat.channelCount == targetFormat.channelCount,
               inputFormat.commonFormat == targetFormat.commonFormat,
               inputFormat.isInterleaved == targetFormat.isInterleaved {
                // A route change can land on the target format directly: flush what the old converter still
                // holds first, so no audio is lost or reordered.
                if let previous = converter {
                    drain(previous, into: file)
                    converter = nil
                }
                let written = Int64(buffer.frameLength)
                try file.write(from: buffer)
                metricsLock.withLock { $0.writtenFrames += written }
                return
            }

            let activeConverter: AVAudioConverter
            if let existing = converter, existing.inputFormat == inputFormat {
                activeConverter = existing
            } else {
                // Input format changed (route change): drain what the old converter still holds first.
                if let previous = converter {
                    drain(previous, into: file)
                    converter = nil
                }
                guard let created = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                    recordWriteError("Could not create AVAudioConverter from \(inputFormat) to \(targetFormat)")
                    return
                }
                created.downmix = true
                converter = created
                activeConverter = created
            }

            let ratio = targetFormat.sampleRate / max(1.0, inputFormat.sampleRate)
            let capacity = max(128, AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 128)
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

            var didProvide = false
            // Pull until the converter has consumed this buffer; it may need several output buffers.
            while true {
                converted.frameLength = 0
                var convertError: NSError?
                let status = activeConverter.convert(to: converted, error: &convertError) { _, outStatus in
                    if didProvide {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    didProvide = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                if let convertError {
                    recordWriteError("AVAudioConverter error: \(convertError.localizedDescription)")
                    return
                }
                if converted.frameLength > 0 {
                    let written = Int64(converted.frameLength)
                    try file.write(from: converted)
                    metricsLock.withLock { $0.writtenFrames += written }
                }
                if status != .haveData || converted.frameLength == 0 {
                    break
                }
            }
        } catch {
            recordWriteError("AVAudioFile write error: \(error.localizedDescription)")
        }
    }

    /// Flushes a converter's buffered tail (end of stream) into the file.
    private func drain(_ activeConverter: AVAudioConverter, into file: AVAudioFile) {
        guard let tail = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4096) else { return }
        while true {
            tail.frameLength = 0
            var flushError: NSError?
            let status = activeConverter.convert(to: tail, error: &flushError) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if flushError != nil || status == .error { return }
            if tail.frameLength > 0 {
                do {
                    let written = Int64(tail.frameLength)
                    try file.write(from: tail)
                    metricsLock.withLock { $0.writtenFrames += written }
                } catch {
                    recordWriteError("AVAudioFile flush error: \(error.localizedDescription)")
                    return
                }
            }
            if status == .endOfStream || tail.frameLength == 0 {
                return
            }
        }
    }

    private func finishOnQueue() {
        guard !isClosed else { return }
        isClosed = true

        if let activeConverter = converter, let file {
            drain(activeConverter, into: file)
        }

        // Close explicitly so the ADTS frames are on disk before anyone reads the file.
        file?.close()
        self.file = nil
        self.converter = nil
        self.liveConverter = nil
    }

    private func forwardLivePCMIfNeeded(_ buffer: AVAudioPCMBuffer) {
        guard let livePCMObserver, let liveTargetFormat else { return }
        let inputFormat = buffer.format
        if inputFormat.sampleRate == liveTargetFormat.sampleRate,
           inputFormat.channelCount == liveTargetFormat.channelCount,
           inputFormat.commonFormat == liveTargetFormat.commonFormat,
           !inputFormat.isInterleaved,
           let ptr = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            livePCMObserver(Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength))))
            return
        }
        let activeLiveConverter: AVAudioConverter
        if let existing = liveConverter, existing.inputFormat == inputFormat {
            activeLiveConverter = existing
        } else {
            guard let created = AVAudioConverter(from: inputFormat, to: liveTargetFormat) else { return }
            created.downmix = true
            liveConverter = created
            activeLiveConverter = created
        }
        let ratio = liveTargetFormat.sampleRate / max(1.0, inputFormat.sampleRate)
        let capacity = max(128, AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 128)
        guard let converted = AVAudioPCMBuffer(pcmFormat: liveTargetFormat, frameCapacity: capacity) else { return }
        var didProvide = false
        var convertError: NSError?
        let status = activeLiveConverter.convert(to: converted, error: &convertError) { _, outStatus in
            if didProvide {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvide = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard convertError == nil, status != .error, converted.frameLength > 0,
              let ptr = converted.floatChannelData?[0] else { return }
        livePCMObserver(Array(UnsafeBufferPointer(start: ptr, count: Int(converted.frameLength))))
    }

    private func recordWriteError(_ message: String) {
        let shouldLog: Bool = metricsLock.withLock { state in
            state.writeErrorCount += 1
            state.lastWriteError = message
            return state.writeErrorCount <= 5
        }
        if shouldLog {
            log.error(message)
        }
    }

    /// Averages >2-channel float input that has no channel layout into a mono buffer at the same sample rate.
    /// Other formats pass through unchanged (AVAudioConverter downmixes mono/stereo itself).
    private static func averagedToMonoIfNeeded(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let format = buffer.format
        guard format.channelCount > 2, format.channelLayout == nil else { return buffer }
        guard format.commonFormat == .pcmFormatFloat32,
              let source = buffer.floatChannelData,
              let monoFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: format.sampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let destination = mono.floatChannelData?[0] else {
            return nil
        }
        let frames = Int(buffer.frameLength)
        let channels = Int(format.channelCount)
        mono.frameLength = buffer.frameLength
        let scale = 1.0 / Float(channels)
        if format.isInterleaved {
            let samples = source[0]
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels {
                    sum += samples[frame * channels + channel]
                }
                destination[frame] = sum * scale
            }
        } else {
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels {
                    sum += source[channel][frame]
                }
                destination[frame] = sum * scale
            }
        }
        return mono
    }

    private static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameLength = source.frameLength
        guard frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: frameLength) else {
            return nil
        }
        copy.frameLength = frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: source.audioBufferList))
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        let bufferCount = min(srcList.count, dstList.count)
        for index in 0..<bufferCount {
            let byteCount = Int(min(srcList[index].mDataByteSize, dstList[index].mDataByteSize))
            if let srcData = srcList[index].mData, let dstData = dstList[index].mData, byteCount > 0 {
                memcpy(dstData, srcData, byteCount)
                dstList[index].mDataByteSize = UInt32(byteCount)
            }
        }
        return copy
    }

    /// RMS level across every channel, for both interleaved and non-interleaved float or int16 buffers.
    private static func computeNormalizedLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return 0 }
        let interleaved = buffer.format.isInterleaved
        let streams = interleaved ? 1 : channels
        let samplesPerStream = interleaved ? frames * channels : frames

        var sumSquares: Double = 0
        if let floatChannels = buffer.floatChannelData {
            for stream in 0..<streams {
                let samples = floatChannels[stream]
                for i in 0..<samplesPerStream {
                    let sample = Double(samples[i])
                    sumSquares += sample * sample
                }
            }
        } else if let int16Channels = buffer.int16ChannelData {
            let scale = 1.0 / 32768.0
            for stream in 0..<streams {
                let samples = int16Channels[stream]
                for i in 0..<samplesPerStream {
                    let sample = Double(samples[i]) * scale
                    sumSquares += sample * sample
                }
            }
        } else {
            return 0
        }

        let rms = sqrt(sumSquares / Double(frames * channels))
        let db = 20.0 * log10(max(rms, 1e-6))
        return Float(max(0.0, min(1.0, (db + 50.0) / 50.0)))
    }
}

private enum CaptureServiceError: LocalizedError {
    case noAudioInputAvailable
    case recorderStartFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAudioInputAvailable:
            return "No audio input channel is currently available."
        case .recorderStartFailed(let backend):
            return "\(backend) failed to start recording."
        }
    }
}
