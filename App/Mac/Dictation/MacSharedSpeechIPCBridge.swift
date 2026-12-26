#if os(macOS)
import AfterwordCore
import AppKit
import Foundation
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
        var configuredCloudProviders: Set<DictationCloudProvider>
        var cloudFailures: CloudCleanupFailureStore
        var recentDictations: RecentDictationContextStore
        var isTrainingCapturing: Bool
    }

    private weak var controller: MacDictationController?
    private let sessionLock: SharedSpeechSessionLock
    private let transcriber: MacDictationTranscriber
    private let socketURL: URL
    private let log: AppLog
    private var server: SharedSpeechIPCServer?
    private var didLogFailure = false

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

    /// Safe to call again while another copy holds the socket (only the first failure is logged).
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
        } catch {
            if !didLogFailure { log.warning("Could not start shared-speech IPC server: \(error.localizedDescription)") }
            didLogFailure = true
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
        let model = await transcriber.resolveModel(prefs.engine, parakeetVariant: prefs.parakeetVariant)
        let ready = await transcriber.isReady(model)
        if ready {
            await MainActor.run { [weak controller] in controller?.warmEngine(forIPC: true) }
        }

        #if AFTERWORD_OWNER_BUILD
        let capabilities = ["partials", "pipeline", "training_capture"]
        #else
        let capabilities = ["partials", "pipeline"]
        #endif

        return SharedSpeechIPCEngineInfo(
            engine: model.variant ?? model.engineID,
            engineID: model.engineID,
            engineDisplayName: model.name,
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
        // The handle lets go of the lock once there is one.
        var hasBegun = false
        defer { if !hasBegun { sessionLock.release(lockToken) } }

        guard let snapshot = await MainActor.run(body: { [weak controller] in
            controller?.ipcSessionSnapshot()
        }) else {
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
        let model = await transcriber.resolveModel(sessionPrefs.engine, parakeetVariant: sessionPrefs.parakeetVariant)
        let hasCloudKey = sessionPrefs.requestedCleanupTier(forBundleID: effectiveBundleID) == .automatic
            ? !snapshot.configuredCloudProviders.isEmpty
            : snapshot.configuredCloudProviders.contains(sessionPrefs.cloudCleanup.model.provider)

        if request.runPipeline {
            #if AFTERWORD_OWNER_BUILD
            let vault = await MainActor.run { MacTrainingCapture.shared.vault }
            Task.detached(priority: .utility) { HubContextClient.shared.refresh(endpoint: vault.localStore().hubEndpoint()) }
            #endif
            let resolvedTier = sessionPrefs.resolvedCleanupTier(
                forBundleID: effectiveBundleID,
                hasConfiguredCloudKey: hasCloudKey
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
            session = try await transcriber.beginSession(
                engine: sessionPrefs.engine,
                parakeetVariant: sessionPrefs.parakeetVariant,
                context: context
            )
        } catch {
            switch error as? MacDictationTranscriber.TranscriberError {
            case nil, .failed: throw SharedSpeechIPCBackendError.transcriptionFailed(error.localizedDescription)
            default: throw SharedSpeechIPCBackendError.engineUnavailable(error.localizedDescription)
            }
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
            context: .init(
                request: request,
                model: model,
                bundleID: effectiveBundleID,
                appName: peerAppName,
                preferences: sessionPrefs,
                projectSymbols: snapshot.projectSymbols,
                hasCloudKey: hasCloudKey,
                cloudFailures: snapshot.cloudFailures,
                recentDictations: snapshot.recentDictations,
                keepsTrainingAudio: bufferTrainingAudio
            ),
            session: session,
            sessionLock: sessionLock,
            lockToken: lockToken,
            controller: controller,
            log: log
        )
        hasBegun = true
        handle.startPartials(onPartial: onPartial)
        return handle
    }
}

// MARK: - Per-Session Handle

private final class MacSharedSpeechIPCSessionHandle: SharedSpeechIPCSessionHandle, @unchecked Sendable {
    /// What the session was begun with.
    struct Context: Sendable {
        var request: SharedSpeechIPCBeginRequest
        var model: MacDictationModel
        var bundleID: String
        var appName: String
        var preferences: MacDictationPreferences
        var projectSymbols: [String]
        var hasCloudKey: Bool
        var cloudFailures: CloudCleanupFailureStore
        var recentDictations: RecentDictationContextStore
        var keepsTrainingAudio: Bool
    }

    private struct State {
        var cancelled = false
        var finished = false
        var lockToken: SharedSpeechSessionLock.Token?
        var partialsTask: Task<Void, Never>?
        var samples: [Float] = []
        /// Saved once the client has the text (`commitDeliveredResult`).
        var pendingCommit: MacFinishedDictation?
    }

    private let context: Context
    private let session: any MacDictationRecognitionSession
    private let sessionLock: SharedSpeechSessionLock
    private weak var controller: MacDictationController?
    private let log: AppLog
    private let state: Mutex<State>

    init(
        context: Context,
        session: any MacDictationRecognitionSession,
        sessionLock: SharedSpeechSessionLock,
        lockToken: SharedSpeechSessionLock.Token,
        controller: MacDictationController?,
        log: AppLog
    ) {
        self.context = context
        self.session = session
        self.sessionLock = sessionLock
        self.controller = controller
        self.log = log
        state = Mutex(State(lockToken: lockToken))
    }

    deinit { releaseLock() }

    var engine: String { context.model.variant ?? context.model.engineID }
    var engineID: String { context.model.engineID }

    func startPartials(onPartial: @escaping @Sendable (String) -> Void) {
        guard let partials = session.partials else { return }
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            for await text in partials {
                guard let self, self.isActive else { break }
                onPartial(text)
            }
        }
        let isActive = state.withLock { state in
            state.partialsTask = task
            return !state.cancelled && !state.finished
        }
        if !isActive { task.cancel() }
    }

    func appendAudio(_ samples: [Float]) {
        let isActive = state.withLock { state in
            guard !state.cancelled, !state.finished else { return false }
            if context.keepsTrainingAudio, state.samples.count + samples.count <= SharedSpeechIPCProtocol.maxSessionSamples {
                state.samples += samples
            }
            return true
        }
        if isActive, !samples.isEmpty { session.append(samples) }
    }

    func cancel() async {
        let (isFirst, partialsTask) = state.withLock { state in
            defer {
                state.cancelled = true
                state.samples = []
                state.pendingCommit = nil
            }
            return (!state.cancelled, state.partialsTask)
        }
        partialsTask?.cancel()
        releaseLock()
        if isFirst { session.cancel() }
    }

    func finish() async throws -> SharedSpeechIPCFinalPayload {
        state.withLock { state in
            state.finished = true
            state.partialsTask?.cancel()
        }
        defer { releaseLock() }
        guard !isCancelled else {
            session.cancel()
            throw CancellationError()
        }

        var timings = DictationStageTimings()
        timings.asrStart = ProcessInfo.processInfo.systemUptime
        (timings.keyUp, timings.captureEnd) = (timings.asrStart, timings.asrStart)
        let transcription: MacDictationTranscription
        do {
            transcription = try await session.finish()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SharedSpeechIPCBackendError.transcriptionFailed(error.localizedDescription)
        }
        timings.asrEnd = ProcessInfo.processInfo.systemUptime
        guard !isCancelled else { throw CancellationError() }

        let raw = transcription.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesPipeline = context.request.runPipeline && !raw.isEmpty
        let pipelineStart = ContinuousClock.now
        let output = usesPipeline ? await runPipeline(raw) : DictationPipeline.Output(
            style: context.preferences.resolvedProfile(forBundleID: context.bundleID).style,
            formattedText: raw, cleanedText: raw, insertionText: raw, cleanup: .skipped, formatMs: 0, cleanupMs: 0
        )
        let pipelineMs = usesPipeline ? MacDictationTranscriber.milliseconds(ContinuousClock.now - pipelineStart) : 0
        let applied = usesPipeline ? SharedSpeechIPCAppliedStage.appliedStages(
            runPipeline: true, style: output.style, cleanupOutcome: output.cleanup
        ) : []
        timings.formatEnd = ProcessInfo.processInfo.systemUptime
        timings.insertEnd = timings.formatEnd

        let text = output.insertionText
        try state.withLock { state in
            guard !state.cancelled, !Task.isCancelled else { throw CancellationError() }
            defer { state.samples = [] }
            guard context.request.captureHistory, !text.isEmpty else { return }
            state.pendingCommit = MacFinishedDictation(
                entry: DictationHistoryEntry(
                    createdAt: Date(),
                    text: text,
                    rawText: raw,
                    engineID: transcription.engineID,
                    model: transcription.model,
                    style: output.style,
                    appBundleID: context.bundleID,
                    appName: context.appName,
                    audioDurationMs: transcription.audioDurationMs,
                    insertion: .accessibility,
                    timings: timings
                ),
                output: output,
                selectedEngine: context.preferences.engine,
                samples: state.samples
            )
        }

        log.info(
            "Shared-speech IPC completed (\(context.bundleID)): \(text.count) chars, "
                + "audio \(transcription.audioDurationMs) ms, asr \(transcription.finishMs) ms, "
                + "pipeline \(pipelineMs) ms, applied=[\(applied.joined(separator: ","))]"
        )

        return SharedSpeechIPCFinalPayload(
            text: text,
            rawText: raw,
            engine: transcription.model ?? engine,
            engineID: transcription.engineID,
            applied: applied,
            audioDurationMs: transcription.audioDurationMs,
            asrMs: transcription.finishMs,
            pipelineMs: pipelineMs
        )
    }

    /// Contract v1: the trimmed cleaned text, with mid-sentence continuation lowercasing applied from
    /// `draftContext`, without leading/trailing join spaces.
    private func runPipeline(_ raw: String) async -> DictationPipeline.Output {
        let cleanup = MacDictationCleanupFactory.resolve(
            preferences: context.preferences,
            targetBundleID: context.bundleID,
            targetWindowTitle: nil,
            isSecure: false,
            hasSelectionForEdit: false,
            hasConfiguredCloudKey: context.hasCloudKey,
            failures: context.cloudFailures,
            log: log
        )
        let background = MacCleanupBackground.now(context.recentDictations)
        var input = DictationPipeline.Input(
            rawText: raw,
            appBundleID: context.bundleID,
            textBefore: context.request.draftContext?.textBefore,
            textAfter: context.request.draftContext?.textAfter,
            preferences: context.preferences,
            projectSymbols: context.projectSymbols,
            isWord: MacDictationController.continuationWordChecker(for: context.preferences),
            applyCleanupGuards: true,
            appName: context.appName,
            recentDictations: background.recentDictations,
            domainPhrases: background.domainPhrases,
            activeWorkContext: background.activeWorkContext
        )
        #if AFTERWORD_OWNER_BUILD
        input.activeThreadSnippet = background.activeThreadSnippet
        input.autoDomainTerms = background.autoDomainTerms
        #endif
        var output = await DictationPipeline.process(
            input,
            cleanup: cleanup.stage,
            cleanupDeadline: cleanup.deadline
        )
        output.insertionText = output.insertionText.trimmingCharacters(in: .whitespacesAndNewlines)
        return output
    }

    func commitDeliveredResult() async {
        guard let finished = state.withLock({ $0.pendingCommit.take() }) else { return }
        await controller?.recordIPCDictation(
            finished, historyAllowed: context.preferences.historyEnabled, trainingAllowed: context.keepsTrainingAudio
        )
    }

    private var isActive: Bool { state.withLock { !$0.cancelled && !$0.finished } }

    private var isCancelled: Bool { Task.isCancelled || state.withLock { $0.cancelled } }

    /// Lets go of the shared session lock, once.
    private func releaseLock() {
        if let token = state.withLock({ $0.lockToken.take() }) { sessionLock.release(token) }
    }
}
#endif
