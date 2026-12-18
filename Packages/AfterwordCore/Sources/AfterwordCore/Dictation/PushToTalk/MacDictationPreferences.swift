import Foundation

// CONTRACT (v2.1 Mac push-to-talk). Owner: Core agent. Public API is frozen; bodies are stubs to implement.

/// The speech engine Mac dictation uses. Explicit choices never silently fall back;
/// `.automatic` deterministically picks the best local model already installed on this Mac
/// (Cohere 2.0 2B → Cohere 2.0 Nano → Parakeet → Apple Speech).
public enum MacDictationEngineChoice: String, Codable, CaseIterable, Sendable, Identifiable {
    case automatic
    case cohere2B
    case cohereNano
    case parakeet
    case appleSpeech

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: "Automatic (Best Installed)"
        case .cohere2B: "Cohere 2.0 (2B · GPU)"
        case .cohereNano: "Cohere 2.0 Nano"
        case .parakeet: "Parakeet (Neural Engine)"
        case .appleSpeech: "Apple Speech"
        }
    }

    /// The transcript engine ID (`"auto"`, `ParakeetModelCatalog.engineID`, `CohereModelCatalog.engineID`, or `"apple-speech"`).
    public var engineID: String {
        switch self {
        case .automatic: "auto"
        case .parakeet: ParakeetModelCatalog.engineID
        case .cohere2B, .cohereNano: CohereModelCatalog.engineID
        case .appleSpeech: "apple-speech"
        }
    }

    /// The Cohere model variant ID when this choice uses Cohere (`nil` otherwise).
    public var cohereVariantID: String? {
        switch self {
        case .cohere2B: CohereModelCatalog.cohere2BID
        case .cohereNano: CohereModelCatalog.cohereNanoID
        case .automatic, .parakeet, .appleSpeech: nil
        }
    }

    /// Live streaming configuration for a **resolved** Cohere dictation engine (`20.0 s` cap for
    /// Cohere 2.0 2B, `15.0 s` cap for Cohere 2.0 Nano; `nil` for non-Cohere or unresolved `.automatic`).
    public var cohereLiveDictationConfiguration: LiveTranscriptionSession.Configuration? {
        switch self {
        case .cohere2B: .cohere2BDictation
        case .cohereNano: .cohereNanoDictation
        case .automatic, .parakeet, .appleSpeech: nil
        }
    }

    /// Resolves `.automatic` to the highest-quality local engine already installed on this Mac.
    /// Explicit choices are returned verbatim (Invariant #5: no silent fallback on explicit requests).
    /// On a base Apple chip (`chip == .base`, e.g. a MacBook Air) Cohere Nano comes before Cohere 2B:
    /// measured on a MacBook Air (M4), 2B's push-to-talk time grows past the 300 ms gate on longer
    /// dictations while Nano stays well under it (docs/DECISIONS.md §20), so 2B downloaded for
    /// recordings no longer silently slows push-to-talk there.
    public func resolved(
        installedCohereVariants: Set<String>,
        installedParakeetVariants: Set<String>,
        preferredParakeetVariant: String,
        supportsAppleSpeech: Bool,
        chip: MacChipClass = .unknown
    ) -> (engine: MacDictationEngineChoice, parakeetVariant: String) {
        guard self == .automatic else {
            return (self, preferredParakeetVariant)
        }
        let cohereOrder: [MacDictationEngineChoice] = chip.prefersFastDictationModel
            ? [.cohereNano, .cohere2B]
            : [.cohere2B, .cohereNano]
        for choice in cohereOrder {
            if let variant = choice.cohereVariantID, installedCohereVariants.contains(variant) {
                return (choice, preferredParakeetVariant)
            }
        }
        if installedParakeetVariants.contains(preferredParakeetVariant) {
            return (.parakeet, preferredParakeetVariant)
        }
        if installedParakeetVariants.contains(ParakeetModelCatalog.fluidSpeechProID) {
            return (.parakeet, ParakeetModelCatalog.fluidSpeechProID)
        }
        if let firstInstalled = ParakeetModelCatalog.presets.first(where: { installedParakeetVariants.contains($0.id) }) {
            return (.parakeet, firstInstalled.id)
        }
        if let anyInstalled = installedParakeetVariants.sorted().first {
            return (.parakeet, anyInstalled)
        }
        if supportsAppleSpeech {
            return (.appleSpeech, preferredParakeetVariant)
        }
        return (.cohere2B, preferredParakeetVariant)
    }
}

/// Apple silicon tier, read from the Metal device name ("Apple M4", "Apple M4 Pro", …).
public enum MacChipClass: String, Sendable, Equatable {
    case base
    case pro
    case max
    case ultra
    case unknown

    public init(metalDeviceName name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("Apple M") else {
            self = .unknown
            return
        }
        let suffix = trimmed.dropFirst("Apple M".count).drop { $0.isNumber }.trimmingCharacters(in: .whitespaces)
        switch suffix.lowercased() {
        case "": self = .base
        case "pro": self = .pro
        case "max": self = .max
        case "ultra": self = .ultra
        default: self = .unknown
        }
    }

    /// Base chips have the smallest GPU, so Automatic push-to-talk takes Cohere Nano over Cohere 2B.
    public var prefersFastDictationModel: Bool { self == .base }
}

/// How dictated text gets into the focused app.
public enum MacInsertionMethod: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Accessibility insertion where it can be verified, otherwise paste.
    case automatic
    /// Always paste (pasteboard → ⌘V → restore).
    case paste

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: "Automatic"
        case .paste: "Always Paste"
        }
    }

    public var shortDescription: String {
        switch self {
        case .automatic: "Types through Accessibility where it can be verified, pastes everywhere else"
        case .paste: "Pastes with ⌘V and restores your clipboard"
        }
    }
}

/// Mac push-to-talk preferences, stored as one JSON blob in `UserDefaults`.
///
/// Decoding is tolerant: a missing key keeps its default and an unknown enum value falls back to
/// the default, so older and newer app versions never lose the whole blob.
public struct MacDictationPreferences: Codable, Equatable, Sendable {
    public static let defaultsKey = "afterword.mac.dictation.preferences"
    /// Longest dictation; capture stops (and transcribes) at this length.
    public static let maxUtteranceSeconds: TimeInterval = 300

    public var isEnabled: Bool = true
    public var hotkey: PushToTalkHotkey = .rightOption
    public var activation: PushToTalkActivation = .holdOrToggle
    public var holdSpaceToMute: Bool = true
    public var engine: MacDictationEngineChoice = .automatic
    public var parakeetVariant: String = ParakeetModelCatalog.fluidSpeechProID
    /// Empty: automatic language (Parakeet) or the system locale (Apple Speech).
    public var localeIdentifier: String = ""
    /// The style for apps without a per-app style.
    public var style: DictationStyle = .clean
    /// Use `appProfiles` (prompt boxes and terminals, Casual in chat apps, Polished in Mail).
    public var perAppProfiles: Bool = true
    public var appProfiles: DictationAppProfiles = DictationAppProfiles()
    public var insertion: MacInsertionMethod = .automatic
    public var restoreClipboard: Bool = true
    /// Keep the microphone engine running between dictations (instant start, but the mic indicator
    /// stays on and Bluetooth headsets stay in their hands-free profile).
    public var keepMicrophoneWarm: Bool = false
    /// When the output is a Bluetooth device, record from the built-in microphone instead, so
    /// AirPods don't drop to the hands-free profile.
    public var preferBuiltInMicWithBluetooth: Bool = true
    /// Longest tail recorded after release so the last word isn't clipped (clamped 0...500). The
    /// tail is adaptive: it ends early once the input has been quiet ~120 ms.
    public var tailPaddingMs: Int = 250
    public var historyEnabled: Bool = true
    /// History older than this is pruned (clamped 1...365).
    public var historyRetentionDays: Int = 30
    public var pasteLastShortcutEnabled: Bool = true
    public var showsHUD: Bool = true
    public var vocabulary: DictationVocabulary = DictationVocabulary()
    /// Local folders whose multi-part file and type names bias dictation (gitignore-aware, bounded).
    public var pinnedProjectPaths: [String] = []
    /// Run FluidAudio CTC vocabulary boosting on Parakeet dictation when the CTC model is installed.
    public var vocabularyBoostingEnabled: Bool = false
    /// Cleanup tier between the deterministic formatter and insertion (default: Fast Local on-device
    /// tagger in chat/mail/notes only, falling back gracefully to Rules Only until downloaded).
    public var cleanupTier: DictationCleanupTier = .localTagger
    /// Cloud / local-LLM cleanup settings (API key stays in macOS Keychain, never here).
    public var cloudCleanup: DictationCloudCleanupConfig = DictationCloudCleanupConfig()
    /// User-defined reusable dictation modes.
    public var customModes: [DictationCustomMode] = []
    /// Currently active custom mode ID (nil = default per-app behavior).
    public var activeCustomModeID: UUID? = nil
    /// Additional user-configured bundle IDs blocked from cloud cleanup (layered over password managers).
    public var deniedCloudBundleIDs: [String] = []
    /// When true and text is selected in a non-secure, non-terminal app, spoken instructions rewrite
    /// the selection. Off by default: a stray selection must never turn a dictation into an LLM
    /// rewrite unless the user opted in.
    public var editModeEnabled: Bool = false
    /// Opt-in Whisper Mode (DEC-42 Tier 1): bypasses energy VAD gates (-44.4 dBFS / -52 dBFS) and
    /// adaptive tail early cutoff, decodes the whole utterance on release (keeping -60 dBFS digital
    /// silence protection), allows Bluetooth headset microphone capture, and keeps cleanup conservative.
    /// Strictly OFF by default so normal dictation is unchanged.
    public var whisperMode: Bool = false

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case hotkey
        case activation
        case holdSpaceToMute
        case engine
        case parakeetVariant
        case localeIdentifier
        case style
        case perAppProfiles
        case appProfiles
        case insertion
        case restoreClipboard
        case keepMicrophoneWarm
        case preferBuiltInMicWithBluetooth
        case tailPaddingMs
        case historyEnabled
        case historyRetentionDays
        case pasteLastShortcutEnabled
        case showsHUD
        case vocabulary
        case pinnedProjectPaths
        case vocabularyBoostingEnabled
        case cleanupTier
        case cloudCleanup
        case customModes
        case activeCustomModeID
        case deniedCloudBundleIDs
        case editModeEnabled
        case whisperMode
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A missing key, a wrong type, or an unknown enum value keeps the default.
        func value<T: Decodable>(_ key: CodingKeys) -> T? {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? nil
        }
        func choice<T: RawRepresentable>(_ key: CodingKeys) -> T? where T.RawValue == String {
            let raw: String? = value(key)
            return raw.flatMap(T.init(rawValue:))
        }
        if let v: Bool = value(.isEnabled) { isEnabled = v }
        if let v: PushToTalkHotkey = choice(.hotkey) { hotkey = v }
        if let v: PushToTalkActivation = choice(.activation) { activation = v }
        if let v: Bool = value(.holdSpaceToMute) { holdSpaceToMute = v }
        if let v: MacDictationEngineChoice = choice(.engine) { engine = v }
        if let v: String = value(.parakeetVariant) { parakeetVariant = v }
        if let v: String = value(.localeIdentifier) { localeIdentifier = v }
        if let v: DictationStyle = choice(.style) { style = v }
        if let v: Bool = value(.perAppProfiles) { perAppProfiles = v }
        if let v: DictationAppProfiles = value(.appProfiles) { appProfiles = v }
        if let v: MacInsertionMethod = choice(.insertion) { insertion = v }
        if let v: Bool = value(.restoreClipboard) { restoreClipboard = v }
        if let v: Bool = value(.keepMicrophoneWarm) { keepMicrophoneWarm = v }
        if let v: Bool = value(.preferBuiltInMicWithBluetooth) { preferBuiltInMicWithBluetooth = v }
        if let v: Int = value(.tailPaddingMs) { tailPaddingMs = v }
        if let v: Bool = value(.historyEnabled) { historyEnabled = v }
        if let v: Int = value(.historyRetentionDays) { historyRetentionDays = v }
        if let v: Bool = value(.pasteLastShortcutEnabled) { pasteLastShortcutEnabled = v }
        if let v: Bool = value(.showsHUD) { showsHUD = v }
        if let v: DictationVocabulary = value(.vocabulary) { vocabulary = v }
        if let v: [String] = value(.pinnedProjectPaths) { pinnedProjectPaths = v }
        if let v: Bool = value(.vocabularyBoostingEnabled) { vocabularyBoostingEnabled = v }
        if let v: DictationCleanupTier = choice(.cleanupTier) { cleanupTier = v }
        if let v: DictationCloudCleanupConfig = value(.cloudCleanup) { cloudCleanup = v }
        if let v: [DictationCustomMode] = value(.customModes) { customModes = v }
        if let v: UUID = value(.activeCustomModeID) { activeCustomModeID = v }
        if let v: [String] = value(.deniedCloudBundleIDs) { deniedCloudBundleIDs = v }
        if let v: Bool = value(.editModeEnabled) { editModeEnabled = v }
        if let v: Bool = value(.whisperMode) { whisperMode = v }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(hotkey, forKey: .hotkey)
        try container.encode(activation, forKey: .activation)
        try container.encode(holdSpaceToMute, forKey: .holdSpaceToMute)
        try container.encode(engine, forKey: .engine)
        try container.encode(parakeetVariant, forKey: .parakeetVariant)
        try container.encode(localeIdentifier, forKey: .localeIdentifier)
        try container.encode(style, forKey: .style)
        try container.encode(perAppProfiles, forKey: .perAppProfiles)
        try container.encode(appProfiles, forKey: .appProfiles)
        try container.encode(insertion, forKey: .insertion)
        try container.encode(restoreClipboard, forKey: .restoreClipboard)
        try container.encode(keepMicrophoneWarm, forKey: .keepMicrophoneWarm)
        try container.encode(preferBuiltInMicWithBluetooth, forKey: .preferBuiltInMicWithBluetooth)
        try container.encode(tailPaddingMs, forKey: .tailPaddingMs)
        try container.encode(historyEnabled, forKey: .historyEnabled)
        try container.encode(historyRetentionDays, forKey: .historyRetentionDays)
        try container.encode(pasteLastShortcutEnabled, forKey: .pasteLastShortcutEnabled)
        try container.encode(showsHUD, forKey: .showsHUD)
        try container.encode(vocabulary, forKey: .vocabulary)
        try container.encode(pinnedProjectPaths, forKey: .pinnedProjectPaths)
        try container.encode(vocabularyBoostingEnabled, forKey: .vocabularyBoostingEnabled)
        try container.encode(cleanupTier, forKey: .cleanupTier)
        try container.encode(cloudCleanup, forKey: .cloudCleanup)
        try container.encode(customModes, forKey: .customModes)
        try container.encode(activeCustomModeID, forKey: .activeCustomModeID)
        try container.encode(deniedCloudBundleIDs, forKey: .deniedCloudBundleIDs)
        try container.encode(editModeEnabled, forKey: .editModeEnabled)
        try container.encode(whisperMode, forKey: .whisperMode)
    }

    public var activeCustomMode: DictationCustomMode? {
        guard let activeCustomModeID else { return nil }
        return customModes.first { $0.id == activeCustomModeID }
    }

    /// True when the global tier, a per-app choice, or a custom mode can pick Fast Local, so its
    /// model should be on this Mac and loaded.
    public var mayUseLocalTagger: Bool {
        cleanupTier == .localTagger
            || (perAppProfiles && appProfiles.overrides.values.contains { $0.cleanupTier == .localTagger })
            || customModes.contains { $0.cleanupTier == .localTagger }
    }

    /// Effective cleanup tier for this utterance (active custom mode override wins over global tier).
    public var effectiveCleanupTier: DictationCleanupTier {
        activeCustomMode?.cleanupTier ?? cleanupTier
    }

    /// Resolves the concrete cleanup tier for `bundleID` (and optional `windowTitle` for
    /// browser-hosted remote-desktop sessions):
    /// 1. Active custom mode's `cleanupTier` override wins if set.
    /// 2. Explicit user per-app override (`appProfiles.overrides[bundleID]?.cleanupTier`, when
    ///    `perAppProfiles` is on) wins next.
    /// 3. `.automatic` uses an explicit allowlist: ONLY known chat, mail, and notes/writing apps
    ///    (`DictationAppProfiles.automaticAIAllowlist`) get AI cleanup—using opt-in BYOK Cloud AI
    ///    when `cloudCleanup.useCloudInAutomatic` is enabled and `hasConfiguredCloudKey` is true
    ///    (and the app is not on the privacy deny-list), otherwise on-device `.foundationModels`.
    ///    Remote viewers (Darko Viewer, Screen Sharing, Chrome Remote Desktop), coding tools,
    ///    terminals, browsers, and unknown apps ALWAYS stay on instant `.rulesOnly` even if
    ///    `perAppProfiles` is off.
    /// 4. `.localTagger` (Fast Local) follows the same allowlist as `.automatic` when it is the
    ///    global or custom-mode tier; an explicit per-app choice is honored anywhere except
    ///    terminal and coding profiles (`flattensNewlines` or `codeSymbols`, built-in or resolved)
    ///    and remote viewers, where it is always `.rulesOnly`.
    public func resolvedCleanupTier(
        forBundleID bundleID: String?,
        windowTitle: String? = nil,
        hasConfiguredCloudKey: Bool = false
    ) -> DictationCleanupTier {
        // Whisper Mode keeps cleanup strictly conservative (deterministic rules/vocabulary only)
        // so low-confidence whispered words are never dropped or rewritten by taggers or LLMs.
        if whisperMode { return .rulesOnly }
        let rawTier: DictationCleanupTier
        var chosenForThisApp = false
        if let modeTier = activeCustomMode?.cleanupTier {
            rawTier = modeTier
        } else if perAppProfiles,
                  let bundleID,
                  let overrideTier = appProfiles.overrides[bundleID]?.cleanupTier {
            rawTier = overrideTier
            chosenForThisApp = true
        } else {
            rawTier = cleanupTier
        }
        if rawTier == .localTagger {
            guard let bundleID,
                  !DictationAppProfiles.isRemoteViewer(bundleID: bundleID, windowTitle: windowTitle) else {
                return .rulesOnly
            }
            guard chosenForThisApp else {
                return DictationAppProfiles.automaticAIAllowlist.contains(bundleID) ? .localTagger : .rulesOnly
            }
            let builtIn = DictationAppProfiles.builtInDefaults[bundleID]
            let resolved = resolvedProfile(forBundleID: bundleID)
            let literal = builtIn?.flattensNewlines == true || builtIn?.codeSymbols == true
                || resolved.flattensNewlines || resolved.options.codeSymbols
            return literal ? .rulesOnly : .localTagger
        }
        guard rawTier == .automatic else { return rawTier }
        guard let bundleID,
              !DictationAppProfiles.isRemoteViewer(bundleID: bundleID, windowTitle: windowTitle),
              DictationAppProfiles.automaticAIAllowlist.contains(bundleID) else {
            return .rulesOnly
        }
        if cloudCleanup.useCloudInAutomatic,
           hasConfiguredCloudKey,
           !DictationPrivacyDenyList.isDenied(bundleID: bundleID, extraDenied: deniedCloudBundleIDs) {
            return .anthropicCloud
        }
        return .foundationModels
    }

    /// `tailPaddingMs` clamped to 0...500. Settings no longer offers it (CBT-86): the tail is
    /// adaptive, ending once the input has been quiet, so only this cap is fixed.
    public var effectiveTailPaddingMs: Int { min(max(tailPaddingMs, 0), 500) }

    /// Automatic (CBT-86): with Bluetooth headphones as the output, record from another microphone
    /// (the built-in one) whenever the Mac has one. Measured: switching AirPods to their mic took
    /// 1.7–3 s on the Studio (the first words lost) and drops them to call quality, and their call
    /// mic is 24 kHz and muffled (CBT-65/71). Only Whisper Mode asks for the headset mic, so
    /// close-talk microphones (AirPods, Voicebuds) can hear whispers. A Mac without another
    /// microphone uses the headset's. The stored `preferBuiltInMicWithBluetooth` is no longer read.
    public var effectivePreferBuiltInMicWithBluetooth: Bool {
        !whisperMode
    }

    /// Automatic keep-warm (CBT-86): keep the microphone running between dictations only when its
    /// cold starts are slow (median press-to-first-audio over `slowColdStartMs` across the last
    /// few dictations) and it isn't a Bluetooth headset, which a running mic would hold in call
    /// quality. `keepMicrophoneWarm` (benches only now) still forces it.
    public static let slowColdStartMs = 300

    public static func automaticKeepWarm(coldStartsMs: [Int], inputIsBluetooth: Bool) -> Bool {
        guard !inputIsBluetooth, coldStartsMs.count >= 3 else { return false }
        let sorted = coldStartsMs.sorted()
        return sorted[sorted.count / 2] > slowColdStartMs
    }

    /// `historyRetentionDays` clamped to 1...365, in seconds.
    public var historyRetention: TimeInterval {
        TimeInterval(min(max(historyRetentionDays, 1), 365)) * 86_400
    }

    /// The configured locale, or nil when automatic.
    public var locale: Locale? {
        let trimmed = localeIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : Locale(identifier: trimmed)
    }

    /// Formatter options for this configuration (language from `localeIdentifier`).
    public var formatterOptions: DictationFormatter.Options {
        DictationFormatter.Options(language: locale?.identifier)
    }

    /// What a target app gets: its profile (when `perAppProfiles`) layered over `style` and
    /// `formatterOptions`.
    public struct ResolvedProfile: Equatable, Sendable {
        public var style: DictationStyle
        public var options: DictationFormatter.Options
        public var flattensNewlines: Bool

        public init(style: DictationStyle, options: DictationFormatter.Options, flattensNewlines: Bool) {
            self.style = style
            self.options = options
            self.flattensNewlines = flattensNewlines
        }
    }

    /// Whether text bound for this app goes on one line. A safety rule, not a style: it holds even
    /// with `perAppProfiles` off (a newline pasted into a terminal could run a command).
    public func flattensNewlines(forBundleID bundleID: String?) -> Bool {
        appProfiles.profile(forBundleID: bundleID)?.flattensNewlines ?? false
    }

    /// Whether Select-to-Rewrite Edit Mode may use a selection in this target: the user opted in
    /// (`editModeEnabled`), the field isn't secure, and the app doesn't flatten newlines (never a
    /// terminal, where a highlighted command or scrollback must not become an LLM rewrite). The
    /// pipeline applies exactly this rule; callers use it before reading or sending a selection.
    public func editModeApplies(forBundleID bundleID: String?, isSecureTarget: Bool) -> Bool {
        editModeEnabled && !isSecureTarget && !flattensNewlines(forBundleID: bundleID)
    }

    public func resolvedProfile(forBundleID bundleID: String?) -> ResolvedProfile {
        var options = formatterOptions
        var resolvedStyle = style
        var flattens = flattensNewlines(forBundleID: bundleID)
        if perAppProfiles, let profile = appProfiles.profile(forBundleID: bundleID) {
            if let endsWithPeriod = profile.endsWithPeriod {
                options.endsWithPeriod = endsWithPeriod
            }
            if let codeSymbols = profile.codeSymbols {
                options.codeSymbols = codeSymbols
            }
            if let preserveLowercaseTerms = profile.preserveLowercaseTerms {
                options.preserveLowercaseTerms = preserveLowercaseTerms
            }
            resolvedStyle = profile.style ?? resolvedStyle
            flattens = profile.flattensNewlines
        }
        if let mode = activeCustomMode {
            resolvedStyle = mode.baseStyle
            if let endsWithPeriod = mode.endsWithPeriod {
                options.endsWithPeriod = endsWithPeriod
            }
            if let codeSymbols = mode.codeSymbols {
                options.codeSymbols = codeSymbols
            }
            if let preserveLowercaseTerms = mode.preserveLowercaseTerms {
                options.preserveLowercaseTerms = preserveLowercaseTerms
            }
        }
        return ResolvedProfile(
            style: resolvedStyle,
            options: options,
            flattensNewlines: flattens
        )
    }

    /// The push-to-talk machine configuration for these preferences.
    public var machineConfiguration: PushToTalkMachine.Configuration {
        PushToTalkMachine.Configuration(activation: activation, holdSpaceToMute: holdSpaceToMute)
    }

    public static func load(from defaults: UserDefaults) -> MacDictationPreferences {
        guard let data = defaults.data(forKey: defaultsKey),
              let preferences = try? JSONDecoder().decode(MacDictationPreferences.self, from: data)
        else { return MacDictationPreferences() }
        return preferences
    }

    public func save(to defaults: UserDefaults) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
