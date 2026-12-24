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
        case .missingAPIKey: return true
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
