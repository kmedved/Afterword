import Foundation

/// What an optional cleanup stage (Foundation Models, MLX, opt-in cloud) sees.
public struct DictationCleanupRequest: Sendable, Equatable {
    public var text: String
    public var style: DictationStyle
    public var appBundleID: String?
    public var vocabulary: DictationVocabulary
    /// Non-empty when Select-to-Rewrite Edit Mode is active (never populated from secure fields).
    public var selectedText: String?
    public var textBefore: String?
    public var textAfter: String?
    public var customMode: DictationCustomMode?
    public var isSecureTarget: Bool
    // Read-only background, so a model can tell what a misheard name or term was meant to be. A model gets it only
    // when `sendSurroundingContext` is on, and never for a secure field.
    /// The app being dictated into, and its window ("T3 Code", "Shot Clock Research").
    public var appName: String?
    public var windowTitle: String?
    /// The last few minutes' finished dictations, newest last (`RecentDictationContextStore`).
    public var recentDictations: [String]
    /// Identifiers scanned from the Macs' pinned project folders.
    public var projectSymbols: [String]
    /// Recurring phrases of the speaker's field ("shot clock"), from the hub.
    public var domainPhrases: [String]
    /// What the speaker is working on, from the hub ("Active T3 threads: nba_darko — Shot Clock Research").
    public var activeWorkContext: String?
    #if !AFTERWORD_DISTRIBUTION
    /// The newest messages of the T3 Code thread the speaker last wrote in, from the hub.
    public var activeThreadSnippet: String?
    /// Text on screen around a field that holds little itself (`WindowTextContextCollector`).
    public var windowContext: String?
    /// What the speaker copied in the last few minutes (`ClipboardRecencyTracker`).
    public var clipboardContext: String?
    /// The speaker's own vocabulary as the hub learned it from their dictations, without the terms they ignored.
    public var autoDomainTerms: [String] = []
    #endif

    public init(
        text: String,
        style: DictationStyle,
        appBundleID: String?,
        vocabulary: DictationVocabulary,
        selectedText: String? = nil,
        textBefore: String? = nil,
        textAfter: String? = nil,
        customMode: DictationCustomMode? = nil,
        isSecureTarget: Bool = false,
        appName: String? = nil,
        windowTitle: String? = nil,
        recentDictations: [String] = [],
        projectSymbols: [String] = [],
        domainPhrases: [String] = [],
        activeWorkContext: String? = nil
    ) {
        self.text = text
        self.style = style
        self.appBundleID = appBundleID
        self.vocabulary = vocabulary
        self.selectedText = selectedText
        self.textBefore = textBefore
        self.textAfter = textAfter
        self.customMode = customMode
        self.isSecureTarget = isSecureTarget
        self.appName = appName
        self.windowTitle = windowTitle
        self.recentDictations = recentDictations
        self.projectSymbols = projectSymbols
        self.domainPhrases = domainPhrases
        self.activeWorkContext = activeWorkContext
    }
}

/// The async cleanup slot between the formatter and insertion.
public protocol DictationCleanupStage: Sendable {
    func cleanup(_ request: DictationCleanupRequest) async throws -> String
}

/// How the cleanup slot went.
public enum DictationCleanupOutcome: String, Codable, Equatable, Sendable {
    /// No cleanup stage configured, or this dictation doesn't need one.
    case skipped
    case applied
    /// It missed the deadline; the formatter's text was used.
    case timedOut
    /// It threw (offline, refusal, …); the formatter's text was used.
    case failed
    /// The chosen on-device model can't run on this iPhone; the formatter's text was used.
    case unavailable
}

public struct DictationCleanupResult: Sendable {
    /// What goes in: the formatter's text unless the cleanup applied.
    public var text: String
    public var outcome: DictationCleanupOutcome
    public var milliseconds = 0
    /// Why it didn't apply ("deadline", "http_401", "over_trimmed"), or didn't in every sentence (then `outcome` is
    /// `applied`), for logs and training records; never any dictated text.
    public var reason: String?
    /// What the stage threw.
    public var error: (any Error)?
    /// Whether the on-device model had yet to answer in this process, for the keyboard's log.
    public var wasCold: Bool?
    #if !AFTERWORD_DISTRIBUTION
    /// What the model wrote and a guard turned down, whole or in some sentences, for Training Capture: only it says
    /// whether the guard stopped a mistake or a good repair.
    public var rejectedText: String?
    #endif
}

/// One dictation's cleanup, the same on the Mac, in the keyboard and in the iPhone's warm session: which ones skip
/// it, the deadline, the guard, then the dictionary's spellings and the style put back. Anything that goes wrong
/// keeps the formatter's text.
public struct DictationCleanup: Sendable {
    public var request: DictationCleanupRequest
    public var options: DictationFormatter.Options
    public var projectSymbols: [String]
    public var isSearchOrURLField: Bool
    /// Off (tests), a short acknowledgement isn't skipped and `DictationCleanupGuard` isn't asked.
    public var appliesGuards: Bool
    public var isCommonWord: (@Sendable (String) -> Bool)?

    /// `request.text` is the formatter's text.
    public init(
        _ request: DictationCleanupRequest,
        options: DictationFormatter.Options = .standard,
        projectSymbols: [String] = [],
        isSearchOrURLField: Bool = false,
        appliesGuards: Bool = true,
        isCommonWord: (@Sendable (String) -> Bool)? = nil
    ) {
        self.request = request
        self.options = options
        self.projectSymbols = projectSymbols
        self.isSearchOrURLField = isSearchOrURLField
        self.appliesGuards = appliesGuards
        self.isCommonWord = isCommonWord
    }

    /// The formatter's text, and why it stays.
    public func keepingText(
        _ outcome: DictationCleanupOutcome, _ reason: String?, milliseconds: Int = 0, wasCold: Bool? = nil
    ) -> DictationCleanupResult {
        DictationCleanupResult(text: request.text, outcome: outcome, milliseconds: milliseconds, reason: reason, wasCold: wasCold)
    }

    /// The formatter's text in place of `reply`, which a guard turned down.
    private func rejecting(_ reply: String, _ verdict: DictationCleanupGuard.Verdict, milliseconds: Int) -> DictationCleanupResult {
        var result = keepingText(.failed, verdict.reason ?? "rejected", milliseconds: milliseconds)
        #if !AFTERWORD_DISTRIBUTION
        result.rejectedText = reply
        #endif
        return result
    }

    /// The result when no model should see this text (`DictationCleanupSkipPolicy`), else nil. `run` asks too; ask
    /// first where a memory or model check would otherwise answer.
    public var skipped: DictationCleanupResult? {
        let isRewrite = request.selectedText != nil
        let skips = appliesGuards
            ? DictationCleanupSkipPolicy.shouldSkipLLM(
                text: request.text,
                style: request.style,
                isSecure: request.isSecureTarget,
                isSearchOrURLField: isSearchOrURLField,
                hasSelectionForEdit: isRewrite
            )
            : request.style == .verbatim && !isRewrite
        guard skips || request.text.allSatisfy(\.isWhitespace) else { return nil }
        let reason = isSearchOrURLField ? "search_or_url_field" : request.style == .verbatim ? "verbatim" : "short_clean"
        return keepingText(.skipped, reason)
    }

    /// Runs `stage`. One that overruns `deadline` is cancelled and never awaited, so a stage that ignores
    /// cancellation can't hold up the text.
    public func run(_ stage: any DictationCleanupStage, deadline: Duration) async -> DictationCleanupResult {
        if let skipped { return skipped }
        let start = ContinuousClock.now
        let race = await DictationCleanupDeadlineGate.race(deadline: deadline) { [request] in try await stage.cleanup(request) }
        let milliseconds = start.duration(to: .now).milliseconds
        switch race {
        case .value(.success(let reply)):
            return checked(reply, milliseconds: milliseconds)
        case .value(.failure(let error)):
            var result = keepingText(.failed, CloudTextError.label(for: error), milliseconds: milliseconds)
            result.error = error
            return result
        case .deadline:
            return keepingText(.timedOut, "deadline", milliseconds: milliseconds)
        case .hidden:
            return keepingText(.skipped, "hidden", milliseconds: milliseconds)
        }
    }

    /// `reply` with the dictionary's spellings and the style restored, or the formatter's text when the guard
    /// rejects it: of a longer dictation, only the sentences it got wrong. A Select-to-Rewrite strips accidental
    /// meta-preambles/fences and validates Edit Mode safety guardrails without forcing dictation style/dictionary overrides.
    public func checked(_ reply: String, milliseconds: Int) -> DictationCleanupResult {
        if let selected = request.selectedText {
            let sanitized = DictationEditMode.sanitize(reply, selectedText: selected, instruction: request.text)
            guard !sanitized.isEmpty else { return keepingText(.failed, "empty", milliseconds: milliseconds) }
            if appliesGuards {
                let verdict = DictationEditMode.validate(
                    selectedText: selected,
                    instruction: request.text,
                    candidate: sanitized
                )
                guard verdict.accepted else { return rejecting(sanitized, verdict, milliseconds: milliseconds) }
            }
            return DictationCleanupResult(text: sanitized, outcome: .applied, milliseconds: milliseconds)
        }
        var reply = Self.withoutWrappers(reply)
        guard !reply.isEmpty else { return keepingText(.failed, "empty", milliseconds: milliseconds) }
        var result = DictationCleanupResult(text: reply, outcome: .applied, milliseconds: milliseconds)
        if appliesGuards {
            var topicPhrases = request.domainPhrases + request.projectSymbols
            #if !AFTERWORD_DISTRIBUTION
            topicPhrases += request.autoDomainTerms
            #endif
            let verdict = DictationCleanupGuard.accepts(
                original: request.text,
                candidate: reply,
                style: request.style,
                glossaryTerms: request.vocabulary.cleanedTerms,
                topicPhrases: topicPhrases,
                isCommonWord: isCommonWord
            )
            if !verdict.accepted {
                guard let recovered = DictationCleanupGuard.recover(
                    original: request.text,
                    candidate: reply,
                    refusedFor: verdict.reason,
                    style: request.style,
                    glossaryTerms: request.vocabulary.cleanedTerms,
                    topicPhrases: topicPhrases,
                    isCommonWord: isCommonWord
                ) else { return rejecting(reply, verdict, milliseconds: milliseconds) }
                result.reason = verdict.reason
                #if !AFTERWORD_DISTRIBUTION
                result.rejectedText = reply
                #endif
                reply = recovered
            }
        }
        // A model may re-case or "correct" dictionary words, or put a full stop back on a casual text.
        let spelled = request.vocabulary.restoringSpellings(
            in: reply, options: options, projectSymbols: projectSymbols, isCommonWord: isCommonWord
        )
        let styled = DictationFormatter.enforcePostCleanupStyle(
            spelled, original: request.text, style: request.style, options: options
        )
        result.text = styled.isEmpty ? request.text : styled
        return result
    }

    /// `reply` without the code fence or the prompt's own tags a model sometimes wraps it in.
    static func withoutWrappers(_ reply: String) -> String {
        var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if text.hasPrefix("```"), text.hasSuffix("```"), lines.count >= 3 {
            text = lines.dropFirst().dropLast().joined(separator: "\n")
        }
        for tag in ["<transcript>", "</transcript>", "<rewritten>", "</rewritten>"] {
            text = text.replacingOccurrences(of: tag, with: "")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
