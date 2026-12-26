#if os(macOS)
import AfterwordCore
import Foundation

extension FoundationModelsCleanupStage {
    static func availabilityDescription() -> (available: Bool, label: String) {
        switch AppleFoundationModels.unavailable() {
        case nil: (true, "Ready (On-Device)")
        case .appleIntelligenceOff: (false, "Enable Apple Intelligence in System Settings")
        case .deviceNotEligible: (false, "Mac not eligible for Apple Intelligence")
        case .modelNotReady: (false, "Downloading on-device model…")
        case .requiresNewerSystem, .unsupportedLocale, .other: (false, "Unavailable on this Mac")
        }
    }
}

// MARK: - Local Loopback LLM Cleanup Stage (MLX / Ollama / LM Studio)

/// Calls a local OpenAI-compatible `/v1/chat/completions` endpoint (loopback-only by default so
/// dictated text never leaves the Mac unexpectedly).
struct LocalLLMCleanupStage: DictationCleanupStage, Sendable {
    let config: DictationCloudCleanupConfig

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        guard !request.isSecureTarget else {
            throw CloudTextError.secureTarget
        }
        guard let url = URL(string: config.localLLMEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw CleanupServiceError.invalidEndpoint
        }
        if !config.allowNonLoopbackLocalLLM, !DictationCloudCleanupConfig.isLoopbackURL(url) {
            throw CleanupServiceError.invalidEndpoint
        }

        let built = DictationCleanupPromptBuilder.build(
            request: request,
            includeSurroundingContext: config.sendSurroundingContext,
            isSmallModel: true
        )
        let payload: [String: Any] = [
            "model": config.localLLMModel,
            "temperature": 0.1,
            "messages": [
                ["role": "system", "content": built.systemPrompt],
                ["role": "user", "content": built.userPrompt],
            ],
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = TimeInterval(config.effectiveTimeoutMs) / 1_000.0
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw CleanupServiceError.httpFailed
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw CleanupServiceError.emptyResponse
        }
        return content
    }
}

/// The numbers are in the log and in training records.
enum CleanupServiceError: Int, Error {
    case invalidEndpoint = 1, httpFailed, emptyResponse
}

// MARK: - Fast Local (Hex's on-device CleanupTaggerV3.1)

/// Fast Local's model on this Mac: downloaded on demand (30 MB, SHA-256 pinned) into
/// `Application Support/Afterword/Models/CleanupTagger`, and one loaded `CleanupTagger` kept while
/// any tier can use it. A dictation never waits on the download or a cold load
/// (`CleanupTaggerStage` fails open to Rules Only until the model is ready).
@MainActor
final class MacCleanupTaggerService: ObservableObject {
    enum Status: Equatable {
        case notInstalled
        case downloading(Double)
        case preparing
        case ready
        case failed(String)
    }

    static let shared = MacCleanupTaggerService()

    nonisolated static let modelRoot: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        let folder = ProcessInfo.processInfo.arguments.contains("--seed-demo") ? "Afterword-Demo" : "Afterword"
        return appSupport
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("CleanupTagger", isDirectory: true)
    }()

    /// The process's one tagger (thread-safe; the dictation pipeline uses it off the main actor).
    nonisolated static let sharedTagger = CleanupTagger(modelRoot: MacCleanupTaggerService.modelRoot)
    nonisolated var tagger: CleanupTagger { Self.sharedTagger }

    @Published private(set) var status: Status
    private var installTask: Task<Void, Never>?

    private init() {
        status = CleanupTaggerModel.isInstalled(root: Self.modelRoot) ? .ready : .notInstalled
    }

    var statusText: String {
        switch status {
        case .notInstalled: "Not downloaded (30 MB)"
        case .downloading(let share): "Downloading… \(Int((share * 100).rounded()))%"
        case .preparing: "Preparing the model…"
        case .ready: tagger.isLoaded ? "Ready (On-Device)" : "Downloaded"
        case .failed(let message): message
        }
    }

    /// Downloads the model when Fast Local can run here and loads it once it's on disk; lets it
    /// go when nothing uses it.
    func sync(with preferences: MacDictationPreferences) {
        guard preferences.isEnabled, preferences.mayUseLocalTagger else {
            tagger.unload()
            return
        }
        if CleanupTaggerModel.isInstalled(root: Self.modelRoot) {
            status = .ready
            tagger.prepare()
        } else {
            install()
        }
    }

    /// Starts (or retries) the download; a no-op while one runs or once installed.
    func install() {
        guard installTask == nil else { return }
        if CleanupTaggerModel.isInstalled(root: Self.modelRoot) {
            status = .ready
            tagger.prepare()
            return
        }
        status = .downloading(0)
        installTask = Task { [weak self] in
            do {
                try await CleanupTaggerModel.install(
                    root: Self.modelRoot,
                    progress: { share in
                        Task { @MainActor in
                            if case .downloading = self?.status { self?.status = .downloading(share) }
                        }
                    },
                    preparing: {
                        Task { @MainActor in self?.status = .preparing }
                    }
                )
                self?.status = .ready
                self?.tagger.prepare()
            } catch is CancellationError {
                self?.status = .notInstalled
            } catch {
                self?.status = .failed(error.localizedDescription)
            }
            self?.installTask = nil
        }
    }

    /// Deletes the model (Settings); Fast Local falls back to Rules Only until it's back.
    func remove() {
        installTask?.cancel()
        installTask = nil
        tagger.unload()
        CleanupTaggerModel.remove(root: Self.modelRoot)
        status = .notInstalled
    }
}

/// What this Mac knows as a dictation ends, for its cleanup: the recent dictations here and, in personal builds, what
/// the hub last said. From memory, never the network.
struct MacCleanupBackground: Sendable {
    var recentDictations: [String]
    var domainPhrases: [String] = []
    var activeWorkContext: String?
    #if AFTERWORD_OWNER_BUILD
    var activeThreadSnippet: String?
    var autoDomainTerms: [String] = []
    #endif

    static func now(_ recents: RecentDictationContextStore) -> MacCleanupBackground {
        #if AFTERWORD_OWNER_BUILD
        let hub = HubContextClient.shared.snapshot()?.ignoring(AutoDomainTermBlocklist.shared.terms)
        return MacCleanupBackground(
            recentDictations: recents.recent(with: hub?.recentDictations ?? []),
            domainPhrases: hub?.domainPhrases ?? [],
            activeWorkContext: hub?.activeWorkContext,
            activeThreadSnippet: hub?.activeT3Snippet,
            autoDomainTerms: hub?.autoDomainTerms ?? []
        )
        #else
        return MacCleanupBackground(recentDictations: recents.recent())
        #endif
    }
}

enum MacDictationCleanupFactory {
    struct Resolution: Sendable {
        /// Nil: the formatter's text goes in as it is.
        var stage: (any DictationCleanupStage)?
        var deadline: Duration = .milliseconds(1_500)
        var usesCloud = false
    }

    static func resolve(
        preferences: MacDictationPreferences,
        targetBundleID: String?,
        targetWindowTitle: String? = nil,
        isSecure: Bool,
        hasSelectionForEdit: Bool,
        hasConfiguredCloudKey: Bool = false,
        failures: CloudCleanupFailureStore = CloudCleanupFailureStore(defaults: nil),
        log: AppLog? = nil,
        onCloudOutcome: (@Sendable (CloudTextModel, Result<Void, any Error>) -> Void)? = nil,
        onLocalFallback: (@Sendable () -> Void)? = nil
    ) -> Resolution {
        guard !isSecure else { return Resolution() }
        var tier = preferences.resolvedCleanupTier(
            forBundleID: targetBundleID,
            windowTitle: targetWindowTitle,
            hasConfiguredCloudKey: hasConfiguredCloudKey
        )
        // Select-to-Rewrite Edit Mode requires an LLM stage; if the user is on `.rulesOnly` and
        // selects text with Edit Mode on, automatically use on-device Apple Foundation Models if
        // available. Never with Edit Mode off (the default: a selection is replaced literally), and
        // never for a terminal-style profile, where a highlighted selection is scrollback.
        let editModeApplies = hasSelectionForEdit
            && MacDictationController.allowsEditMode(preferences, bundleID: targetBundleID, isSecure: isSecure)
        if tier == .rulesOnly || tier == .localTagger, editModeApplies,
           AppleFoundationModels.unavailable() == nil {
            tier = .foundationModels
        }

        let timeout = Duration.milliseconds(preferences.cloudCleanup.effectiveTimeoutMs)
        // Multi-sentence Edit Mode rewrites generate more output tokens than short dictations.
        let editTimeout = editModeApplies ? max(timeout, .milliseconds(4_000)) : timeout
        var llmConfig = preferences.cloudCleanup
        if editModeApplies {
            llmConfig.timeoutMs = max(llmConfig.effectiveTimeoutMs, 4_000)
        }
        let foundationModels = FoundationModelsCleanupStage(
            includeSurroundingContext: preferences.cloudCleanup.sendSurroundingContext,
            locale: preferences.locale
        )
        switch tier {
        case .rulesOnly:
            return Resolution()
        case .localTagger:
            return Resolution(
                stage: CleanupTaggerStage(tagger: MacCleanupTaggerService.sharedTagger),
                deadline: CleanupTaggerStage.deadline
            )
        case .automatic, .foundationModels:
            guard AppleFoundationModels.unavailable() == nil else { return Resolution() }
            return Resolution(stage: foundationModels, deadline: max(editTimeout, .milliseconds(2_000)))
        case .localLLM:
            return Resolution(stage: LocalLLMCleanupStage(config: llmConfig), deadline: editTimeout)
        case .anthropicCloud:
            guard !DictationPrivacyDenyList.isDenied(bundleID: targetBundleID) else { return Resolution() }
            let isAutomatic = preferences.requestedCleanupTier(forBundleID: targetBundleID) == .automatic
            let cloud = CloudFailoverCleanupStage(
                config: llmConfig,
                isAutomatic: isAutomatic,
                extraDeniedBundleIDs: [],
                apiKeys: { provider in
                    // From memory; then re-read in the background so a key removed outside Afterword
                    // stops being used (CBT-92).
                    defer { MacKeychainKeyCache.shared.refresh(provider) }
                    return MacKeychainKeyCache.shared.keys(for: provider)
                },
                failures: failures,
                warn: { log?.warning($0) },
                onModelOutcome: onCloudOutcome
            )
            // Automatic goes on to the next keyed provider when one has no key or is backed off, or on-device
            // when no cloud provider is usable.
            return Resolution(
                stage: isAutomatic ? AutomaticCleanupStage(cloud: cloud, local: {
                    onLocalFallback?()
                    return foundationModels
                }) : cloud,
                deadline: editTimeout,
                usesCloud: true
            )
        }
    }
}
#endif
