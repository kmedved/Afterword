import Foundation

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
    /// or a terminal on another Mac). Fast Local never runs in them, and a model's reply goes in on one line.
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

    /// The chat, mail, and notes/writing apps Fast Local (`DictationCleanupTier.localTagger`) runs in as the global
    /// tier. Its tagger drops words that matter in code ("commit"), so everything else stays on `.rulesOnly`.
    public static let fastLocalAllowlist: Set<String> = [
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

/// Raw transcript in, text to insert out, in a fixed stage order:
/// raw → profile (per-app style + options) → `DictationFormatter.format` → cleanup slot
/// (deadline, falls back to its input) → newline flattening (profile, or a model's reply in a terminal) →
/// `DictationFormatter.insertionText(before:after:)`. Never adds a trailing newline or Return.
public enum DictationPipeline {
    public struct Input: Sendable {
        public var rawText: String
        public var appBundleID: String?
        /// The app and its window, for the cleanup model (`DictationCleanupRequest`) and to know a remote desktop.
        public var appName: String?
        public var windowTitle: String?
        /// Background for the cleanup model: `DictationCleanupRequest`'s fields of the same names.
        public var recentDictations: [String]
        public var domainPhrases: [String]
        public var activeWorkContext: String?
        #if !AFTERWORD_DISTRIBUTION
        public var activeThreadSnippet: String?
        public var windowContext: String?
        public var clipboardContext: String?
        public var autoDomainTerms: [String] = []
        #endif
        /// Text just before / after the cursor in the target, when readable (never from secure fields).
        public var textBefore: String?
        public var textAfter: String?
        /// Currently selected text in the target (for Select-to-Rewrite Edit Mode; never from secure fields).
        public var selectedText: String?
        /// The selection's length in UTF-16 units as the app reports it: of a long one `selectedText` is only the
        /// beginning, and it's nil when the app wouldn't give the text.
        public var selectionLength: Int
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
            selectionLength: Int = 0,
            isSecureTarget: Bool = false,
            preferences: MacDictationPreferences,
            projectSymbols: [String] = [],
            isWord: (@Sendable (String) -> Bool)? = nil,
            applyCleanupGuards: Bool = false,
            appName: String? = nil,
            windowTitle: String? = nil,
            recentDictations: [String] = [],
            domainPhrases: [String] = [],
            activeWorkContext: String? = nil
        ) {
            self.rawText = rawText
            self.appBundleID = appBundleID
            self.appName = appName
            self.windowTitle = windowTitle
            self.recentDictations = recentDictations
            self.domainPhrases = domainPhrases
            self.activeWorkContext = activeWorkContext
            self.textBefore = textBefore
            self.textAfter = textAfter
            self.selectedText = selectedText
            self.selectionLength = selectionLength
            self.isSecureTarget = isSecureTarget
            self.preferences = preferences
            self.projectSymbols = projectSymbols
            self.isWord = isWord
            self.applyCleanupGuards = applyCleanupGuards
        }
    }

    /// A dictation that was formatted and cleaned up before it got here, with these same preferences and target.
    public struct Prepared: Sendable {
        public var formattedText: String
        public var cleaned: DictationCleanupResult

        public init(formattedText: String, cleaned: DictationCleanupResult) {
            self.formattedText = formattedText
            self.cleaned = cleaned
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
        /// Why cleanup `failed` ("http_401", "over_trimmed", "timeout"), or was `applied` without some of its sentences;
        /// never any dictated text.
        public var cleanupReason: String?
        #if !AFTERWORD_DISTRIBUTION
        public var skippedShortClean = false
        /// The cleanup a guard turned down, whole or in some sentences (`DictationCleanupResult.rejectedText`).
        public var rejectedCleanup: String?
        #endif
        public var formatMs: Int
        public var cleanupMs: Int
        /// A Select-to-Rewrite that gave no text: nothing goes in, so the spoken instruction never
        /// overwrites the selection.
        public var selectionRewriteFailed: Bool
        /// True when Select-to-Rewrite Edit Mode succeeded and `insertionText` replaces the selected text.
        public var isSelectionRewrite: Bool

        public init(
            style: DictationStyle,
            formattedText: String,
            cleanedText: String,
            insertionText: String,
            cleanup: DictationCleanupOutcome,
            cleanupReason: String? = nil,
            formatMs: Int,
            cleanupMs: Int,
            selectionRewriteFailed: Bool = false,
            isSelectionRewrite: Bool = false
        ) {
            self.style = style
            self.formattedText = formattedText
            self.cleanedText = cleanedText
            self.insertionText = insertionText
            self.cleanup = cleanup
            self.cleanupReason = cleanupReason
            self.formatMs = formatMs
            self.cleanupMs = cleanupMs
            self.selectionRewriteFailed = selectionRewriteFailed
            self.isSelectionRewrite = isSelectionRewrite
        }
    }

    /// The longest selection Select-to-Rewrite takes, in UTF-16 units.
    public static let maxSelectionLength = 4_000

    /// Measured as selected, not trimmed: of a longer selection only the beginning may have been read, or nothing.
    private static func isTooLong(_ selected: String?, length: Int) -> Bool {
        max(length, selected?.utf16.count ?? 0) > maxSelectionLength
    }

    /// Whether a selection is one to rewrite, or to refuse because it's too long. The dictation replaces any
    /// other (none, or only spaces) as it would without Edit Mode.
    public static func isSelectionToRewrite(_ selected: String?, length: Int) -> Bool {
        isTooLong(selected, length: length) || selected?.contains { !$0.isWhitespace } == true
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
    ///   the target's profile doesn't flatten newlines (never in a terminal). One that can't run,
    ///   fails or is too long (`maxSelectionLength`) inserts nothing (`selectionRewriteFailed`).
    /// - Applied cleanup output (outside Edit Mode) gets the personal dictionary's spellings and
    ///   sound-alike spellings restored again, so an LLM can't undo them.
    /// - Flattening turns every whitespace run that holds a line break into one space and
    ///   keeps list markers ("1. a 2. b", "- a - b"), which still read as a list on one line.
    /// - Trailing whitespace and line breaks are dropped before the join, so the inserted text
    ///   never ends with a newline.
    /// - `prepared` takes the place of the formatter and the cleanup slot; the rest still runs.
    public static func process(
        _ input: Input,
        cleanup: (any DictationCleanupStage)? = nil,
        cleanupDeadline: Duration = .milliseconds(1_500),
        prepared: Prepared? = nil
    ) async -> Output {
        let preferences = input.preferences
        let resolved = preferences.resolvedProfile(forBundleID: input.appBundleID)
        let style = resolved.style

        let formatStart = ContinuousClock.now
        var formatted = prepared?.formattedText ?? DictationFormatter.format(
            input.rawText,
            style: style,
            vocabulary: preferences.vocabulary,
            options: resolved.options,
            projectSymbols: input.projectSymbols,
            isCommonWord: input.isWord
        )
        #if !AFTERWORD_DISTRIBUTION
        if prepared == nil, style != .verbatim {
            // Pass manual dictionary terms alongside hub-learned terms so exact personal addresses are never
            // overridden by a similar hub-learned address (e.g. stacy@gmail.com vs stacey@gmail.com).
            formatted = SoundAlikeSpelling.restoringEmails(
                preferences.vocabulary.terms + input.autoDomainTerms,
                in: formatted, language: resolved.options.language, isCommonWord: input.isWord
            )
        }
        #endif
        let formatMs = formatStart.duration(to: .now).milliseconds

        // Select-to-Rewrite needs the user's opt-in, a non-secure field, and a target that isn't a
        // terminal (`flattensNewlines`): highlighted scrollback must never become an LLM rewrite.
        let rewrites = preferences.editModeApplies(forBundleID: input.appBundleID, isSecureTarget: input.isSecureTarget)
            && isSelectionToRewrite(input.selectedText, length: input.selectionLength)
        let isTooLong = rewrites && isTooLong(input.selectedText, length: input.selectionLength)
        let effectiveSelectedText = rewrites ? (input.selectedText ?? "") : nil
        var request = DictationCleanupRequest(
            text: formatted,
            style: style,
            appBundleID: input.appBundleID,
            vocabulary: preferences.vocabulary,
            selectedText: effectiveSelectedText,
            textBefore: input.isSecureTarget ? nil : input.textBefore,
            textAfter: input.isSecureTarget ? nil : input.textAfter,
            customMode: preferences.activeCustomMode,
            isSecureTarget: input.isSecureTarget,
            appName: input.appName,
            windowTitle: input.windowTitle,
            recentDictations: input.recentDictations,
            projectSymbols: input.projectSymbols,
            domainPhrases: input.domainPhrases,
            activeWorkContext: input.activeWorkContext
        )
        #if !AFTERWORD_DISTRIBUTION
        request.activeThreadSnippet = input.activeThreadSnippet
        request.windowContext = input.isSecureTarget ? nil : input.windowContext
        request.clipboardContext = input.isSecureTarget ? nil : input.clipboardContext
        request.autoDomainTerms = input.autoDomainTerms
        #endif
        let slot = DictationCleanup(
            request,
            options: resolved.options,
            projectSymbols: input.projectSymbols,
            appliesGuards: input.applyCleanupGuards,
            isCommonWord: input.isWord
        )
        var cleaned = slot.keepingText(.skipped, nil)
        if let prepared, !rewrites {
            cleaned = prepared.cleaned
        } else if let cleanup, !isTooLong {
            cleaned = await slot.run(cleanup, deadline: cleanupDeadline)
        }
        let cleanupReason = cleaned.outcome == .failed || cleaned.outcome == .applied ? cleaned.reason : nil
        if prepared == nil || rewrites, cleaned.outcome == .timedOut, Task.isCancelled { cleaned.outcome = .failed }

        let flattens = resolved.flattensNewlines || (cleaned.outcome == .applied
            && preferences.flattensCleanupReply(forBundleID: input.appBundleID, windowTitle: input.windowTitle))
        var text = flattens ? flatteningNewlines(cleaned.text) : cleaned.text
        while let last = text.last, last.isWhitespace || last.isNewline {
            text.removeLast()
        }
        let protectedTerms = preferences.vocabulary.cleanedTerms + input.projectSymbols
        let selectionRewriteFailed = effectiveSelectedText != nil && cleaned.outcome != .applied && !isBlank(formatted)
        let insertion: String
        let isSelectionRewrite: Bool
        if text.isEmpty || selectionRewriteFailed {
            insertion = ""
            isSelectionRewrite = false
        } else if effectiveSelectedText != nil, let selected = input.selectedText {
            // Select-to-Rewrite replaces the exact selected range directly without extra join spaces, and keeps
            // the spaces and line breaks at its ends (a triple-click selects the paragraph's own) unless the
            // target flattens newlines (terminals / remote viewers must never receive a Return).
            insertion = DictationEditMode.preserveWhitespace(
                rewritten: cleaned.text,
                matching: selected,
                flattenNewlines: flattens
            )
            isSelectionRewrite = !insertion.isEmpty && cleaned.outcome == .applied
        } else {
            insertion = DictationFormatter.insertionText(
                for: text,
                before: input.textBefore,
                after: input.textAfter,
                isWord: input.isWord,
                protectedTerms: protectedTerms
            )
            isSelectionRewrite = false
        }

        let output = Output(
            style: style,
            formattedText: formatted,
            cleanedText: cleaned.text,
            insertionText: insertion,
            cleanup: cleaned.outcome,
            cleanupReason: cleanupReason,
            formatMs: formatMs,
            cleanupMs: cleaned.milliseconds,
            selectionRewriteFailed: selectionRewriteFailed,
            isSelectionRewrite: isSelectionRewrite
        )
        #if !AFTERWORD_DISTRIBUTION
        var diagnosed = output
        diagnosed.skippedShortClean = cleaned.reason == "short_clean"
        diagnosed.rejectedCleanup = cleaned.rejectedText
        return diagnosed
        #else
        return output
        #endif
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
}
