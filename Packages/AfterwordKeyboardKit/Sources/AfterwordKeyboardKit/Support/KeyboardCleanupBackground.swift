import AfterwordCore
import Foundation

/// Read-only background for one keyboard dictation's cleanup, the same whether the keyboard or Afterword's warm session
/// transcribes it: the App Group's recent dictations and project identifiers and, in personal builds, what the hub last
/// said (`HubContextClient`). Nothing here waits for the network.
public struct KeyboardCleanupBackground: Equatable, Sendable {
    /// The field's text on each side of the cursor as the dictation started.
    public var textBefore: String?
    public var textAfter: String?
    public var recentDictations: [String] = []
    public var projectSymbols: [String] = []
    public var domainPhrases: [String] = []
    public var activeWorkContext: String?

    public init() {}

    /// Reads the App Group's files (off the main thread, please).
    public static func load(
        textBefore: String?, textAfter: String?, bridge: KeyboardBridge?, now: Date = Date()
    ) -> KeyboardCleanupBackground {
        var background = KeyboardCleanupBackground()
        background.textBefore = textBefore
        background.textAfter = textAfter
        background.projectSymbols = SharedProjectSymbols.load(bridge: bridge).symbols
        var others: [RecentDictation] = []
        #if !AFTERWORD_DISTRIBUTION
        if let hub = HubContextClient.shared.snapshot(now: now) {
            others = hub.recentDictations
            background.domainPhrases = hub.domainPhrases
            background.activeWorkContext = hub.activeWorkContext
        }
        #endif
        if let bridge {
            background.recentDictations = RecentDictationContextStore(bridge: bridge).recent(with: others, now: now)
        }
        return background
    }

    /// The cleanup request for `text`. iOS doesn't tell a keyboard which app it types into.
    public func request(text: String, style: DictationStyle, vocabulary: DictationVocabulary) -> DictationCleanupRequest {
        DictationCleanupRequest(
            text: text, style: style, appBundleID: nil, vocabulary: vocabulary,
            textBefore: textBefore, textAfter: textAfter,
            recentDictations: recentDictations, projectSymbols: projectSymbols,
            domainPhrases: domainPhrases, activeWorkContext: activeWorkContext
        )
    }
}
