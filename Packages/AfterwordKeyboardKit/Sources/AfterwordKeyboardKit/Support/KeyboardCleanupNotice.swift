import AfterwordCore
import Foundation

/// The strip's notice when a dictation went in without the cloud cleanup it should have had because no key is left to ask:
/// the last one was refused just now, or they are all still paused. It says why, what became of the text, and what to do.
public enum KeyboardCleanupNotice {
    /// Longer than this, a line is cut short on an unfolded Duo, whose strip has half the keyboard.
    private static let lineLimit = 44

    /// Nil when nothing needs saying: a cloud model cleaned it up (whichever one), no cloud cleanup was due, or the
    /// problem passes by itself (offline, a slow network, no key saved, a backup key to ask next time).
    ///
    /// `engine`: what the text was cleaned up with, `status` how that went, `failure` why it wasn't the cloud, and
    /// `httpStatus` what a provider answered this time: a refusal just now always shows, a pause every ten minutes.
    public static func notice(
        engine: String?,
        status: String?,
        failure: CloudFailure?,
        httpStatus: Int?,
        defaults: UserDefaults?,
        now: Date = Date()
    ) -> KeyboardFallbackNotice? {
        let applied = status == DictationCleanupOutcome.applied.rawValue
        if applied, engine.flatMap(CloudTextModel.init(rawValue:)) != nil { return nil }
        guard let failure, failure.isAccountProblem else { return nil }
        let isFresh = httpStatus.map(CloudCleanupFailure.isAuthOrBillingStatus) == true
        guard CloudCleanupFailureStore(defaults: defaults).isNoticeDue(isFresh: isFresh, now: now) else { return nil }
        let result = !applied ? "Not cleaned up" : engine == "fast-local" ? "Used Fast Local" : "Done on device"
        guard let breakdown = failure.breakdown else {
            return KeyboardFallbackNotice(title: failure.headline, detail: joined(result, failure.cleanupFix))
        }
        // The keys failed for different reasons: those take the second line, with whose they were if there's room.
        let why = breakdown.count <= lineLimit ? breakdown : failure.reasons
        return KeyboardFallbackNotice(title: "\(failure.headline) · \(result)", detail: joined(why, "Fix one"))
    }

    /// Why an edit's rewrite got nothing from the cloud, and that nothing changed. Nil leaves the caller's own words.
    public static func editFailed(_ failure: CloudFailure?) -> String? {
        guard let failure else { return nil }
        let whole = "\(failure.headline). Not edited"
        return whole.count <= lineLimit ? whole : "\(failure.shortHeadline). Not edited"
    }

    private static func joined(_ first: String, _ fix: String?) -> String {
        let both = [first, fix].compactMap(\.self).joined(separator: " · ")
        return both.count <= lineLimit ? both : first
    }
}
