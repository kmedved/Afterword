#if !AFTERWORD_DISTRIBUTION
import Foundation
import Synchronization

/// How the hub's own cleanup of a dictation went, in the same reply as its text (`POST /v1/transcribe/finish`).
public struct HubPipelinedCleanup: Codable, Equatable, Sendable {
    /// The formatter's text, before the cleanup model.
    public var formattedText: String?
    /// What goes in. Nil when cleanup failed or was late: the device formats the raw text and cleans it up itself.
    public var cleanedText: String?
    /// The model asked (`CloudTextModel.rawValue`).
    public var engine: String?
    public var status: DictationCleanupOutcome
    public var ms: Int
    public var reason: String?
    /// The reply a guard turned down, whole or in some sentences, for the device's Training Capture.
    public var rejectedText: String?
    public var provider: DictationCloudProvider?
    public var httpStatus: Int?
    /// Every key on the hub that could have been asked is in its 7-day backoff.
    public var isPaused: Bool
    /// Why no cloud model cleaned it up, with the hub's own keys.
    public var failure: CloudFailure?
    /// The hub's cloud provider was unavailable (timeout, network error, 401/402/403/429/5xx, backoff),
    /// so Automatic may fall back to on-device cleanup; a guard rejection or refusal keeps the formatter's text.
    public var fallbackToLocal: Bool
    public var context: RecentDictationDiagnostic.Context?

    public init(
        formattedText: String? = nil,
        cleanedText: String? = nil,
        engine: String? = nil,
        status: DictationCleanupOutcome,
        ms: Int = 0,
        reason: String? = nil,
        rejectedText: String? = nil,
        provider: DictationCloudProvider? = nil,
        httpStatus: Int? = nil,
        isPaused: Bool = false,
        failure: CloudFailure? = nil,
        fallbackToLocal: Bool? = nil,
        context: RecentDictationDiagnostic.Context? = nil
    ) {
        self.formattedText = formattedText
        self.cleanedText = cleanedText
        self.engine = engine
        self.status = status
        self.ms = ms
        self.reason = reason
        self.rejectedText = rejectedText
        self.provider = provider
        self.httpStatus = httpStatus
        self.isPaused = isPaused
        self.failure = failure
        self.fallbackToLocal = fallbackToLocal ?? (status == .timedOut || isPaused)
        self.context = context
    }

    /// The text to use as it is: a model cleaned it up, or it needed none ("Sounds good."). Nil otherwise.
    public var finalText: String? {
        guard status == .applied || status == .skipped, let cleanedText, !cleanedText.isEmpty else { return nil }
        return cleanedText
    }

    /// The hub has no cleaned text although it could ask a provider: asking again from here would only take longer, and
    /// could be charged twice. A hub with no key, or whose keys are all paused, got nothing from the cloud and leaves it
    /// to a device that has a key of its own (`deviceHasKey`). Without one, the hub's pause is why there's no cleanup.
    public func triedCloud(deviceHasKey: Bool) -> Bool {
        guard finalText == nil, reason != CloudTextError.label(for: CloudTextError.missingAPIKey) else { return false }
        return !(isPaused && deviceHasKey)
    }

    /// The hub's text in place of the device's own formatter and cleanup. Nil when the device still has a cleanup of
    /// its own to run: its cloud model (`triedCloud`), or in Automatic on-device fallback when the hub's cloud
    /// provider was unavailable. A guard rejection, refusal, or named-model failure keeps `formattedText` directly.
    public func prepared(for tier: DictationCleanupTier, deviceHasKey: Bool) -> DictationPipeline.Prepared? {
        guard let formattedText else { return nil }
        if let finalText {
            var cleaned = DictationCleanupResult(text: finalText, outcome: status, milliseconds: ms, reason: reason)
            cleaned.rejectedText = rejectedText
            return DictationPipeline.Prepared(formattedText: formattedText, cleaned: cleaned)
        }
        guard triedCloud(deviceHasKey: deviceHasKey) else { return nil }
        if tier == .automatic, fallbackToLocal { return nil }
        var cleaned = DictationCleanupResult(text: formattedText, outcome: status, milliseconds: ms, reason: reason)
        cleaned.rejectedText = rejectedText
        return DictationPipeline.Prepared(formattedText: formattedText, cleaned: cleaned)
    }

    /// Flat, beside the reply's `text` and `engine`.
    private enum CodingKeys: String, CodingKey {
        case formattedText, cleanedText
        case engine = "cleanupEngine"
        case status = "cleanupStatus"
        case ms = "cleanupMs"
        case reason = "cleanupReason"
        case rejectedText = "cleanupRejectedText"
        case provider = "cleanupProvider"
        case httpStatus = "cleanupHTTPStatus"
        case isPaused = "cleanupPaused"
        case failure = "cleanupFailure"
        case fallbackToLocal = "cleanupFallbackToLocal"
        case context = "cleanupContext"
    }

    /// Throws without a `cleanupStatus` (a reply with only the raw text).
    public init(from decoder: Decoder) throws {
        let reply = try decoder.container(keyedBy: CodingKeys.self)
        let status = try reply.decode(DictationCleanupOutcome.self, forKey: .status)
        self.init(status: status)
        reply.read(.formattedText, into: &formattedText)
        reply.read(.cleanedText, into: &cleanedText)
        reply.read(.engine, into: &engine)
        reply.read(.ms, into: &ms)
        reply.read(.reason, into: &reason)
        reply.read(.rejectedText, into: &rejectedText)
        reply.read(.provider, into: &provider)
        reply.read(.httpStatus, into: &httpStatus)
        reply.read(.isPaused, into: &isPaused)
        reply.read(.failure, into: &failure)
        reply.read(.context, into: &context)
        if reply.contains(.fallbackToLocal) {
            reply.read(.fallbackToLocal, into: &fallbackToLocal)
        } else {
            fallbackToLocal = status == .timedOut || isPaused
        }
        // A hub that doesn't send it yet.
        if failure == nil, finalText == nil {
            failure = CloudFailure(label: reason, provider: provider ?? engine.flatMap(CloudTextModel.init(rawValue:))?.provider)
        }
    }
}

/// What the hub needs to format and clean up a dictation as the device that heard it would: its settings, and what is
/// around the cursor there. The finish request's `cleanup` object.
public struct HubCleanupRequest: Codable, Equatable, Sendable {
    public var style: DictationStyle = .clean
    /// The transcript's language (BCP 47); nil is English.
    public var locale: String?
    public var appBundleID: String?
    public var appName: String?
    public var windowTitle: String?
    public var textBefore: String?
    public var textAfter: String?
    public var windowContext: String?
    public var clipboardContext: String?
    /// Terms of the hub's the owner ignores on the device (`AutoDomainTermBlocklist`).
    public var ignoredTerms: [String] = []
    public var vocabulary = DictationVocabulary()
    public var projectSymbols: [String] = []
    /// The device's recent dictations, newest last.
    public var recentDictations: [String] = []
    /// Added by the hub (`GET /v1/context`'s answer).
    public var hubContext: HubContextSnapshot?
    public var isSearchOrURLField = false
    /// A secure field: no model sees the text, and nothing of it is kept.
    public var blocksCleanup = false
    public var flattensNewlines = false
    // `DictationFormatter.Options`, flat.
    public var formatsLists = true
    public var spokenPunctuation = true
    public var numbersAsDigits = true
    public var endsWithPeriod = true
    public var codeSymbols = false
    public var preserveLowercaseTerms = false
    public var customMode: DictationCustomMode?
    public var wantsCleanup = false
    public var cleanupTier: DictationCleanupTier = .rulesOnly
    /// Nil: a model this hub doesn't know.
    public var cloudModel: CloudTextModel?
    public var useCloudInAutomatic = true
    public var sendSurroundingContext = true
    /// How long the hub's cleanup may take, so the raw text still arrives in time (at most 2 s).
    public var cleanupTimeoutMs: Int?

    public init() {}

    /// The words the hub's recognizer leans towards: the device's dictionary and what the hub has learned.
    public var recognitionTerms: [String] {
        vocabulary.recognitionHints + (hubContext?.ignoring(ignoredTerms).autoDomainTerms ?? [])
    }

    /// Cleanup with these settings runs in the cloud, so the hub can do it.
    public static func usesCloud(tier: DictationCleanupTier, useCloudInAutomatic: Bool) -> Bool {
        tier == .anthropicCloud || (tier == .automatic && useCloudInAutomatic)
    }

    public var options: DictationFormatter.Options {
        get {
            var options = DictationFormatter.Options.standard
            options.language = locale
            options.formatsLists = formatsLists
            options.spokenPunctuation = spokenPunctuation
            options.numbersAsDigits = numbersAsDigits
            options.endsWithPeriod = endsWithPeriod
            options.codeSymbols = codeSymbols
            options.preserveLowercaseTerms = preserveLowercaseTerms
            return options
        }
        set {
            locale = newValue.language
            formatsLists = newValue.formatsLists
            spokenPunctuation = newValue.spokenPunctuation
            numbersAsDigits = newValue.numbersAsDigits
            endsWithPeriod = newValue.endsWithPeriod
            codeSymbols = newValue.codeSymbols
            preserveLowercaseTerms = newValue.preserveLowercaseTerms
        }
    }
}

extension HubCleanupRequest {
    /// A missing key keeps its default. An unknown tier or model asks for nothing, so the hub never cleans up with
    /// another one than the device chose.
    public init(from decoder: Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        saved.read(.style, into: &style)
        saved.read(.locale, into: &locale)
        saved.read(.appBundleID, into: &appBundleID)
        saved.read(.appName, into: &appName)
        saved.read(.windowTitle, into: &windowTitle)
        saved.read(.textBefore, into: &textBefore)
        saved.read(.textAfter, into: &textAfter)
        saved.read(.windowContext, into: &windowContext)
        saved.read(.clipboardContext, into: &clipboardContext)
        saved.read(.ignoredTerms, into: &ignoredTerms)
        saved.read(.vocabulary, into: &vocabulary)
        saved.read(.projectSymbols, into: &projectSymbols)
        saved.read(.recentDictations, into: &recentDictations)
        saved.read(.hubContext, into: &hubContext)
        saved.read(.isSearchOrURLField, into: &isSearchOrURLField)
        saved.read(.blocksCleanup, into: &blocksCleanup)
        saved.read(.flattensNewlines, into: &flattensNewlines)
        saved.read(.formatsLists, into: &formatsLists)
        saved.read(.spokenPunctuation, into: &spokenPunctuation)
        saved.read(.numbersAsDigits, into: &numbersAsDigits)
        saved.read(.endsWithPeriod, into: &endsWithPeriod)
        saved.read(.codeSymbols, into: &codeSymbols)
        saved.read(.preserveLowercaseTerms, into: &preserveLowercaseTerms)
        saved.read(.customMode, into: &customMode)
        saved.read(.wantsCleanup, into: &wantsCleanup)
        saved.read(.cleanupTier, into: &cleanupTier)
        saved.read(.cloudModel, into: &cloudModel)
        saved.read(.useCloudInAutomatic, into: &useCloudInAutomatic)
        saved.read(.sendSurroundingContext, into: &sendSurroundingContext)
        saved.read(.cleanupTimeoutMs, into: &cleanupTimeoutMs)
    }
}

extension HubCleanupRequest {
    /// This Mac's settings for a dictation into `bundleID`, for the hub to clean it up as this Mac would; the caller adds
    /// what is around the cursor. Nil when that isn't a cloud model's work: another cleanup is chosen, Verbatim, or a
    /// denied app. The hub has the keys, so none is needed here.
    public init?(_ preferences: MacDictationPreferences, bundleID: String?) {
        let profile = preferences.resolvedProfile(forBundleID: bundleID)
        guard profile.style != .verbatim, !DictationPrivacyDenyList.isDenied(bundleID: bundleID),
              preferences.resolvedCleanupTier(forBundleID: bundleID, hasConfiguredCloudKey: true).usesCloud else { return nil }
        self.init()
        wantsCleanup = true
        style = profile.style
        options = profile.options
        flattensNewlines = profile.flattensNewlines
        vocabulary = preferences.vocabulary
        customMode = preferences.activeCustomMode
        appBundleID = bundleID
        cleanupTier = preferences.requestedCleanupTier(forBundleID: bundleID)
        cloudModel = preferences.cloudCleanup.model
        useCloudInAutomatic = preferences.cloudCleanup.useCloudInAutomatic
        sendSurroundingContext = preferences.cloudCleanup.sendSurroundingContext
        cleanupTimeoutMs = HubTranscriptionClient.pipelinedCleanupTimeoutMs(within: HubTranscriptionClient.macPipelinedDeadline)
    }
}

extension MacDictationPreferences {
    /// Whether the hub's Cohere 2B may race this Mac's own model for a dictation into `bundleID`. Only Automatic leaves
    /// the engine open (one asked for by name is never swapped), and a Mac that runs 2B itself gains nothing. Not
    /// Verbatim, whose fillers the hub leaves out, and never a denied app.
    public func mayRaceHub(runsCohere2B: Bool, bundleID: String?) -> Bool {
        engine == .automatic && !runsCohere2B
            && resolvedProfile(forBundleID: bundleID).style != .verbatim
            && !DictationPrivacyDenyList.isDenied(bundleID: bundleID)
    }
}

/// The JSON part of a finish request.
public struct HubFinishMetadata: Codable, Equatable, Sendable {
    /// `STREAM_META_MAX` in `training-pull.py`.
    static let maxBytes = 64 * 1024

    /// The language the recognizer is told.
    public var locale: String?
    /// Nil: only the raw text is wanted.
    public var cleanup: HubCleanupRequest?

    public init(locale: String? = nil, cleanup: HubCleanupRequest? = nil) {
        self.locale = locale
        self.cleanup = cleanup
    }

    /// `[uint32 big-endian length][that much UTF-8 JSON][tail]`. A dictionary too large for it leaves the cleanup to
    /// the device.
    func envelope(tail: Data) -> Data {
        var json = (try? JSONEncoder().encode(self)) ?? Data("{}".utf8)
        if json.count > Self.maxBytes { json = (try? JSONEncoder().encode(HubFinishMetadata(locale: locale))) ?? Data("{}".utf8) }
        var body = Data(capacity: 4 + json.count + tail.count)
        withUnsafeBytes(of: UInt32(json.count).bigEndian) { body.append(contentsOf: $0) }
        body.append(json)
        body.append(tail)
        return body
    }
}

/// The hub's side: formats a transcript and cleans it up with the hub's own keys and connection, for the device that
/// asked. It runs after the recognizer has let go of the GPU.
public struct HubCleanupPipeline: Sendable {
    public static let defaultTimeoutMs = 1_200
    public static let maxTimeoutMs = 2_000

    private let projectSymbols: @Sendable () async -> [String]
    private let recentDictations: RecentDictationContextStore
    private let failures: CloudCleanupFailureStore
    private let apiKeys: @Sendable (DictationCloudProvider) -> [CloudAPIKey]
    private let isCommonEnglishWord: (@Sendable (String) -> Bool)?
    private let client: CloudTextClient
    private let warn: (@Sendable (String) -> Void)?

    /// `projectSymbols`, `recentDictations` and `failures` are the hub's own. `apiKeys` must never prompt.
    public init(
        projectSymbols: @escaping @Sendable () async -> [String] = { [] },
        recentDictations: RecentDictationContextStore,
        failures: CloudCleanupFailureStore,
        apiKeys: @escaping @Sendable (DictationCloudProvider) -> [CloudAPIKey],
        isCommonEnglishWord: (@Sendable (String) -> Bool)? = nil,
        client: CloudTextClient = CloudTextClient(),
        warn: (@Sendable (String) -> Void)? = nil
    ) {
        self.projectSymbols = projectSymbols
        self.recentDictations = recentDictations
        self.failures = failures
        self.apiKeys = apiKeys
        self.isCommonEnglishWord = isCommonEnglishWord
        self.client = client
        self.warn = warn
    }

    /// Opens the connection to the provider the next cleanup will ask, while the owner is still speaking.
    public func prewarm(primary: CloudTextModel, isAutomatic: Bool) {
        let model = CloudCleanupFailover.prewarmModel(
            primary: primary, isAutomatic: isAutomatic, failures: failures, apiKeys: apiKeys
        )
        if let model { CloudTextClient.openConnection(for: model) }
    }

    /// Nil when the device didn't ask for a cloud cleanup, or its text may not have one: it gets the raw text alone.
    public func run(_ text: String, for request: HubCleanupRequest) async -> HubPipelinedCleanup? {
        guard request.wantsCleanup, request.style != .verbatim, !request.blocksCleanup,
              HubCleanupRequest.usesCloud(tier: request.cleanupTier, useCloudInAutomatic: request.useCloudInAutomatic),
              request.appBundleID == nil || !DictationPrivacyDenyList.isDenied(bundleID: request.appBundleID) else { return nil }
        let isAutomatic = request.cleanupTier == .automatic
        // A model asked for by name is that one or none.
        guard let model = request.cloudModel ?? (isAutomatic ? .gemini35FlashLite : nil) else { return nil }

        let started = ContinuousClock.now
        let deadline = Duration.milliseconds(min(max(request.cleanupTimeoutMs ?? Self.defaultTimeoutMs, 0), Self.maxTimeoutMs))
        let isCommonWord = DictationLanguageCode.code(request.locale) == "en" ? isCommonEnglishWord : nil
        let mine = await projectSymbols()
        let symbols = request.projectSymbols + mine.filter { !request.projectSymbols.contains($0) }
        let hub = request.hubContext?.ignoring(request.ignoredTerms)
        let formatted = SoundAlikeSpelling.restoringEmails(
            request.vocabulary.terms + (hub?.autoDomainTerms ?? []),
            in: DictationFormatter.format(
                text, style: request.style, vocabulary: request.vocabulary, options: request.options,
                projectSymbols: symbols, isCommonWord: isCommonWord
            ),
            language: request.locale, isCommonWord: isCommonWord
        )
        let elsewhere = recentDictations.recent(with: hub?.recentDictations ?? [])
        let recents = elsewhere.filter { !request.recentDictations.contains($0) } + request.recentDictations
        var asking = DictationCleanupRequest(
            text: formatted,
            style: request.style,
            appBundleID: request.appBundleID,
            vocabulary: request.vocabulary,
            textBefore: request.textBefore,
            textAfter: request.textAfter,
            customMode: request.customMode,
            appName: request.appName,
            windowTitle: request.windowTitle,
            recentDictations: Array(recents.suffix(RecentDictationContextStore.maxEntries)),
            projectSymbols: symbols,
            domainPhrases: hub?.domainPhrases ?? [],
            activeWorkContext: hub?.activeWorkContext
        )
        asking.activeThreadSnippet = hub?.activeT3Snippet
        asking.windowContext = request.windowContext
        asking.clipboardContext = request.clipboardContext
        asking.autoDomainTerms = hub?.autoDomainTerms ?? []
        let cleanup = DictationCleanup(
            asking,
            options: request.options,
            projectSymbols: symbols,
            isSearchOrURLField: request.isSearchOrURLField,
            isCommonWord: isCommonWord
        )

        let asked = Mutex<(model: CloudTextModel?, provider: DictationCloudProvider?, httpStatus: Int?)>((nil, nil, nil))
        let stage = CloudFailoverCleanupStage(
            config: DictationCloudCleanupConfig(
                model: model,
                timeoutMs: deadline.milliseconds,
                sendSurroundingContext: request.sendSurroundingContext,
                useCloudInAutomatic: request.useCloudInAutomatic
            ),
            isAutomatic: isAutomatic,
            // Checked above; the iPhone can't name the app.
            extraDeniedBundleIDs: nil,
            apiKeys: apiKeys,
            failures: failures,
            client: client,
            warn: warn,
            onModelOutcome: { model, outcome in
                asked.withLock { asked in
                    asked.model = model
                    guard case .failure(let error) = outcome, let status = CloudTextError.httpStatus(of: error) else {
                        asked.provider = asked.httpStatus == nil ? model.provider : asked.provider
                        return
                    }
                    (asked.provider, asked.httpStatus) = (model.provider, status)
                }
            }
        )
        let result = await cleanup.run(stage, deadline: deadline - started.duration(to: .now))
        guard !Task.isCancelled else { return nil }
        recentDictations.record(result.text, isSecureTarget: false, appBundleID: request.appBundleID)

        // A line break typed into a terminal would run a command.
        let flattens = request.flattensNewlines || (result.outcome == .applied && MacDictationPreferences().flattensCleanupReply(
            forBundleID: request.appBundleID, windowTitle: request.windowTitle
        ))
        let isFinal = result.outcome == .applied || result.outcome == .skipped
        let heard = asked.withLock { $0 }
        var failure = isFinal ? nil : CloudCleanupFailover.failure(
            label: result.reason, primary: model, isAutomatic: isAutomatic, failures: failures, apiKeys: apiKeys
        )
        failure?.creditFix = "Add credit, Retry on hub"
        let isPaused = failure?.isAccountProblem == true
        let fallbackToLocal = result.outcome == .timedOut
            || isPaused
            || result.error.map(AutomaticCleanupStage.isUnavailable) == true
        return HubPipelinedCleanup(
            formattedText: formatted,
            cleanedText: !isFinal ? nil : flattens ? DictationPipeline.flattenedToOneLine(result.text) : result.text,
            engine: result.outcome == .skipped ? nil : (heard.model ?? model).rawValue,
            status: result.outcome,
            ms: result.milliseconds,
            reason: result.reason,
            rejectedText: result.rejectedText,
            provider: heard.provider,
            httpStatus: heard.httpStatus,
            isPaused: isPaused,
            failure: failure,
            fallbackToLocal: fallbackToLocal,
            context: result.outcome == .skipped ? .init() : .init(
                cleanup.request, includesSurroundingContext: request.sendSurroundingContext
            )
        )
    }
}
#endif
