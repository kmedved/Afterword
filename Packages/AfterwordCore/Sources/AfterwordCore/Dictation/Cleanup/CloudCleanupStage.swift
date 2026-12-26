import Foundation

/// Sends **text only** (never audio) to the chosen BYOK provider with the user's own key.
public struct CloudCleanupStage: DictationCleanupStage {
    private let config: DictationCloudCleanupConfig
    private let extraDeniedBundleIDs: [String]?
    private let apiKeyProvider: @Sendable (DictationCloudProvider) -> String?
    private let client: CloudTextClient
    private let warn: (@Sendable (String) -> Void)?
    private let onOutcome: (@Sendable (DictationCloudProvider, Result<Void, any Error>) -> Void)?

    /// `extraDeniedBundleIDs`: refused beside `DictationPrivacyDenyList`'s own, which refuses an app it can't name.
    /// Nil on the iPhone, where iOS doesn't tell a keyboard the app it types into.
    /// `onOutcome`: how each request to the provider went (whatever Automatic does next), so a rejected key or an
    /// empty account can be shown (`CloudCleanupFailureStore`) and cleared by the next cleanup that works.
    public init(
        config: DictationCloudCleanupConfig,
        extraDeniedBundleIDs: [String]?,
        apiKeyProvider: @escaping @Sendable (DictationCloudProvider) -> String?,
        client: CloudTextClient = CloudTextClient(),
        warn: (@Sendable (String) -> Void)? = nil,
        onOutcome: (@Sendable (DictationCloudProvider, Result<Void, any Error>) -> Void)? = nil
    ) {
        self.config = config
        self.extraDeniedBundleIDs = extraDeniedBundleIDs
        self.apiKeyProvider = apiKeyProvider
        self.client = client
        self.warn = warn
        self.onOutcome = onOutcome
    }

    public func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        guard !request.isSecureTarget else { throw CloudTextError.secureTarget }
        if let extraDeniedBundleIDs,
           DictationPrivacyDenyList.isDenied(bundleID: request.appBundleID, extraDenied: extraDeniedBundleIDs) {
            throw CloudTextError.deniedApp
        }
        let provider = config.model.provider
        guard let apiKey = apiKeyProvider(provider), !apiKey.isEmpty else { throw CloudTextError.missingAPIKey }
        let prompt = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: config.sendSurroundingContext)
        do {
            let reply = try await client.cleanup(prompt: prompt, apiKey: apiKey, config: config)
            onOutcome?(provider, .success(()))
            return reply
        } catch {
            // Automatic cleans up on-device after most of these, so only this line shows a dead key.
            if !Task.isCancelled {
                warn?("Cloud cleanup failed (\(provider.shortName) \(CloudTextError.label(for: error)))")
                onOutcome?(provider, .failure(error))
            }
            throw error
        }
    }
}

/// Runs cloud cleanup with per-provider 7-day backoff on auth/billing/out-of-tokens failures.
///
/// - In `Automatic` mode, when a provider has no key, is backed off or returns an auth/billing/out-of-tokens error
///   (401/402/403, which records the 7-day backoff), immediately tries the next one
///   (`CloudCleanupFailover.orderedModels`: Gemini, then OpenAI, then Claude, after the selected model).
/// - In manual mode (`isAutomatic == false`), respects Invariant 5: never silently swaps models, and skips calls
///   while the chosen provider is backed off (`CloudTextError.backedOff`).
public struct CloudFailoverCleanupStage: DictationCleanupStage {
    private let config: DictationCloudCleanupConfig
    private let isAutomatic: Bool
    private let extraDeniedBundleIDs: [String]?
    private let apiKeyProvider: @Sendable (DictationCloudProvider) -> String?
    private let failures: CloudCleanupFailureStore
    private let client: CloudTextClient
    private let now: @Sendable () -> Date
    private let warn: (@Sendable (String) -> Void)?
    private let onModelOutcome: (@Sendable (CloudTextModel, Result<Void, any Error>) -> Void)?

    public init(
        config: DictationCloudCleanupConfig,
        isAutomatic: Bool,
        extraDeniedBundleIDs: [String]?,
        apiKeyProvider: @escaping @Sendable (DictationCloudProvider) -> String?,
        failures: CloudCleanupFailureStore,
        client: CloudTextClient = CloudTextClient(),
        now: @escaping @Sendable () -> Date = Date.init,
        warn: (@Sendable (String) -> Void)? = nil,
        onModelOutcome: (@Sendable (CloudTextModel, Result<Void, any Error>) -> Void)? = nil
    ) {
        self.config = config
        self.isAutomatic = isAutomatic
        self.extraDeniedBundleIDs = extraDeniedBundleIDs
        self.apiKeyProvider = apiKeyProvider
        self.failures = failures
        self.client = client
        self.now = now
        self.warn = warn
        self.onModelOutcome = onModelOutcome
    }

    public func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        guard !request.isSecureTarget else { throw CloudTextError.secureTarget }
        if let extraDeniedBundleIDs,
           DictationPrivacyDenyList.isDenied(bundleID: request.appBundleID, extraDenied: extraDeniedBundleIDs) {
            throw CloudTextError.deniedApp
        }
        let timestamp = now()
        // What to report when no provider could be asked: the first that refused or is backed off, not that a later
        // one has no key.
        var firstError: (any Error)?
        for model in isAutomatic ? CloudCleanupFailover.orderedModels(primary: config.model) : [config.model] {
            // The key first: a provider whose key was removed is not "paused".
            guard let apiKey = apiKeyProvider(model.provider), !apiKey.isEmpty else { continue }
            if failures.isBackedOff(provider: model.provider, now: timestamp) {
                firstError = firstError ?? CloudTextError.backedOff(model.provider)
                continue
            }
            do {
                return try await runSingle(model: model, apiKey: apiKey, request: request, now: timestamp)
            } catch {
                // Only auth/billing/out-of-tokens errors go on to the next provider; transient outages/timeouts
                // let AutomaticCleanupStage drop straight to local cleanup.
                guard isAutomatic, !Task.isCancelled, let status = CloudTextError.httpStatus(of: error),
                      CloudCleanupFailure.isAuthOrBillingStatus(status) else { throw error }
                firstError = firstError ?? error
            }
        }
        throw firstError ?? CloudTextError.missingAPIKey
    }

    private func runSingle(
        model: CloudTextModel, apiKey: String, request: DictationCleanupRequest, now: Date
    ) async throws -> String {
        var modelConfig = config
        modelConfig.model = model
        let stage = CloudCleanupStage(
            config: modelConfig,
            extraDeniedBundleIDs: nil,
            apiKeyProvider: { _ in apiKey },
            client: client,
            warn: warn,
            onOutcome: { provider, outcome in
                failures.note(provider: provider, outcome: outcome, now: now)
                onModelOutcome?(model, outcome)
            }
        )
        return try await stage.cleanup(request)
    }
}

/// Keep the local attempt inside the same deadline and output guard as the cloud attempt.
/// Refusals, field restrictions and cancellation must not start a second cleanup.
public struct AutomaticCleanupStage: DictationCleanupStage {
    private let cloud: any DictationCleanupStage
    private let local: @Sendable () -> (any DictationCleanupStage)?

    public init(cloud: any DictationCleanupStage, local: @escaping @Sendable () -> (any DictationCleanupStage)?) {
        self.cloud = cloud
        self.local = local
    }

    public func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        do {
            return try await cloud.cleanup(request)
        } catch {
            guard !Task.isCancelled, Self.isUnavailable(error), let stage = local() else { throw error }
            return try await stage.cleanup(request)
        }
    }

    /// Whether the provider can't be used now: no key, a rejected key, no credit or quota left, an outage, or no
    /// network. A malformed request (400) or a retired model (404) is a fault to fix, so it stays a failure.
    public static func isUnavailable(_ error: any Error) -> Bool {
        switch error as? CloudTextError {
        case .missingAPIKey, .backedOff: return true
        case .httpError(let status, _): return [401, 402, 403, 408, 429].contains(status) || (500...599).contains(status)
        default: break
        }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .timedOut:
            return true
        default:
            return false
        }
    }
}
