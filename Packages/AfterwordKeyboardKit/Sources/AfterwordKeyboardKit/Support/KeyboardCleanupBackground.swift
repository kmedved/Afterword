import AfterwordCore
import Foundation

/// Read-only background for one keyboard dictation's cleanup, the same whether the keyboard or Afterword's warm session
/// transcribes it: the App Group's recent dictations and project identifiers and, in personal builds, what the hub last
/// said (`HubContextClient`). Nothing here waits for the network.
public struct KeyboardCleanupBackground: Equatable, Sendable {
    /// The field's text on each side of the cursor as the dictation started.
    public var textBefore: String?
    public var textAfter: String?
    /// Non-empty when Select-to-Rewrite Edit Mode is active on selected text.
    public var selectedText: String?
    public var recentDictations: [String] = []
    public var projectSymbols: [String] = []
    public var domainPhrases: [String] = []
    public var activeWorkContext: String?
    #if !AFTERWORD_DISTRIBUTION
    public var activeThreadSnippet: String?
    public var autoDomainTerms: [String] = []
    public var ignoredTerms: [String] = []
    #endif

    public init() {}

    /// Reads the App Group's files (off the main thread, please). A private dictation gets none of it.
    public static func load(
        textBefore: String?, textAfter: String?, isPrivate: Bool = false, bridge: KeyboardBridge?, now: Date = Date()
    ) -> KeyboardCleanupBackground {
        var background = KeyboardCleanupBackground()
        guard !isPrivate else { return background }
        background.textBefore = textBefore
        background.textAfter = textAfter
        background.projectSymbols = SharedProjectSymbols.load(bridge: bridge).symbols
        var others: [RecentDictation] = []
        #if !AFTERWORD_DISTRIBUTION
        background.ignoredTerms = AutoDomainTermBlocklist.shared.terms
        if let hub = HubContextClient.shared.snapshot(now: now)?.ignoring(background.ignoredTerms) {
            others = hub.recentDictations
            background.domainPhrases = hub.domainPhrases
            background.activeWorkContext = hub.activeWorkContext
            background.activeThreadSnippet = hub.activeT3Snippet
            background.autoDomainTerms = hub.autoDomainTerms
        }
        #endif
        if let bridge {
            background.recentDictations = RecentDictationContextStore(bridge: bridge).recent(with: others, now: now)
        }
        return background
    }

    /// The cleanup request for `text`. iOS doesn't tell a keyboard which app it types into.
    public func request(text: String, style: DictationStyle, vocabulary: DictationVocabulary) -> DictationCleanupRequest {
        var request = DictationCleanupRequest(
            text: text, style: style, appBundleID: nil, vocabulary: vocabulary,
            selectedText: selectedText, textBefore: textBefore, textAfter: textAfter,
            recentDictations: recentDictations, projectSymbols: projectSymbols,
            domainPhrases: domainPhrases, activeWorkContext: activeWorkContext
        )
        #if !AFTERWORD_DISTRIBUTION
        request.activeThreadSnippet = activeThreadSnippet
        request.autoDomainTerms = autoDomainTerms
        #endif
        return request
    }

    #if !AFTERWORD_DISTRIBUTION
    /// How long a dictation waits for a hub that already has its audio.
    public static func hubDeadline(audioSeconds: Double, preferences: KeyboardPreferences) -> Duration {
        cleansUpInCloud(preferences) ? HubTranscriptionClient.phonePipelinedDeadline(audioSeconds: audioSeconds)
            : HubTranscriptionClient.phoneDeadline(audioSeconds: audioSeconds)
    }

    /// What the hub is asked for: with a cloud model chosen, to clean the text up too, as this iPhone would
    /// (`request`). It adds its own domain phrases and work context.
    public func hubMetadata(
        style: DictationStyle, preferences: KeyboardPreferences, isSearchOrURLField: Bool = false, deadline: Duration
    ) -> HubFinishMetadata {
        guard selectedText == nil, Self.cleansUpInCloud(preferences) else { return HubFinishMetadata() }
        var request = HubCleanupRequest()
        request.wantsCleanup = true
        request.style = style
        request.options = preferences.formatting
        request.vocabulary = preferences.vocabulary
        request.textBefore = textBefore
        request.textAfter = textAfter
        request.isSearchOrURLField = isSearchOrURLField
        request.projectSymbols = projectSymbols
        request.recentDictations = recentDictations
        request.ignoredTerms = ignoredTerms
        request.cleanupTier = preferences.effectiveHostCleanupTier
        request.cloudModel = preferences.hostCloudModel
        request.useCloudInAutomatic = preferences.hostUsesCloudInAutomatic
        request.sendSurroundingContext = preferences.hostSendsSurroundingContext
        request.cleanupTimeoutMs = HubTranscriptionClient.pipelinedCleanupTimeoutMs(within: deadline)
        return HubFinishMetadata(cleanup: request)
    }

    private static func cleansUpInCloud(_ preferences: KeyboardPreferences) -> Bool {
        HubCleanupRequest.usesCloud(
            tier: preferences.effectiveHostCleanupTier, useCloudInAutomatic: preferences.hostUsesCloudInAutomatic
        )
    }
    #endif
}
