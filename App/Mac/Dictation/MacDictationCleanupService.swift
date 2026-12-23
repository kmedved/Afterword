#if os(macOS)
import AfterwordCore
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - On-Device Apple Foundation Models Cleanup Stage

/// Runs dictation cleanup & Select-to-Rewrite completely on-device via Apple Intelligence's
/// `FoundationModels.framework` (`SystemLanguageModel.default`). Never touches the network.
struct FoundationModelsCleanupStage: DictationCleanupStage, Sendable {
    var displayName: String { "On-Device AI" }

    let includeSurroundingContext: Bool
    let locale: Locale?

    init(includeSurroundingContext: Bool = false, locale: Locale? = nil) {
        self.includeSurroundingContext = includeSurroundingContext
        self.locale = locale
    }

    static func prewarm(
        style: DictationStyle,
        vocabulary: DictationVocabulary,
        customMode: DictationCustomMode?,
        locale: Locale?
    ) {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *),
              case .available = SystemLanguageModel.default.availability else { return }
        let targetLocale = locale ?? Locale.current
        guard SystemLanguageModel.default.supportsLocale(targetLocale) else { return }
        let request = DictationCleanupRequest(
            text: "",
            style: style,
            appBundleID: nil,
            vocabulary: vocabulary,
            customMode: customMode
        )
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let session = LanguageModelSession(instructions: built.systemPrompt)
        session.prewarm()
        #endif
    }

    static func availabilityDescription() -> (available: Bool, label: String) {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return (true, "Ready (On-Device)")
            case .unavailable(let reason):
                switch reason {
                case .appleIntelligenceNotEnabled:
                    return (false, "Enable Apple Intelligence in System Settings")
                case .deviceNotEligible:
                    return (false, "Mac not eligible for Apple Intelligence")
                case .modelNotReady:
                    return (false, "Downloading on-device model…")
                @unknown default:
                    return (false, "Unavailable on this Mac")
                }
            }
        }
        #endif
        return (false, "Requires macOS 26+")
    }

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            throw CleanupServiceError.unavailable("Apple Foundation Models requires macOS 26+.")
        }
        guard case .available = SystemLanguageModel.default.availability else {
            throw CleanupServiceError.unavailable(Self.availabilityDescription().label)
        }
        let targetLocale = locale ?? Locale.current
        guard SystemLanguageModel.default.supportsLocale(targetLocale) else {
            throw CleanupServiceError.unavailable("Apple Foundation Models does not support \(targetLocale.identifier).")
        }
        let built = DictationCleanupPromptBuilder.build(
            request: request,
            includeSurroundingContext: includeSurroundingContext
        )
        let session = LanguageModelSession(instructions: built.systemPrompt)
        let options = GenerationOptions(temperature: 0.1)
        let response: LanguageModelSession.Response<String>
        do {
            response = try await session.respond(to: built.userPrompt, options: options)
        } catch {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--verify-cleanup") {
                print("[Cleanup][FM][ERROR] isEditMode=\(built.isEditMode) type=\(type(of: error)) error=\(error)")
            }
            #endif
            throw error
        }
        let cleaned = Self.stripWrappers(response.content)
        guard !cleaned.isEmpty else {
            throw CleanupServiceError.emptyResponse
        }
        return cleaned
        #else
        throw CleanupServiceError.unavailable("FoundationModels framework unavailable.")
        #endif
    }

    static func stripWrappers(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), text.hasSuffix("```") {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count >= 3 {
                text = lines.dropFirst().dropLast().joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        for tag in ["<transcript>", "</transcript>", "<rewritten>", "</rewritten>"] {
            text = text.replacingOccurrences(of: tag, with: "")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Local Loopback LLM Cleanup Stage (MLX / Ollama / LM Studio)

/// Calls a local OpenAI-compatible `/v1/chat/completions` endpoint (loopback-only by default so
/// dictated text never leaves the Mac unexpectedly).
struct LocalLLMCleanupStage: DictationCleanupStage, Sendable {
    var displayName: String { "Local LLM" }

    let config: DictationCloudCleanupConfig

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        guard !request.isSecureTarget else {
            throw AnthropicCleanupError.secureTarget
        }
        guard let url = URL(string: config.localLLMEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw CleanupServiceError.invalidEndpoint("Invalid local LLM URL.")
        }
        if !config.allowNonLoopbackLocalLLM, !DictationCloudCleanupConfig.isLoopbackURL(url) {
            throw CleanupServiceError.invalidEndpoint("Local LLM endpoint must be localhost/127.0.0.1.")
        }

        let built = DictationCleanupPromptBuilder.build(
            request: request,
            includeSurroundingContext: config.sendSurroundingContext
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
            throw CleanupServiceError.httpFailed(http.statusCode)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw CleanupServiceError.emptyResponse
        }
        let cleaned = FoundationModelsCleanupStage.stripWrappers(content)
        guard !cleaned.isEmpty else { throw CleanupServiceError.emptyResponse }
        return cleaned
    }
}

// MARK: - Text-Only Multi-Provider BYOK Cloud Cleanup Stage

/// Sends **text only** (never audio) to the selected BYOK cloud provider (Google Gemini, Anthropic
/// Claude, or OpenAI), honoring the password-manager deny-list,
/// secure-target guard, Keychain-only BYOK key, and refusal/offline fallback.
struct CloudCleanupStage: DictationCleanupStage, Sendable {
    var displayName: String { config.model.provider.shortName }

    let config: DictationCloudCleanupConfig
    let extraDeniedBundleIDs: [String]
    let apiKeyProvider: @Sendable (DictationCloudProvider) -> String?
    let client: CloudCleanupClient
    let log: AppLog?

    init(
        config: DictationCloudCleanupConfig,
        extraDeniedBundleIDs: [String],
        apiKeyProvider: @escaping @Sendable (DictationCloudProvider) -> String? = { provider in
            // From memory; then re-read in the background so a key removed outside Afterword
            // stops being used (CBT-92).
            defer { MacKeychainKeyCache.shared.refresh(provider) }
            return MacKeychainKeyCache.shared.key(for: provider)
        },
        client: CloudCleanupClient = CloudCleanupClient(),
        log: AppLog? = nil
    ) {
        self.config = config
        self.extraDeniedBundleIDs = extraDeniedBundleIDs
        self.apiKeyProvider = apiKeyProvider
        self.client = client
        self.log = log
    }

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        guard !request.isSecureTarget else {
            throw AnthropicCleanupError.secureTarget
        }
        guard !DictationPrivacyDenyList.isDenied(
            bundleID: request.appBundleID,
            extraDenied: extraDeniedBundleIDs
        ) else {
            throw AnthropicCleanupError.deniedApp
        }
        guard let apiKey = apiKeyProvider(config.model.provider), !apiKey.isEmpty else {
            throw AnthropicCleanupError.missingAPIKey
        }
        let built = DictationCleanupPromptBuilder.build(
            request: request,
            includeSurroundingContext: config.sendSurroundingContext
        )
        do {
            let text = try await client.cleanup(prompt: built, apiKey: apiKey, config: config)
            return FoundationModelsCleanupStage.stripWrappers(text)
        } catch {
            // Automatic cleans up on-device after most of these, so only this line shows a dead key.
            if !Task.isCancelled {
                log?.warning("Cloud cleanup failed (\(config.model.provider.shortName) \(TranslationPipeline.reason(for: error)))")
            }
            throw error
        }
    }
}

typealias AnthropicCloudCleanupStage = CloudCleanupStage

// MARK: - Factory

enum CleanupServiceError: Error, LocalizedError, Sendable {
    case unavailable(String)
    case invalidEndpoint(String)
    case httpFailed(Int)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): reason
        case .invalidEndpoint(let reason): reason
        case .httpFailed(let code): "Local LLM returned HTTP \(code)."
        case .emptyResponse: "Cleanup model returned empty text."
        }
    }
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

enum MacDictationCleanupFactory {
    struct Resolution: Sendable {
        let stage: (any DictationCleanupStage)?
        let deadline: Duration
        let usesCloud: Bool
    }

    static func resolve(
        preferences: MacDictationPreferences,
        targetBundleID: String?,
        targetWindowTitle: String? = nil,
        isSecure: Bool,
        hasSelectionForEdit: Bool,
        hasConfiguredCloudKey: Bool = false,
        log: AppLog? = nil
    ) -> Resolution {
        guard !isSecure else {
            return Resolution(stage: nil, deadline: .milliseconds(1_500), usesCloud: false)
        }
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
           FoundationModelsCleanupStage.availabilityDescription().available {
            tier = .foundationModels
        }

        let timeout = Duration.milliseconds(preferences.cloudCleanup.effectiveTimeoutMs)
        switch tier {
        case .rulesOnly:
            return Resolution(stage: nil, deadline: .milliseconds(1_500), usesCloud: false)
        case .localTagger:
            return Resolution(
                stage: CleanupTaggerStage(tagger: MacCleanupTaggerService.sharedTagger),
                deadline: CleanupTaggerStage.deadline,
                usesCloud: false
            )
        case .automatic, .foundationModels:
            guard FoundationModelsCleanupStage.availabilityDescription().available else {
                return Resolution(stage: nil, deadline: .milliseconds(1_500), usesCloud: false)
            }
            return Resolution(
                stage: FoundationModelsCleanupStage(
                    includeSurroundingContext: preferences.cloudCleanup.sendSurroundingContext,
                    locale: preferences.locale
                ),
                deadline: max(timeout, .milliseconds(2_000)),
                usesCloud: false
            )
        case .localLLM:
            return Resolution(
                stage: LocalLLMCleanupStage(config: preferences.cloudCleanup),
                deadline: timeout,
                usesCloud: false
            )
        case .anthropicCloud:
            if DictationPrivacyDenyList.isDenied(
                bundleID: targetBundleID,
                extraDenied: preferences.deniedCloudBundleIDs
            ) {
                return Resolution(stage: nil, deadline: .milliseconds(1_500), usesCloud: false)
            }
            let cloud = CloudCleanupStage(
                config: preferences.cloudCleanup,
                extraDeniedBundleIDs: preferences.deniedCloudBundleIDs,
                log: log
            )
            guard preferences.requestedCleanupTier(forBundleID: targetBundleID) == .automatic else {
                return Resolution(stage: cloud, deadline: timeout, usesCloud: true)
            }
            let stage = AutomaticCleanupStage(cloud: cloud) {
                FoundationModelsCleanupStage(
                    includeSurroundingContext: preferences.cloudCleanup.sendSurroundingContext,
                    locale: preferences.locale
                )
            }
            return Resolution(stage: stage, deadline: timeout, usesCloud: true)
        }
    }
}
#endif
