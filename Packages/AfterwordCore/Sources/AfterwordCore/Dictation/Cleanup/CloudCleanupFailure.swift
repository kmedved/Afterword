import Foundation

/// The cloud provider rejected the key or the account (HTTP 401, 402 or 403), so every dictation falls back
/// until the owner switches providers or updates the key. Settings shows it; the next cloud cleanup that works
/// clears it.
public struct CloudCleanupFailure: Codable, Equatable, Sendable {
    public var provider: DictationCloudProvider
    public var statusCode: Int
    public var recordedAt: Date

    public init(provider: DictationCloudProvider, statusCode: Int, recordedAt: Date = Date()) {
        self.provider = provider
        self.statusCode = statusCode
        self.recordedAt = recordedAt
    }

    /// A rejected key (401), no billing or credits left (402), or access refused (403).
    public static func isAuthOrBillingStatus(_ statusCode: Int) -> Bool {
        statusCode == 401 || statusCode == 402 || statusCode == 403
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
}

extension CloudTextError {
    /// The HTTP status a cloud model answered with, when `error` is one.
    public static func httpStatus(of error: any Error) -> Int? {
        if case CloudTextError.httpError(let status, _)? = error as? CloudTextError { return status }
        return nil
    }
}

/// The last auth or billing failure of cloud cleanup, in `defaults` (the App Group's on the iPhone, so the
/// keyboard and the app see the same one). Nil defaults keep nothing.
public struct CloudCleanupFailureStore: @unchecked Sendable {
    public static let defaultKey = "dictation.cloudCleanupFailure.v1"

    private let defaults: UserDefaults?
    private let key: String

    public init(defaults: UserDefaults?, key: String = CloudCleanupFailureStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    /// Keeps a 401, 402 or 403 from `provider`; any other status is ignored and returns nil.
    @discardableResult
    public func record(provider: DictationCloudProvider, statusCode: Int, now: Date = Date()) -> CloudCleanupFailure? {
        guard CloudCleanupFailure.isAuthOrBillingStatus(statusCode), let defaults else { return nil }
        let failure = CloudCleanupFailure(provider: provider, statusCode: statusCode, recordedAt: now)
        guard let data = try? JSONEncoder().encode(failure) else { return nil }
        defaults.set(data, forKey: key)
        return failure
    }

    /// Forgets the failure: any (nil), or only `provider`'s.
    public func clear(for provider: DictationCloudProvider? = nil) {
        guard let defaults else { return }
        if let provider, current()?.provider != provider { return }
        defaults.removeObject(forKey: key)
    }

    /// The failure kept: any (nil), or only `provider`'s.
    public func current(for provider: DictationCloudProvider? = nil) -> CloudCleanupFailure? {
        guard let data = defaults?.data(forKey: key),
              let failure = try? JSONDecoder().decode(CloudCleanupFailure.self, from: data) else { return nil }
        if let provider, failure.provider != provider { return nil }
        return failure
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
