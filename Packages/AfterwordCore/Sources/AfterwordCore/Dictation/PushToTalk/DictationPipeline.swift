import Foundation
import Synchronization

// CONTRACT (v2.1 Mac push-to-talk). Owner: Core agent. Public API is frozen; bodies are stubs to implement.

/// Per-app dictation behavior. Code- and prompt-aware behavior lives here as options, never as
/// new `DictationStyle` cases (the iPhone keyboard persists and cycles those).
public struct DictationAppProfile: Codable, Equatable, Sendable {
    /// nil: the preferences' default style.
    public var style: DictationStyle?
    /// nil: inherit global cleanup tier (or Automatic autorouting).
    public var cleanupTier: DictationCleanupTier?
    /// nil: the formatter's default (end lines with a period).
    public var endsWithPeriod: Bool?
    /// Newlines become spaces (terminals: a pasted newline could run a command).
    public var flattensNewlines: Bool
    /// nil: inherit default (false). True turns on spoken code symbols and casing commands.
    public var codeSymbols: Bool?
    /// nil: inherit default (false). True keeps all-lowercase dictionary terms lowercase even at sentence start.
    public var preserveLowercaseTerms: Bool?

    public init(
        style: DictationStyle? = nil,
        cleanupTier: DictationCleanupTier? = nil,
        endsWithPeriod: Bool? = nil,
        flattensNewlines: Bool = false,
        codeSymbols: Bool? = nil,
        preserveLowercaseTerms: Bool? = nil
    ) {
        self.style = style
        self.cleanupTier = cleanupTier
        self.endsWithPeriod = endsWithPeriod
        self.flattensNewlines = flattensNewlines
        self.codeSymbols = codeSymbols
        self.preserveLowercaseTerms = preserveLowercaseTerms
    }

    private enum CodingKeys: String, CodingKey {
        case style
        case cleanupTier
        case endsWithPeriod
        case flattensNewlines
        case codeSymbols
        case preserveLowercaseTerms
    }

    /// Tolerant: a missing or mistyped key keeps its default and an unknown style/tier is nil.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawStyle = (try? container.decodeIfPresent(String.self, forKey: .style)) ?? nil
        style = rawStyle.flatMap(DictationStyle.init(rawValue:))
        let rawTier = (try? container.decodeIfPresent(String.self, forKey: .cleanupTier)) ?? nil
        cleanupTier = rawTier.flatMap(DictationCleanupTier.init(rawValue:))
        endsWithPeriod = (try? container.decodeIfPresent(Bool.self, forKey: .endsWithPeriod)) ?? nil
        flattensNewlines = ((try? container.decodeIfPresent(Bool.self, forKey: .flattensNewlines)) ?? nil) ?? false
        codeSymbols = (try? container.decodeIfPresent(Bool.self, forKey: .codeSymbols)) ?? nil
        preserveLowercaseTerms = (try? container.decodeIfPresent(Bool.self, forKey: .preserveLowercaseTerms)) ?? nil
    }

    public static let chat = DictationAppProfile(style: .casual)
    public static let mail = DictationAppProfile(style: .polished)
    /// AI prompt boxes and IDEs: clean text, no forced trailing period, spoken code symbols, keep-lowercase terms.
    public static let prompt = DictationAppProfile(
        style: .clean,
        endsWithPeriod: false,
        codeSymbols: true,
        preserveLowercaseTerms: true
    )
    /// Terminals running TUI agents or shells: a prompt, on one line.
    public static let terminal = DictationAppProfile(
        style: .clean,
        endsWithPeriod: false,
        flattensNewlines: true,
        codeSymbols: true,
        preserveLowercaseTerms: true
    )
}

/// Per-app profiles keyed by bundle ID.
public struct DictationAppProfiles: Codable, Equatable, Sendable {
    /// User overrides; win over `builtInDefaults`.
    public var overrides: [String: DictationAppProfile]

    public init(overrides: [String: DictationAppProfile] = [:]) {
        self.overrides = overrides
    }

    private enum CodingKeys: String, CodingKey {
        case overrides
    }

    /// Tolerant: an override that can't be read is dropped, never the whole set.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lossy = (try? container.decodeIfPresent([String: LossyProfile].self, forKey: .overrides)) ?? nil
        overrides = (lossy ?? [:]).compactMapValues(\.profile)
    }

    private struct LossyProfile: Decodable {
        let profile: DictationAppProfile?

        init(from decoder: Decoder) throws {
            profile = try? DictationAppProfile(from: decoder)
        }
    }

    /// Hard-coded defaults. Apps not listed use the preferences' default style and options.
    public static let builtInDefaults: [String: DictationAppProfile] = [
        // AI prompt boxes & IDEs
        "com.t3tools.t3code": .prompt,
        "local.t3tabs.desktop": .prompt,
        "com.anthropic.claudefordesktop": .prompt,
        "com.openai.codex": .prompt,
        "com.apple.dt.Xcode": .prompt,
        "com.microsoft.VSCode": .prompt,
        "com.todesktop.230313mzl4w4u92": .prompt,
        "dev.zed.Zed": .prompt,
        // Terminals
        "com.apple.Terminal": .terminal,
        "com.googlecode.iterm2": .terminal,
        "com.mitchellh.ghostty": .terminal,
        "dev.warp.Warp-Stable": .terminal,
        // Chat
        "com.apple.MobileSMS": .chat,
        "com.tinyspeck.slackmacgap": .chat,
        "com.hnc.Discord": .chat,
        "net.whatsapp.WhatsApp": .chat,
        "ru.keepcoder.Telegram": .chat,
        // Mail
        "com.apple.mail": .mail,
        "com.microsoft.Outlook": .mail,
        "com.readdle.SparkDesktop": .mail,
        "com.superhuman.Superhuman": .mail,
        "com.mimestream.Mimestream": .mail,
    ]

    /// Known remote-desktop viewer apps whose remote window content is opaque (could be T3 Code
    /// or a terminal on another Mac). `Automatic` cleanup ALWAYS stays `.rulesOnly` in these apps.
    public static let remoteViewerBundleIDs: Set<String> = [
        "com.kmedved.darko-display.viewer",
        "com.apple.ScreenSharing",
        "com.microsoft.rdc.macos",
        "com.realvnc.vncviewer",
    ]

    /// Returns true if the target is a known remote-desktop viewer (including browser-hosted
    /// Chrome Remote Desktop tabs).
    public static func isRemoteViewer(bundleID: String?, windowTitle: String? = nil) -> Bool {
        guard let bundleID else { return false }
        if remoteViewerBundleIDs.contains(bundleID) { return true }
        if (bundleID == "com.google.Chrome" || bundleID.hasPrefix("com.google.Chrome.") || bundleID == "com.apple.Safari"),
           let title = windowTitle,
           title.localizedCaseInsensitiveContains("Remote Desktop") {
            return true
        }
        return false
    }

    /// Explicit allowlist of chat, mail, and notes/writing apps that receive on-device Apple
    /// Foundation Models cleanup under `DictationCleanupTier.automatic`. Everything else (coding
    /// apps, terminals, unknown IDEs, browsers, and remote viewers) stays on instant `.rulesOnly`.
    public static let automaticAIAllowlist: Set<String> = [
        // Chat
        "com.apple.MobileSMS",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "net.whatsapp.WhatsApp",
        "ru.keepcoder.Telegram",
        // Mail
        "com.apple.mail",
        "com.microsoft.Outlook",
        "com.readdle.SparkDesktop",
        "com.superhuman.Superhuman",
        "com.mimestream.Mimestream",
        // Notes & writing
        "com.apple.Notes",
        "com.apple.TextEdit",
        "com.apple.iWork.Pages",
        "net.shinyfrog.bear",
        "md.obsidian",
    ]

    /// The override, else the built-in default, else nil.
    public func profile(forBundleID bundleID: String?) -> DictationAppProfile? {
        guard let bundleID else { return nil }
        return overrides[bundleID] ?? Self.builtInDefaults[bundleID]
    }
}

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

    public init(
        text: String,
        style: DictationStyle,
        appBundleID: String?,
        vocabulary: DictationVocabulary,
        selectedText: String? = nil,
        textBefore: String? = nil,
        textAfter: String? = nil,
        customMode: DictationCustomMode? = nil,
        isSecureTarget: Bool = false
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
    }
}

/// The async cleanup slot between the formatter and insertion. A no-op in v2.1.
public protocol DictationCleanupStage: Sendable {
    /// Short display name for the HUD ("On-device", "Claude").
    var displayName: String { get }
    func cleanup(_ request: DictationCleanupRequest) async throws -> String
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

    public var displayName: String { cloud.displayName }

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
        switch error as? AnthropicCleanupError {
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

/// How the cleanup slot went.
public enum DictationCleanupOutcome: String, Codable, Equatable, Sendable {
    /// No cleanup stage configured.
    case skipped
    case applied
    /// It missed the deadline; the formatter's text was used.
    case timedOut
    /// It threw (offline, refusal, …); the formatter's text was used.
    case failed
}

/// Raw transcript in, text to insert out, in a fixed stage order:
/// raw → profile (per-app style + options) → `DictationFormatter.format` → cleanup slot
/// (deadline, falls back to its input) → newline flattening (profile) →
/// `DictationFormatter.insertionText(before:after:)`. Never adds a trailing newline or Return.
public enum DictationPipeline {
    public struct Input: Sendable {
        public var rawText: String
        public var appBundleID: String?
        /// Text just before / after the cursor in the target, when readable (never from secure fields).
        public var textBefore: String?
        public var textAfter: String?
        /// Currently selected text in the target (for Select-to-Rewrite Edit Mode; never from secure fields).
        public var selectedText: String?
        public var isSecureTarget: Bool
        public var preferences: MacDictationPreferences
        /// Multi-part identifiers scanned from pinned project folders (separate budget from `vocabulary.maxHints`).
        public var projectSymbols: [String]
        /// Optional dictionary word checker for mid-sentence continuation lowercasing.
        public var isWord: (@Sendable (String) -> Bool)?
        /// When true (production LLM callers and benchmarks), applies `DictationCleanupSkipPolicy`
        /// before calling the stage and `DictationCleanupGuard` before accepting its output.
        public var applyCleanupGuards: Bool

        public init(
            rawText: String,
            appBundleID: String?,
            textBefore: String?,
            textAfter: String?,
            selectedText: String? = nil,
            isSecureTarget: Bool = false,
            preferences: MacDictationPreferences,
            projectSymbols: [String] = [],
            isWord: (@Sendable (String) -> Bool)? = nil,
            applyCleanupGuards: Bool = false
        ) {
            self.rawText = rawText
            self.appBundleID = appBundleID
            self.textBefore = textBefore
            self.textAfter = textAfter
            self.selectedText = selectedText
            self.isSecureTarget = isSecureTarget
            self.preferences = preferences
            self.projectSymbols = projectSymbols
            self.isWord = isWord
            self.applyCleanupGuards = applyCleanupGuards
        }
    }

    public struct Output: Sendable, Equatable {
        public var style: DictationStyle
        /// After the formatter (before cleanup).
        public var formattedText: String
        /// After cleanup (equals `formattedText` unless cleanup applied).
        public var cleanedText: String
        /// Joined to the surrounding text; what gets inserted. Empty means nothing to insert.
        public var insertionText: String
        public var cleanup: DictationCleanupOutcome
        public var formatMs: Int
        public var cleanupMs: Int

        public init(
            style: DictationStyle,
            formattedText: String,
            cleanedText: String,
            insertionText: String,
            cleanup: DictationCleanupOutcome,
            formatMs: Int,
            cleanupMs: Int
        ) {
            self.style = style
            self.formattedText = formattedText
            self.cleanedText = cleanedText
            self.insertionText = insertionText
            self.cleanup = cleanup
            self.formatMs = formatMs
            self.cleanupMs = cleanupMs
        }
    }

    /// Runs every stage. `cleanup` nil skips the slot. A cleanup stage that throws or misses
    /// `cleanupDeadline` falls back to the formatter's text; nothing is ever lost or blocked.
    ///
    /// Details:
    /// - Blank formatter output skips the cleanup slot (`skipped`) and inserts nothing.
    /// - Cleanup output is trimmed; blank output counts as `failed`. A stage that misses the
    ///   deadline is cancelled and never awaited, so a stage that ignores cancellation can't
    ///   block insertion. Cancelling the caller's task counts as `failed`. Verbatim style skips
    ///   cleanup completely unless Select-to-Rewrite Edit Mode is active on selected text.
    /// - Select-to-Rewrite Edit Mode runs only when `editModeEnabled`, the target isn't secure, and
    ///   the target's profile doesn't flatten newlines (never in a terminal).
    /// - Applied cleanup output (outside Edit Mode) gets the personal dictionary's spellings and
    ///   sound-alike spellings restored again, so an LLM can't undo them.
    /// - Flattening turns every whitespace run that holds a line break into one space and
    ///   keeps list markers ("1. a 2. b", "- a - b"), which still read as a list on one line.
    /// - Trailing whitespace and line breaks are dropped before the join, so the inserted text
    ///   never ends with a newline.
    public static func process(
        _ input: Input,
        cleanup: (any DictationCleanupStage)? = nil,
        cleanupDeadline: Duration = .milliseconds(1_500)
    ) async -> Output {
        let clock = ContinuousClock()
        let preferences = input.preferences
        let resolved = preferences.resolvedProfile(forBundleID: input.appBundleID)
        let style = resolved.style

        let formatStart = clock.now
        let formatted = DictationFormatter.format(
            input.rawText,
            style: style,
            vocabulary: preferences.vocabulary,
            options: resolved.options,
            projectSymbols: input.projectSymbols,
            isCommonWord: input.isWord
        )
        let formatMs = milliseconds(formatStart.duration(to: clock.now))

        var cleaned = formatted
        var outcome = DictationCleanupOutcome.skipped
        var cleanupMs = 0
        let activeCustomMode = preferences.activeCustomMode
        // Select-to-Rewrite needs the user's opt-in, a non-secure field, and a target that isn't a
        // terminal (`flattensNewlines`): highlighted scrollback must never become an LLM rewrite.
        let effectiveSelectedText: String? = {
            guard preferences.editModeApplies(forBundleID: input.appBundleID, isSecureTarget: input.isSecureTarget),
                  let trimmed = input.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return nil }
            return trimmed
        }()
        // Verbatim style must never be altered by an LLM cleanup stage (Select-to-Rewrite Edit Mode
        // still runs when the user explicitly selected text to transform). Production callers also
        // apply `DictationCleanupSkipPolicy` so trivial 1-2 word replies skip LLM latency cleanly.
        let skippedByPolicy = input.applyCleanupGuards
            && DictationCleanupSkipPolicy.shouldSkipLLM(
                text: formatted,
                style: style,
                isSecure: input.isSecureTarget,
                hasSelectionForEdit: effectiveSelectedText != nil
            )
        let shouldRunCleanup = !isBlank(formatted)
            && !skippedByPolicy
            && (style != .verbatim || effectiveSelectedText != nil)
        if let cleanup, shouldRunCleanup {
            let request = DictationCleanupRequest(
                text: formatted,
                style: style,
                appBundleID: input.appBundleID,
                vocabulary: preferences.vocabulary,
                selectedText: effectiveSelectedText,
                textBefore: input.isSecureTarget ? nil : input.textBefore,
                textAfter: input.isSecureTarget ? nil : input.textAfter,
                customMode: activeCustomMode,
                isSecureTarget: input.isSecureTarget
            )
            let cleanupStart = clock.now
            let race = await runCleanup(cleanup, request: request, deadline: cleanupDeadline)
            cleanupMs = milliseconds(cleanupStart.duration(to: clock.now))
            switch race {
            case let .finished(.success(text)):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    outcome = .failed
                } else if effectiveSelectedText == nil, style != .verbatim {
                    if input.applyCleanupGuards,
                       !DictationCleanupGuard.accepts(
                           original: formatted,
                           candidate: trimmed,
                           style: style,
                           glossaryTerms: preferences.vocabulary.cleanedTerms,
                           isCommonWord: input.isWord
                       ).accepted {
                        outcome = .failed
                    } else {
                        // An LLM may re-case or "correct" dictionary words, or tack a final period
                        // onto a `.casual` / `endsWithPeriod == false` utterance; restore both.
                        let restored = restoringDictionarySpellings(in: trimmed, input: input, options: resolved.options)
                        cleaned = DictationFormatter.enforcePostCleanupStyle(
                            restored,
                            original: formatted,
                            style: style,
                            options: resolved.options
                        )
                        outcome = .applied
                    }
                } else {
                    cleaned = trimmed
                    outcome = .applied
                }
            case .finished(.failure), .cancelled:
                outcome = .failed
            case .timedOut:
                outcome = .timedOut
            }
        }

        var text = resolved.flattensNewlines ? flatteningNewlines(cleaned) : cleaned
        while let last = text.last, last.isWhitespace || last.isNewline {
            text.removeLast()
        }
        let protectedTerms = preferences.vocabulary.cleanedTerms + input.projectSymbols
        let insertion: String
        if text.isEmpty {
            insertion = ""
        } else if effectiveSelectedText != nil && outcome == .applied {
            // Select-to-Rewrite replaces the exact selected range directly without extra join spaces.
            insertion = text
        } else {
            insertion = DictationFormatter.insertionText(
                for: text,
                before: input.textBefore,
                after: input.textAfter,
                isWord: input.isWord,
                protectedTerms: protectedTerms
            )
        }

        return Output(
            style: style,
            formattedText: formatted,
            cleanedText: cleaned,
            insertionText: insertion,
            cleanup: outcome,
            formatMs: formatMs,
            cleanupMs: cleanupMs
        )
    }

    /// `text` with the personal dictionary's exact spellings, project symbols, and sound-alike
    /// spellings restored, exactly as the formatter's last two stages apply them. Used on cleanup
    /// output so Foundation Models / Claude can never silently undo a dictionary spelling.
    static func restoringDictionarySpellings(
        in text: String,
        input: Input,
        options: DictationFormatter.Options
    ) -> String {
        let vocabulary = input.preferences.vocabulary
        let spelled = vocabulary.restoringTermSpellings(
            in: text,
            preserveLowercase: options.preserveLowercaseTerms,
            extraTerms: input.projectSymbols,
            joinSpokenIdentifiers: options.codeSymbols,
            isCommonWord: input.isWord
        )
        return SoundAlikeSpelling.apply(
            vocabulary.cleanedTerms + input.projectSymbols,
            to: spelled,
            language: options.language,
            allowDistinctiveLowercaseTerms: options.preserveLowercaseTerms,
            isCommonWord: input.isWord
        )
    }

    /// `text` on one line (terminals): what the pipeline does for a flattening profile, also used
    /// for Paste Last into a terminal.
    public static func flattenedToOneLine(_ text: String) -> String {
        flatteningNewlines(text)
    }

    /// Every whitespace run that holds a line break becomes one space; then trimmed.
    static func flatteningNewlines(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count)
        var run = ""
        var runHasBreak = false
        func flushRun() {
            output += runHasBreak ? " " : run
            run = ""
            runHasBreak = false
        }
        for character in text {
            if character.isWhitespace || character.isNewline {
                run.append(character)
                if character.isNewline { runHasBreak = true }
            } else {
                if !run.isEmpty { flushRun() }
                output.append(character)
            }
        }
        if !run.isEmpty { flushRun() }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isBlank(_ text: String) -> Bool {
        text.allSatisfy { $0.isWhitespace || $0.isNewline }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let components = duration.components
        let ms = Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }

    // MARK: Cleanup race

    enum CleanupRace: Sendable {
        case finished(Result<String, any Error>)
        case timedOut
        case cancelled
    }

    /// Runs `stage` against `deadline` without ever waiting on a stage that overruns it.
    static func runCleanup(
        _ stage: any DictationCleanupStage,
        request: DictationCleanupRequest,
        deadline: Duration
    ) async -> CleanupRace {
        if Task.isCancelled { return .cancelled }
        let race = CleanupRaceBox()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CleanupRace, Never>) in
                guard race.install(continuation) else { return }
                let work = Task {
                    let result: Result<String, any Error>
                    do {
                        result = .success(try await stage.cleanup(request))
                    } catch {
                        result = .failure(error)
                    }
                    race.deliver(.finished(result))
                }
                let timer = Task {
                    try? await Task.sleep(for: deadline)
                    race.deliver(.timedOut)
                }
                race.track([work, timer])
            }
        } onCancel: {
            race.deliver(.cancelled)
        }
        race.cancelTasks()
        return result
    }
}

/// The first of the cleanup, the deadline, or cancellation wins; the rest are ignored.
private final class CleanupRaceBox: Sendable {
    private struct State {
        var continuation: CheckedContinuation<DictationPipeline.CleanupRace, Never>?
        var result: DictationPipeline.CleanupRace?
        var tasks: [Task<Void, Never>] = []
        var tasksCancelled = false
    }

    private let state = Mutex(State())

    /// Stores the continuation, or resumes it at once if the race is already decided (returns false).
    func install(_ continuation: CheckedContinuation<DictationPipeline.CleanupRace, Never>) -> Bool {
        let decided: DictationPipeline.CleanupRace? = state.withLock { state in
            if let result = state.result { return result }
            state.continuation = continuation
            return nil
        }
        if let decided {
            continuation.resume(returning: decided)
            return false
        }
        return true
    }

    func deliver(_ outcome: DictationPipeline.CleanupRace) {
        let continuation: CheckedContinuation<DictationPipeline.CleanupRace, Never>? = state.withLock { state in
            guard state.result == nil else { return nil }
            state.result = outcome
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(returning: outcome)
    }

    func track(_ tasks: [Task<Void, Never>]) {
        let cancelNow = state.withLock { state in
            state.tasks += tasks
            return state.tasksCancelled
        }
        if cancelNow { tasks.forEach { $0.cancel() } }
    }

    func cancelTasks() {
        let tasks = state.withLock { state in
            state.tasksCancelled = true
            defer { state.tasks = [] }
            return state.tasks
        }
        tasks.forEach { $0.cancel() }
    }
}
