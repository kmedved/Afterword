import Foundation

/// The cloud provider rejected the key or the account (HTTP 401, 402 or 403), so cloud cleanup backs off that
/// provider for `backoffDuration` (7 days) until the backoff expires, the owner updates the key, or a cleanup works.
public struct CloudCleanupFailure: Codable, Equatable, Sendable {
    /// How long a provider is backed off after an auth, billing, or out-of-tokens failure (one week).
    public static let backoffDuration: TimeInterval = 7 * 86_400

    public var provider: DictationCloudProvider
    public var statusCode: Int
    public var recordedAt: Date

    public init(provider: DictationCloudProvider, statusCode: Int, recordedAt: Date = Date()) {
        self.provider = provider
        self.statusCode = statusCode
        self.recordedAt = recordedAt
    }

    /// A rejected key (401), no billing/credits/API tokens left (402), or access refused (403).
    public static func isAuthOrBillingStatus(_ statusCode: Int) -> Bool {
        statusCode == 401 || statusCode == 402 || statusCode == 403
    }

    /// When this provider's backoff expires.
    public var backoffUntil: Date {
        recordedAt.addingTimeInterval(Self.backoffDuration)
    }

    /// True while this failure is still inside its 7-day backoff window at `now`.
    public func isBackedOff(at now: Date = Date()) -> Bool {
        Self.isAuthOrBillingStatus(statusCode) && now < backoffUntil
    }

    /// What the status means, in a few words.
    public var detail: String {
        switch statusCode {
        case 401: "invalid API key"
        case 402: "billing/credits"
        case 403: "access denied"
        default: "error"
        }
    }

    /// Settings' warning: `fallback` names the cleanup dictations use meanwhile.
    public func bannerMessage(fallback: String = "local cleanup") -> String {
        "\(provider.displayName) cleanup failed (HTTP \(statusCode) — \(detail)). "
            + "Falling back to \(fallback) until you switch providers or update your API key."
    }

    /// Settings' warning while a 7-day backoff is active.
    public func backoffBannerMessage(fallback: String, now: Date = Date()) -> String {
        guard isBackedOff(at: now) else { return bannerMessage(fallback: fallback) }
        let until = Self.untilFormatter.string(from: backoffUntil)
        return "\(provider.displayName) cleanup paused until \(until) (HTTP \(statusCode) — \(detail)). "
            + "Using \(fallback) in the meantime."
    }

    private static let untilFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()
}

extension CloudTextError {
    /// The HTTP status a cloud model answered with, when `error` is one.
    public static func httpStatus(of error: any Error) -> Int? {
        if case CloudTextError.httpError(let status, _)? = error as? CloudTextError { return status }
        return nil
    }
}

/// Per-provider auth/billing/quota failures of cloud cleanup, in `defaults` (the App Group's on the iPhone,
/// so the keyboard and the app share the same 7-day backoff state). Decodes older single-failure entries too.
public struct CloudCleanupFailureStore: @unchecked Sendable {
    public static let defaultKey = "dictation.cloudCleanupFailure.v1"

    private struct StorePayload: Codable {
        var byProvider: [String: CloudCleanupFailure]
    }

    private let defaults: UserDefaults?
    private let key: String

    public init(defaults: UserDefaults?, key: String = CloudCleanupFailureStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    private func loadAll() -> [String: CloudCleanupFailure] {
        guard let data = defaults?.data(forKey: key) else { return [:] }
        if let payload = try? JSONDecoder().decode(StorePayload.self, from: data) {
            return payload.byProvider
        }
        if let legacy = try? JSONDecoder().decode(CloudCleanupFailure.self, from: data) {
            return [legacy.provider.rawValue: legacy]
        }
        return [:]
    }

    private func saveAll(_ map: [String: CloudCleanupFailure]) {
        guard let defaults else { return }
        if map.isEmpty {
            defaults.removeObject(forKey: key)
            return
        }
        guard let data = try? JSONEncoder().encode(StorePayload(byProvider: map)) else { return }
        defaults.set(data, forKey: key)
    }

    /// Keeps a 401, 402 or 403 from `provider`; any other status is ignored and returns nil.
    @discardableResult
    public func record(provider: DictationCloudProvider, statusCode: Int, now: Date = Date()) -> CloudCleanupFailure? {
        guard CloudCleanupFailure.isAuthOrBillingStatus(statusCode), defaults != nil else { return nil }
        let failure = CloudCleanupFailure(provider: provider, statusCode: statusCode, recordedAt: now)
        var map = loadAll()
        map[provider.rawValue] = failure
        saveAll(map)
        return failure
    }

    /// Forgets the failure: any (nil), or only `provider`'s.
    public func clear(for provider: DictationCloudProvider? = nil) {
        guard let defaults else { return }
        guard let provider else {
            defaults.removeObject(forKey: key)
            return
        }
        var map = loadAll()
        guard map.removeValue(forKey: provider.rawValue) != nil else { return }
        saveAll(map)
    }

    /// The failure kept: most recent across providers (nil), or only `provider`'s.
    public func current(for provider: DictationCloudProvider? = nil) -> CloudCleanupFailure? {
        let map = loadAll()
        if let provider { return map[provider.rawValue] }
        return map.values.max { ($0.recordedAt, $0.provider.rawValue) < ($1.recordedAt, $1.provider.rawValue) }
    }

    /// The failure for `provider` when it is still inside its 7-day backoff window at `now`.
    public func activeBackoff(for provider: DictationCloudProvider, now: Date = Date()) -> CloudCleanupFailure? {
        guard let failure = current(for: provider), failure.isBackedOff(at: now) else { return nil }
        return failure
    }

    /// True while `provider` is backed off at `now`.
    public func isBackedOff(provider: DictationCloudProvider, now: Date = Date()) -> Bool {
        activeBackoff(for: provider, now: now) != nil
    }

    /// What `CloudCleanupStage`'s `onOutcome` heard: a cleanup that worked clears `provider`'s failure, an auth
    /// or billing failure is kept, and anything else (offline, 429, 5xx) leaves it as it was.
    public func note(provider: DictationCloudProvider, outcome: Result<Void, any Error>, now: Date = Date()) {
        switch outcome {
        case .success:
            clear(for: provider)
        case .failure(let error):
            if let status = CloudTextError.httpStatus(of: error) { record(provider: provider, statusCode: status, now: now) }
        }
    }
}

/// Automatic's 7-day failover policy: when the primary provider (e.g. Google Gemini Flash-Lite) is out of API
/// tokens or rejected, back off that provider for a week and switch to Claude Sonnet 5.5 in the meantime.
/// Manual named cloud models never substitute another model (Invariant 5), but still skip backed-off calls.
public enum CloudCleanupFailover {
    /// Automatic's backup cloud model when `primary`'s provider is backed off.
    public static func backupModel(for primary: CloudTextModel) -> CloudTextModel {
        primary.provider == .anthropic ? .gemini35FlashLite : .sonnet55
    }

    /// Ordered cloud models to consider right now, skipping any provider in its 7-day backoff window.
    /// Failover to the backup cloud model applies only when the primary provider actually has a key
    /// configured and is backed off (a missing primary key never silently spends another provider's key
    /// that may be saved only for translation).
    public static func candidateModels(
        primary: CloudTextModel,
        isAutomatic: Bool,
        failures: CloudCleanupFailureStore,
        hasAPIKey: (DictationCloudProvider) -> Bool,
        now: Date = Date()
    ) -> [CloudTextModel] {
        guard hasAPIKey(primary.provider) else { return [] }
        guard isAutomatic else {
            return failures.isBackedOff(provider: primary.provider, now: now) ? [] : [primary]
        }
        let ordered = [primary, backupModel(for: primary)]
        var seen = Set<DictationCloudProvider>()
        return ordered.filter { model in
            guard seen.insert(model.provider).inserted else { return false }
            return hasAPIKey(model.provider) && !failures.isBackedOff(provider: model.provider, now: now)
        }
    }

    /// The cloud model whose TLS connection should be prewarmed, or nil when no cloud model will be called.
    public static func prewarmModel(
        primary: CloudTextModel,
        isAutomatic: Bool,
        failures: CloudCleanupFailureStore,
        hasAPIKey: (DictationCloudProvider) -> Bool,
        now: Date = Date()
    ) -> CloudTextModel? {
        candidateModels(primary: primary, isAutomatic: isAutomatic, failures: failures, hasAPIKey: hasAPIKey, now: now).first
    }

    /// Human-readable fallback label for Settings when `primary` is backed off.
    public static func activeFallbackLabel(
        primary: CloudTextModel,
        isAutomatic: Bool,
        failures: CloudCleanupFailureStore,
        hasAPIKey: (DictationCloudProvider) -> Bool,
        localFallback: String,
        manualFallback: String = "Rules Only",
        now: Date = Date()
    ) -> String {
        guard isAutomatic else { return manualFallback }
        let backup = backupModel(for: primary)
        if backup.provider != primary.provider,
           hasAPIKey(backup.provider),
           !failures.isBackedOff(provider: backup.provider, now: now) {
            return backup.displayName
        }
        return localFallback
    }
}
