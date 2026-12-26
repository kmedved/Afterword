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
    @Bindable var settings: AfterwordSettings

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
            controller.refreshCloudCleanupFailure()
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
                    Pill("Accessibility & Mic Ready", symbol: "checkmark", tint: .green)
                }
            }
            if controller.permissions.secureInputActive {
                warning("Secure keyboard entry is on in another app; the hotkey can't work until it's off.")
            }
        } footer: {
            #if AFTERWORD_OWNER_BUILD
            Text("Dictate into any app with a hotkey. Audio is never added to your library or synced to iCloud. This personal build keeps it for Training, below, unless you turn that off, and a Mac without Cohere 2.0 (2B) also sends it to your hub.").caption()
            #else
            Text("Dictate into any app with a hotkey. Audio stays in memory and is never saved, added to your library, or synced.").caption()
            #endif
        }
    }

    // MARK: - Permissions

    private var permissionsSection: some View {
        Section {
            LabeledContent {
                if controller.permissions.accessibility {
                    Pill("Granted", symbol: "checkmark", tint: .green)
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
            Text("macOS ties Accessibility to the app's signature, so grant it to a signed build (the installed Afterword) for it to stick across updates.").caption()
        }
    }

    @ViewBuilder
    private var microphoneControl: some View {
        switch controller.permissions.microphone {
        case .authorized:
            Pill("Granted", symbol: "checkmark", tint: .green)
        case .denied, .restricted:
            HStack(spacing: 8) {
                Pill("Denied", symbol: "xmark", tint: .red)
                Button("Open Settings…") { MacDictationPermissions.openMicrophoneSettings() }
                    .controlSize(.small)
            }
        default:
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

            Picker("Activation", selection: $controller.preferences.activation) {
                ForEach(PushToTalkActivation.allCases) { activation in
                    Text(activation.displayName).tag(activation)
                }
            }
            .explained(preferences.activation.shortDescription)

            Toggle("Hold Space to Mute", isOn: $controller.preferences.holdSpaceToMute)
                .explained("While dictating, hold Space to pause the microphone and release it to carry on. A quick tap still types a space.")

            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $controller.preferences.pasteLastShortcutEnabled) {
                    HStack(spacing: 6) {
                        Text("Paste Last Dictation")
                        MacDictationKeycap(controller.pasteLastShortcutDisplay)
                    }
                }
                Text("Pastes your most recent dictation into the focused app, for when one lands in the wrong place.").caption()
                if preferences.isEnabled, preferences.pasteLastShortcutEnabled, !controller.isPasteLastShortcutRegistered {
                    warning("\(controller.pasteLastShortcutDisplay) isn't available; another app may be using it. Paste Last is still in the menu bar.")
                }
            }
        }
    }

    // MARK: - Engine

    private var engineSection: some View {
        Section {
            Picker("Engine", selection: $controller.preferences.engine) {
                ForEach(MacDictationEngineChoice.allCases) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }

            if preferences.engine == .automatic {
                LabeledContent("Active Model", value: activeModelSummary)
                if MacChipClass.current.prefersFastDictationModel {
                    if !controller.installedCohereVariants.contains(CohereModelCatalog.cohereNanoID) {
                        inlineDownloadRow(
                            .cohere(CohereModelCatalog.cohereNanoID),
                            title: "Download Cohere 2.0 Nano",
                            detail: "Fast push-to-talk on this Mac: Cohere 2.0 (2B) gets slow on its GPU past a few seconds of speech, and Nano makes only about one more error per 150 words."
                        )
                    }
                } else if !controller.installedCohereVariants.contains(CohereModelCatalog.cohere2BID) {
                    inlineDownloadRow(
                        .cohere(CohereModelCatalog.cohere2BID),
                        title: "Upgrade to Cohere 2.0 (2B)",
                        detail: "Fewest errors of any local model, on the GPU with no Neural Engine contention."
                    )
                }
                engineGuide(controller.dictationModel.ref)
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
                    inlineDownloadRow(
                        .parakeet(preferences.parakeetVariant),
                        title: "Download \(ParakeetModelCatalog.shortName(for: preferences.parakeetVariant))",
                        detail: "Runs offline on Apple Neural Engine."
                    )
                }
                engineGuide(.parakeet(preferences.parakeetVariant))
            } else if let cohereVariant = preferences.engine.cohereVariantID {
                if !controller.installedCohereVariants.contains(cohereVariant) {
                    inlineDownloadRow(
                        .cohere(cohereVariant),
                        title: "Download \(CohereModelCatalog.shortName(for: cohereVariant))",
                        detail: "Required to use this engine offline on this Mac."
                    )
                } else {
                    Text("Running on \(CohereModelCatalog.backendName), 14 languages.").caption()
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
                        Pill("Bluetooth", symbol: "wave.3.right", tint: .blue)
                    }
                }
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
            Text(MacChipClass.current.prefersFastDictationModel
                ? "Automatic uses the best model already installed on this Mac and keeps it warm. On this Mac's GPU it takes Cohere 2.0 Nano before Cohere 2.0 (2B), then Parakeet, then Apple Speech: 2B is accurate but slow for push-to-talk here."
                : "Automatic uses the best model already installed on this Mac (Cohere 2.0 → Nano → Parakeet → Apple Speech) and keeps it warm so dictation starts immediately.").caption()
        }
    }

    /// Push-to-talk models judged on this Mac's measurements: the frontier plus whatever is selected,
    /// installed, or needed for the vocabulary booster stays visible.
    private var pushToTalkList: ModelChoiceList {
        var pinned = (transcription?.listedModels ?? []).union([.parakeet(preferences.parakeetVariant), controller.dictationModel.ref])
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

    private var activeModelSummary: String {
        switch controller.dictationModel {
        case .cohere(CohereModelCatalog.cohere2BID): "Cohere 2.0 (2B · \(CohereModelCatalog.backendName))"
        case .cohere: "Cohere 2.0 Nano (\(CohereModelCatalog.backendName))"
        case .parakeet(let variant): ParakeetModelCatalog.shortName(for: variant)
        case .appleSpeech: "Apple Speech (Built-in)"
        }
    }

    @ViewBuilder
    private func inlineDownloadRow(_ ref: ASRModelRef, title: String, detail: String) -> some View {
        let progress = transcription?.downloadProgress(of: .speech(ref))
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ref.preset.map { "\(title) (\($0.approximateSize))" } ?? title)
                        .font(.callout.weight(.medium))
                    Text(detail).caption()
                }
                Spacer(minLength: 8)
                if progress == nil, let transcription {
                    Button("Download") {
                        Task { await transcription.download(.speech(ref)) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(transcription.isDownloadingAnyModel)
                }
            }
            if let progress { PercentProgress(value: progress).controlSize(.small) }
            if let error = transcription?.modelErrors[.engine(ref.engine)] { warning(error) }
        }
        .padding(.vertical, 2)
    }

    private var localeOptions: [String] {
        let model = controller.dictationModel.ref
        var options = Self.localeCandidates.filter { model.supportsLocale(Locale(identifier: $0)) }
        let current = preferences.localeIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty, !options.contains(current) {
            options.insert(current, at: 0)
        }
        return options
    }

    private var unsupportedLocaleMessage: String? {
        let model = controller.dictationModel.ref
        guard let locale = preferences.locale, !model.supportsLocale(locale) else { return nil }
        return "\(model.preset?.shortName ?? model.displayName) doesn't support \(Self.localeName(locale.identifier)). Choose Automatic or another language."
    }

    private static func localeName(_ identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    // MARK: - Style

    private var styleSection: some View {
        Section {
            Picker("Default Style", selection: $controller.preferences.style) {
                ForEach(DictationStyle.allCases) { style in
                    Label(style.displayName, systemImage: style.symbolName).tag(style)
                }
            }
            .explained(preferences.style.shortDescription)

            Toggle("Per-App Styles", isOn: $controller.preferences.perAppProfiles)
                .explained("AI prompt boxes and terminals get clean text without a final period (terminals on one line), chat apps get Casual, and Mail gets Polished.")

            DisclosureGroup(isExpanded: $showsAppStyles) {
                ForEach(sortedAppProfiles, id: \.bundleID) { item in
                    appProfileRow(bundleID: item.bundleID, profile: item.profile)
                }
            } label: {
                disclosureLabel("App Styles", detail: "\(effectiveAppProfiles.count) apps")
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
                        Pill("Custom", symbol: "slider.horizontal.3", tint: .blue)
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
                Text("Hex's on-device cleanup model removes ums, stutters and simple self-corrections (\u{201C}Tuesday, actually Wednesday\u{201D}) in about 3 ms, and never adds a word you didn't say. It runs in chat, mail and notes apps; coding tools, terminals, remote viewers and other apps stay on Rules Only. A one-time 30 MB download; until it's ready, dictation uses Rules Only.").caption()
            }

            if preferences.cleanupTier.usesFoundationModels {
                LabeledContent("Apple Intelligence", value: controller.foundationModelsStatus)
                if preferences.cleanupTier == .automatic {
                    Toggle("Use Cloud AI (BYOK)", isOn: $controller.preferences.cloudCleanup.useCloudInAutomatic)
                }
                Text(
                    preferences.cleanupTier == .automatic
                        ? (preferences.cloudCleanup.useCloudInAutomatic
                            ? "Cleans up dictation in every app with the selected model, or the next provider you saved a key for when that one refuses. Offline or without a key it uses Apple Foundation Models on this Mac. Text for a terminal always goes in on one line. Password managers and secure fields are left alone."
                            : "Cleans up dictation in every app with Apple Foundation Models on this Mac. Text for a terminal always goes in on one line. Password managers and secure fields are left alone.")
                        : "Runs on-device Apple Foundation Models in every non-secure app to strip fillers, resolve self-corrections, and fix context-obvious mishearings. Audio and text stay on your Mac."
                ).caption()
            }

            if preferences.cleanupTier == .localLLM {
                TextField("Endpoint URL", text: $controller.preferences.cloudCleanup.localLLMEndpoint)
                    .textFieldStyle(.roundedBorder)
                TextField("Model ID", text: $controller.preferences.cloudCleanup.localLLMModel)
                    .textFieldStyle(.roundedBorder)
                Text("Loopback-only by default (127.0.0.1 / localhost) so text stays on your Mac.").caption()
            }

            if preferences.cleanupTier == .anthropicCloud
                || (preferences.cleanupTier == .automatic && preferences.cloudCleanup.useCloudInAutomatic) {
                let selectedProvider = preferences.cloudCleanup.model.provider
                let hasKey = controller.hasSelectedCloudAPIKey
                Picker("Cloud Model", selection: $controller.preferences.cloudCleanup.model) {
                    ForEach(CloudTextModel.forCleanup) { model in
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
                if let failureWarning = controller.cloudCleanupFailureWarning {
                    warning(failureWarning)
                    HStack(spacing: 8) {
                        Button("Retry \(selectedProvider.shortName) Now") {
                            controller.retryCloudCleanupNow()
                        }
                        .controlSize(.small)
                        if let configuredFallback = DictationCloudProvider.preferredReconciliationOrder.first(where: {
                            $0 != selectedProvider && controller.configuredCloudProviders.contains($0)
                        }) {
                            Button("Switch to \(configuredFallback.defaultModel.displayName)") {
                                controller.preferences.cloudCleanup.model = configuredFallback.defaultModel
                            }
                            .controlSize(.small)
                        }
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
                    "Send context (text around the cursor, recent dictations)",
                    isOn: $controller.preferences.cloudCleanup.sendSurroundingContext
                )
                if preferences.cleanupTier == .anthropicCloud {
                    Text("Always uses the selected model, never another provider. Choose Automatic to go on to the next one, or on-device, when it can't be used.").caption()
                }
                Text("The provider gets the dictation's text and up to 80 words from your personal dictionary, plus the active custom mode's instructions and the selected text in Edit Mode. With context on, it also gets the app and window names, up to 1,000 characters on each side of the cursor, your dictations of the last 5 minutes and names from pinned projects. Never audio. Keys stay in Keychain. Password managers and secure fields are blocked.").caption()
            }

            Toggle("Select-to-Rewrite Edit Mode", isOn: $controller.preferences.editModeEnabled)
            Text(
                preferences.editModeEnabled
                    ? "Highlight text in a non-secure app, hold your hotkey, and speak an instruction to rewrite it in place. Never runs in terminals."
                    : "Off by default: dictating with text selected replaces it literally with what you said."
            ).caption()

            DisclosureGroup(isExpanded: $showsCustomModes) {
                Picker("Active Mode", selection: $controller.preferences.activeCustomModeID) {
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
                disclosureLabel("Custom Modes", detail: preferences.activeCustomMode?.name ?? (preferences.customModes.isEmpty ? "None" : "\(preferences.customModes.count) saved"))
            }
        } header: {
            Text("Cleanup & Rewrite")
        } footer: {
            Text("Rules Only is fastest (<10 ms). Apple Intelligence runs on-device; Cloud AI needs your own key and never gets audio.").caption()
        }
    }

    // MARK: - Personal Dictionary

    private var dictionarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("Words & Names")
                let terms = preferences.vocabulary.terms
                if terms.isEmpty {
                    Text("Add names, product terms, and jargon the engine should listen for and spell your way.").caption()
                } else {
                    MacFlowLayout(spacing: 6) {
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
                    Text("Swap what's heard for what you want written, like \"post gress\" → \"Postgres\".").caption()
                } else {
                    boxed(replacements, id: \.id, row: replacementRow)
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
                        Pill("\(controller.projectSymbols.count) symbols",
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
                    Text("Also using \(count) symbols synced via iCloud from \(ListFormatter.localizedString(byJoining: hosts)) (names only; no paths or files).").caption()
                }
                if preferences.pinnedProjectPaths.isEmpty {
                    Text("Pin code repositories to bias multi-part file and type names (respects .gitignore; single common words are ignored). Symbol names, never paths, sync to your other Macs.").caption()
                } else {
                    boxed(preferences.pinnedProjectPaths, id: \.self) { path in
                        HStack(spacing: 8) {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                            Text((path as NSString).abbreviatingWithTildeInPath)
                                .font(.callout.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            removeButton("Remove folder") {
                                controller.preferences.pinnedProjectPaths.removeAll { $0 == path }
                            }
                        }
                        .padding(.vertical, 5)
                    }
                }
            }
            .padding(.vertical, 2)

            if controller.resolvedEngineChoice.engine == .parakeet || controller.isVocabularyBoostInstalled {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(
                        "Acoustic Vocabulary Boosting (Parakeet)",
                        value: !controller.isVocabularyBoostInstalled ? "Off until the model is downloaded"
                            : controller.resolvedEngineChoice.engine == .parakeet ? "On" : "On with Parakeet"
                    )
                    .help(ModelGuide.Helper.vocabularyBooster.useWhen)
                    HStack(spacing: 8) {
                        Text("Booster Model")
                            .font(.callout)
                        Text(MacVocabularyBooster.approximateModelSizeLabel)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if controller.isDownloadingVocabularyBoost {
                            PercentProgress(value: controller.vocabularyBoostDownloadProgress)
                                .frame(width: 152)
                                .controlSize(.small)
                        } else if controller.isVocabularyBoostInstalled {
                            Pill("Ready", symbol: "checkmark", tint: .green)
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
                    Text("Automatic: on whenever the model is installed. Improves recognition of custom dictionary words and project symbols when using Parakeet. Skipped automatically on ordinary prose.").caption()
                }
                .padding(.vertical, 2)
            }

            #if AFTERWORD_OWNER_BUILD
            MacAutoDomainTermsRow(manualTerms: preferences.vocabulary.cleanedTerms)
            #endif
        } header: {
            Text("Personal Dictionary")
        } footer: {
            Text("Words and replacements sync through your private iCloud Library zone (never audio) to Mac and iPhone. Prompt and terminal profiles also apply spoken code symbols and keep lowercase dictionary terms lowercase.").caption()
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
                Pill("Over \(DictationVocabulary.maxReplacementWords) words", symbol: "exclamationmark.triangle", tint: .orange)
            } else if !replacement.isUsable {
                Pill("Has no effect", symbol: "exclamationmark.triangle", tint: .orange)
            }
            removeButton("Remove replacement \(replacement.from)") {
                controller.preferences.vocabulary.replacements.removeAll { $0.id == replacement.id }
            }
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
            Text("Text only, kept locally on this Mac and never synced. Paste Last pastes the newest entry.").caption()
        }
    }

    // MARK: - Advanced

    private var advancedSection: some View {
        let stats = controller.latency
        return Section {
            DisclosureGroup(isExpanded: $showsAdvanced) {
                Picker("Insertion Method", selection: $controller.preferences.insertion) {
                    ForEach(MacInsertionMethod.allCases) { method in
                        Text(method.displayName).tag(method)
                    }
                }
                .explained(preferences.insertion.shortDescription)
                Toggle("Restore Clipboard After Pasting", isOn: $controller.preferences.restoreClipboard)
                Toggle("Show Floating Pill (HUD)", isOn: $controller.preferences.showsHUD)

                LabeledContent("Microphone Warm Between Dictations", value: controller.isMicrophoneKeptWarm ? "On" : "Off")
                    .explained(controller.coldStartSummary)
                LabeledContent("Microphone with Bluetooth Headphones", value: "Automatic")
                    .explained("Afterword prefers a USB microphone or this Mac's own microphone to keep Bluetooth headphones in high-quality playback.")
                LabeledContent("Tail After Release", value: "Up to \(preferences.effectiveTailPaddingMs) ms")
                    .explained("Automatic: keeps listening briefly after you release the hotkey and stops as soon as you've gone quiet, so your final word isn't clipped.")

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
                if case let summary = controller.lastTimingSummary, !summary.isEmpty {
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
                    Text("Off by default and auto-turns off after 7 days. Captures raw/cleaned transcripts, audio levels, and optional 16 kHz WAV clips locally in Application Support (never synced, never logged to system logs, and never recorded in password managers or secure fields).").caption()
                }
            } label: {
                disclosureLabel("Advanced & Diagnostics", detail: stats.p50.map { "p50 \($0) ms" })
            }
        }
    }

    // MARK: - Helpers

    private func disclosureLabel(_ title: String, detail: String?) -> some View {
        HStack {
            Text(title)
            Spacer()
            if let detail {
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Rows in a box of their own, with a line between them.
    private func boxed<Item, ID: Hashable>(
        _ items: [Item], id: KeyPath<Item, ID>, @ViewBuilder row: @escaping (Item) -> some View
    ) -> some View {
        VStack(spacing: 0) {
            ForEach(items, id: id) { item in
                row(item)
                if item[keyPath: id] != items.last?[keyPath: id] { Divider() }
            }
        }
        .padding(.horizontal, 8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func removeButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "minus.circle.fill")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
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

#if AFTERWORD_OWNER_BUILD
/// The terms the hub learned from the owner's dictations, each with a button to ignore it on this Mac.
private struct MacAutoDomainTermsRow: View {
    let manualTerms: [String]

    @State private var learned: [String] = []
    @State private var ignored = AutoDomainTermBlocklist.shared.terms

    private var terms: [String] {
        let known = Set((ignored + manualTerms).map { $0.lowercased() })
        return learned.filter { !known.contains($0.lowercased()) }
    }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                if terms.isEmpty {
                    Text("Names and terms you use in several dictations appear here once this Mac reaches your hub.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    MacFlowLayout(spacing: 6) {
                        ForEach(terms, id: \.self) { term in
                            MacDictationTermChip(term: term) {
                                AutoDomainTermBlocklist.shared.ignore(term)
                                ignored = AutoDomainTermBlocklist.shared.terms
                            }
                        }
                    }
                }
                if !ignored.isEmpty {
                    Menu("\(ignored.count) ignored") {
                        ForEach(ignored, id: \.self) { term in
                            Button("Use “\(term)” Again") {
                                AutoDomainTermBlocklist.shared.restore(term)
                                ignored = AutoDomainTermBlocklist.shared.terms
                            }
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }
            .padding(.top, 6)
        } label: {
            LabeledContent("Learned from your dictations", value: terms.isEmpty ? "" : "\(terms.count)")
        }
        .task {
            let vault = MacTrainingCapture.shared.vault
            let endpoint = await Task.detached { vault.localStore().hubEndpoint() }.value
            learned = await HubContextClient.shared.fetch(endpoint: endpoint)?.autoDomainTerms ?? []
        }
    }
}
#endif
#endif
