import Foundation

/// Sends **text only** (never audio) to the chosen BYOK provider with the user's own key.
public struct CloudCleanupStage: DictationCleanupStage {
    private let config: DictationCloudCleanupConfig
    private let extraDeniedBundleIDs: [String]?
    private let apiKeyProvider: @Sendable (DictationCloudProvider) -> String?
    private let client: CloudTextClient
    private let warn: (@Sendable (String) -> Void)?

    /// `extraDeniedBundleIDs`: refused beside `DictationPrivacyDenyList`'s own, which refuses an app it can't name.
    /// Nil on the iPhone, where iOS doesn't tell a keyboard the app it types into.
    public init(
        config: DictationCloudCleanupConfig,
        extraDeniedBundleIDs: [String]?,
        apiKeyProvider: @escaping @Sendable (DictationCloudProvider) -> String?,
        client: CloudTextClient = CloudTextClient(),
        warn: (@Sendable (String) -> Void)? = nil
    ) {
        self.config = config
        self.extraDeniedBundleIDs = extraDeniedBundleIDs
        self.apiKeyProvider = apiKeyProvider
        self.client = client
        self.warn = warn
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
            return try await client.cleanup(prompt: prompt, apiKey: apiKey, config: config)
        } catch {
            // Automatic cleans up on-device after most of these, so only this line shows a dead key.
            if !Task.isCancelled { warn?("Cloud cleanup failed (\(provider.shortName) \(CloudTextError.label(for: error)))") }
            throw error
        }
    }
}

/// Runs cloud cleanup with a 7-day backoff for each key a provider refuses (401/402/403: rejected, or out of credit).
///
/// - A provider's keys are asked in order, passing over backed-off ones, within the one cleanup
///   (`CloudCleanupFailureStore.rotate`).
/// - In `Automatic`, a provider without a key it will take gives way to the next one
///   (`CloudCleanupFailover.orderedModels`: Gemini, then OpenAI, then Claude, after the selected model).
/// - A model chosen by name (`isAutomatic == false`) is never swapped (Invariant 5): once all its provider's keys are
///   backed off, nothing is asked (`CloudTextError.backedOff`).
public struct CloudFailoverCleanupStage: DictationCleanupStage {
    private let config: DictationCloudCleanupConfig
    private let isAutomatic: Bool
    private let extraDeniedBundleIDs: [String]?
    private let apiKeys: @Sendable (DictationCloudProvider) -> [CloudAPIKey]
    private let failures: CloudCleanupFailureStore
    private let client: CloudTextClient
    private let now: @Sendable () -> Date
    private let warn: (@Sendable (String) -> Void)?
    private let onModelOutcome: (@Sendable (CloudTextModel, Result<Void, any Error>) -> Void)?

    /// `apiKeys`: a provider's, in order. `onModelOutcome`: how each request went, whatever is asked next.
    public init(
        config: DictationCloudCleanupConfig,
        isAutomatic: Bool,
        extraDeniedBundleIDs: [String]?,
        apiKeys: @escaping @Sendable (DictationCloudProvider) -> [CloudAPIKey],
        failures: CloudCleanupFailureStore,
        client: CloudTextClient = CloudTextClient(),
        now: @escaping @Sendable () -> Date = Date.init,
        warn: (@Sendable (String) -> Void)? = nil,
        onModelOutcome: (@Sendable (CloudTextModel, Result<Void, any Error>) -> Void)? = nil
    ) {
        self.config = config
        self.isAutomatic = isAutomatic
        self.extraDeniedBundleIDs = extraDeniedBundleIDs
        self.apiKeys = apiKeys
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
        for model in CloudCleanupFailover.models(primary: config.model, isAutomatic: isAutomatic) {
            let keys = apiKeys(model.provider)
            guard !keys.isEmpty else { continue }
            do {
                return try await failures.rotate(
                    through: keys, now: timestamp, onOutcome: { onModelOutcome?(model, $0) }
                ) { key in try await ask(model, with: key, request) }
            } catch {
                // Only a provider that takes none of its keys gives way to the next one; transient outages/timeouts
                // let AutomaticCleanupStage drop straight to local cleanup.
                guard !Task.isCancelled, CloudCleanupFailure.isRefusal(error) else { throw error }
                firstError = firstError ?? error
            }
        }
        throw firstError ?? CloudTextError.missingAPIKey
    }

    private func ask(_ model: CloudTextModel, with key: CloudAPIKey, _ request: DictationCleanupRequest) async throws -> String {
        var config = config
        config.model = model
        let stage = CloudCleanupStage(
            config: config, extraDeniedBundleIDs: nil, apiKeyProvider: { _ in key.value }, client: client, warn: warn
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
