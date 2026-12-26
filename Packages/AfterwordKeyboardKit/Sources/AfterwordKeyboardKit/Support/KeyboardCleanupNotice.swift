import AfterwordCore
import Foundation

/// The strip's notice when a dictation went in without the cloud cleanup it should have had because no key is left to ask:
/// the last one was refused just now, or they are all still paused.
public enum KeyboardCleanupNotice {
    /// A pause lasts a week, so its notice comes back this often at most. A fresh refusal always shows.
    public static let pausedInterval: TimeInterval = 10 * 60
    static let shownKey = "dictation.cloudCleanupPausedNotice.v1"

    /// Nil when nothing needs saying: a cloud model cleaned it up (whichever one), no cloud cleanup was due, or the
    /// problem passes by itself (offline, a slow network, no key saved, a backup key to ask next time).
    ///
    /// `engine`: what the text was cleaned up with, `status` how that went, `provider` and `httpStatus` the cloud
    /// provider that refused; `isPaused`: every key that could be asked is backed off.
    public static func notice(
        engine: String?,
        status: String?,
        provider: DictationCloudProvider?,
        httpStatus: Int?,
        isPaused: Bool,
        defaults: UserDefaults?,
        now: Date = Date()
    ) -> KeyboardFallbackNotice? {
        let applied = status == DictationCleanupOutcome.applied.rawValue
        if applied, engine.flatMap(CloudTextModel.init(rawValue:)) != nil { return nil }
        guard isPaused else { return nil }
        if let httpStatus, CloudCleanupFailure.isAuthOrBillingStatus(httpStatus) {
            let name = provider?.companyName ?? "The provider"
            let why = switch httpStatus {
            case 401: "\(name) refused the API key"
            case 402: "\(name) out of credit"
            default: "\(name) refused access"
            }
            return KeyboardFallbackNotice(title: "Cloud cleanup unavailable", detail: "\(why) (HTTP \(httpStatus)) · Check Settings")
        }
        let shown = Date(timeIntervalSince1970: defaults?.double(forKey: shownKey) ?? 0)
        // A clock set back doesn't silence it.
        guard !(0..<pausedInterval).contains(now.timeIntervalSince(shown)) else { return nil }
        defaults?.set(now.timeIntervalSince1970, forKey: shownKey)
        return KeyboardFallbackNotice(
            title: applied && engine == "fast-local" ? "Using Fast Local" : "Text not cleaned up",
            detail: "Cloud cleanup paused · Check Settings"
        )
    }
}
