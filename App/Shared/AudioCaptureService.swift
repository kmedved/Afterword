import AfterwordCore
import AVFAudio
import Foundation
import Observation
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

/// A call to record (Mac only): the app it is in, nil when none was detected, and the microphone that app uses.
struct CallCaptureRequest: Sendable, Equatable {
    var source: CallSource?
    var microphoneUID: String?

    /// "Zoom call", or "call".
    var label: String { source.map { "\($0.name) call" } ?? "call" }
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
///   - A call: `MacCallCapture` (system-audio tap + microphone) -> ADTS `.aac` via `AVAudioFile` (24 kHz / 96 kbps
///     stereo, left = Me, right = Others), and nothing in its place: a microphone alone would miss the others.
/// - **Straight into the Private section** (iPhone and Mac): the `AVAudioEngine` tap -> `PrivateDraftWriter`, which seals
///   each piece as it comes. Nothing in its place either: the others write files that aren't sealed.
///
/// A health monitor checks throughout capture that audio keeps reaching the file. A backend that never
/// delivers audio is replaced in place (foreground only); once audio exists, a stall finalizes the playable
/// prefix as `.interrupted` instead of discarding it. Start, stop, and backend switches are serialized.
///
/// On watchOS a `WKExtendedRuntimeSession` keeps the app running wrist-down for the length of a recording.
@MainActor
@Observable
final class AudioCaptureService: NSObject, AVAudioRecorderDelegate {
    enum CaptureBackend: String, Sendable {
        case avAudioRecorderADTS
        case avAudioRecorderCBRCAF
        case avAudioEngineADTS
        #if os(macOS)
        case callTapADTS
        #endif

        /// Writes through `EngineAudioWriter`, which counts its frames exactly; a recorder is judged by file size.
        var usesEngineWriter: Bool { self != .avAudioRecorderADTS && self != .avAudioRecorderCBRCAF }
    }

    fileprivate struct DraftMetadata: Codable, Sendable {
        let id: UUID
        let createdAt: Date
        var audioFilename: String
        let localeIdentifier: String?
        let continuationOf: UUID?
        var backend: String
        /// For a call, so one recovered after a crash is still a call.
        var audioLayout: RecordingAudioLayout?
        var callApp: String?
    }

    private(set) var isRecording = false
    private(set) var activeRecordingID: UUID?
    private(set) var activeBackend: CaptureBackend?
    private(set) var startedAt: Date?
    /// The call being recorded; nil while recording anything else.
    private(set) var activeCall: CallCaptureRequest?
    /// The recording that is starting, under way or being closed, when it goes straight into the Private section.
    private(set) var privateRecordingID: UUID?
    private(set) var lastInterruptedRecordingID: UUID?
    private(set) var lastError: String?
    /// True while a recording is starting, stopping, or switching backends; Record/Stop controls should be
    /// disabled so a second tap can't start a parallel recording or race the stop.
    var isTransitioning: Bool { isStarting || isStopping || isSwitchingBackend }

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
    /// The Private section's stores, only while a recording into it starts: its file is sealed with their key.
    private var privateStores: PrivateStores?
    /// Such a recording's file. It has all of the key it needs, so it goes on when the section locks.
    private var privateDraft: PrivateDraftWriter?
    private var activeDraftDirectory: URL?
    private var activeDraftMetadata: DraftMetadata?
    /// The last draft this launch made. Launch recovery leaves it alone from its first moment: an intent can start a
    /// recording while the app is still launching, before `activeRecordingID` is set.
    private var latestDraftID: UUID?
    private var triedBackends: [CaptureBackend] = []
    private var watchdogTask: Task<Void, Never>?
    private var isStarting = false
    private var isStopping = false
    private var isSwitchingBackend = false
    private var engineConfigObserver: NSObjectProtocol?
    #if os(watchOS)
    private var runtimeSession: WKExtendedRuntimeSession?
    /// Reacquisition attempts after the system ended the session mid-recording (reset when one starts).
    private var runtimeSessionRestarts = 0
    #endif

    var onClipFinalized: ((CapturedClip) async throws -> Void)?
    /// A recording made straight into the Private section is complete, and the section can take it in.
    var onPrivateDraftFinished: () async -> Void = {}
    var onRecordingStarted: () -> Void = {}
    var onRecordingEnded: () -> Void = {}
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
    private var callCapture: MacCallCapture?
    #endif

    private var effectivePreferredBackends: [CaptureBackend] {
        if privateRecordingID != nil { return [.avAudioEngineADTS] }
        #if os(macOS)
        if activeCall != nil { return [.callTapADTS] }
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
            if id == latestDraftID { continue }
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

    /// With `privateStores` it is made straight into the Private section.
    func startRecording(
        continuationOf: UUID? = nil, call: CallCaptureRequest? = nil, into privateStores: PrivateStores? = nil
    ) async -> Bool {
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
        activeCall = call

        let id = UUID()
        let directory: URL
        self.privateStores = privateStores
        defer { self.privateStores = nil }
        if let privateStores {
            privateRecordingID = id
            directory = privateStores.draftFolder(for: id)
        } else {
            latestDraftID = id
            directory = draftsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        }
        do {
            if privateStores == nil {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                #if os(macOS)
                if case .held(let lock) = ExclusiveFileLock.claim(ExclusiveFileLock.draftLockURL(draftDirectory: directory)) {
                    draftLock = lock
                }
                #endif
            }
            // Write draft metadata before audio starts so a crash in the first moments still recovers
            // `continuationOf` and the true start time.
            let firstBackend = effectivePreferredBackends[0]
            var metadata = DraftMetadata(
                id: id,
                createdAt: Date(),
                audioFilename: filename(for: firstBackend),
                localeIdentifier: Locale.current.identifier,
                continuationOf: continuationOf,
                backend: firstBackend.rawValue,
                audioLayout: call == nil ? nil : .stereoMeOthers,
                callApp: call?.source?.bundleID
            )
            // A private one says all this itself, sealed (`PrivateDraftDetails`).
            if privateStores == nil { try writeDraftMetadata(metadata, in: directory) }

            #if os(watchOS)
            startExtendedRuntimeSession()
            #endif
            try activateAudioSessionForRecording()

            triedBackends = []
            let started = try await startNextAvailableBackend(in: directory)
            if started.filename != metadata.audioFilename || started.backend.rawValue != metadata.backend {
                metadata.audioFilename = started.filename
                metadata.backend = started.backend.rawValue
                try writeDraftMetadata(metadata, in: directory)
            }

            activeDraftDirectory = directory
            activeDraftMetadata = metadata
            activeRecordingID = id
            activeBackend = started.backend
            startedAt = metadata.createdAt
            isRecording = true
            onRecordingStarted()
            if continuationOf != nil { dismissInterruptionBanner() }
            armCaptureWatchdog(recordingID: id, directory: directory, backend: started.backend)
            log.info("Started \(started.backend.rawValue) recording \(logName(id)) (\(started.filename))")
            return true
        } catch {
            await cleanupFailedStart(directory: directory)
            lastError = "Could not start recording: \(error.localizedDescription)"
            log.error("Capture start failed: \(error)")
            return false
        }
    }

    /// False when there was nothing to save, or it couldn't be.
    @discardableResult
    func stopRecording(reason: RecordingEndReason = .userStopped) async -> Bool {
        guard isRecording, !isStopping, let directory = activeDraftDirectory, let id = activeRecordingID else {
            return false
        }
        isStopping = true
        defer { isStopping = false }
        #if os(macOS)
        defer { draftLock = nil }
        #endif

        #if os(watchOS)
        // The clip is only safe once it is saved and queued: until then the app keeps running wrist-down.
        defer { endExtendedRuntimeSession() }
        #endif

        stopWatchdog()

        let writerMetrics = await teardownActiveBackend()
        deactivateAudioSession()
        let savedMetadata = activeDraftMetadata
        if let privateDraft {
            let isSaved = await finish(privateDraft, in: directory, reason: reason, writtenFrames: writerMetrics?.writtenFrames)
            clearActiveCapture()
            if isSaved { await onPrivateDraftFinished() }
            return isSaved
        }
        clearActiveCapture()

        do {
            let backend = savedMetadata.flatMap { CaptureBackend(rawValue: $0.backend) }
            let knownWrittenFrames = backend?.usesEngineWriter == true ? writerMetrics?.writtenFrames : nil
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
                return false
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
            return true
        } catch {
            lastError = "Failed finalizing recording: \(error.localizedDescription)"
            log.error("Finalization failed for \(id): \(error)")
            return false
        }
    }

    /// Closes what was recorded straight into the Private section. It is sealed and whole already. `writtenFrames` is nil when
    /// the watchdog closed its writer before, which only stops a recording that has some.
    private func finish(_ draft: PrivateDraftWriter, in directory: URL, reason: RecordingEndReason, writtenFrames: Int64?) async -> Bool {
        guard writtenFrames != 0 else {
            try? fileManager.removeItem(at: directory)
            lastError = "Recording contained no audio frames."
            return false
        }
        do {
            try await Task.detached(priority: .userInitiated) { try draft.finish(reason) }.value
        } catch {
            // It is taken in up to where the disk took it, like one that was cut off.
            log.error("Couldn't close a private recording: \(error)")
            lastError = "The end of your private recording couldn’t be saved: \(error.localizedDescription) What came before it is in Private."
        }
        if reason == .interrupted, lastError == nil {
            lastError = "Your private recording was interrupted. The audio up to that point is in Private."
        }
        log.info("Finished a private recording")
        return true
    }

    /// The log says nothing of which recordings the Private section has.
    private func logName(_ id: UUID) -> String { privateRecordingID == nil ? id.uuidString : "in Private" }

    /// Saves what was captured so far because recording can't go on.
    private func saveInterrupted(_ reason: String, telling message: String? = nil) async {
        guard isRecording else { return }
        log.warning(reason)
        if let message { lastError = message }
        await stopRecording(reason: .interrupted)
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
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothHFP]
        var isHighQuality = false
        if hqRequested, #available(iOS 26.0, *) {
            do {
                try session.setCategory(.playAndRecord, mode: .default, options: options.union(.bluetoothHighQualityRecording))
                isHighQuality = true
            } catch {
                log.warning("iOS HQ Bluetooth recording option failed, falling back to HFP: \(error.localizedDescription)")
            }
        }
        if !isHighQuality { try session.setCategory(.playAndRecord, mode: .default, options: options) }
        try? session.setPrefersNoInterruptionsFromSystemAlerts(hqRequested)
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

    private func filename(for backend: CaptureBackend) -> String {
        if privateRecordingID != nil { return PrivateDraftWriter.filename }
        return backend == .avAudioRecorderCBRCAF ? AudioCaptureConfiguration.constantBitrateCAFFilename : AudioCaptureConfiguration.adtsAACFilename
    }

    private func startNextAvailableBackend(in directory: URL) async throws -> (backend: CaptureBackend, filename: String) {
        let candidates = effectivePreferredBackends.filter { !triedBackends.contains($0) }
        var lastBackendError: Error = CaptureServiceError.noAudioInputAvailable

        for backend in candidates {
            triedBackends.append(backend)
            do {
                let filename = filename(for: backend)
                let url = directory.appendingPathComponent(filename)
                try? fileManager.removeItem(at: url)
                let format = AudioCaptureConfiguration.voiceDefault
                switch backend {
                case .avAudioRecorderADTS: try startAVAudioRecorder(url, settings: format.avAudioRecorderAACSettings())
                case .avAudioRecorderCBRCAF: try startAVAudioRecorder(url, settings: format.avAudioRecorderConstantBitrateCAFSettings())
                case .avAudioEngineADTS: try startAVAudioEngineADTS(url)
                #if os(macOS)
                case .callTapADTS: try await startCallCapture(url)
                #endif
                }
                return (backend, filename)
            } catch {
                lastBackendError = error
                log.warning("Capture backend \(backend.rawValue) unavailable, trying fallback: \(error.localizedDescription)")
            }
        }
        throw lastBackendError
    }

    private func startAVAudioRecorder(_ url: URL, settings: [String: Any]) throws {
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.delegate = self
        recorder.isMeteringEnabled = true
        guard recorder.prepareToRecord(), recorder.record() else {
            recorder.stop()
            try? fileManager.removeItem(at: url)
            throw CaptureServiceError.recorderStartFailed
        }
        self.recorder = recorder
    }

    private func startAVAudioEngineADTS(_ adtsURL: URL) throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureServiceError.noAudioInputAvailable
        }

        let file: any SoundFile
        if let privateRecordingID {
            guard let privateStores else { throw CaptureServiceError.recorderStartFailed }
            let details = PrivateDraftDetails(createdAt: Date(), sourceDevice: device, localeIdentifier: Locale.current.identifier)
            let draft = try privateStores.makeDraft(privateRecordingID, details: details)
            (privateDraft, file) = (draft, draft)
        } else {
            file = try AudioCaptureConfiguration.voiceDefault.makeADTSFile(at: adtsURL)
        }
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
    }

    #if os(macOS)
    private func startCallCapture(_ url: URL) async throws {
        let file = try AudioCaptureConfiguration.callStereo.makeADTSFile(at: url)
        let writer = EngineAudioWriter(file: file, livePCMObserver: livePCMObserver, log: log)
        let capture = MacCallCapture(
            microphoneUID: activeCall?.microphoneUID,
            log: log,
            onBuffer: { writer.enqueue(buffer: $0) },
            onGap: { writer.appendSilence(seconds: $0) },
            onFailure: { [weak self] reason in
                Task { @MainActor [weak self] in
                    // Not when it is already being saved, or another recording has started since.
                    guard let self, callCapture?.hasFailed == true else { return }
                    await saveInterrupted(
                        "Call capture can't go on; finalizing captured audio: \(reason)",
                        telling: "Recording the call stopped: \(reason) What was captured has been saved."
                    )
                }
            }
        )
        do {
            try await capture.start()
        } catch {
            writer.closeSynchronously()
            try? fileManager.removeItem(at: url)
            throw error
        }
        callCapture = capture
        engineWriter = writer
    }

    /// The call app moved to another microphone: record from that one too. While capture is still starting this does
    /// nothing, and the next call, a second later, does it.
    func followCallMicrophone(uid: String?) {
        guard let callCapture, activeCall?.microphoneUID != uid else { return }
        activeCall?.microphoneUID = uid
        callCapture.follow(microphoneUID: uid)
    }

    /// Each side's level now, and whether the others were ever heard; nil unless a call is being recorded.
    func currentCallLevels() -> MacCallCapture.Levels? {
        callCapture?.levels
    }
    #endif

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
        #if os(macOS)
        let callCapture = self.callCapture
        self.callCapture = nil
        #endif
        if let writer = engineWriter {
            self.engineWriter = nil
            let log = self.log
            let previous = writerCloseTask
            writerCloseTask = Task {
                _ = await previous?.value
                #if os(macOS)
                await callCapture?.stop()
                #endif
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
                #if os(macOS)
                // Changing microphones: audio comes back in a moment, or `onFailure` says it won't.
                if self.callCapture?.isSettling == true { continue }
                let isCallRunning = self.callCapture?.isRunning ?? false
                #else
                let isCallRunning = false
                #endif
                let sample = self.currentHealthSample()
                let alive = self.recorder?.isRecording ?? self.audioEngine?.isRunning ?? isCallRunning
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
                        backend: backend
                    )
                    return
                }
            }
        }
    }

    private func failOverStalledBackend(
        recordingID: UUID,
        directory: URL,
        backend: CaptureBackend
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
        let closedFileHasAudio = activeDraftAudioURL.map(Self.fileHasDecodableAudio) ?? false
        if (finalMetrics?.writtenFrames ?? 0) > 0 || closedFileHasAudio {
            log.warning("Stalled backend \(backend.rawValue) had already captured audio; saving it instead of switching")
            lastError = "Recording stopped because the microphone stopped delivering audio. What was captured has been saved."
            isSwitchingBackend = false
            _ = await stopRecording(reason: .interrupted)
            return
        }
        // This backend captured nothing at all (e.g. a priming-only file), so its file holds nothing to keep.
        if let activeDraftAudioURL { try? fileManager.removeItem(at: activeDraftAudioURL) }

        do {
            let fallback = try await startNextAvailableBackend(in: directory)
            if var updated = activeDraftMetadata {
                updated.audioFilename = fallback.filename
                updated.backend = fallback.backend.rawValue
                try writeDraftMetadata(updated, in: directory)
                activeDraftMetadata = updated
            }
            activeBackend = fallback.backend
            log.info("Switched stalled capture \(recordingID) to fallback backend \(fallback.backend.rawValue) (\(fallback.filename))")
            armCaptureWatchdog(recordingID: recordingID, directory: directory, backend: fallback.backend)
        } catch {
            log.error("All capture backends stalled or failed for \(logName(recordingID)): \(error.localizedDescription)")
            let wasCall = activeCall != nil
            await cleanupFailedStart(directory: directory)
            clearActiveCapture()
            lastError = wasCall
                ? "The call wasn't recorded: no audio arrived. Check the connected audio devices and try again."
                : "No microphone audio was received. Check microphone permissions or connected audio devices and try again."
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

    private var activeDraftAudioURL: URL? {
        guard let activeDraftDirectory, let activeDraftMetadata else { return nil }
        return activeDraftDirectory.appendingPathComponent(activeDraftMetadata.audioFilename)
    }

    private func currentDraftFileSize() -> Int64 {
        Int64((try? activeDraftAudioURL?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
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
        let candidateFilenames = [
            metadata?.audioFilename, AudioCaptureConfiguration.adtsAACFilename, AudioCaptureConfiguration.constantBitrateCAFFilename,
        ].compactMap(\.self)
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
            continuationOf: metadata?.continuationOf,
            audioLayout: metadata?.audioLayout,
            callApp: metadata?.callApp
        )

        return CapturedClip(manifest: manifest, audioURL: audioURL, draftDirectoryURL: directory)
    }

    private nonisolated static func loadDraftMetadata(in directory: URL) -> DraftMetadata? {
        let metaURL = directory.appendingPathComponent("draft-meta.json")
        guard let data = try? Data(contentsOf: metaURL) else { return nil }
        return try? AfterwordJSONCoding.makeDecoder().decode(DraftMetadata.self, from: data)
    }

    /// The microphone's level now (0...1), for a meter to ask as often as it draws. Nothing measures it otherwise, so a
    /// recording with no meter on screen costs the main thread nothing.
    func currentLevel() -> Float {
        guard let recorder else { return engineWriter?.snapshotMetrics().normalizedLevel ?? 0 }
        recorder.updateMeters()
        return max(0, min(1, (recorder.averagePower(forChannel: 0) + 50) / 50))
    }

    private func clearActiveCapture() {
        let wasRecording = isRecording
        isRecording = false
        activeRecordingID = nil
        activeCall = nil
        (privateRecordingID, privateDraft) = (nil, nil)
        activeBackend = nil
        activeDraftDirectory = nil
        activeDraftMetadata = nil
        triedBackends = []
        startedAt = nil
        if wasRecording {
            onRecordingEnded()
        }
    }

    private func cleanupFailedStart(directory: URL) async {
        stopWatchdog()
        await teardownActiveBackend()
        deactivateAudioSession()
        #if os(watchOS)
        endExtendedRuntimeSession()
        #endif
        triedBackends = []
        activeCall = nil
        (privateRecordingID, privateDraft) = (nil, nil)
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
            await saveInterrupted("Audio input disappeared after a route change; finalizing captured audio safely")
            return
        }
        writer.installTap(on: inputNode)
        do {
            engine.prepare()
            try engine.start()
            log.info("Restarted AVAudioEngine after a route change: input=\(Int(newFormat.sampleRate)) Hz \(newFormat.channelCount) ch")
        } catch {
            await saveInterrupted("AVAudioEngine could not restart after a route change (\(error.localizedDescription)); finalizing captured audio safely")
        }
    }

    private func removeEngineConfigurationObserver() {
        if let engineConfigObserver {
            NotificationCenter.default.removeObserver(engineConfigObserver)
            self.engineConfigObserver = nil
        }
    }

    /// Never removed: the service lives as long as the app.
    private func installAudioSessionObservers() {
        #if !os(macOS)
        _ = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                rawType == AVAudioSession.InterruptionType.began.rawValue
            else { return }
            Task { @MainActor [weak self] in
                await self?.saveInterrupted("Audio session interrupted; finalizing recording safely")
            }
        }

        _ = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.saveInterrupted("Media services reset; finalizing active recording")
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
            guard let self, let current = self.recorder, ObjectIdentifier(current) == finished else { return }
            await self.saveInterrupted("AVAudioRecorder stopped unexpectedly; finalizing captured audio")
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

    /// Reacquires the wrist-down extended runtime session once the app is `.active`, when a
    /// recording started before foreground activation (for example via Action Button, Siri, or a
    /// complication).
    func ensureRuntimeSession() {
        guard isRecording, !isStopping, runtimeSession == nil else { return }
        if startExtendedRuntimeSession() {
            log.info("Acquired watchOS extended runtime session after app became active")
        }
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
            guard let self, let current = self.runtimeSession, ObjectIdentifier(current) == expiring else { return }
            await self.saveInterrupted(
                "watchOS extended runtime is about to expire; finalizing the recording safely",
                telling: "Recording reached the Apple Watch background time limit and was saved."
            )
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

/// A file that takes sound as it comes.
private protocol SoundFile: AnyObject {
    var processingFormat: AVAudioFormat { get }
    func write(from buffer: AVAudioPCMBuffer) throws
    func close()
}

extension AVAudioFile: SoundFile {}
extension PrivateDraftWriter: SoundFile {}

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
        var queuedFrames: Int64 = 0
        var normalizedLevel: Float = 0
        var writeErrorCount: Int = 0
        var lastWriteError: String?
    }

    /// Upper bound on audio waiting for the disk (≈ 5 s at 48 kHz, whatever the size of its buffers: a call's are ten
    /// times smaller than an engine tap's). Beyond it new audio is dropped and counted instead of growing memory
    /// without limit; the health monitor then sees no progress.
    private static let maxQueuedFrames: Int64 = 64 * 4_800

    private let queue = DispatchQueue(label: "com.kmedved.afterword.capture.writer", qos: .userInitiated)
    private let targetFormat: AVAudioFormat
    private let livePCMObserver: (@Sendable ([Float]) -> Void)?
    private let liveTargetFormat: AVAudioFormat?
    private let log: AppLog
    private let metricsLock = OSAllocatedUnfairLock(initialState: Metrics())

    // Guarded strictly by `queue`.
    private var file: (any SoundFile)?
    private var converter: AVAudioConverter?
    private var liveConverter: AVAudioConverter?
    private var isClosed = false

    init(file: any SoundFile, livePCMObserver: (@Sendable ([Float]) -> Void)? = nil, log: AppLog) {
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
            guard state.queuedFrames < Self.maxQueuedFrames else {
                state.droppedFrames += frameLength
                return false
            }
            state.queuedFrames += frameLength
            return true
        }
        guard accepted else { return }

        guard let copied = Self.copyPCMBuffer(buffer) else {
            metricsLock.withLock { $0.queuedFrames -= frameLength }
            return
        }
        let transfer = SendablePCMBuffer(buffer: copied)
        queue.async { [self] in
            writeBufferOnQueue(transfer.buffer)
            metricsLock.withLock { $0.queuedFrames -= frameLength }
        }
    }

    /// Fills a gap in what was captured (a call changing microphones), so times in the recording stay the call's own.
    func appendSilence(seconds: Double) {
        queue.async { [self] in
            guard !isClosed, let file, let silence = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4_096) else { return }
            // What the converter still holds was said before the gap.
            if let held = converter {
                drain(held, into: file)
                converter = nil
            }
            for channel in 0..<Int(targetFormat.channelCount) {
                silence.floatChannelData?[channel].update(repeating: 0, count: Int(silence.frameCapacity))
            }
            var remaining = Int(seconds * targetFormat.sampleRate)
            while remaining > 0 {
                silence.frameLength = AVAudioFrameCount(min(remaining, Int(silence.frameCapacity)))
                remaining -= Int(silence.frameLength)
                do {
                    try write(silence, to: file)
                } catch {
                    recordWriteError("Audio file write error: \(error.localizedDescription)")
                    return
                }
            }
            livePCMObserver?([Float](repeating: 0, count: Int(seconds * 16_000)))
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

        // The input format changed (route change): flush what the old converter still holds first, so no audio is
        // lost or reordered.
        if let previous = converter, previous.inputFormat != buffer.format {
            drain(previous, into: file)
            converter = nil
        }
        do {
            if Self.isSame(buffer.format, targetFormat) {
                try write(buffer, to: file)
                return
            }
            guard let active = Self.converter(from: buffer.format, to: targetFormat, reusing: &converter) else {
                recordWriteError("Could not create AVAudioConverter from \(buffer.format) to \(targetFormat)")
                return
            }
            try Self.convert(buffer, with: active) { try write($0, to: file) }
        } catch {
            recordWriteError("Audio file write error: \(error.localizedDescription)")
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer, to file: any SoundFile) throws {
        let frames = Int64(buffer.frameLength)
        try file.write(from: buffer)
        metricsLock.withLock { $0.writtenFrames += frames }
    }

    private static func isSame(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        a.sampleRate == b.sampleRate && a.channelCount == b.channelCount
            && a.commonFormat == b.commonFormat && a.isInterleaved == b.isInterleaved
    }

    private static func converter(
        from input: AVAudioFormat, to output: AVAudioFormat, reusing cached: inout AVAudioConverter?
    ) -> AVAudioConverter? {
        if cached?.inputFormat != input {
            cached = AVAudioConverter(from: input, to: output)
            cached?.downmix = true
        }
        return cached
    }

    /// Pulls until the converter has consumed `buffer`, which may take several output buffers.
    private static func convert(
        _ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, emit: (AVAudioPCMBuffer) throws -> Void
    ) throws {
        let ratio = converter.outputFormat.sampleRate / max(1.0, buffer.format.sampleRate)
        let capacity = max(128, AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 128)
        guard let converted = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
        var didProvide = false
        while true {
            converted.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, outStatus in
                outStatus.pointee = didProvide ? .noDataNow : .haveData
                defer { didProvide = true }
                return didProvide ? nil : buffer
            }
            if let error { throw error }
            if converted.frameLength > 0 { try emit(converted) }
            if status != .haveData || converted.frameLength == 0 { return }
        }
    }

    /// Flushes a converter's buffered tail (end of stream) into the file.
    private func drain(_ activeConverter: AVAudioConverter, into file: any SoundFile) {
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
                    try write(tail, to: file)
                } catch {
                    recordWriteError("Audio file flush error: \(error.localizedDescription)")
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
        func forward(_ buffer: AVAudioPCMBuffer) {
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { return }
            livePCMObserver(Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))))
        }
        if Self.isSame(buffer.format, liveTargetFormat) {
            forward(buffer)
        } else if let active = Self.converter(from: buffer.format, to: liveTargetFormat, reusing: &liveConverter) {
            try? Self.convert(buffer, with: active, emit: forward)
        }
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
        let channels = Int(format.channelCount), stride = buffer.stride
        let scale = 1 / Float(channels)
        mono.frameLength = buffer.frameLength
        for frame in 0..<Int(buffer.frameLength) {
            var sum: Float = 0
            for channel in 0..<channels {
                sum += source[channel][frame * stride]
            }
            destination[frame] = sum * scale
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
        let frames = Int(buffer.frameLength), channels = Int(buffer.format.channelCount), stride = buffer.stride
        guard frames > 0, channels > 0 else { return 0 }

        var sumSquares: Double = 0
        if let float = buffer.floatChannelData {
            for channel in 0..<channels {
                for frame in 0..<frames {
                    let sample = Double(float[channel][frame * stride])
                    sumSquares += sample * sample
                }
            }
        } else if let int16 = buffer.int16ChannelData {
            for channel in 0..<channels {
                for frame in 0..<frames {
                    let sample = Double(int16[channel][frame * stride]) / 32768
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
    case recorderStartFailed

    var errorDescription: String? {
        switch self {
        case .noAudioInputAvailable:
            return "No audio input channel is currently available."
        case .recorderStartFailed:
            return "AVAudioRecorder failed to start recording."
        }
    }
}
