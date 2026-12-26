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
/// - In `Automatic` mode, when the primary provider (e.g. Google Gemini Flash-Lite) is backed off or returns an
///   auth/billing/out-of-tokens error (401/402/403), records the 7-day backoff and immediately tries the backup
///   cloud model (`CloudCleanupFailover.backupModel`, e.g. Claude Sonnet 5.5) if keyed and not backed off.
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
        let primary = config.model
        guard let primaryKey = apiKeyProvider(primary.provider), !primaryKey.isEmpty else {
            throw CloudTextError.missingAPIKey
        }
        if !isAutomatic {
            if failures.isBackedOff(provider: primary.provider, now: timestamp) {
                throw CloudTextError.backedOff(primary.provider)
            }
            return try await runSingle(model: primary, apiKey: primaryKey, request: request, now: timestamp)
        }

        let ordered = [primary, CloudCleanupFailover.backupModel(for: primary)]
        var seen = Set<DictationCloudProvider>()
        var lastError: (any Error)?
        for model in ordered where seen.insert(model.provider).inserted {
            if failures.isBackedOff(provider: model.provider, now: timestamp) {
                lastError = CloudTextError.backedOff(model.provider)
                continue
            }
            let apiKey = model.provider == primary.provider ? primaryKey : apiKeyProvider(model.provider)
            guard let apiKey, !apiKey.isEmpty else {
                if lastError == nil { lastError = CloudTextError.missingAPIKey }
                continue
            }
            do {
                return try await runSingle(model: model, apiKey: apiKey, request: request, now: timestamp)
            } catch {
                lastError = error
                if Task.isCancelled { throw error }
                // Only auth/billing/out-of-tokens errors trigger immediate failover to the backup cloud model;
                // transient outages/timeouts let AutomaticCleanupStage drop straight to local cleanup.
                if let status = CloudTextError.httpStatus(of: error), CloudCleanupFailure.isAuthOrBillingStatus(status) {
                    continue
                }
                throw error
            }
        }
        throw lastError ?? CloudTextError.missingAPIKey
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
