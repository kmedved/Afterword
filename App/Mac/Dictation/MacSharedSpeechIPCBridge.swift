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

        #if AFTERWORD_OWNER_BUILD
        let (vault, isSecureInputActive) = await MainActor.run {
            (MacTrainingCapture.shared.vault, MacDictationPermissions.isSecureInputActive)
        }
        let mayRaceHub = !isSecureInputActive && sessionPrefs.mayRaceHub(
            runsCohere2B: model == .cohere(CohereModelCatalog.cohere2BID), bundleID: effectiveBundleID
        )
        // Reads files other work can hold locked, so nothing here waits for it.
        let hubEndpoint = Task.detached(priority: .userInitiated) {
            let endpoint = vault.localStore().hubEndpoint()
            if mayRaceHub { HubTranscriptionClient.shared.warmUp(endpoint: endpoint) }
            if request.runPipeline { HubContextClient.shared.refresh(endpoint: endpoint) }
            return endpoint
        }
        #endif

        if request.runPipeline {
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

        var context = MacDictationRecognitionContext(
            locale: sessionPrefs.locale,
            contextualStrings: sessionPrefs.vocabulary.recognitionHints,
            boostingTerms: sessionPrefs.vocabulary.boostingTerms(projectSymbols: snapshot.projectSymbols),
            vocabularyBoostingEnabled: sessionPrefs.vocabularyBoostingEnabled,
            verbatim: sessionPrefs.resolvedProfile(forBundleID: effectiveBundleID).style == .verbatim
        )
        #if AFTERWORD_OWNER_BUILD
        context.learnedTerms = MacLearnedTerms()
        #endif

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
        let isPrivacyDenied = DictationPrivacyDenyList.isDenied(bundleID: effectiveBundleID)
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
        #if AFTERWORD_OWNER_BUILD
        if mayRaceHub { handle.streamToHub(hubEndpoint) }
        #endif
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
        #if AFTERWORD_OWNER_BUILD
        /// The audio on its way to the hub, once its address is known.
        var hub: HubStreamingSession?
        var hubAttaching: Task<HubStreamingSession?, Never>?
        /// What was said until then; nil when nothing waits for it.
        var hubBacklog: [Float]?
        var sampleCount = 0
        #endif
    }

    /// What was heard, and who heard it.
    private struct Heard {
        var transcription: MacDictationTranscription
        /// Which way the hub race went, for the log.
        var raceNote = ""
        #if AFTERWORD_OWNER_BUILD
        var hub: HubStreamingSession?
        /// What the hub made of its text, when that text won.
        var hubCleanup: HubPipelinedCleanup?
        /// True when a cleanup-bearing `/finish` already left this Mac and timed out or failed ambiguously, so running
        /// a second cloud cleanup locally would double-charge the provider.
        var hubDispatchedCleanup = false
        /// Nil when this Mac's own model won.
        var hubASRMs: Int?
        #endif
    }

    /// What the pipeline made of it, and the cloud provider asked (by the hub, when its text won).
    private struct Processed {
        var output: DictationPipeline.Output
        var provider: DictationCloudProvider?
        var httpStatus: Int?
        #if AFTERWORD_OWNER_BUILD
        var diagnosis = RecentDictationDiagnostic.Cleanup()
        var context = RecentDictationDiagnostic.Context()
        #endif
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
            #if AFTERWORD_OWNER_BUILD
            state.sampleCount += samples.count
            state.hub?.appendFloat(samples) // only hands them to its own queue
            state.hubBacklog? += samples
            #endif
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
        #if AFTERWORD_OWNER_BUILD
        state.withLock { $0.hub.take() }?.abort()
        #endif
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
        let heard: Heard
        do {
            heard = try await transcribe()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SharedSpeechIPCBackendError.transcriptionFailed(error.localizedDescription)
        }
        timings.asrEnd = ProcessInfo.processInfo.systemUptime
        guard !isCancelled else { throw CancellationError() }

        let transcription = heard.transcription
        let raw = transcription.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesPipeline = context.request.runPipeline && !raw.isEmpty
        let pipelineStart = ContinuousClock.now
        let processed = usesPipeline ? await runPipeline(raw, heard: heard) : Processed(output: DictationPipeline.Output(
            style: context.preferences.resolvedProfile(forBundleID: context.bundleID).style,
            formattedText: raw, cleanedText: raw, insertionText: raw, cleanup: .skipped, formatMs: 0, cleanupMs: 0
        ))
        let output = processed.output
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
            var finished = MacFinishedDictation(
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
                samples: state.samples,
                cleanupHTTPStatus: processed.httpStatus,
                cleanupProvider: processed.provider?.rawValue
            )
            #if AFTERWORD_OWNER_BUILD
            finished.hubHeard = heard.hub.map {
                heard.hubASRMs == nil ? HubHeardDictation(id: $0.streamID)
                    : HubHeardDictation(id: $0.streamID, raw: transcription.rawText, cleanup: heard.hubCleanup)
            }
            finished.diagnostic = RecentDictationDiagnostic.Winner(
                engine: transcription.engineID, model: transcription.model, streamed: heard.hubASRMs != nil
            ).map {
                RecentDictationDiagnostic(
                    timestamp: finished.entry.createdAt, appName: context.appName, winner: $0,
                    audioSeconds: Double(transcription.audioDurationMs) / 1_000, stopTailBytes: heard.hub?.stopTailBytes,
                    asrMs: heard.hubASRMs ?? transcription.finishMs, cleanup: processed.diagnosis,
                    stopToInsertMs: timings.releaseToInsertMs, context: processed.context
                )
            }
            #endif
            state.pendingCommit = finished
        }

        log.info(
            "Shared-speech IPC completed (\(context.bundleID)): \(text.count) chars, "
                + "audio \(transcription.audioDurationMs) ms, asr \(transcription.finishMs) ms, "
                + "pipeline \(pipelineMs) ms, applied=[\(applied.joined(separator: ","))]\(heard.raceNote)"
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

    /// The text from this Mac's own model, raced by the hub's better one where the hub has the audio too.
    private func transcribe() async throws -> Heard {
        #if AFTERWORD_OWNER_BUILD
        if let hub = await state.withLock({ $0.hubAttaching })?.value { return try await race(hub) }
        #endif
        return Heard(transcription: try await session.finish())
    }

    #if AFTERWORD_OWNER_BUILD
    /// Sends the session to the hub while it's spoken, from its first sample, once the hub's address is read. Called
    /// before any audio arrives.
    func streamToHub(_ endpoint: Task<TrainingHubEndpoint?, Never>) {
        state.withLock { state in
            state.hubBacklog = []
            state.hubAttaching = Task.detached(priority: .userInitiated) { [weak self] in
                let stream = await endpoint.value.map { HubStreamingSession(endpoint: $0) }
                return self?.attach(stream)
            }
        }
    }

    /// Hands `hub` what was said so far; the rest follows as it comes. Nil without a hub, or once cancelled.
    private func attach(_ hub: HubStreamingSession?) -> HubStreamingSession? {
        state.withLock { state in
            let said = state.hubBacklog.take() ?? []
            guard let hub, !state.cancelled else { return nil }
            if !said.isEmpty { hub.appendFloat(said) }
            state.hub = hub
            return hub
        }
    }

    private struct EmptyLocalSpeech: Error {
        let transcription: MacDictationTranscription
    }

    /// True when the hub rejected `/finish` cleanly before running cloud cleanup, so local cleanup is safe to run.
    private static func hubRejectedBeforeCleanup(_ miss: HubTranscriptionAttempt) -> Bool {
        guard case .miss(let reason, _, let statusCode) = miss else { return false }
        switch reason {
        case .notConfigured, .unauthorized, .busy, .unavailable, .tooLong, .lowMemory, .slowUpload, .empty:
            return true
        case .httpError:
            return statusCode.map { (400..<500).contains($0) } ?? false
        case .deadlineExceeded, .offline, .invalidReply, .cancelled:
            return false
        }
    }

    /// As push-to-talk's race (`MacDictationController.transcribe`): the hub's text and its own cleanup of it, or this
    /// Mac's text when the hub has none by the deadline. The race then drops the hub's request, cleanup included, so
    /// only one of them asks a cloud model.
    private func race(_ hub: HubStreamingSession) async throws -> Heard {
        guard await !MacDictationPermissions.isSecureInputActive else {
            hub.abort()
            return Heard(transcription: try await session.finish())
        }
        let cleanup = hubCleanupRequest()
        let metadata = HubFinishMetadata(locale: context.preferences.locale?.identifier, cleanup: cleanup)
        let deadline = cleanup?.wantsCleanup == true
            ? HubTranscriptionClient.macPipelinedDeadline : HubTranscriptionClient.defaultMacDeadline
        let session = session
        let raced: HubTranscriptionRaceResult<MacDictationTranscription>
        do {
            raced = try await HubTranscriptionRacer.race(
                // A hub that didn't answer when last asked isn't waited for.
                hubDeadline: HubTranscriptionClient.isAnswering(hub.endpoint) ? deadline : .zero,
                hub: { await hub.finish(metadata: metadata) },
                local: {
                    let local = try await session.finish()
                    try HubTranscriptionRacer.requireSpeech(in: local.rawText, orThrow: EmptyLocalSpeech(transcription: local))
                    return local
                }
            )
        } catch let empty as EmptyLocalSpeech {
            return Heard(
                transcription: empty.transcription,
                raceNote: ", hub=miss(empty-local)",
                hub: hub,
                hubDispatchedCleanup: hub.didDispatchCleanupFinish
            )
        }
        switch raced {
        case .hub(let text, let engine, let asrMs, let totalMs, let cleanup):
            session.cancel()
            let transcription = MacDictationTranscription(
                rawText: text,
                engineID: HubTranscriptionClient.hubCohere2BEngineID,
                model: engine,
                audioDurationMs: state.withLock { $0.sampleCount } / 16,
                finishMs: totalMs
            )
            let cleaned = cleanup.map { " cleanup=\($0.status.rawValue) \($0.ms)ms" } ?? ""
            return Heard(
                transcription: transcription, raceNote: ", hub=hit asr=\(asrMs)ms total=\(totalMs)ms\(cleaned)",
                hub: hub, hubCleanup: cleanup, hubASRMs: asrMs
            )
        case .local(let transcription, let miss):
            if miss.missReason == .unauthorized {
                _ = await MainActor.run { MacTrainingCapture.shared.vault }.localStore().removeHubEndpoint()
            }
            let dispatchedCleanup = hub.didDispatchCleanupFinish && !Self.hubRejectedBeforeCleanup(miss)
            return Heard(
                transcription: transcription,
                raceNote: ", hub=miss(\(miss.missReason?.rawValue ?? "miss")) \(miss.totalMs)ms",
                hub: hub,
                hubDispatchedCleanup: dispatchedCleanup
            )
        }
    }

    /// What the hub needs to clean the session up as this Mac would, or nil for its raw text alone.
    private func hubCleanupRequest() -> HubCleanupRequest? {
        let request = context.request
        guard request.captureHistory else {
            // The hub remembers what it hears for the owner's other devices, unless it's told to keep nothing.
            var keepsNothing = HubCleanupRequest()
            keepsNothing.blocksCleanup = true
            keepsNothing.vocabulary = context.preferences.vocabulary
            keepsNothing.ignoredTerms = AutoDomainTermBlocklist.shared.terms
            return keepsNothing
        }
        guard request.runPipeline, var asked = HubCleanupRequest(context.preferences, bundleID: context.bundleID) else { return nil }
        asked.appName = context.appName
        asked.textBefore = request.draftContext?.textBefore
        asked.textAfter = request.draftContext?.textAfter
        asked.projectSymbols = context.projectSymbols
        asked.ignoredTerms = AutoDomainTermBlocklist.shared.terms
        asked.recentDictations = MacCleanupBackground.now(context.recentDictations).recentDictations
        return asked
    }
    #endif

    /// Contract v1: the trimmed cleaned text, with mid-sentence continuation lowercasing applied from
    /// `draftContext`, without leading/trailing join spaces. The hub's cleanup of its own text goes in as it is.
    private func runPipeline(_ raw: String, heard: Heard) async -> Processed {
        let cloudAsked = Mutex<(model: CloudTextModel, httpStatus: Int?)?>(nil)
        let usedLocalFallback = Mutex(false)
        #if AFTERWORD_OWNER_BUILD
        let requestedTier = context.preferences.requestedCleanupTier(forBundleID: context.bundleID)
        // Asking a provider again right after the hub did (or after a cleanup-bearing /finish already left this Mac)
        // would risk double-charging and add another cleanup wait.
        let hubTriedCloud = heard.hubCleanup?.triedCloud(deviceHasKey: context.hasCloudKey) == true || heard.hubDispatchedCleanup
        let prepared = heard.hubCleanup?.prepared(for: requestedTier, deviceHasKey: context.hasCloudKey)
        #else
        let hubTriedCloud = false
        let prepared: DictationPipeline.Prepared? = nil
        #endif
        let hasCloudKey = context.hasCloudKey && !hubTriedCloud
        let cleanup = MacDictationCleanupFactory.resolve(
            preferences: context.preferences,
            targetBundleID: context.bundleID,
            targetWindowTitle: nil,
            isSecure: false,
            hasSelectionForEdit: false,
            hasConfiguredCloudKey: hasCloudKey,
            failures: context.cloudFailures,
            log: log,
            onCloudOutcome: { model, outcome in
                let error: (any Error)? = if case .failure(let error) = outcome { error } else { nil }
                cloudAsked.withLock { $0 = (model, error.flatMap(CloudTextError.httpStatus(of:))) }
            },
            onLocalFallback: { usedLocalFallback.withLock { $0 = true } }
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
            cleanupDeadline: cleanup.deadline,
            prepared: prepared
        )
        output.insertionText = output.insertionText.trimmingCharacters(in: .whitespacesAndNewlines)
        let asked = cloudAsked.withLock { $0 }
        #if AFTERWORD_OWNER_BUILD
        let hub = heard.hubCleanup
        var processed = Processed(
            output: output, provider: asked?.model.provider ?? hub?.provider, httpStatus: asked == nil ? hub?.httpStatus : asked?.httpStatus
        )
        let wentLocal = usedLocalFallback.withLock { $0 }
        let localModel: String? = switch cleanup.stage {
        case _ where prepared != nil: nil
        case _ where wentLocal: "apple-fm"
        case is FoundationModelsCleanupStage: "apple-fm"
        case is LocalLLMCleanupStage: context.preferences.cloudCleanup.localLLMModel
        case is CleanupTaggerStage: "fast-local"
        default: nil
        }
        processed.diagnosis = .init(
            provider: localModel == nil ? processed.provider?.rawValue : localModel == "apple-fm" ? "apple" : "local",
            model: localModel ?? asked?.model.rawValue ?? hub?.engine,
            outcome: output.cleanup,
            reason: output.skippedShortClean ? "short_clean" : output.cleanupReason,
            httpStatus: processed.httpStatus,
            milliseconds: output.cleanupMs + (prepared == nil && hubTriedCloud ? hub?.ms ?? 0 : 0),
            localFallback: wentLocal || (hubTriedCloud && prepared == nil && cleanup.stage != nil && output.cleanup != .skipped),
            cloudFailure: hubTriedCloud ? hub?.failure : nil
        )
        let sendsContext = context.preferences.cloudCleanup.sendSurroundingContext
        let usedCloud = cleanup.usesCloud && asked != nil
        processed.context = (prepared != nil || hubTriedCloud ? hub?.context : nil) ?? (output.cleanup == .skipped ? .init() : .init(
            surrounding: localModel != "fast-local" && sendsContext
                && [input.textBefore, input.textAfter].contains { $0?.isEmpty == false },
            recent: usedCloud && !background.recentDictations.isEmpty,
            symbols: usedCloud && !context.projectSymbols.isEmpty,
            hubT3: usedCloud && background.activeWorkContext?.isEmpty == false
        ))
        return processed
        #else
        return Processed(output: output, provider: asked?.model.provider, httpStatus: asked?.httpStatus)
        #endif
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
