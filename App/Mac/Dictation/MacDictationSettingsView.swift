#if os(macOS)
import AfterwordCore
import AppKit
import AVFoundation
import SwiftUI

// CONTRACT (v2.1 Mac push-to-talk). Owner: UI agent. API is frozen.

/// Settings → Dictation.
struct MacDictationSettingsView: View {
    @ObservedObject var controller: MacDictationController
    @ObservedObject private var fastLocal = MacCleanupTaggerService.shared
    var transcription: TranscriptionCoordinator? = nil
    /// For the "Show all models" switch shared with Transcription settings.
    @ObservedObject var settings: AfterwordSettings

    @State private var newTerm = ""
    @State private var newReplacementFrom = ""
    @State private var newReplacementTo = ""
    @State private var apiKeyInput = ""
    @State private var newModeName = ""
    @State private var newModePrompt = ""
    @State private var showsAppStyles = false
    @State private var showsCustomModes = false
    @State private var showsAllHistory = false
    @State private var showsAdvanced = false
    @State private var confirmsClearHistory = false
    @State private var confirmsPurgeDiagnostics = false
    @State private var appInfo: [String: MacDictationAppInfo] = [:]

    private static let compactHistoryLimit = 5
    private static let visibleHistoryLimit = 50

    private static let retentionOptions: [(days: Int, label: String)] = [
        (7, "1 Week"),
        (30, "30 Days"),
        (90, "90 Days"),
        (365, "1 Year"),
    ]

    /// Locales offered for dictation; Parakeet models filter this to the languages they support.
    private static let localeCandidates = [
        "en_US", "en_GB", "en_AU", "de_DE", "fr_FR", "es_ES", "es_MX", "it_IT", "pt_BR", "pt_PT",
        "nl_NL", "pl_PL", "sv_SE", "da_DK", "fi_FI", "cs_CZ", "uk_UA", "ru_RU", "ja_JP", "ko_KR", "zh_CN",
    ]

    private var preferences: MacDictationPreferences { controller.preferences }

    private var permissionsAllGranted: Bool {
        controller.permissions.accessibility
            && controller.permissions.microphone == .authorized
            && !controller.permissions.needsInputMonitoring
    }

    var body: some View {
        Form {
            statusSection
            if !permissionsAllGranted {
                permissionsSection
            }
            shortcutSection
            engineSection
            styleSection
            cleanupAndModesSection
            dictionarySection
            historySection
            #if AFTERWORD_OWNER_BUILD
            MacTrainingSettingsSection()
            #endif
            advancedSection
        }
        .formStyle(.grouped)
        .onAppear {
            controller.refreshPermissions()
            controller.refreshDiagnosticsSummary()
            if !preferences.customModes.isEmpty { showsCustomModes = true }
        }
        // Coming back from System Settings after granting a permission.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.refreshPermissions()
        }
        .task { appInfo = MacDictationAppInfo.lookup(bundleIDs: Array(effectiveAppProfiles.keys)) }
        .confirmationDialog("Clear Dictation History?", isPresented: $confirmsClearHistory, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { controller.clearHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every saved dictation on this Mac is deleted. This can't be undone.")
        }
        .confirmationDialog("Delete Local Diagnostics?", isPresented: $confirmsPurgeDiagnostics, titleVisibility: .visible) {
            Button("Delete All Diagnostics", role: .destructive) { controller.purgeDiagnostics() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes all locally captured Mac dictation diagnostic logs and audio clips.")
        }
    }

    // MARK: - Status

    private var statusSection: some View {
        let status = MacDictationStatusSummary(controller: controller)
        return Section {
            Toggle("Enable Dictation", isOn: $controller.preferences.isEnabled)
            LabeledContent("Status") {
                HStack(spacing: 6) {
                    Image(systemName: status.symbol)
                        .foregroundStyle(status.tint)
                    Text(status.title)
                        .foregroundStyle(.secondary)
                }
            }
            if let detail = status.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if permissionsAllGranted {
                LabeledContent("Permissions") {
                    MacPill(text: "Accessibility & Mic Ready", symbol: "checkmark", tint: .green)
                }
            }
            if controller.permissions.secureInputActive {
                warning("Secure keyboard entry is on in another app; the hotkey can't work until it's off.")
            }
        } footer: {
            footnote("Dictate into any app with a hotkey. Audio stays in memory and is never saved, added to your library, or synced.")
        }
    }

    // MARK: - Permissions

    private var permissionsSection: some View {
        Section {
            LabeledContent {
                if controller.permissions.accessibility {
                    MacPill(text: "Granted", symbol: "checkmark", tint: .green)
                } else {
                    Button("Grant…") { controller.requestAccessibility() }
                        .controlSize(.small)
                }
            } label: {
                Text("Accessibility")
                Text("For the hotkey and typing into other apps")
            }

            LabeledContent {
                microphoneControl
            } label: {
                Text("Microphone")
                Text("To hear you while you hold the hotkey")
            }

            if controller.permissions.needsInputMonitoring {
                LabeledContent {
                    Button("Grant…") { controller.requestInputMonitoring() }
                        .controlSize(.small)
                } label: {
                    Text("Input Monitoring")
                    Text("macOS is withholding key presses: Space to mute, Escape, and shortcuts need it")
                }
            }
        } header: {
            HStack {
                Text("Permissions")
                Spacer()
                Button {
                    controller.refreshPermissions()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Check permissions again")
            }
        } footer: {
            footnote("macOS ties Accessibility to the app's signature, so grant it to a signed build (the installed Afterword) for it to stick across updates.")
        }
    }

    @ViewBuilder
    private var microphoneControl: some View {
        switch controller.permissions.microphone {
        case .authorized:
            MacPill(text: "Granted", symbol: "checkmark", tint: .green)
        case .denied, .restricted:
            HStack(spacing: 8) {
                MacPill(text: "Denied", symbol: "xmark", tint: .red)
                Button("Open Settings…") { MacDictationPermissions.openMicrophoneSettings() }
                    .controlSize(.small)
            }
        case .notDetermined:
            Button("Allow…") {
                Task { await controller.requestMicrophone() }
            }
            .controlSize(.small)
        @unknown default:
            Button("Allow…") {
                Task { await controller.requestMicrophone() }
            }
            .controlSize(.small)
        }
    }

    // MARK: - Shortcut

    private var shortcutSection: some View {
        Section("Shortcut") {
            Picker("Hotkey", selection: $controller.preferences.hotkey) {
                ForEach(PushToTalkHotkey.allCases) { hotkey in
                    Text(hotkey.displayName).tag(hotkey)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Picker("Activation", selection: $controller.preferences.activation) {
                    ForEach(PushToTalkActivation.allCases) { activation in
                        Text(activation.displayName).tag(activation)
                    }
                }
                caption(preferences.activation.shortDescription)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Hold Space to Mute", isOn: $controller.preferences.holdSpaceToMute)
                caption("While dictating, hold Space to pause the microphone and release it to carry on. A quick tap still types a space.")
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $controller.preferences.pasteLastShortcutEnabled) {
                    HStack(spacing: 6) {
                        Text("Paste Last Dictation")
                        MacDictationKeycap(controller.pasteLastShortcutDisplay)
                    }
                }
                caption("Pastes your most recent dictation into the focused app, for when one lands in the wrong place.")
                if preferences.isEnabled, preferences.pasteLastShortcutEnabled, !controller.isPasteLastShortcutRegistered {
                    warning("\(controller.pasteLastShortcutDisplay) isn't available; another app may be using it. Paste Last is still in the menu bar.")
                }
            }
        }
    }

    // MARK: - Engine

    private var engineSection: some View {
        let resolved = controller.resolvedEngineChoice
        return Section {
            Picker("Engine", selection: $controller.preferences.engine) {
                ForEach(MacDictationEngineChoice.allCases) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }

            if preferences.engine == .automatic {
                LabeledContent("Active Model") {
                    Text(activeModelSummary(resolved))
                        .foregroundStyle(.secondary)
                }
                if MacChipClass.current.prefersFastDictationModel {
                    if !controller.installedCohereVariants.contains(CohereModelCatalog.cohereNanoID) {
                        inlineCohereDownloadRow(
                            variant: CohereModelCatalog.cohereNanoID,
                            title: "Download Cohere 2.0 Nano",
                            detail: "Fast push-to-talk on this Mac: Cohere 2.0 (2B) gets slow on its GPU past a few seconds of speech, and Nano makes only about one more error per 150 words."
                        )
                    }
                } else if !controller.installedCohereVariants.contains(CohereModelCatalog.cohere2BID) {
                    inlineCohereDownloadRow(
                        variant: CohereModelCatalog.cohere2BID,
                        title: "Upgrade to Cohere 2.0 (2B)",
                        detail: "Fewest errors of any local model, on the GPU with no Neural Engine contention."
                    )
                }
                if let ref = resolvedRef { engineGuide(ref) }
            } else if preferences.engine == .parakeet {
                let shown = Set(pushToTalkList.visible.map(\.ref))
                Picker("Model", selection: $controller.preferences.parakeetVariant) {
                    ForEach(ParakeetModelCatalog.presets.filter { shown.contains(.parakeet($0.id)) }) { preset in
                        let installed = controller.installedParakeetVariants.contains(preset.id)
                        Text(installed ? preset.displayName : "\(preset.displayName) — Not Downloaded")
                            .tag(preset.id)
                    }
                    if ParakeetModelCatalog.preset(for: preferences.parakeetVariant) == nil {
                        Text(preferences.parakeetVariant).tag(preferences.parakeetVariant)
                    }
                }
                if !controller.installedParakeetVariants.contains(preferences.parakeetVariant) {
                    inlineParakeetDownloadRow(variant: preferences.parakeetVariant)
                }
                engineGuide(.parakeet(preferences.parakeetVariant))
            } else if let cohereVariant = preferences.engine.cohereVariantID {
                if !controller.installedCohereVariants.contains(cohereVariant) {
                    inlineCohereDownloadRow(
                        variant: cohereVariant,
                        title: "Download \(CohereModelCatalog.shortName(for: cohereVariant))",
                        detail: "Required to use this engine offline on this Mac."
                    )
                } else {
                    let backendLabel = controller.installedCohereBackends[cohereVariant]?.displayName ?? "Core ML"
                    caption("Running on \(backendLabel), 14 languages.")
                }
                engineGuide(.cohere(cohereVariant))
            }

            Picker("Language", selection: $controller.preferences.localeIdentifier) {
                Text("Automatic").tag("")
                Divider()
                ForEach(localeOptions, id: \.self) { identifier in
                    Text(Self.localeName(identifier)).tag(identifier)
                }
            }
            if let unsupported = unsupportedLocaleMessage {
                warning(unsupported)
            }

            LabeledContent("Engine Status") {
                HStack(spacing: 8) {
                    Text(controller.engineStatus)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                    Button("Reload") { controller.reloadEngine() }
                        .controlSize(.small)
                        .help("Load the dictation engine again")
                }
            }
            LabeledContent("Active Microphone") {
                HStack(spacing: 6) {
                    Text(controller.activeMicrophoneName ?? "System Default")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if controller.activeMicrophoneIsBluetooth {
                        MacPill(text: "Bluetooth", symbol: "wave.3.right", tint: .blue)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Whisper Mode", isOn: $controller.preferences.whisperMode)
                caption("For very quiet or whispered speech (e.g. close-talk earbuds or AirPods). Bypasses speech-energy gates, records the full release tail, allows Bluetooth headset microphones, and keeps cleanup conservative.")
            }
            Button("Compare models\u{2026}") {
                MacSettingsNavigation.shared.requestedFrontierJob = .pushToTalk
                MacSettingsNavigation.shared.requestedTab = .transcription
            }
            .help("Open the Speed vs accuracy chart for push-to-talk in Transcription settings")
            Toggle("Show all models", isOn: $settings.showAllModels)
                .help("Lists every Parakeet model in the picker, including ones another model beats on both speed and accuracy. Hiding never changes your choice.")
        } header: {
            Text("Engine")
        } footer: {
            footnote(MacChipClass.current.prefersFastDictationModel
                ? "Automatic uses the best model already installed on this Mac and keeps it warm. On this Mac's GPU it takes Cohere 2.0 Nano before Cohere 2.0 (2B), then Parakeet, then Apple Speech: 2B is accurate but slow for push-to-talk here."
                : "Automatic uses the best model already installed on this Mac (Cohere 2.0 → Nano → Parakeet → Apple Speech) and keeps it warm so dictation starts immediately.")
        }
    }

    /// The model Automatic or an explicit choice resolves to, as a benchmark reference.
    private var resolvedRef: ASRModelRef? {
        let resolved = controller.resolvedEngineChoice
        switch resolved.engine {
        case .cohere2B, .cohereNano: return resolved.engine.cohereVariantID.map { .cohere($0) }
        case .parakeet: return .parakeet(resolved.parakeetVariant)
        case .appleSpeech, .automatic: return .appleSpeech
        }
    }

    /// Push-to-talk models judged on this Mac's measurements: the frontier plus whatever is selected,
    /// installed, or needed for the vocabulary booster stays visible.
    private var pushToTalkList: ModelChoiceList {
        var pinned: Set<ASRModelRef> = [.parakeet(preferences.parakeetVariant)]
        if let resolvedRef { pinned.insert(resolvedRef) }
        pinned.formUnion(controller.installedParakeetVariants.map { .parakeet($0) })
        pinned.formUnion(controller.installedCohereVariants.map { .cohere($0) })
        if let variant = transcription?.downloadingParakeetVariant { pinned.insert(.parakeet(variant)) }
        if let variant = transcription?.downloadingCohereVariant { pinned.insert(.cohere(variant)) }
        if preferences.vocabularyBoostingEnabled { pinned.insert(.parakeet(ParakeetModelCatalog.fluidSpeechProID)) }
        let models = CohereModelCatalog.presets.map { ASRModelRef.cohere($0.id) }
            + ParakeetModelCatalog.presets.map { .parakeet($0.id) } + [.appleSpeech]
        return ModelChoiceBuilder.build(
            job: .pushToTalk,
            models: models,
            device: ModelBenchmarks.bundled.device(platform: "macOS"),
            locale: preferences.localeIdentifier.isEmpty ? nil : Locale(identifier: preferences.localeIdentifier),
            pinned: pinned,
            showAll: settings.showAllModels
        )
    }

    /// "Use when" and the measured verdict for the engine in use.
    @ViewBuilder
    private func engineGuide(_ ref: ASRModelRef) -> some View {
        let list = pushToTalkList
        if let choice = list.all.first(where: { $0.ref == ref }) {
            ModelChoiceCaption(choice: choice, list: list)
        }
    }

    private func activeModelSummary(_ resolved: (engine: MacDictationEngineChoice, parakeetVariant: String)) -> String {
        switch resolved.engine {
        case .cohere2B:
            let backend = controller.installedCohereBackends[CohereModelCatalog.cohere2BID]?.displayName
            return backend.map { "Cohere 2.0 (2B · \($0))" } ?? "Cohere 2.0 (2B)"
        case .cohereNano:
            let backend = controller.installedCohereBackends[CohereModelCatalog.cohereNanoID]?.displayName
            return backend.map { "Cohere 2.0 Nano (\($0))" } ?? "Cohere 2.0 Nano"
        case .parakeet:
            return ParakeetModelCatalog.shortName(for: resolved.parakeetVariant)
        case .appleSpeech, .automatic:
            return "Apple Speech (Built-in)"
        }
    }

    @ViewBuilder
    private func inlineCohereDownloadRow(variant: String, title: String, detail: String) -> some View {
        let isDownloading = transcription?.downloadingCohereVariant == variant
        let progress = transcription?.cohereDownloadProgress ?? 0
        let preset = CohereModelCatalog.preset(for: variant)
        let sizeText = CohereMetalAvailability.isSupported
            ? (preset?.metalApproximateSize ?? "")
            : (preset?.approximateSize ?? "")
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sizeText.isEmpty ? title : "\(title) (\(sizeText))")
                        .font(.callout.weight(.medium))
                    caption(detail)
                }
                Spacer(minLength: 8)
                if isDownloading {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if let transcription {
                    Button("Download") {
                        Task { await transcription.downloadCohereModel(variant: variant) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(transcription.isDownloadingAnyModel)
                }
            }
            if isDownloading {
                ProgressView(value: progress, total: 1.0)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
            if let error = transcription?.cohereDownloadError {
                warning(error)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func inlineParakeetDownloadRow(variant: String) -> some View {
        let isDownloading = transcription?.downloadingParakeetVariant == variant
        let progress = transcription?.parakeetDownloadProgress ?? 0
        let name = ParakeetModelCatalog.shortName(for: variant)
        let sizeText = ParakeetModelCatalog.preset(for: variant)?.approximateSize ?? ""
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sizeText.isEmpty ? "Download \(name)" : "Download \(name) (\(sizeText))")
                        .font(.callout.weight(.medium))
                    caption("Runs offline on Apple Neural Engine.")
                }
                Spacer(minLength: 8)
                if isDownloading {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if let transcription {
                    Button("Download") {
                        Task { await transcription.downloadParakeetModel(variant: variant) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(transcription.isDownloadingAnyModel)
                }
            }
            if isDownloading {
                ProgressView(value: progress, total: 1.0)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
            if let error = transcription?.parakeetDownloadError {
                warning(error)
            }
        }
        .padding(.vertical, 2)
    }

    private var localeOptions: [String] {
        var options = Self.localeCandidates
        let resolved = controller.resolvedEngineChoice
        if resolved.engine == .parakeet {
            options = options.filter {
                ParakeetModelCatalog.supportsLocale(Locale(identifier: $0), for: resolved.parakeetVariant)
            }
        } else if resolved.engine.cohereVariantID != nil {
            options = options.filter {
                CohereModelCatalog.supportsLocale(Locale(identifier: $0))
            }
        }
        let current = preferences.localeIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty, !options.contains(current) {
            options.insert(current, at: 0)
        }
        return options
    }

    private var unsupportedLocaleMessage: String? {
        guard let locale = preferences.locale else { return nil }
        let resolved = controller.resolvedEngineChoice
        if resolved.engine == .parakeet,
           !ParakeetModelCatalog.supportsLocale(locale, for: resolved.parakeetVariant) {
            return "\(ParakeetModelCatalog.shortName(for: resolved.parakeetVariant)) doesn't support \(Self.localeName(locale.identifier)). Choose Automatic or another language."
        }
        if let cohereVariant = resolved.engine.cohereVariantID, !CohereModelCatalog.supportsLocale(locale) {
            return "\(CohereModelCatalog.shortName(for: cohereVariant)) doesn't support \(Self.localeName(locale.identifier)). Choose Automatic or another language."
        }
        return nil
    }

    private static func localeName(_ identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    // MARK: - Style

    private var styleSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Picker("Default Style", selection: $controller.preferences.style) {
                    ForEach(DictationStyle.allCases) { style in
                        Label(style.displayName, systemImage: style.symbolName).tag(style)
                    }
                }
                caption(preferences.style.shortDescription)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Per-App Styles", isOn: $controller.preferences.perAppProfiles)
                caption("AI prompt boxes and terminals get clean text without a final period (terminals on one line), chat apps get Casual, and Mail gets Polished.")
            }

            DisclosureGroup(isExpanded: $showsAppStyles) {
                ForEach(sortedAppProfiles, id: \.bundleID) { item in
                    appProfileRow(bundleID: item.bundleID, profile: item.profile)
                }
            } label: {
                HStack {
                    Text("App Styles")
                    Spacer()
                    Text("\(effectiveAppProfiles.count) apps")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!preferences.perAppProfiles)
        } header: {
            Text("Style")
        }
    }

    /// Built-in profiles with the user's overrides on top.
    private var effectiveAppProfiles: [String: DictationAppProfile] {
        DictationAppProfiles.builtInDefaults.merging(preferences.appProfiles.overrides) { _, override in override }
    }

    private var sortedAppProfiles: [(bundleID: String, profile: DictationAppProfile)] {
        effectiveAppProfiles
            .map { (bundleID: $0.key, profile: $0.value) }
            .sorted { lhs, rhs in
                let lhsGroup = Self.profileGroupOrder(lhs.profile)
                let rhsGroup = Self.profileGroupOrder(rhs.profile)
                if lhsGroup != rhsGroup { return lhsGroup < rhsGroup }
                return appName(for: lhs.bundleID).localizedStandardCompare(appName(for: rhs.bundleID)) == .orderedAscending
            }
    }

    private func appProfileRow(bundleID: String, profile: DictationAppProfile) -> some View {
        let info = appInfo[bundleID]
        let style = profile.style ?? preferences.style
        return HStack(spacing: 10) {
            Group {
                if let icon = info?.icon {
                    Image(nsImage: icon)
                        .resizable()
                } else {
                    Image(systemName: "app.dashed")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(appName(for: bundleID))
                    if preferences.appProfiles.overrides[bundleID] != nil {
                        MacPill(text: "Custom", symbol: "slider.horizontal.3", tint: .blue)
                    }
                }
                Text(bundleID)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                Label(style.displayName, systemImage: style.symbolName)
                    .labelStyle(.titleAndIcon)
                    .font(.callout)
                let options = Self.optionsDescription(
                    profile,
                    resolvedCleanup: preferences.cleanupTier == .automatic || preferences.cleanupTier == .localTagger
                        || profile.cleanupTier != nil
                        ? preferences.resolvedCleanupTier(
                            forBundleID: bundleID,
                            hasConfiguredCloudKey: controller.hasSelectedCloudAPIKey
                        )
                        : nil
                )
                if !options.isEmpty {
                    Text(options)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 1)
        .opacity(info?.isInstalled == false ? 0.65 : 1)
    }

    private func appName(for bundleID: String) -> String {
        appInfo[bundleID]?.name ?? MacDictationAppInfo.knownNames[bundleID] ?? bundleID
    }

    private static func optionsDescription(
        _ profile: DictationAppProfile,
        resolvedCleanup: DictationCleanupTier? = nil
    ) -> String {
        var parts: [String] = []
        if let resolvedCleanup {
            parts.append(resolvedCleanup.shortBadge)
        }
        if profile.endsWithPeriod == false { parts.append("No final period") }
        if profile.codeSymbols == true { parts.append("Code symbols") }
        if profile.preserveLowercaseTerms == true { parts.append("Lowercase terms") }
        if profile.flattensNewlines { parts.append("One line") }
        return parts.joined(separator: " · ")
    }

    /// Prompt boxes, terminals, chat, mail, then anything else.
    private static func profileGroupOrder(_ profile: DictationAppProfile) -> Int {
        if profile.flattensNewlines { return 1 }
        if profile.endsWithPeriod == false { return 0 }
        switch profile.style {
        case .casual: return 2
        case .polished: return 3
        default: return 4
        }
    }

    // MARK: - Insertion

    private var cleanupAndModesSection: some View {
        Section {
            Picker("Cleanup Engine", selection: $controller.preferences.cleanupTier) {
                ForEach(DictationCleanupTier.allCases) { tier in
                    Text(tier.displayName).tag(tier)
                }
            }
            .help(ModelGuide.Helper.fastLocalCleanup.useWhen)

            if preferences.mayUseLocalTagger {
                LabeledContent("Fast Local Model") {
                    HStack(spacing: 8) {
                        Text(fastLocal.statusText)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        switch fastLocal.status {
                        case .notInstalled, .failed:
                            Button(fastLocal.status == .notInstalled ? "Download" : "Retry") { fastLocal.install() }
                                .controlSize(.small)
                        case .ready:
                            Button("Remove") { fastLocal.remove() }
                                .controlSize(.small)
                        case .downloading, .preparing:
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                caption("Hex's on-device cleanup model removes ums, stutters and simple self-corrections (\u{201C}Tuesday, actually Wednesday\u{201D}) in about 3 ms, and never adds a word you didn't say. It runs in chat, mail and notes apps; coding tools, terminals, remote viewers and other apps stay on Rules Only. A one-time 30 MB download; until it's ready, dictation uses Rules Only.")
            }

            if preferences.cleanupTier.usesFoundationModels {
                LabeledContent("Apple Intelligence") {
                    Text(controller.foundationModelsStatus)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if preferences.cleanupTier == .automatic {
                    Toggle(
                        "Use Cloud AI (BYOK) in Chat & Mail",
                        isOn: $controller.preferences.cloudCleanup.useCloudInAutomatic
                    )
                }
                caption(
                    preferences.cleanupTier == .automatic
                        ? (preferences.cloudCleanup.useCloudInAutomatic
                            ? "Uses BYOK Cloud AI (text-only) in allowlisted chat, mail, and notes apps (Messages, WhatsApp, Slack, Discord, Telegram, Mail, Notes, Pages, Obsidian), while keeping coding tools, terminals, remote viewers, and all other apps on instant Rules Only."
                            : "Runs on-device Apple Foundation Models only in allowlisted chat, mail, and notes apps (Messages, WhatsApp, Slack, Discord, Telegram, Mail, Notes, Pages, Obsidian); coding tools, terminals, remote viewers, and all other apps stay on instant Rules Only.")
                        : "Runs on-device Apple Foundation Models in every non-secure app to strip fillers, resolve self-corrections, and fix context-obvious mishearings. Audio and text stay on your Mac."
                )
            }

            if preferences.cleanupTier == .localLLM {
                TextField("Endpoint URL", text: $controller.preferences.cloudCleanup.localLLMEndpoint)
                    .textFieldStyle(.roundedBorder)
                TextField("Model ID", text: $controller.preferences.cloudCleanup.localLLMModel)
                    .textFieldStyle(.roundedBorder)
                caption("Loopback-only by default (127.0.0.1 / localhost) so text stays on your Mac.")
            }

            if preferences.cleanupTier == .anthropicCloud
                || (preferences.cleanupTier == .automatic && preferences.cloudCleanup.useCloudInAutomatic) {
                let selectedProvider = preferences.cloudCleanup.model.provider
                let hasKey = controller.hasSelectedCloudAPIKey
                Picker("Cloud Model", selection: $controller.preferences.cloudCleanup.model) {
                    ForEach(DictationCloudModel.allCases) { model in
                        Text(model.displayName).tag(model)
                    }
                }
                .onChange(of: preferences.cloudCleanup.model.provider) { _, _ in
                    apiKeyInput = ""
                }
                if let missingWarning = controller.missingCloudKeyWarning {
                    warning(missingWarning)
                    if let configuredFallback = DictationCloudProvider.preferredReconciliationOrder.first(where: {
                        controller.configuredCloudProviders.contains($0)
                    }) {
                        Button("Switch to \(configuredFallback.defaultModel.displayName)") {
                            controller.preferences.cloudCleanup.model = configuredFallback.defaultModel
                        }
                        .controlSize(.small)
                    }
                }
                HStack(spacing: 8) {
                    SecureField(
                        hasKey ? "\(selectedProvider.displayName) key saved in Keychain (enter to replace)" : selectedProvider.keyPlaceholder,
                        text: $apiKeyInput
                    )
                    .textFieldStyle(.roundedBorder)
                    Button("Save") {
                        controller.saveCloudAPIKey(apiKeyInput, for: selectedProvider)
                        apiKeyInput = ""
                    }
                    .controlSize(.small)
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if hasKey {
                        Button("Clear", role: .destructive) {
                            controller.clearCloudAPIKey(for: selectedProvider)
                        }
                        .controlSize(.small)
                    }
                }
                Toggle(
                    "Sync API keys via iCloud Keychain",
                    isOn: Binding(
                        get: { preferences.cloudCleanup.syncKeyInICloudKeychain },
                        set: { controller.updateCloudKeychainSync($0) }
                    )
                )
                Toggle(
                    "Send surrounding text around cursor",
                    isOn: $controller.preferences.cloudCleanup.sendSurroundingContext
                )
                caption(
                    preferences.cleanupTier == .anthropicCloud
                        ? "Applies to every non-denied app. Choose Automatic with \"Use Cloud AI in Chat & Mail\" to keep Terminal, Xcode, T3 Code, and remote viewers on instant Rules Only."
                        : "Text-only opt-in (audio never leaves your Mac). Keys stay in Keychain per provider. Password managers and secure fields are always blocked; offline or refusal falls back to on-device rules."
                )
            }

            Toggle("Select-to-Rewrite Edit Mode", isOn: $controller.preferences.editModeEnabled)
            caption(
                preferences.editModeEnabled
                    ? "Highlight text in a non-secure app, hold your hotkey, and speak an instruction to rewrite it in place. Never runs in terminals."
                    : "Off by default: dictating with text selected replaces it literally with what you said."
            )

            DisclosureGroup(isExpanded: $showsCustomModes) {
                Picker(
                    "Active Mode",
                    selection: Binding(
                        get: { preferences.activeCustomModeID },
                        set: { controller.preferences.activeCustomModeID = $0 }
                    )
                ) {
                    Text("None (Use Per-App Style)").tag(Optional<UUID>.none)
                    ForEach(preferences.customModes) { mode in
                        Text(mode.name).tag(Optional(mode.id))
                    }
                }

                if preferences.customModes.isEmpty {
                    Button("Add Starter Modes (Tight Prose, Concise Email, Code & Prompt)") {
                        controller.addStarterCustomModes()
                    }
                    .controlSize(.small)
                } else {
                    ForEach(preferences.customModes) { mode in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mode.name).font(.callout.weight(.medium))
                                Text(mode.systemPrompt)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                controller.removeCustomMode(id: mode.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove custom mode")
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    TextField("New mode name", text: $newModeName)
                        .textFieldStyle(.roundedBorder)
                    HStack(spacing: 8) {
                        TextField("Prompt instruction…", text: $newModePrompt)
                            .textFieldStyle(.roundedBorder)
                        Button("Add Mode") {
                            controller.addCustomMode(name: newModeName, prompt: newModePrompt)
                            newModeName = ""
                            newModePrompt = ""
                        }
                        .controlSize(.small)
                        .disabled(
                            newModeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || newModePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }
                }
            } label: {
                HStack {
                    Text("Custom Modes")
                    Spacer()
                    Text(preferences.activeCustomMode?.name ?? (preferences.customModes.isEmpty ? "None" : "\(preferences.customModes.count) saved"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Cleanup & Rewrite")
        } footer: {
            footnote("Rules Only is fastest (<10 ms). Apple Intelligence runs on-device; Cloud AI is strictly opt-in text-only.")
        }
    }

    private var tailPaddingBinding: Binding<Double> {
        Binding(
            get: { Double(controller.preferences.effectiveTailPaddingMs) },
            set: { newValue in
                let snapped = Int((newValue / 25).rounded()) * 25
                let clamped = min(max(snapped, 0), 500)
                if clamped != controller.preferences.tailPaddingMs {
                    controller.preferences.tailPaddingMs = clamped
                }
            }
        )
    }

    // MARK: - Personal Dictionary

    private var dictionarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("Words & Names")
                let terms = preferences.vocabulary.terms
                if terms.isEmpty {
                    caption("Add names, product terms, and jargon the engine should listen for and spell your way.")
                } else {
                    MacDictationFlowLayout(spacing: 6) {
                        ForEach(Array(terms.enumerated()), id: \.offset) { index, term in
                            MacDictationTermChip(term: term) { removeTerm(at: index) }
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField("Word or name", text: $newTerm, prompt: Text("Add a word or name"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addTerms)
                    Button("Add", action: addTerms)
                        .disabled(newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 8) {
                Text("Replacements")
                let replacements = preferences.vocabulary.replacements
                if replacements.isEmpty {
                    caption("Swap what's heard for what you want written, like \"post gress\" → \"Postgres\".")
                } else {
                    VStack(spacing: 0) {
                        ForEach(replacements) { replacement in
                            replacementRow(replacement)
                            if replacement.id != replacements.last?.id {
                                Divider()
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                HStack(spacing: 8) {
                    TextField("Heard", text: $newReplacementFrom, prompt: Text("When I say"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addReplacement)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                    TextField("Written", text: $newReplacementTo, prompt: Text("Write"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addReplacement)
                    Button("Add", action: addReplacement)
                        .disabled(!canAddReplacement)
                }
            }
            .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Pinned Project Folders")
                    Spacer()
                    if controller.isScanningProjects {
                        ProgressView().controlSize(.mini)
                    } else if !controller.projectSymbols.isEmpty {
                        MacPill(
                            text: "\(controller.projectSymbols.count) symbols",
                            symbol: "chevron.left.forwardslash.chevron.right",
                            tint: .blue
                        )
                    }
                    if !preferences.pinnedProjectPaths.isEmpty {
                        Button {
                            controller.rescanPinnedProjects()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("Rescan pinned project folders")
                    }
                    Button("Add Folder…", action: pickPinnedProjectFolder)
                        .controlSize(.small)
                }
                if !controller.syncedProjectSymbols.isEmpty {
                    let synced = controller.syncedProjectSymbols.values.sorted { $0.hostLabel < $1.hostLabel }
                    let hosts = synced.map { $0.hostLabel.isEmpty ? "another Mac" : $0.hostLabel }
                    let count = synced.reduce(0) { $0 + $1.symbols.count }
                    caption("Also using \(count) symbols synced via iCloud from \(ListFormatter.localizedString(byJoining: hosts)) (names only; no paths or files).")
                }
                if preferences.pinnedProjectPaths.isEmpty {
                    caption("Pin code repositories to bias multi-part file and type names (respects .gitignore; single common words are ignored). Symbol names, never paths, sync to your other Macs.")
                } else {
                    VStack(spacing: 0) {
                        ForEach(preferences.pinnedProjectPaths, id: \.self) { path in
                            HStack(spacing: 8) {
                                Image(systemName: "folder")
                                    .foregroundStyle(.secondary)
                                Text((path as NSString).abbreviatingWithTildeInPath)
                                    .font(.callout.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                Button {
                                    controller.preferences.pinnedProjectPaths.removeAll { $0 == path }
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .help("Remove folder")
                            }
                            .padding(.vertical, 5)
                            if path != preferences.pinnedProjectPaths.last { Divider() }
                        }
                    }
                    .padding(.horizontal, 8)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .padding(.vertical, 2)

            if controller.resolvedEngineChoice.engine == .parakeet || controller.isVocabularyBoostInstalled {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Acoustic Vocabulary Boosting (Parakeet)", isOn: $controller.preferences.vocabularyBoostingEnabled)
                        .help(ModelGuide.Helper.vocabularyBooster.useWhen)
                        .disabled(!controller.isVocabularyBoostInstalled)
                    HStack(spacing: 8) {
                        Text("Booster Model")
                            .font(.callout)
                        Text(MacVocabularyBooster.approximateModelSizeLabel)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if controller.isDownloadingVocabularyBoost {
                            ProgressView(value: controller.vocabularyBoostDownloadProgress)
                                .progressViewStyle(.linear)
                                .frame(width: 110)
                                .controlSize(.small)
                            Text("\(Int((controller.vocabularyBoostDownloadProgress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else if controller.isVocabularyBoostInstalled {
                            MacPill(text: "Ready", symbol: "checkmark", tint: .green)
                            Button(role: .destructive) {
                                Task { await controller.removeVocabularyBoostModel() }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove vocabulary boosting model")
                        } else {
                            Button("Download") {
                                Task { await controller.downloadVocabularyBoostModel() }
                            }
                            .controlSize(.small)
                        }
                    }
                    if let error = controller.vocabularyBoostError {
                        warning(error)
                    }
                    caption("Improves recognition of custom dictionary words and project symbols when using Parakeet. Skipped automatically on ordinary prose.")
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Personal Dictionary")
        } footer: {
            footnote("Words and replacements sync through your private iCloud Library zone (never audio) to Mac and iPhone. Prompt and terminal profiles also apply spoken code symbols and keep lowercase dictionary terms lowercase.")
        }
    }

    private func pickPinnedProjectFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Pin Folder"
        if panel.runModal() == .OK, let url = panel.url {
            let path = url.standardizedFileURL.path
            if !controller.preferences.pinnedProjectPaths.contains(path) {
                controller.preferences.pinnedProjectPaths.append(path)
            }
        }
    }

    private func replacementRow(_ replacement: DictationReplacement) -> some View {
        HStack(spacing: 8) {
            Text(replacement.from)
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundStyle(.secondary)
            if replacement.to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("(removed)")
                    .foregroundStyle(.secondary)
            } else {
                Text(replacement.to)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if replacement.isTooLong {
                MacPill(text: "Over \(DictationVocabulary.maxReplacementWords) words", symbol: "exclamationmark.triangle", tint: .orange)
            } else if !replacement.isUsable {
                MacPill(text: "Has no effect", symbol: "exclamationmark.triangle", tint: .orange)
            }
            Button {
                removeReplacement(id: replacement.id)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove replacement")
            .accessibilityLabel("Remove replacement \(replacement.from)")
        }
        .padding(.vertical, 6)
    }

    private var canAddReplacement: Bool {
        let from = newReplacementFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        return !from.isEmpty && from != newReplacementTo.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Adds the typed term; commas or new lines add several at once.
    private func addTerms() {
        let candidates = newTerm
            .split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return }
        var terms = controller.preferences.vocabulary.terms
        var known = Set(terms.map { $0.lowercased() })
        for candidate in candidates where known.insert(candidate.lowercased()).inserted {
            terms.append(candidate)
        }
        if terms != controller.preferences.vocabulary.terms {
            controller.preferences.vocabulary.terms = terms
        }
        newTerm = ""
    }

    private func removeTerm(at index: Int) {
        guard controller.preferences.vocabulary.terms.indices.contains(index) else { return }
        controller.preferences.vocabulary.terms.remove(at: index)
    }

    private func addReplacement() {
        guard canAddReplacement else { return }
        let from = newReplacementFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        let to = newReplacementTo.trimmingCharacters(in: .whitespacesAndNewlines)
        var replacements = controller.preferences.vocabulary.replacements
        if let index = replacements.firstIndex(where: { $0.from.caseInsensitiveCompare(from) == .orderedSame }) {
            replacements[index].to = to
        } else {
            replacements.append(DictationReplacement(from: from, to: to))
        }
        controller.preferences.vocabulary.replacements = replacements
        newReplacementFrom = ""
        newReplacementTo = ""
    }

    private func removeReplacement(id: UUID) {
        controller.preferences.vocabulary.replacements.removeAll { $0.id == id }
    }

    // MARK: - History

    private var historySection: some View {
        let entries = controller.history.entries
        let limit = showsAllHistory ? Self.visibleHistoryLimit : Self.compactHistoryLimit
        return Section {
            if entries.isEmpty {
                HStack {
                    Spacer()
                    VStack(spacing: 4) {
                        Image(systemName: "text.bubble")
                            .font(.title3)
                            .foregroundStyle(.tertiary)
                        Text("No dictations yet")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 8)
            } else {
                ForEach(entries.prefix(limit)) { entry in
                    MacDictationHistoryRow(
                        entry: entry,
                        copy: { controller.copy(entry) },
                        paste: { controller.paste(entry) },
                        delete: { controller.deleteHistoryEntry(id: entry.id) }
                    )
                }
                if entries.count > Self.compactHistoryLimit {
                    Button(showsAllHistory ? "Show Less" : "Show All (\(min(entries.count, Self.visibleHistoryLimit)))") {
                        showsAllHistory.toggle()
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            HStack {
                Text("Recent Dictations")
                Spacer()
                Button("Clear…", role: .destructive) { confirmsClearHistory = true }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .disabled(entries.isEmpty)
            }
        } footer: {
            footnote("Text only, kept locally on this Mac and never synced. Paste Last works from this list.")
        }
    }

    // MARK: - Advanced

    private var advancedSection: some View {
        let stats = controller.latency
        return Section {
            DisclosureGroup(isExpanded: $showsAdvanced) {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Insertion Method", selection: $controller.preferences.insertion) {
                        ForEach(MacInsertionMethod.allCases) { method in
                            Text(method.displayName).tag(method)
                        }
                    }
                    caption(preferences.insertion.shortDescription)
                }
                Toggle("Restore Clipboard After Pasting", isOn: $controller.preferences.restoreClipboard)
                Toggle("Show Floating Pill (HUD)", isOn: $controller.preferences.showsHUD)

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Keep Microphone Warm", isOn: $controller.preferences.keepMicrophoneWarm)
                    caption("Starts instantly, but keeps the mic indicator on and AirPods in call quality. Off, the mic starts when you press the hotkey.")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Use Built-in Mic with Bluetooth Headphones", isOn: $controller.preferences.preferBuiltInMicWithBluetooth)
                        .disabled(preferences.whisperMode)
                    caption(preferences.whisperMode
                        ? "Overridden while Whisper Mode is on so Bluetooth headset microphones can capture quiet speech."
                        : "Keeps AirPods and Bluetooth headphones in high-quality audio mode while dictating.")
                }
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Tail After Release") {
                        HStack(spacing: 10) {
                            Slider(value: tailPaddingBinding, in: 0...500, step: 25)
                                .frame(minWidth: 160, maxWidth: 220)
                            Text("\(preferences.effectiveTailPaddingMs) ms")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 54, alignment: .trailing)
                        }
                    }
                    caption("Brief adaptive tail after releasing the hotkey so your final word isn't clipped.")
                }

                Toggle("Keep Dictation History", isOn: $controller.preferences.historyEnabled)
                Picker("Keep History For", selection: $controller.preferences.historyRetentionDays) {
                    ForEach(Self.retentionOptions, id: \.days) { option in
                        Text(option.label).tag(option.days)
                    }
                    if !Self.retentionOptions.contains(where: { $0.days == preferences.historyRetentionDays }) {
                        Text("\(preferences.historyRetentionDays) Days").tag(preferences.historyRetentionDays)
                    }
                }
                .disabled(!preferences.historyEnabled)

                LabeledContent("Recent Speed") {
                    HStack(spacing: 8) {
                        if let p50 = stats.p50, let p95 = stats.p95 {
                            Text("p50 \(p50) ms · p95 \(p95) ms (\(stats.count))")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        } else {
                            Text("No measurements yet")
                                .foregroundStyle(.secondary)
                        }
                        if stats.count > 0 {
                            Button("Reset") { controller.clearLatencyStats() }
                                .controlSize(.small)
                        }
                    }
                }
                if let summary = controller.lastResult?.timingSummary, !summary.isEmpty {
                    LabeledContent("Last Dictation") {
                        Text(summary)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(
                        "Record Local Diagnostics (7 Days)",
                        isOn: Binding(
                            get: { controller.diagnosticSummary.isEnabled },
                            set: { controller.setDiagnosticsEnabled($0) }
                        )
                    )
                    if controller.diagnosticSummary.isEnabled {
                        Toggle(
                            "Include Dictation Audio Clips (Up to 30 WAVs)",
                            isOn: Binding(
                                get: { controller.diagnosticSummary.saveAudio },
                                set: { controller.setDiagnosticsSaveAudio($0) }
                            )
                        )
                    }
                    if controller.diagnosticSummary.totalBytes > 0 || controller.diagnosticSummary.isEnabled {
                        HStack(spacing: 8) {
                            let s = controller.diagnosticSummary
                            let logKB = Int((Double(s.logBytes) / 1_024.0).rounded())
                            let audioMB = Double(s.audioBytes) / 1_048_576.0
                            Text(
                                s.audioFileCount > 0
                                    ? String(format: "%d KB logs · %d clips (%.1f MB)", logKB, s.audioFileCount, audioMB)
                                    : "\(logKB) KB logs"
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            Spacer()
                            if s.totalBytes > 0 {
                                Button("Reveal in Finder") { controller.revealDiagnosticsInFinder() }
                                    .controlSize(.small)
                                Button("Delete All", role: .destructive) { confirmsPurgeDiagnostics = true }
                                    .controlSize(.small)
                            }
                        }
                    }
                    caption("Off by default and auto-turns off after 7 days. Captures raw/cleaned transcripts, audio levels, and optional 16 kHz WAV clips locally in Application Support (never synced, never logged to system logs, and never recorded in password managers or secure fields).")
                }
            } label: {
                HStack {
                    Text("Advanced & Diagnostics")
                    Spacer()
                    if let p50 = stats.p50 {
                        Text("p50 \(p50) ms")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func warning(_ text: String) -> some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
        .font(.callout)
    }
}

// MARK: - Status summary (Settings and the menu bar)

/// One line describing whether push-to-talk can be used right now, and what to do if not.
struct MacDictationStatusSummary {
    let title: String
    let symbol: String
    let tint: Color
    /// What to do about it, or how to use it.
    let detail: String?
    /// Whether the hotkey is expected to work.
    let isReady: Bool

    @MainActor
    init(controller: MacDictationController) {
        let preferences = controller.preferences
        let permissions = controller.permissions
        let howTo = Self.howToUse(preferences)

        switch controller.phase {
        case .listening:
            self.init(title: controller.isMuted ? "Muted" : "Listening", symbol: "mic.fill", tint: .red, detail: nil, isReady: true)
            return
        case .transcribing:
            self.init(title: "Transcribing", symbol: "waveform", tint: .secondary, detail: nil, isReady: true)
            return
        default:
            break
        }

        if !preferences.isEnabled || controller.phase == .off {
            self.init(title: "Off", symbol: "mic.slash", tint: .secondary, detail: "Turn on Dictation in Settings to use the hotkey.", isReady: false)
        } else if let ownership = controller.ownershipProblem {
            self.init(title: "In use by another Afterword", symbol: "exclamationmark.triangle.fill", tint: .orange, detail: ownership, isReady: false)
        } else if !permissions.accessibility {
            self.init(title: "Needs Accessibility", symbol: "lock.fill", tint: .orange, detail: "Afterword needs Accessibility to see the hotkey and type into other apps.", isReady: false)
        } else if permissions.microphone == .denied || permissions.microphone == .restricted {
            self.init(title: "Needs Microphone", symbol: "mic.slash.fill", tint: .orange, detail: "Allow microphone access in System Settings → Privacy & Security.", isReady: false)
        } else if permissions.secureInputActive {
            self.init(title: "Secure input on", symbol: "lock.shield", tint: .orange, detail: "Secure keyboard entry is on in another app; the hotkey can't work until it's off.", isReady: false)
        } else if case .unavailable(let reason) = controller.phase {
            self.init(title: "Unavailable", symbol: "exclamationmark.triangle.fill", tint: .orange, detail: reason, isReady: false)
        } else if !controller.isHotkeyActive {
            self.init(title: "Hotkey inactive", symbol: "exclamationmark.triangle.fill", tint: .orange, detail: "Afterword couldn't watch the hotkey. Check Accessibility, then turn Dictation off and on.", isReady: false)
        } else if case .failed(let message) = controller.phase {
            self.init(title: "Ready", symbol: "checkmark.circle.fill", tint: .green, detail: "Last dictation failed: \(message)", isReady: true)
        } else {
            self.init(title: "Ready", symbol: "checkmark.circle.fill", tint: .green, detail: howTo, isReady: true)
        }
    }

    private init(title: String, symbol: String, tint: Color, detail: String?, isReady: Bool) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.detail = detail
        self.isReady = isReady
    }

    /// "Hold Right Option (⌥) to talk, or tap it to start and stop."
    static func howToUse(_ preferences: MacDictationPreferences) -> String {
        let key = preferences.hotkey.displayName
        switch preferences.activation {
        case .holdOrToggle: return "Hold \(key) to talk, or tap it to start and stop."
        case .holdOnly: return "Hold \(key) to talk."
        case .toggleOnly: return "Tap \(key) to start and stop."
        }
    }
}

// MARK: - Pieces

/// A shortcut drawn as a keycap, e.g. ⌃⌥⌘V.
struct MacDictationKeycap: View {
    let keys: String

    init(_ keys: String) {
        self.keys = keys
    }

    var body: some View {
        Text(keys)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
            )
            .fixedSize()
            .accessibilityLabel("Shortcut \(keys)")
    }
}

private struct MacDictationTermChip: View {
    let term: String
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(term)
                .lineLimit(1)
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove \(term)")
            .accessibilityLabel("Remove \(term)")
        }
        .font(.callout)
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background(Color.accentColor.opacity(0.12), in: Capsule())
    }
}

private struct MacDictationHistoryRow: View {
    let entry: DictationHistoryEntry
    let copy: () -> Void
    let paste: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(Self.timestamp(entry.createdAt))
                        .monospacedDigit()
                    if let app = entry.appName, !app.isEmpty {
                        Text("·")
                        Text(app)
                            .lineLimit(1)
                    }
                    Text("·")
                    Label(entry.style.displayName, systemImage: entry.style.symbolName)
                        .labelStyle(.titleAndIcon)
                    Text("·")
                    Label(Self.insertionLabel(entry.insertion), systemImage: Self.insertionSymbol(entry.insertion))
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(entry.insertion == .notInserted ? Color.orange : Color.secondary)
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Text(entry.text.isEmpty ? "(empty)" : entry.text)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .foregroundStyle(entry.text.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .help(entry.text)
            }

            HStack(spacing: 2) {
                iconButton("doc.on.doc", help: "Copy", action: copy)
                    .disabled(entry.text.isEmpty)
                iconButton("arrow.down.doc", help: "Paste into the focused app", action: paste)
                    .disabled(entry.text.isEmpty)
                iconButton("trash", help: "Delete", action: delete)
            }
            .padding(.top, 1)
        }
        .padding(.vertical, 2)
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(help)
        .accessibilityLabel(help)
    }

    private static func timestamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    private static func insertionLabel(_ insertion: DictationHistoryEntry.Insertion) -> String {
        switch insertion {
        case .accessibility: "Typed"
        case .paste: "Pasted"
        case .notInserted: "Not inserted"
        }
    }

    private static func insertionSymbol(_ insertion: DictationHistoryEntry.Insertion) -> String {
        switch insertion {
        case .accessibility: "character.cursor.ibeam"
        case .paste: "doc.on.clipboard"
        case .notInserted: "exclamationmark.circle"
        }
    }
}

/// Wraps its children onto as many lines as needed.
private struct MacDictationFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > maxWidth, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}

/// Name and icon for a bundle ID, from Launch Services when the app is installed.
struct MacDictationAppInfo {
    let name: String
    let icon: NSImage?
    let isInstalled: Bool

    /// Names for the built-in profiles' apps when they aren't installed.
    static let knownNames: [String: String] = [
        "com.t3tools.t3code": "T3 Code",
        "com.anthropic.claudefordesktop": "Claude",
        "com.openai.codex": "Codex",
        "com.apple.Terminal": "Terminal",
        "com.googlecode.iterm2": "iTerm",
        "com.mitchellh.ghostty": "Ghostty",
        "dev.warp.Warp-Stable": "Warp",
        "com.apple.MobileSMS": "Messages",
        "com.tinyspeck.slackmacgap": "Slack",
        "com.hnc.Discord": "Discord",
        "net.whatsapp.WhatsApp": "WhatsApp",
        "ru.keepcoder.Telegram": "Telegram",
        "com.apple.mail": "Mail",
        "com.microsoft.Outlook": "Outlook",
    ]

    @MainActor
    static func lookup(bundleIDs: [String]) -> [String: MacDictationAppInfo] {
        var result: [String: MacDictationAppInfo] = [:]
        for bundleID in bundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                let name = FileManager.default.displayName(atPath: url.path)
                let trimmed = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
                result[bundleID] = MacDictationAppInfo(
                    name: trimmed,
                    icon: NSWorkspace.shared.icon(forFile: url.path),
                    isInstalled: true
                )
            } else {
                result[bundleID] = MacDictationAppInfo(
                    name: knownNames[bundleID] ?? bundleID,
                    icon: nil,
                    isInstalled: false
                )
            }
        }
        return result
    }
}
#endif
