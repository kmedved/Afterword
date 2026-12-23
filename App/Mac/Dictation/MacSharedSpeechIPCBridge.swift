#if os(macOS)
import AfterwordCore
import AppKit
import Foundation
import Speech
import Synchronization

/// Bridges `SharedSpeechIPCServer` (`~/Library/Application Support/Afterword/shared-speech/engine.sock`)
/// directly to Afterword's warm `MacDictationTranscriber`, `DictationPipeline`, `SharedSpeechSessionLock`,
/// local history, and (in personal builds only) `MacTrainingCapture`.
///
/// Never opens `MacDictationAudioCapture`, never touches `MacTextInserter`, and never pops `MacDictationHUD`.
final class MacSharedSpeechIPCBridge: SharedSpeechIPCBackend, @unchecked Sendable {
    struct SessionSnapshot: Sendable {
        var preferences: MacDictationPreferences
        var projectSymbols: [String]
        var hasSelectedCloudAPIKey: Bool
        var transcriber: MacDictationTranscriber
        var isTrainingCapturing: Bool
    }

    private weak var controller: MacDictationController?
    private let sessionLock: SharedSpeechSessionLock
    private let transcriber: MacDictationTranscriber
    private let socketURL: URL
    private let log: AppLog
    private var server: SharedSpeechIPCServer?

    init(
        controller: MacDictationController,
        sessionLock: SharedSpeechSessionLock,
        transcriber: MacDictationTranscriber,
        socketURL: URL,
        log: AppLog
    ) {
        self.controller = controller
        self.sessionLock = sessionLock
        self.transcriber = transcriber
        self.socketURL = socketURL
        self.log = log
    }

    var isRunning: Bool {
        server?.isRunning ?? false
    }

    func start() {
        guard server == nil else { return }
        let log = self.log
        let config = SharedSpeechIPCServer.Configuration(socketURL: socketURL)
        let authorizer = MacSharedSpeechPeerAuthorizer(
            expectedTeamIdentifier: SharedSpeechIPCProtocol.defaultTeamIdentifier,
            allowedBundleIDs: SharedSpeechIPCProtocol.defaultAllowedClientBundleIDs
        )
        let created = SharedSpeechIPCServer(
            configuration: config,
            authorizer: authorizer,
            backend: self,
            log: { message in log.info(message) }
        )
        do {
            try created.start()
            server = created
        } catch SharedSpeechIPCServerError.alreadyOwnedByAnotherProcess {
            log.info("Shared-speech IPC socket is owned by another Afterword instance; skipping bind")
        } catch {
            log.warning("Could not start shared-speech IPC server: \(error.localizedDescription)")
        }
    }

    func stop() {
        server?.stop()
        server = nil
    }

    // MARK: - SharedSpeechIPCBackend

    func engineInfo() async -> SharedSpeechIPCEngineInfo {
        let prefs: MacDictationPreferences = await MainActor.run { [weak controller] in
            controller?.preferences ?? MacDictationPreferences()
        }
        let installedCohere = await transcriber.installedCohereVariants()
        let installedParakeet = await transcriber.installedParakeetVariants()
        let resolved = await transcriber.resolveEngine(prefs.engine, parakeetVariant: prefs.parakeetVariant)
        let descriptor = Self.engineDescriptor(for: resolved)
        let ready = Self.isEngineReady(
            resolved: resolved,
            installedCohere: installedCohere,
            installedParakeet: installedParakeet
        )
        if ready {
            await MainActor.run { [weak controller] in
                controller?.warmEngineForIPC()
            }
        }

        #if AFTERWORD_OWNER_BUILD
        let capabilities = ["partials", "pipeline", "training_capture"]
        #else
        let capabilities = ["partials", "pipeline"]
        #endif

        return SharedSpeechIPCEngineInfo(
            engine: descriptor.engine,
            engineID: descriptor.engineID,
            engineDisplayName: descriptor.displayName,
            ready: ready,
            capabilities: capabilities
        )
    }

    func beginSession(
        request: SharedSpeechIPCBeginRequest,
        peer: SharedSpeechPeerIdentity,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> any SharedSpeechIPCSessionHandle {
        guard let lockToken = sessionLock.tryAcquire(.ipc(sessionID: request.id)) else {
            throw SharedSpeechIPCBackendError.busy("Afterword dictation is busy")
        }

        guard let snapshot = await MainActor.run(body: { [weak controller] in
            controller?.ipcSessionSnapshot()
        }) else {
            sessionLock.release(lockToken)
            throw SharedSpeechIPCBackendError.engineUnavailable("Afterword dictation controller unavailable")
        }

        var sessionPrefs = snapshot.preferences
        // Contract v1: `locale: null` requests automatic language detection (empty identifier),
        // rather than inheriting a forced Mac dictation locale.
        sessionPrefs.localeIdentifier = request.locale?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !request.hints.isEmpty {
            // Merge per-request hints ahead of persisted terms without mutating saved preferences.
            sessionPrefs.vocabulary.terms = request.hints + sessionPrefs.vocabulary.terms
        }

        let effectiveBundleID = request.appBundleId ?? peer.signingIdentifier
        let resolved = await snapshot.transcriber.resolveEngine(
            sessionPrefs.engine,
            parakeetVariant: sessionPrefs.parakeetVariant
        )
        let descriptor = Self.engineDescriptor(for: resolved)

        if request.runPipeline {
            let resolvedTier = sessionPrefs.resolvedCleanupTier(
                forBundleID: effectiveBundleID,
                hasConfiguredCloudKey: snapshot.hasSelectedCloudAPIKey
            )
            if resolvedTier == .localTagger {
                _ = await MainActor.run {
                    MacCleanupTaggerService.sharedTagger.prepare()
                }
            }
        }

        let context = MacDictationRecognitionContext(
            locale: sessionPrefs.locale,
            contextualStrings: sessionPrefs.vocabulary.recognitionHints,
            boostingTerms: sessionPrefs.vocabulary.boostingTerms(projectSymbols: snapshot.projectSymbols),
            vocabularyBoostingEnabled: sessionPrefs.vocabularyBoostingEnabled,
            verbatim: sessionPrefs.resolvedProfile(forBundleID: effectiveBundleID).style == .verbatim
        )

        let session: any MacDictationRecognitionSession
        do {
            session = try await snapshot.transcriber.beginSession(
                engine: sessionPrefs.engine,
                parakeetVariant: sessionPrefs.parakeetVariant,
                context: context
            )
        } catch let error as MacDictationTranscriber.TranscriberError {
            sessionLock.release(lockToken)
            switch error {
            case .modelNotInstalled, .modelBeingRemoved, .appleSpeechUnavailable,
                 .appleSpeechModelInstalling, .unsupportedLocale:
                throw SharedSpeechIPCBackendError.engineUnavailable(error.localizedDescription)
            case .failed:
                throw SharedSpeechIPCBackendError.transcriptionFailed(error.localizedDescription)
            }
        } catch {
            sessionLock.release(lockToken)
            throw SharedSpeechIPCBackendError.transcriptionFailed(error.localizedDescription)
        }

        #if AFTERWORD_OWNER_BUILD
        let isPrivacyDenied = DictationPrivacyDenyList.isDenied(
            bundleID: effectiveBundleID,
            extraDenied: sessionPrefs.deniedCloudBundleIDs
        )
        let bufferTrainingAudio = request.captureHistory && snapshot.isTrainingCapturing && !isPrivacyDenied
        #else
        let bufferTrainingAudio = false
        #endif

        let peerAppName = await MainActor.run {
            NSRunningApplication(processIdentifier: peer.pid)?.localizedName ?? "T3 Tabs"
        }

        let handle = MacSharedSpeechIPCSessionHandle(
            request: request,
            engine: descriptor.engine,
            engineID: descriptor.engineID,
            effectiveBundleID: effectiveBundleID,
            peerAppName: peerAppName,
            sessionPreferences: sessionPrefs,
            projectSymbols: snapshot.projectSymbols,
            hasSelectedCloudAPIKey: snapshot.hasSelectedCloudAPIKey,
            session: session,
            sessionLock: sessionLock,
            lockToken: lockToken,
            bufferTrainingAudio: bufferTrainingAudio,
            controller: controller,
            log: log
        )
        handle.startPartials(onPartial: onPartial)
        return handle
    }

    // MARK: - Helpers

    private static func engineDescriptor(
        for resolved: (engine: MacDictationEngineChoice, parakeetVariant: String)
    ) -> (engine: String, engineID: String, displayName: String) {
        switch resolved.engine {
        case .cohere2B:
            return (CohereModelCatalog.cohere2BID, CohereModelCatalog.engineID, "Cohere 2.0 (2B)")
        case .cohereNano:
            return (CohereModelCatalog.cohereNanoID, CohereModelCatalog.engineID, "Cohere 2.0 Nano")
        case .parakeet:
            let variant = resolved.parakeetVariant
            let full = ParakeetModelCatalog.preset(for: variant)?.displayName ?? variant
            let display = full.firstIndex(of: "(").map { full[..<$0].trimmingCharacters(in: .whitespaces) } ?? full
            return (variant, ParakeetModelCatalog.engineID, display)
        case .appleSpeech, .automatic:
            return (AppleSpeechTranscriptionEngine.engineID, AppleSpeechTranscriptionEngine.engineID, "Apple Speech")
        }
    }

    private static func isEngineReady(
        resolved: (engine: MacDictationEngineChoice, parakeetVariant: String),
        installedCohere: Set<String>,
        installedParakeet: Set<String>
    ) -> Bool {
        switch resolved.engine {
        case .cohere2B:
            return installedCohere.contains(CohereModelCatalog.cohere2BID)
        case .cohereNano:
            return installedCohere.contains(CohereModelCatalog.cohereNanoID)
        case .parakeet:
            return installedParakeet.contains(resolved.parakeetVariant)
        case .appleSpeech, .automatic:
            if #available(macOS 26.0, *) { return SpeechTranscriber.isAvailable }
            return false
        }
    }
}

// MARK: - Per-Session Handle

private final class MacSharedSpeechIPCSessionHandle: SharedSpeechIPCSessionHandle, @unchecked Sendable {
    private struct PendingCommit: Sendable {
        var text: String
        var rawText: String
        var formattedText: String
        var cleanedText: String
        var engineID: String
        var model: String?
        var selectedEngine: String
        var style: DictationStyle
        var cleanupOutcome: DictationCleanupOutcome
        var cleanupMs: Int
        var appBundleID: String?
        var appName: String?
        var audioDurationMs: Int
        var timings: DictationStageTimings
        var samples: [Float]
        var historyAllowedAtStart: Bool
        var trainingAllowedAtStart: Bool
    }

    private struct State {
        var cancelled = false
        var finished = false
        var lockToken: SharedSpeechSessionLock.Token?
        var partialsTask: Task<Void, Never>?
        var capturedSamples: [Float] = []
        var pendingCommit: PendingCommit?
    }

    let engine: String
    let engineID: String

    private let request: SharedSpeechIPCBeginRequest
    private let effectiveBundleID: String
    private let peerAppName: String
    private let sessionPreferences: MacDictationPreferences
    private let projectSymbols: [String]
    private let hasSelectedCloudAPIKey: Bool
    private let session: any MacDictationRecognitionSession
    private let sessionLock: SharedSpeechSessionLock
    private let bufferTrainingAudio: Bool
    private weak var controller: MacDictationController?
    private let log: AppLog
    private let state: Mutex<State>

    init(
        request: SharedSpeechIPCBeginRequest,
        engine: String,
        engineID: String,
        effectiveBundleID: String,
        peerAppName: String,
        sessionPreferences: MacDictationPreferences,
        projectSymbols: [String],
        hasSelectedCloudAPIKey: Bool,
        session: any MacDictationRecognitionSession,
        sessionLock: SharedSpeechSessionLock,
        lockToken: SharedSpeechSessionLock.Token,
        bufferTrainingAudio: Bool,
        controller: MacDictationController?,
        log: AppLog
    ) {
        self.request = request
        self.engine = engine
        self.engineID = engineID
        self.effectiveBundleID = effectiveBundleID
        self.peerAppName = peerAppName
        self.sessionPreferences = sessionPreferences
        self.projectSymbols = projectSymbols
        self.hasSelectedCloudAPIKey = hasSelectedCloudAPIKey
        self.session = session
        self.sessionLock = sessionLock
        self.bufferTrainingAudio = bufferTrainingAudio
        self.controller = controller
        self.log = log
        self.state = Mutex(State(lockToken: lockToken))
    }

    deinit {
        if let token = state.withLock({ s -> SharedSpeechSessionLock.Token? in
            let t = s.lockToken
            s.lockToken = nil
            return t
        }) {
            sessionLock.release(token)
        }
    }

    func startPartials(onPartial: @escaping @Sendable (String) -> Void) {
        guard let partials = session.partials else { return }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            for await text in partials {
                guard let self, !Task.isCancelled else { break }
                let active = self.state.withLock { !$0.cancelled && !$0.finished }
                guard active else { break }
                onPartial(text)
            }
        }
        let installed = state.withLock { s -> Bool in
            guard !s.cancelled && !s.finished else { return false }
            s.partialsTask = task
            return true
        }
        if !installed {
            task.cancel()
        }
    }

    func appendAudio(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let mayAppend = state.withLock { s -> Bool in
            guard !s.cancelled && !s.finished else { return false }
            if bufferTrainingAudio,
               s.capturedSamples.count + samples.count <= SharedSpeechIPCProtocol.maxSessionSamples {
                s.capturedSamples.append(contentsOf: samples)
            }
            return true
        }
        guard mayAppend else { return }
        session.append(samples)
    }

    func cancel() async {
        let teardown = state.withLock { s -> (alreadyCancelled: Bool, token: SharedSpeechSessionLock.Token?, partials: Task<Void, Never>?) in
            let wasCancelled = s.cancelled
            s.cancelled = true
            s.capturedSamples.removeAll(keepingCapacity: false)
            s.pendingCommit = nil
            let token = s.lockToken
            s.lockToken = nil
            let partials = s.partialsTask
            s.partialsTask = nil
            return (wasCancelled, token, partials)
        }
        teardown.partials?.cancel()
        if let token = teardown.token {
            sessionLock.release(token)
        }
        if !teardown.alreadyCancelled {
            session.cancel()
        }
    }

    func finish() async throws -> SharedSpeechIPCFinalPayload {
        let partialsTask = state.withLock { s -> Task<Void, Never>? in
            guard !s.cancelled && !s.finished else { return nil }
            s.finished = true
            let task = s.partialsTask
            s.partialsTask = nil
            return task
        }
        partialsTask?.cancel()

        defer {
            releaseLockOnce()
        }

        guard !isCancelled, !Task.isCancelled else {
            session.cancel()
            throw CancellationError()
        }

        let asrStart = ProcessInfo.processInfo.systemUptime
        let transcription: MacDictationTranscription
        do {
            transcription = try await session.finish()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SharedSpeechIPCBackendError.transcriptionFailed(error.localizedDescription)
        }
        let asrEnd = ProcessInfo.processInfo.systemUptime

        guard !isCancelled, !Task.isCancelled else {
            throw CancellationError()
        }

        let raw = transcription.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedEngine = transcription.model ?? engine
        let resolvedEngineID = transcription.engineID

        let finalText: String
        let formattedText: String
        let cleanedText: String
        let style: DictationStyle
        let cleanupOutcome: DictationCleanupOutcome
        let cleanupMs: Int
        let pipelineMs: Int
        let applied: [String]

        if request.runPipeline, !raw.isEmpty {
            let pipelineStart = ContinuousClock.now
            let cleanupResolution = MacDictationCleanupFactory.resolve(
                preferences: sessionPreferences,
                targetBundleID: effectiveBundleID,
                targetWindowTitle: nil,
                isSecure: false,
                hasSelectionForEdit: false,
                hasConfiguredCloudKey: hasSelectedCloudAPIKey,
                log: log
            )
            let output = await DictationPipeline.process(
                DictationPipeline.Input(
                    rawText: raw,
                    appBundleID: effectiveBundleID,
                    textBefore: request.draftContext?.textBefore,
                    textAfter: request.draftContext?.textAfter,
                    selectedText: nil,
                    isSecureTarget: false,
                    preferences: sessionPreferences,
                    projectSymbols: projectSymbols,
                    isWord: MacDictationController.continuationWordChecker(for: sessionPreferences),
                    applyCleanupGuards: true
                ),
                cleanup: cleanupResolution.stage,
                cleanupDeadline: cleanupResolution.deadline
            )
            pipelineMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - pipelineStart)
            // Contract v1: return trimmed cleanedText with mid-sentence continuation lowercasing
            // applied from draftContext, without leading/trailing join spaces.
            finalText = output.insertionText.trimmingCharacters(in: .whitespacesAndNewlines)
            formattedText = output.formattedText
            cleanedText = output.cleanedText
            style = output.style
            cleanupOutcome = output.cleanup
            cleanupMs = output.cleanupMs
            applied = SharedSpeechIPCAppliedStage.appliedStages(
                runPipeline: true,
                style: output.style,
                cleanupOutcome: output.cleanup
            )
        } else {
            finalText = raw
            formattedText = raw
            cleanedText = raw
            style = sessionPreferences.resolvedProfile(forBundleID: effectiveBundleID).style
            cleanupOutcome = .skipped
            cleanupMs = 0
            pipelineMs = 0
            applied = []
        }

        guard !isCancelled, !Task.isCancelled else {
            throw CancellationError()
        }

        let formatEnd = ProcessInfo.processInfo.systemUptime
        let staged: Bool = state.withLock { s in
            guard !s.cancelled else {
                s.capturedSamples.removeAll(keepingCapacity: false)
                s.pendingCommit = nil
                return false
            }
            let capturedSamples = s.capturedSamples
            s.capturedSamples.removeAll(keepingCapacity: false)
            if request.captureHistory, !finalText.isEmpty {
                var timings = DictationStageTimings()
                timings.keyUp = asrStart
                timings.captureEnd = asrStart
                timings.asrStart = asrStart
                timings.asrEnd = asrEnd
                timings.formatEnd = formatEnd
                timings.insertEnd = formatEnd
                s.pendingCommit = PendingCommit(
                    text: finalText,
                    rawText: raw,
                    formattedText: formattedText,
                    cleanedText: cleanedText,
                    engineID: resolvedEngineID,
                    model: transcription.model,
                    selectedEngine: sessionPreferences.engine.rawValue,
                    style: style,
                    cleanupOutcome: cleanupOutcome,
                    cleanupMs: cleanupMs,
                    appBundleID: effectiveBundleID,
                    appName: peerAppName,
                    audioDurationMs: transcription.audioDurationMs,
                    timings: timings,
                    samples: capturedSamples,
                    historyAllowedAtStart: sessionPreferences.historyEnabled,
                    trainingAllowedAtStart: bufferTrainingAudio
                )
            }
            return true
        }
        guard staged else {
            throw CancellationError()
        }

        log.info(
            "Shared-speech IPC completed (\(effectiveBundleID)): \(finalText.count) chars, "
                + "audio \(transcription.audioDurationMs) ms, asr \(transcription.finishMs) ms, "
                + "pipeline \(pipelineMs) ms, applied=[\(applied.joined(separator: ","))]"
        )

        return SharedSpeechIPCFinalPayload(
            text: finalText,
            rawText: raw,
            engine: resolvedEngine,
            engineID: resolvedEngineID,
            applied: applied,
            audioDurationMs: transcription.audioDurationMs,
            asrMs: transcription.finishMs,
            pipelineMs: pipelineMs
        )
    }

    func commitDeliveredResult() async {
        let pending = state.withLock { s -> PendingCommit? in
            guard !s.cancelled else {
                s.pendingCommit = nil
                return nil
            }
            let out = s.pendingCommit
            s.pendingCommit = nil
            return out
        }
        guard let pending else { return }
        await controller?.recordIPCDictation(
            text: pending.text,
            rawText: pending.rawText,
            formattedText: pending.formattedText,
            cleanedText: pending.cleanedText,
            engineID: pending.engineID,
            model: pending.model,
            selectedEngine: pending.selectedEngine,
            style: pending.style,
            cleanupOutcome: pending.cleanupOutcome,
            cleanupMs: pending.cleanupMs,
            appBundleID: pending.appBundleID,
            appName: pending.appName,
            audioDurationMs: pending.audioDurationMs,
            timings: pending.timings,
            samples: pending.samples,
            historyAllowedAtStart: pending.historyAllowedAtStart,
            trainingAllowedAtStart: pending.trainingAllowedAtStart
        )
    }

    private var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    private func releaseLockOnce() {
        if let token = state.withLock({ s -> SharedSpeechSessionLock.Token? in
            let t = s.lockToken
            s.lockToken = nil
            return t
        }) {
            sessionLock.release(token)
        }
    }
}
#endif
