import Foundation

/// A provider rejected a key or its account (HTTP 401, 402 or 403), so cloud cleanup backs off that key for
/// `backoffDuration` (7 days), until the backoff expires, the owner replaces the key, or a request with it works.
public struct CloudCleanupFailure: Codable, Equatable, Sendable {
    /// How long a key is backed off after an auth, billing, or out-of-tokens failure (one week).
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

    /// The provider refused the key, or it was backed off already: another key or provider may still answer.
    static func isRefusal(_ error: any Error) -> Bool {
        if case .backedOff? = error as? CloudTextError { return true }
        return CloudTextError.httpStatus(of: error).map(isAuthOrBillingStatus) == true
    }

    /// When this key's backoff expires.
    public var backoffUntil: Date {
        recordedAt.addingTimeInterval(Self.backoffDuration)
    }

    /// True while this failure is still inside its 7-day backoff window at `now`.
    public func isBackedOff(at now: Date = Date()) -> Bool {
        Self.isAuthOrBillingStatus(statusCode) && now < backoffUntil
    }

    /// What was wrong with the key, in a few words. `CloudFailure` has the whole sentence.
    public var detail: String {
        switch statusCode {
        case 401: "rejected"
        case 402: "out of credit"
        case 403: "refused access"
        default: "refused"
        }
    }

    /// A paused key's badge in Settings.
    public var badge: String { "Paused: \(detail)" }

    /// Why each of `keys` was refused, in order. Empty while one of them can be asked, or without any.
    public static func refusals(
        of keys: [CloudAPIKey], in failures: [CloudAPIKey.ID: CloudCleanupFailure]
    ) -> [CloudCleanupFailure] {
        let refused = keys.compactMap { failures[$0.id] }
        return refused.count == keys.count ? refused : []
    }
}

extension CloudTextError {
    /// The HTTP status a cloud model answered with, when `error` is one.
    public static func httpStatus(of error: any Error) -> Int? {
        if case CloudTextError.httpError(let status, _)? = error as? CloudTextError { return status }
        return nil
    }
}

/// The keys providers refused, in `defaults` (the App Group's on the iPhone, so the keyboard and the app share the same
/// 7-day backoffs), by `CloudAPIKey.id` and never by the key itself. An older build's failures, kept for a whole provider,
/// don't decode: its keys are asked once more.
public struct CloudCleanupFailureStore: @unchecked Sendable {
    public static let defaultKey = "dictation.cloudCleanupFailure.v1"

    private struct StorePayload: Codable {
        var byKey: [CloudAPIKey.ID: CloudCleanupFailure]
    }

    private let defaults: UserDefaults?
    private let key: String

    public init(defaults: UserDefaults?, key: String = CloudCleanupFailureStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    private func load() -> [CloudAPIKey.ID: CloudCleanupFailure] {
        guard let data = defaults?.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode(StorePayload.self, from: data))?.byKey ?? [:]
    }

    private func save(_ failures: [CloudAPIKey.ID: CloudCleanupFailure]) {
        guard !failures.isEmpty, let data = try? JSONEncoder().encode(StorePayload(byKey: failures)) else {
            defaults?.removeObject(forKey: key)
            return
        }
        defaults?.set(data, forKey: key)
    }

    /// The failures inside their 7-day backoff at `now`.
    public func active(now: Date = Date()) -> [CloudAPIKey.ID: CloudCleanupFailure] {
        load().filter { $0.value.isBackedOff(at: now) }
    }

    /// Whether to say again that no key is left to ask: always when one was refused just now (`isFresh`), else every ten
    /// minutes at most, as a pause lasts a week. `key`: which notice.
    public func isNoticeDue(_ key: String = "dictation.cloudCleanupPausedNotice.v1", isFresh: Bool, now: Date = Date()) -> Bool {
        guard !isFresh else { return true }
        let shown = Date(timeIntervalSince1970: defaults?.double(forKey: key) ?? 0)
        // A clock set back doesn't silence it.
        guard !(0..<Self.noticeInterval).contains(now.timeIntervalSince(shown)) else { return false }
        defaults?.set(now.timeIntervalSince1970, forKey: key)
        return true
    }

    static let noticeInterval: TimeInterval = 10 * 60

    /// True while `key` is backed off at `now`.
    public func isBackedOff(_ key: CloudAPIKey, now: Date = Date()) -> Bool {
        active(now: now)[key.id] != nil
    }

    /// Backs `key` off after a 401, 402 or 403; any other status is ignored and returns nil.
    @discardableResult
    public func record(_ key: CloudAPIKey, statusCode: Int, now: Date = Date()) -> CloudCleanupFailure? {
        guard CloudCleanupFailure.isAuthOrBillingStatus(statusCode), defaults != nil else { return nil }
        let failure = CloudCleanupFailure(provider: key.provider, statusCode: statusCode, recordedAt: now)
        var failures = active(now: now)
        failures[key.id] = failure
        save(failures)
        return failure
    }

    /// Lets `keys` be asked again at once.
    public func clear(_ keys: [CloudAPIKey]) {
        let failures = load(), ids = Set(keys.map(\.id))
        let kept = failures.filter { !ids.contains($0.key) }
        if kept.count != failures.count { save(kept) }
    }

    /// How a request with `key` went: one that worked ends its backoff, an auth or billing failure starts one, and
    /// anything else (offline, 429, 5xx) leaves it as it was.
    func note(_ key: CloudAPIKey, _ outcome: Result<Void, any Error>, now: Date) {
        switch outcome {
        case .success:
            clear([key])
        case .failure(let error):
            if let status = CloudTextError.httpStatus(of: error) { record(key, statusCode: status, now: now) }
        }
    }

    /// `request` with each of a provider's `keys` in turn: one refused (HTTP 401, 402 or 403) is backed off for 7 days and
    /// the next is asked at once. Any other failure (offline, 429, 5xx) is the answer.
    ///
    /// Throws the first refusal when every key is refused, or `backedOff` when they all were already. `asksPaused` asks
    /// the backed-off ones after the others instead of not at all: for what the owner taps and waits for.
    /// `onOutcome` hears each request once its backoff is saved.
    public func rotate<Reply>(
        through keys: [CloudAPIKey],
        asksPaused: Bool = false,
        now: Date = Date(),
        onOutcome: ((Result<Void, any Error>) -> Void)? = nil,
        _ request: (CloudAPIKey) async throws -> Reply
    ) async throws -> Reply {
        guard let provider = keys.first?.provider else { throw CloudTextError.missingAPIKey }
        let failures = active(now: now)
        let paused = keys.filter { failures[$0.id] != nil }
        var refusal: (any Error)?
        for key in keys.filter({ failures[$0.id] == nil }) + (asksPaused ? paused : []) {
            do {
                let reply = try await request(key)
                note(key, .success(()), now: now)
                onOutcome?(.success(()))
                return reply
            } catch {
                guard !Task.isCancelled else { throw error }
                note(key, .failure(error), now: now)
                onOutcome?(.failure(error))
                guard CloudCleanupFailure.isRefusal(error) else { throw error }
                refusal = refusal ?? error
            }
        }
        throw refusal ?? CloudTextError.backedOff(provider)
    }
}

/// Which models cloud cleanup may ask. Each provider's own keys are tried in order first (`CloudCleanupFailureStore.rotate`).
/// Automatic then goes on to the next provider with a key while the selected one's are all refused; a model chosen by name
/// is never substituted (Invariant 5).
public enum CloudCleanupFailover {
    /// Automatic's models: `primary`, then the other providers' in this order.
    public static func orderedModels(primary: CloudTextModel) -> [CloudTextModel] {
        [primary] + [.gemini35FlashLite, .gpt62Sol, .sonnet55].filter { $0.provider != primary.provider }
    }

    static func models(primary: CloudTextModel, isAutomatic: Bool) -> [CloudTextModel] {
        isAutomatic ? orderedModels(primary: primary) : [primary]
    }

    /// Ordered cloud models to consider right now: those of providers with a key that isn't in its 7-day backoff.
    public static func candidateModels(
        primary: CloudTextModel,
        isAutomatic: Bool,
        failures: CloudCleanupFailureStore,
        apiKeys: (DictationCloudProvider) -> [CloudAPIKey],
        now: Date = Date()
    ) -> [CloudTextModel] {
        let paused = failures.active(now: now)
        return models(primary: primary, isAutomatic: isAutomatic).filter { model in
            apiKeys(model.provider).contains { paused[$0.id] == nil }
        }
    }

    /// Why each key of every model that may be asked was refused. Empty while one can be asked, or without any.
    public static func refusals(
        primary: CloudTextModel,
        isAutomatic: Bool,
        failures: CloudCleanupFailureStore,
        apiKeys: (DictationCloudProvider) -> [CloudAPIKey],
        now: Date = Date()
    ) -> [CloudCleanupFailure] {
        let keys = models(primary: primary, isAutomatic: isAutomatic).flatMap { apiKeys($0.provider) }
        return CloudCleanupFailure.refusals(of: keys, in: failures.active(now: now))
    }

    /// Why a cleanup got nothing from the cloud: every key's refusal, or what `label` says of the one model it could
    /// still ask. Nil when that isn't the cloud's doing, and in Automatic without any key, which cleans up on the device.
    public static func failure(
        label: String?,
        primary: CloudTextModel,
        isAutomatic: Bool,
        failures: CloudCleanupFailureStore,
        apiKeys: (DictationCloudProvider) -> [CloudAPIKey],
        now: Date = Date()
    ) -> CloudFailure? {
        let refusals = refusals(primary: primary, isAutomatic: isAutomatic, failures: failures, apiKeys: apiKeys, now: now)
        guard refusals.isEmpty else { return CloudFailure(label: label, refusals: refusals) }
        // Refused keys are backed off by now, so the first one left is the one that failed.
        let asked = candidateModels(primary: primary, isAutomatic: isAutomatic, failures: failures, apiKeys: apiKeys, now: now).first
        guard asked != nil || !isAutomatic else { return nil }
        return CloudFailure(label: label, provider: (asked ?? primary).provider)
    }

    /// The cloud model whose TLS connection should be prewarmed, or nil when no cloud model will be called.
    public static func prewarmModel(
        primary: CloudTextModel,
        isAutomatic: Bool,
        failures: CloudCleanupFailureStore,
        apiKeys: (DictationCloudProvider) -> [CloudAPIKey],
        now: Date = Date()
    ) -> CloudTextModel? {
        candidateModels(primary: primary, isAutomatic: isAutomatic, failures: failures, apiKeys: apiKeys, now: now).first
    }

    /// Human-readable fallback label for Settings when `primary` is backed off.
    public static func activeFallbackLabel(
        primary: CloudTextModel,
        isAutomatic: Bool,
        failures: CloudCleanupFailureStore,
        apiKeys: (DictationCloudProvider) -> [CloudAPIKey],
        localFallback: String,
        manualFallback: String = "Rules Only",
        now: Date = Date()
    ) -> String {
        guard isAutomatic else { return manualFallback }
        return candidateModels(primary: primary, isAutomatic: true, failures: failures, apiKeys: apiKeys, now: now)
            .first { $0.provider != primary.provider }?.displayName ?? localFallback
    }
}
