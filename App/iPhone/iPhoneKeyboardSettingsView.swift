#if os(iOS)
import AfterwordCore
import AfterwordKeyboardKit
import AVFAudio
import Combine
import SwiftUI
import UIKit

/// The keyboard's preferences as the app edits them. Each edit is one targeted change applied
/// to the App Group bridge's current preferences under its cross-process lock
/// (`KeyboardBridge.updatePreferences`), never a copy written back over them, so a word the
/// keyboard added meanwhile survives. A Darwin notification tells a keyboard on screen (and the
/// warm session), and the keyboard's own changes come back the same way.
@MainActor
final class KeyboardSettingsModel: ObservableObject {
    @Published private(set) var preferences: KeyboardPreferences
    /// The keyboard's latest in-keyboard dictation: engine, fallback, and Stop to text in the
    /// field (`last-dictation.json`; never text).
    @Published private(set) var lastDictation: KeyboardLastDictation?
    let bridge: KeyboardBridge?
    private var observer: KeyboardBridgeSignalObserver?

    init(bridge: KeyboardBridge?) {
        self.bridge = bridge
        preferences = bridge?.preferences ?? .default
        lastDictation = KeyboardLastDictationTelemetry.read(bridge: bridge)
        observer = bridge.map { _ in
            KeyboardBridgeSignalObserver(.preferences) { [weak self] in
                MainActor.assumeIsolated { self?.reload() }
            }
        }
    }

    func reload() {
        reloadLastDictation()
        guard let stored = bridge?.preferences, stored != preferences else { return }
        preferences = stored
    }

    /// Re-reads the keyboard's latest dictation (Settings shows it while open).
    func reloadLastDictation() {
        let latest = KeyboardLastDictationTelemetry.read(bridge: bridge)
        if latest != lastDictation { lastDictation = latest }
    }

    /// A binding that writes only its own field.
    func binding<Value: Equatable>(_ keyPath: WritableKeyPath<KeyboardPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { self.preferences[keyPath: keyPath] },
            set: { value in
                guard self.preferences[keyPath: keyPath] != value else { return }
                self.update { $0[keyPath: keyPath] = value }
            }
        )
    }

    func addTerm(_ term: String) {
        update { _ = $0.addTerm(term) }
    }

    func removeTerms(_ terms: [String]) {
        update { $0.removeTerms(terms) }
    }

    func addReplacement(_ replacement: DictationReplacement) {
        update { _ = $0.addReplacement(replacement) }
    }

    func removeReplacements(ids: Set<UUID>) {
        update { $0.removeReplacements(ids: ids) }
    }

    /// Applies `change` to the stored preferences (or, with no App Group, to the local copy).
    func update(_ change: (inout KeyboardPreferences) -> Void) {
        guard let bridge else {
            change(&preferences)
            KeyboardKitPreferences.applyTypingSettings(preferences)
            return
        }
        let stored = bridge.updatePreferences(change)
        KeyboardKitPreferences.applyTypingSettings(stored)
        if stored.vocabulary != preferences.vocabulary {
            SharedSpeechModels.mirrorVocabulary(stored.vocabulary)
        }
        if stored != preferences { preferences = stored }
        KeyboardBridgeSignal.preferences.post()
    }
}

/// Settings › Keyboard: setup checklist, dictation capture and warm session, engine, default
/// style, personal dictionary and replacements, typing switches, and the Keyboard Sandbox.
struct iPhoneKeyboardSettingsView: View {
    let store: AfterwordStore
    @StateObject private var model: KeyboardSettingsModel
    @State private var newTerm = ""
    @State private var newFrom = ""
    @State private var newTo = ""
    @ObservedObject private var fastLocal = PhoneCleanupTaggerInstaller.shared
    @State private var showsSetupDetails = false
    @State private var showsAdvanced = false
    // Read when the page appears (`refresh`): Settings makes this view again each time it redraws its own list, and the
    // Keychain, the App Group and the diagnostics folder are not to be read for that.
    @State private var microphoneGranted = false
    @State private var cloudKeys: [DictationCloudProvider: [CloudAPIKey]] = [:]
    /// The keys a provider refused, as the keyboard or the warm session kept them.
    @State private var cloudKeyFailures: [CloudAPIKey.ID: CloudCleanupFailure] = [:]
    @State private var syncsCloudKeys = true
    @State private var diagnostics: KeyboardDiagnosticCapture.Summary?
    @State private var diagnosticExportURL: URL?
    @State private var confirmsPurgeDiagnostics = false
    /// What the keyboard last reported about Full Access, read again while this page shows.
    @State private var fullAccessReport: KeyboardBridge.FullAccessReport?

    init(store: AfterwordStore) {
        self.store = store
        _model = StateObject(wrappedValue: KeyboardSettingsModel(bridge: store.dictationSession?.bridge ?? KeyboardBridge.shared()))
    }

    private func refresh() {
        model.reload()
        fullAccessReport = model.bridge?.fullAccessReport
        diagnostics = KeyboardDiagnosticCapture.shared.summary()
        microphoneGranted = AVAudioApplication.shared.recordPermission == .granted
        syncsCloudKeys = PhoneDictationCleanup.cloudConfig.syncKeyInICloudKeychain
        if syncsCloudKeys { ProviderKeyStore.syncSavedKeys() }
        cloudKeys = PhoneCloudKeys.all()
        reloadCloudKeyFailures()
    }

    private func reloadCloudKeyFailures() {
        cloudKeyFailures = PhoneCloudKeys.failures.active()
    }

    private var configuredCloudProviders: Set<DictationCloudProvider> { Set(cloudKeys.keys) }

    private var isSetupComplete: Bool {
        model.bridge != nil && fullAccessReport?.isOn == true && microphoneGranted
    }

    var body: some View {
        Form {
            setupSection
            dictationSection
            translationSection
            dictionarySection
            replacementsSection
            typingSection
            SmartContextAutocorrectSection()
            KeyboardLabsSection()
            #if AFTERWORD_OWNER_BUILD
            Section {
                NavigationLink("Training Capture") { iPhoneTrainingCaptureView() }
            } footer: {
                Text("Personal build: keep your own dictations for a few weeks so your Mac can tune Afterword.")
            }
            #endif
            diagnosticsSection
            advancedSection
        }
        .navigationTitle("Keyboard")
        .navigationBarTitleDisplayMode(.inline)
        .tint(libraryTint)
        .onAppear {
            refresh()
            if store.dictationSession?.isWarm == true { showsAdvanced = true }
        }
        .confirmationDialog("Delete Local Diagnostics?", isPresented: $confirmsPurgeDiagnostics, titleVisibility: .visible) {
            Button("Delete All Diagnostics", role: .destructive) {
                KeyboardDiagnosticCapture.shared.purgeAll()
                diagnosticExportURL = nil
                diagnostics = KeyboardDiagnosticCapture.shared.summary()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes all locally captured typing logs, dictation logs, and diagnostic audio clips on this iPhone.")
        }
        .task {
            // Both only redraw the page when they changed.
            while !Task.isCancelled {
                fullAccessReport = model.bridge?.fullAccessReport
                model.reloadLastDictation()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            reloadCloudKeyFailures()
        }
    }

    // MARK: - Setup

    @ViewBuilder
    private var setupSection: some View {
        if isSetupComplete {
            Section {
                DisclosureGroup(isExpanded: $showsSetupDetails) {
                    checklistRows
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(libraryTint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Keyboard Ready")
                                .font(.body.weight(.medium))
                            Text("Automatic (In-Keyboard) · \(model.preferences.warmEngine.displayName)")
                                .caption()
                        }
                    }
                }
            }
        } else {
            Section {
                checklistRows
            } header: {
                Text("Setup")
            } footer: {
                Text("The keyboard reports its status each time it opens in another app. Full Access is needed for on-device dictation and shared settings.")
            }
        }
    }

    @ViewBuilder
    private var checklistRows: some View {
        checklistRow(
            "Add the Afterword keyboard",
            detail: "Settings › General › Keyboard › Keyboards › Add New Keyboard › Afterword",
            done: fullAccessReport != nil
        )
        checklistRow(
            "Allow Full Access",
            detail: fullAccessDetail,
            done: fullAccessReport?.isOn == true
        )
        checklistRow(
            "Allow the microphone",
            detail: "Afterword asks the first time you dictate.",
            done: microphoneGranted
        )
        Button("Open Settings", systemImage: "gear") {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        }
        if model.bridge == nil {
            Label("The App Group isn't available, so settings can't reach the keyboard.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .font(.footnote)
        }
    }

    private var fullAccessDetail: String {
        let purpose = "Needed for dictation and shared settings. Typing works without it."
        guard let report = fullAccessReport, report.isOn else { return purpose }
        let reported = Date(timeIntervalSince1970: report.at).formatted(.relative(presentation: .named))
        return "\(purpose) Last reported on \(reported)."
    }

    private func checklistRow(_ title: String, detail: String, done: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? libraryTint : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? "Done" : "Not done")
    }

    // MARK: - Dictation

    private var dictationSection: some View {
        Section {
            let engines = keyboardEngineList
            automaticEngineRow
            ForEach(engines.visible.filter { keyboardOffers($0.ref) }) { choice in
                keyboardEngineRow(choice, list: engines)
            }
            Toggle("Show all \(engines.all.filter { keyboardOffers($0.ref) }.count) engines", isOn: settingsShowAll)
            ModelFrontierChart(list: engines, inUse: selectedKeyboardRef)
            if model.preferences.warmEngine == .parakeet {
                let variant = model.preferences.parakeetVariant
                modelStatus(
                    .speech(.parakeet(variant)), name: ParakeetModelCatalog.shortName(for: variant),
                    size: ParakeetModelCatalog.preset(for: variant)?.approximateSize ?? "model"
                )
            }
            // Under Automatic too: its download may be running, or have stopped.
            if model.preferences.warmEngine == .cohereNano
                || (model.preferences.automaticEngine && CohereNanoKeyboardPolicy.isEligible()
                    && store.transcription?.installedModels.contains(.cohereNano) == false) {
                modelStatus(.cohereNano, name: "Cohere Nano", size: Self.megabytes(CohereNanoModelStore.release.bytes))
                if !CohereNanoKeyboardPolicy.isEligible() {
                    Text("The keyboard runs Cohere Nano only on iPhones with 8 GB of memory; here it dictates with Apple Speech in the keyboard, and with Cohere Nano in the warm session.")
                        .caption()
                }
            }
            Picker("Default Style", selection: model.binding(\.style)) {
                ForEach(DictationStyle.allCases) { style in
                    Text(style.displayName).tag(style)
                }
            }
            cleanupControls
            lastDictationRow
            LabeledContent("Live preview while dictating", value: "Automatic")
                .explained("Shows your words as you speak whenever the keyboard has the memory to spare.")
            LabeledContent("Microphone with Bluetooth", value: "Automatic")
                .explained(Self.microphoneSummary)
            NavigationLink {
                MicCalibrationView(session: store.dictationSession)
            } label: {
                Label("Mic Calibration", systemImage: "waveform.badge.mic")
            }
        } header: {
            Text("Dictation")
        } footer: {
            Text("\(model.preferences.style.shortDescription) Dictation runs directly inside the keyboard on iOS 26+ (falling back to Apple Speech while a model loads). With Apple Foundation Models on, cleanup runs on-device and automatically skips search/URL fields and 1–2 word replies.")
        }
    }

    static var microphoneSummary: String {
        guard let headset = KeyboardMicrophoneSetting.connectedHeadset else {
            return "Dictation prefers your connected headset. After repeated dropouts, it tries the iPhone mic once and returns to the headset automatically."
        }
        let choice = KeyboardMicrophoneSetting.choose(headset: headset)
        if choice.reason == "repeated-dropout" {
            return "Audio from \(headset) cut out twice. The keyboard will try the iPhone mic once, then return to \(headset)."
        }
        if choice.preferIPhone { return "The iPhone mic was clearer in your recent comparison with \(headset). The keyboard will try \(headset) again in a few minutes." }
        return "Dictation prefers the mic on \(headset)."
    }

    // MARK: - Engine list

    private var settingsShowAll: Binding<Bool> {
        Binding(get: { store.settings.showAllModels }, set: { store.settings.showAllModels = $0 })
    }

    private var selectedKeyboardRef: ASRModelRef {
        switch model.preferences.warmEngine {
        case .appleSpeech: return .appleSpeech
        case .cohereNano: return .cohere(CohereModelCatalog.cohereNanoID)
        case .parakeet: return .parakeet(model.preferences.parakeetVariant)
        }
    }

    /// Cohere Nano only on iPhones with 8 GB or more, where the keyboard can hold it, unless already chosen.
    private func keyboardOffers(_ ref: ASRModelRef) -> Bool {
        ref != .cohere(CohereModelCatalog.cohereNanoID) || CohereNanoKeyboardPolicy.isEligible() || selectedKeyboardRef == ref
    }

    /// Keyboard engines judged on the in-keyboard measurements; the chosen and downloaded ones stay listed.
    private var keyboardEngineList: ModelChoiceList {
        let models = [ASRModelRef.cohere(CohereModelCatalog.cohereNanoID)]
            + ParakeetModelCatalog.presets.map { .parakeet($0.id) } + [.appleSpeech]
        return ModelChoiceBuilder.build(
            job: .keyboard,
            models: models,
            device: ModelBenchmarks.bundled.device(platform: "iOS"),
            // The keyboard recognizes English (`PhoneDictationSessionService.dictationLocale`).
            locale: Locale(identifier: "en_US"),
            pinned: (store.transcription?.listedModels ?? []).union([selectedKeyboardRef]),
            showAll: store.settings.showAllModels,
            ineligible: { ref in
                ref == .cohere(CohereModelCatalog.cohereNanoID) && !CohereNanoKeyboardPolicy.isEligible() ? .needsMoreMemory : nil
            }
        )
    }

    /// Automatic (CBT-86, the default): the best engine installed for this iPhone, chosen by
    /// Afterword (`AfterwordStore.resolveAutomaticKeyboardEngine`).
    private var automaticEngineRow: some View {
        let isSelected = model.preferences.automaticEngine
        return KeyboardEngineRow(name: "Automatic", isSelected: isSelected) {
            Text(isSelected
                 ? "Using \(selectedKeyboardRef.shortName): the best engine installed on this iPhone. Afterword downloads a better one on Wi-Fi and switches by itself.\(hubSentence)"
                 : "Let Afterword pick the best engine installed on this iPhone.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } select: {
            model.update { $0.automaticEngine = true }
            if let coordinator = store.transcription, let bridge = model.bridge {
                store.resolveAutomaticKeyboardEngine(bridge: bridge, coordinator: coordinator)
                model.reload()
            }
        }
    }

    /// The personal build's Automatic also asks the paired Mac, whether or not Training Capture is on.
    private var hubSentence: String {
        #if AFTERWORD_OWNER_BUILD
        if PhoneTrainingCapture.store?.hubEndpoint() != nil {
            return " It also sends the audio to your Mac over your private network, and uses the Mac's text when that comes first."
        }
        #endif
        return ""
    }

    private func keyboardEngineRow(_ choice: ModelChoice, list: ModelChoiceList) -> some View {
        KeyboardEngineRow(
            name: choice.ref.shortName, badge: modelFrontierBadge(choice),
            isSelected: !model.preferences.automaticEngine && choice.ref == selectedKeyboardRef
        ) {
            ModelChoiceCaption(choice: choice, list: list)
        } select: {
            model.update { preferences in
                // An engine picked here is kept: Automatic is off until chosen again.
                preferences.automaticEngine = false
                switch choice.ref.engine {
                case CohereModelCatalog.engineID: preferences.warmEngine = .cohereNano
                case ParakeetModelCatalog.engineID:
                    preferences.warmEngine = .parakeet
                    preferences.parakeetVariant = choice.ref.variant ?? preferences.parakeetVariant
                default: preferences.warmEngine = .appleSpeech
                }
            }
        }
    }

    // MARK: - Translation

    private var translationSection: some View {
        Section {
            NavigationLink {
                KeyboardTranslationSettingsView(model: model)
            } label: {
                LabeledContent("Translation", value: model.preferences.translation.enabled ? "中 key on" : "Off")
            }
        } footer: {
            Text("Turn English into Mandarin from the keyboard: tap 中 to translate what you typed, or hold it to speak English.")
        }
    }

    // MARK: - Advanced & Warm Session

    private var advancedSection: some View {
        Section {
            DisclosureGroup(isExpanded: $showsAdvanced) {
                // Automatic (CBT-86): the keyboard records by itself and turns to Afterword's warm
                // session only when needed. It stays warm for 15 minutes.
                LabeledContent("Capture", value: "Automatic")
                Text("Dictation records in the keyboard. When it can't, Afterword records it and keeps the microphone ready for 15 minutes after each use.")
                    .caption()
                HStack {
                    TimelineView(.periodic(from: .now, by: 1)) { warmStatusBadge(at: $0.date) }
                    Spacer()
                    if store.dictationSession?.isWarm == true {
                        Button("Stop", systemImage: "stop.fill") {
                            store.dictationSession?.stopWarmSession(reason: "stopped in Settings")
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button("Start", systemImage: "mic.fill") {
                            Task { await store.dictationSession?.startWarmSession() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.dictationSession == nil || store.capture.isRecording)
                    }
                }
                NavigationLink {
                    KeyboardSandboxView(store: store)
                } label: {
                    Label("Try Keyboard Sandbox", systemImage: "keyboard")
                }
            } label: {
                LabeledContent("Advanced & Warm Session") {
                    Text(store.dictationSession?.isWarm == true ? "Warm" : "Automatic")
                        .caption()
                }
            }
        } footer: {
            Text("In-keyboard dictation is automatic on iOS 26+ and needs no warm session. Expand for warm-session controls and the typing sandbox.")
        }
    }

    /// The keyboard's latest in-keyboard dictation: which engine wrote it and how fast
    /// ("Cohere Nano · 280 ms"), or why another engine took it ("Apple Speech · still
    /// loading"). Never the dictated text.
    @ViewBuilder
    private var lastDictationRow: some View {
        if let last = model.lastDictation {
            VStack(alignment: .leading, spacing: 2) {
                LabeledContent("Last dictation") {
                    Text(last.summary)
                        .multilineTextAlignment(.trailing)
                }
                if let cleanup = last.cleanupSummary { Text(cleanup).caption() }
                Text(Date(timeIntervalSince1970: last.at).formatted(.relative(presentation: .named)))
                    .caption()
            }
            .accessibilityElement(children: .combine)
        } else {
            LabeledContent("Last dictation", value: "None yet")
        }
    }

    /// A keyboard model in the App Group: downloaded (the keyboard and the warm session can load it), downloading,
    /// preparing, or a Download button.
    @ViewBuilder
    private func modelStatus(_ model: LocalModel, name: String, size: String) -> some View {
        let coordinator = store.transcription
        if coordinator?.installedModels.contains(model) == true {
            Label("Downloaded", systemImage: "checkmark.circle")
                .foregroundStyle(libraryTint)
                .font(.subheadline)
        } else if model == .cohereNano, coordinator?.isPreparingCohereNano == true {
            ProgressView {
                Text("Preparing \(name)…").font(.subheadline)
            }
        } else if let progress = coordinator?.downloadProgress(of: model) {
            ProgressView(value: progress) {
                Text("Downloading \(name)…").font(.subheadline)
            }
        } else {
            Button("Download \(name) (\(size))", systemImage: "arrow.down.circle") {
                Task { await coordinator?.download(model) }
            }
            .disabled(coordinator == nil || coordinator?.isDownloadingAnyModel == true)
        }
        if let error = coordinator?.modelErrors[model.family] {
            Text(error).font(.footnote).foregroundStyle(.orange)
        }
    }

    private static func megabytes(_ bytes: Int64) -> String {
        "\(Int((Double(bytes) / 1_000_000).rounded())) MB"
    }

    private func warmStatusBadge(at now: Date) -> some View {
        let session = store.dictationSession
        let state = session?.state ?? .offline
        let title: String
        let symbol: String
        let tint: Color
        switch state {
        case .offline:
            (title, symbol, tint) = ("Off", "mic.slash", .secondary)
        case .ready:
            let remaining = max(0, (session?.expiresAt ?? now).timeIntervalSince(now))
            let minutes = Int(remaining / 60), seconds = Int(remaining) % 60
            (title, symbol, tint) = (String(format: "Warm · %d:%02d", minutes, seconds), "mic.fill", libraryTint)
        case .starting:
            (title, symbol, tint) = ("Starting…", "mic.fill", libraryTint)
        case .recording:
            (title, symbol, tint) = ("Dictating", "waveform", recordTint)
        case .transcribing:
            (title, symbol, tint) = ("Transcribing…", "text.bubble", libraryTint)
        case .failed:
            (title, symbol, tint) = (session?.lastMessage ?? "Failed", "exclamationmark.triangle", .orange)
        }
        return Label(title, systemImage: symbol)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(tint)
            .accessibilityLabel("Warm session: \(title)")
    }

    private func selectCloudModel(_ choice: CloudTextModel) {
        model.update { $0.hostCloudModel = choice }
    }

    @ViewBuilder
    private var cleanupControls: some View {
        let tier = model.preferences.effectiveHostCleanupTier
        let cloudModel = model.preferences.hostCloudModel
        Picker("Text Cleanup", selection: Binding(
            get: { model.preferences.effectiveHostCleanupTier },
            set: { choice in
                model.update { $0.hostCleanupTier = choice }
                if choice == .localTagger || choice == .automatic {
                    fastLocal.install()
                    PhoneDictationCleanup.prepareLocalTaggerIfSelected()
                }
            }
        )) {
            Text("Automatic").tag(DictationCleanupTier.automatic)
            Text("Rules Only (Fastest)").tag(DictationCleanupTier.rulesOnly)
            Text("Fast Local (On-Device · ~3 ms)").tag(DictationCleanupTier.localTagger)
            Text("Apple Foundation Models (On-Device)").tag(DictationCleanupTier.foundationModels)
            Text("Cloud AI (Text-Only BYOK)").tag(DictationCleanupTier.anthropicCloud)
        }
        if tier == .automatic {
            let refused = CloudFailure(label: nil, refusals: CloudCleanupFailover.refusals(
                primary: cloudModel, isAutomatic: true, failures: PhoneCloudKeys.failures, apiKeys: { cloudKeys[$0] ?? [] }
            ))
            let active = CloudCleanupFailover.candidateModels(
                primary: cloudModel, isAutomatic: true,
                failures: PhoneCloudKeys.failures, apiKeys: { cloudKeys[$0] ?? [] }
            ).first
            let usesCloud = model.preferences.hostUsesCloudInAutomatic
            Toggle("Use Cloud AI", isOn: model.binding(\.hostUsesCloudInAutomatic))
            if usesCloud {
                Text(active.map { "Uses \($0.shortName) for dictation text. Offline, it uses Fast Local." }
                    ?? refused.map { "Using Fast Local: \($0.message)." }
                    ?? "Using Fast Local. Save a \(cloudModel.provider.displayName) key to use \(cloudModel.shortName) when online.")
                    .caption()
            }
        }
        if tier == .localTagger || tier == .automatic {
            LabeledContent("Fast Local Model") {
                HStack(spacing: 8) {
                    Text(fastLocal.statusText)
                    switch fastLocal.status {
                    case .notInstalled, .failed:
                        Button(fastLocal.status == .notInstalled ? "Download" : "Retry") { fastLocal.install() }
                            .buttonStyle(.borderless)
                    case .downloading, .preparing:
                        ProgressView()
                    case .ready, .unavailable:
                        EmptyView()
                    }
                }
            }
            .font(.footnote)
            Text("Removes ums, stutters and simple self-corrections (\u{201C}Tuesday, actually Wednesday\u{201D}) in a few milliseconds, and never adds a word you didn't say. Runs in Afterword and, on iPhones with 8 GB of memory or more, inside the keyboard; never in login, URL, search or number fields. A one-time 30 MB download; until it's ready, dictation uses Rules Only.")
                .caption()
        }
        if tier == .foundationModels {
            LabeledContent("Apple Intelligence", value: PhoneDictationCleanup.foundationModelsAvailability().label)
                .font(.footnote)
        }
        if tier == .automatic || tier == .anthropicCloud {
            let provider = cloudModel.provider
            Picker("Cloud Model", selection: Binding(
                get: { model.preferences.hostCloudModel },
                set: selectCloudModel
            )) {
                ForEach(CloudTextModel.forCleanup) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }
            let keys = cloudKeys[provider] ?? []
            CloudKeyList(
                provider: provider, keys: keys, failures: cloudKeyFailures,
                edit: { edit in
                    guard PhoneCloudKeys.edit(edit, for: provider) else { return false }
                    cloudKeys = PhoneCloudKeys.all()
                    reloadCloudKeyFailures()
                    return true
                },
                retry: { key in
                    PhoneCloudKeys.failures.clear([key])
                    reloadCloudKeyFailures()
                }
            )
            .id(provider)
            if let failure = CloudFailure(label: nil, refusals: CloudCleanupFailure.refusals(of: keys, in: cloudKeyFailures)) {
                let activeFallback = CloudCleanupFailover.activeFallbackLabel(
                    primary: cloudModel,
                    isAutomatic: tier == .automatic,
                    failures: PhoneCloudKeys.failures,
                    apiKeys: { cloudKeys[$0] ?? [] },
                    localFallback: "Fast Local"
                )
                Label(failure.settingsWarning(fallback: activeFallback, isAutomatic: tier == .automatic),
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                if let fallback = DictationCloudProvider.preferredReconciliationOrder.first(where: {
                    $0 != provider && configuredCloudProviders.contains($0)
                }) {
                    Button("Switch to \(fallback.defaultModel.displayName)") { selectCloudModel(fallback.defaultModel) }
                        .font(.footnote)
                }
            }
            if !configuredCloudProviders.contains(provider) {
                if tier == .anthropicCloud {
                    Label("No \(provider.displayName) key saved. Dictation uses Rules Only until you save a key.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let fallback = DictationCloudProvider.preferredReconciliationOrder.first(where: configuredCloudProviders.contains) {
                    Button("Switch to \(fallback.defaultModel.displayName)") { selectCloudModel(fallback.defaultModel) }
                        .font(.footnote)
                }
            }
            Toggle("Send context", isOn: model.binding(\.hostSendsSurroundingContext))
                .font(.footnote)
            Toggle("Sync API keys via iCloud Keychain", isOn: Binding(get: { syncsCloudKeys }, set: syncCloudKeys))
                .font(.footnote)
            Text("The keyboard with Full Access and warm sessions send your provider the dictation text and the words in your personal dictionary. With context on, they also send up to 1,000 characters on each side of the cursor, your dictations of the last 5 minutes and names from your Macs' pinned projects. Never audio, and nothing from password, code, search or address fields.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Toggle("Select-to-Rewrite Edit Mode", isOn: model.binding(\.editModeEnabled))
        Text(
            model.preferences.editModeEnabled
                ? "Highlight text in a non-literal field, tap Dictate, and speak an instruction to rewrite it in place with 1-tap Strip Undo."
                : "Off by default: dictating with text selected replaces it literally with what you said."
        )
        .caption()
    }

    /// Saves every key again, as one that iCloud Keychain syncs or not.
    private func syncCloudKeys(_ syncs: Bool) {
        syncsCloudKeys = syncs
        PhoneDictationCleanup.cloudConfig.syncKeyInICloudKeychain = syncs
        for provider in DictationCloudProvider.allCases {
            _ = ProviderKeyStore.updateSynchronizable(syncs, for: provider)
        }
        cloudKeys = PhoneCloudKeys.all()
    }

    // MARK: - Personal dictionary

    private var dictionarySection: some View {
        Section {
            ForEach(Array(model.preferences.vocabulary.terms.enumerated()), id: \.offset) { _, term in
                Text(term)
            }
            .onDelete { offsets in
                let terms = model.preferences.vocabulary.terms
                model.removeTerms(offsets.compactMap { terms.indices.contains($0) ? terms[$0] : nil })
            }
            HStack {
                TextField("Add a word or name", text: $newTerm)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(addTerm)
                Button("Add", action: addTerm)
                    .disabled(newTerm.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            #if AFTERWORD_OWNER_BUILD
            NavigationLink("Learned from Your Dictations") {
                iPhoneAutoDomainTermsView(manualTerms: model.preferences.vocabulary.cleanedTerms)
            }
            #endif
        } header: {
            Text("Personal Dictionary")
        } footer: {
            Text("Never autocorrected, offered while typing, and spelled exactly in dictation.")
        }
    }

    private func addTerm() {
        let term = newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        model.addTerm(term)
        newTerm = ""
    }

    private var replacementsSection: some View {
        Section {
            ForEach(model.preferences.vocabulary.replacements) { replacement in
                LabeledContent(replacement.from) {
                    Text(replacement.to).foregroundStyle(.secondary)
                }
            }
            .onDelete { offsets in
                let replacements = model.preferences.vocabulary.replacements
                model.removeReplacements(ids: Set(offsets.compactMap { replacements.indices.contains($0) ? replacements[$0].id : nil }))
            }
            VStack(spacing: 8) {
                TextField("When I say…", text: $newFrom)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Type…", text: $newTo)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if DictationReplacement(from: newFrom, to: newTo).isTooLong {
                    Text("Use \(DictationVocabulary.maxReplacementWords) words or fewer; longer phrases are never matched.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Add Replacement", action: addReplacement)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .disabled(!Self.canAdd(DictationReplacement(from: newFrom, to: newTo)))
            }
        } header: {
            Text("Replacements")
        } footer: {
            Text("Whole words, any capitalization, applied to every dictation.")
        }
    }

    private func addReplacement() {
        let replacement = DictationReplacement(
            from: newFrom.trimmingCharacters(in: .whitespacesAndNewlines),
            to: newTo.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard Self.canAdd(replacement) else { return }
        model.addReplacement(replacement)
        newFrom = ""
        newTo = ""
    }

    private static func canAdd(_ replacement: DictationReplacement) -> Bool {
        replacement.isUsable && !replacement.isTooLong
    }

    // MARK: - Typing

    private var typingSection: some View {
        Section("Typing") {
            Toggle("Autocorrect", isOn: model.binding(\.autocorrect))
            Toggle("Swipe Typing", isOn: model.binding(\.swipeTyping))
            Toggle("Haptics", isOn: model.binding(\.haptics))
            Toggle("Auto-Capitalization", isOn: model.binding(\.autoCapitalization))
        }
    }

    // MARK: - Local Diagnostics (Opt-In)

    private var diagnosticsSection: some View {
        let isOn = diagnostics?.isEnabled == true
        let hasData = (diagnostics?.totalBytes ?? 0) > 0
        return Section {
            #if AFTERWORD_OWNER_BUILD
            RecentDictationsView(defaults: KeyboardKitStorage.defaults)
            #endif
            Toggle(
                "Record Local Diagnostics (7 Days)",
                isOn: Binding(
                    get: { isOn },
                    set: { enabled in
                        KeyboardDiagnosticCapture.shared.setEnabled(enabled)
                        KeyboardBridgeSignal.preferences.post()
                        diagnosticExportURL = nil
                        diagnostics = KeyboardDiagnosticCapture.shared.summary()
                    }
                )
            )
            if isOn {
                Toggle(
                    "Include Dictation Audio Clips",
                    isOn: Binding(
                        get: { diagnostics?.saveAudio == true },
                        set: { save in
                            KeyboardDiagnosticCapture.shared.setSaveAudio(save)
                            KeyboardBridgeSignal.preferences.post()
                            diagnostics = KeyboardDiagnosticCapture.shared.summary()
                        }
                    )
                )
                if let expires = diagnostics?.expiresAt {
                    LabeledContent("Auto-off") {
                        Text(expires.formatted(date: .abbreviated, time: .shortened))
                            .caption()
                    }
                }
            }
            if let diagnostics, hasData || isOn {
                LabeledContent("Stored locally") {
                    Text(Self.formatDiagnosticStorage(diagnostics))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if hasData {
                if let exportURL = diagnosticExportURL {
                    ShareLink(item: exportURL) {
                        Label("Share Diagnostics Archive", systemImage: "square.and.arrow.up")
                    }
                } else {
                    Button {
                        diagnosticExportURL = KeyboardDiagnosticCapture.shared.exportZipURL()
                    } label: {
                        Label("Prepare Diagnostics Export", systemImage: "archivebox")
                    }
                }
                Button("Delete All Diagnostics", role: .destructive) {
                    confirmsPurgeDiagnostics = true
                }
            }
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Off by default. After 7 days it turns off and deletes everything it recorded. Captures touch coordinates, autocorrect decisions, dictation transcripts, audio levels, and up to 30 recent WAV clips locally inside the App Group (excluded from iCloud backups and never synced or written to system logs). Password, OTP, credit-card, address, email, phone, URL, and search fields are never recorded.")
        }
    }

    private static func formatDiagnosticStorage(_ s: KeyboardDiagnosticCapture.Summary) -> String {
        let logKB = Int((Double(s.typingBytes + s.dictationBytes) / 1_024.0).rounded())
        if s.audioFileCount > 0 {
            let audioMB = Double(s.audioBytes) / 1_048_576.0
            return String(format: "%d KB logs · %d clips (%.1f MB)", logKB, s.audioFileCount, audioMB)
        }
        return "\(logKB) KB logs"
    }
}

// MARK: - Keyboard Sandbox

/// The live Afterword keyboard inside the app, typing into a buffer, next to a native text field
/// for comparison. Dictation goes through the same App Group bridge and warm session the
/// keyboard extension uses.
private struct KeyboardSandboxView: View {
    let store: AfterwordStore
    @StateObject private var sandbox = KeyboardSandboxModel()
    @State private var nativeText = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Native Text Field") {
                    TextField("Type with the system keyboard", text: $nativeText, axis: .vertical)
                        .lineLimit(2...4)
                }
                Section {
                    Text(sandbox.buffer.text.isEmpty ? "Type below…" : sandbox.buffer.text)
                        .foregroundStyle(sandbox.buffer.text.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
                        .textSelection(.enabled)
                    Button("Clear", systemImage: "xmark.circle") { sandbox.buffer.replace(with: "") }
                        .disabled(sandbox.buffer.text.isEmpty)
                } header: {
                    Text("Afterword Keyboard")
                } footer: {
                    if let message = sandbox.message {
                        Text(message)
                    }
                }
            }
            AfterwordKeyboardSandboxView(host: sandbox.host)
                .fixedSize(horizontal: false, vertical: true)
        }
        .navigationTitle("Keyboard Sandbox")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { sandbox.attach(session: store.dictationSession) }
        .onChange(of: store.dictationSession?.state) { _, state in
            if let state { sandbox.sessionChanged(state) }
        }
        .onDisappear { sandbox.detach() }
    }
}

/// Drives the Sandbox's keyboard: typing goes into `buffer`; Dictate sends the warm session a
/// command over the bridge and types its result, exactly as the keyboard extension does.
@MainActor
private final class KeyboardSandboxModel: ObservableObject {
    let buffer = KeyboardTextBuffer()
    let dictation = KeyboardDictationModel()
    let host: AfterwordKeyboardHost
    @Published var message: String?
    private weak var session: PhoneDictationSessionService?
    private var jobID: String?
    private var startSent = false
    private var startTask: Task<Void, Never>?
    private var progress = WarmJobProgress()
    private var cancellables: Set<AnyCancellable> = []

    init() {
        host = AfterwordKeyboardHost(buffer: buffer, model: dictation)
        host.allowsHaptics = { KeyboardKitPreferences.current.haptics }
        // The 中 key works here as in the keyboard, with the same keys and Foundation Models.
        host.translator = KeyboardTranslator()
        buffer.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        dictation.hasFullAccess = true
        dictation.isWarmAvailable = true
        dictation.style = KeyboardKitPreferences.current.style
        dictation.onDictateTap = { [weak self] in self?.startDictation() }
        dictation.onStopTap = { [weak self] in self?.stopOrAbort() }
        dictation.onCancelTap = { [weak self] in
            self?.cancelDictation()
        }
        dictation.onStyleSelected = { [weak self] style in self?.dictation.style = style }
        dictation.onOpenURL = { _ in }
    }

    func attach(session: PhoneDictationSessionService?) {
        self.session = session
        host.syncSettings()
    }

    func detach() {
        cancelDictation()
    }

    private func startDictation() {
        guard let session, let bridge = session.bridge else {
            message = "Dictation needs the App Group; typing still works."
            return
        }
        guard jobID == nil else { return }
        message = nil
        let job = UUID().uuidString
        jobID = job
        startSent = false
        progress = WarmJobProgress()
        dictation.stagePhase = .starting
        startTask?.cancel()
        startTask = Task { [weak self] in
            // Re-check before opening the microphone: releasing Dictate right after tap can clear
            // `jobID` before this Task begins executing.
            guard let self, !Task.isCancelled, self.jobID == job else { return }
            if !session.isWarm {
                guard await session.startWarmSession(jobID: job) else {
                    guard self.jobID == job else { return }
                    self.jobID = nil
                    self.startSent = false
                    self.startTask = nil
                    self.dictation.stagePhase = .idle
                    self.message = session.lastMessage ?? "Couldn't open the microphone."
                    return
                }
            }
            guard !Task.isCancelled, self.jobID == job else { return }
            self.startSent = true
            self.startTask = nil
            bridge.send(.start, jobID: job, style: self.dictation.style, document: self.buffer.documentIdentifier)
            KeyboardBridgeSignal.command.post()
        }
    }

    private func stopOrAbort() {
        guard jobID != nil else { return }
        if !startSent {
            // Released before cold startup sent `.start`: abort cleanly so we neither open the
            // microphone after release nor send Stop ahead of Start.
            startTask?.cancel()
            startTask = nil
            jobID = nil
            dictation.stagePhase = .idle
            return
        }
        send(.stop)
    }

    private func cancelDictation() {
        startTask?.cancel()
        startTask = nil
        if startSent, jobID != nil { send(.cancel) }
        jobID = nil
        startSent = false
        dictation.stagePhase = .idle
    }

    private func send(_ kind: KeyboardCommandKind) {
        guard let job = jobID, let bridge = session?.bridge else { return }
        bridge.send(kind, jobID: job, style: dictation.style)
        KeyboardBridgeSignal.command.post()
    }

    func sessionChanged(_ state: KeyboardDictationState) {
        guard let job = jobID else { return }
        switch state {
        case .starting: dictation.stagePhase = .starting
        case .recording: dictation.stagePhase = .recording
        case .transcribing: dictation.stagePhase = .transcribing
        case .ready, .offline, .failed: break
        }
        // The session's idle `.ready` before this job begins is not its end.
        switch progress.observe(state) {
        case nil:
            return
        case .finished:
            jobID = nil
            startSent = false
            dictation.stagePhase = .idle
            if let bridge = session?.bridge, let result = bridge.pendingResult(), result.jobID == job,
               bridge.claimResult(result.id) {
                host.insertDictation(result.text, style: result.style)
            }
        case .failed:
            jobID = nil
            startSent = false
            message = session?.lastMessage
            dictation.stagePhase = .idle
        }
    }
}

/// A way to choose the keyboard's engine: Automatic, or one engine.
private struct KeyboardEngineRow<Explanation: View>: View {
    let name: String
    var badge: String?
    let isSelected: Bool
    @ViewBuilder let explanation: Explanation
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? libraryTint : Color.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(name)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                        if let badge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(libraryTint)
                        }
                    }
                    explanation
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The API keys as Settings shows and changes them.
private enum PhoneCloudKeys {
    static var failures: CloudCleanupFailureStore { CloudCleanupFailureStore(defaults: KeyboardKitStorage.defaults) }

    static func all() -> [DictationCloudProvider: [CloudAPIKey]] { ProviderKeyStore.allKeys() }

    /// A key entered or taken away loses its backoff.
    static func edit(_ edit: ProviderKeyEdit, for provider: DictationCloudProvider) -> Bool {
        guard ProviderKeyStore.save(
            edit, for: provider, synchronizable: PhoneDictationCleanup.cloudConfig.syncKeyInICloudKeychain
        ) != nil else { return false }
        failures.clear(edit.touched(for: provider))
        return true
    }
}

/// Settings › Keyboard › Translation: the 中 key (off until turned on here), Simplified or
/// Traditional characters, the tone, the translator (a BYOK cloud model, Claude Sonnet 5.5 by
/// default, with Apple Intelligence on this iPhone as the fallback), names and family terms to
/// keep consistent, and what the strip shows after translating.
private struct KeyboardTranslationSettingsView: View {
    @ObservedObject var model: KeyboardSettingsModel
    @State private var cloudKeys: [DictationCloudProvider: [CloudAPIKey]] = [:]
    @State private var newEnglish = ""
    @State private var newChinese = ""

    private var settings: KeyboardTranslationSettings { model.preferences.translation }

    var body: some View {
        Form {
            Section {
                Toggle("Translate key (中)", isOn: model.binding(\.translation.enabled))
            } footer: {
                Text("Adds 中 to the keyboard's suggestion bar. Tap it to turn the English you typed into Mandarin, or hold it, say it in English and let go. Undo puts your English back. Never in password, login, email, web address, search or number fields.")
            }
            Section("Chinese") {
                Picker("Characters", selection: model.binding(\.translation.script)) {
                    ForEach(ChineseScript.allCases) { Text($0.displayName).tag($0) }
                }
                Picker("Tone", selection: model.binding(\.translation.tone)) {
                    ForEach(TranslationTone.allCases) { Text($0.displayName).tag($0) }
                }
            }
            translatorSection
            glossarySection
            Section {
                Toggle("Show Pinyin", isOn: model.binding(\.translation.showPinyin))
                Toggle("Show English read-back", isOn: model.binding(\.translation.showReadBack))
            } header: {
                Text("After translating")
            } footer: {
                Text("Shown beside Undo. The read-back translates the Chinese back into English with a second request to the same translator.")
            }
        }
        .navigationTitle("Translation")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { cloudKeys = PhoneCloudKeys.all() }
    }

    @ViewBuilder
    private var translatorSection: some View {
        let provider = settings.model.provider
        let onDevice = PhoneDictationCleanup.foundationModelsAvailability()
        Section {
            Picker("Translator", selection: model.binding(\.translation.model)) {
                ForEach(CloudTextModel.forTranslation) { Text($0.translationName).tag($0) }
            }
            CloudKeyList(provider: provider, keys: cloudKeys[provider] ?? [], allowsChanges: false, edit: { edit in
                guard PhoneCloudKeys.edit(edit, for: provider) else { return false }
                cloudKeys = PhoneCloudKeys.all()
                return true
            })
            .id(provider)
            let refused = CloudFailure(label: nil, refusals: CloudCleanupFailure.refusals(
                of: cloudKeys[provider] ?? [], in: PhoneCloudKeys.failures.active()
            ))
            if let refused {
                Label(
                    "\(refused.message). " + (settings.onDeviceFallback && onDevice.available
                        ? "Translations run on this iPhone until that's fixed. " : "中 can't translate until that's fixed. ")
                        + (refused.fix.map { "\($0)." } ?? ""),
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
            if cloudKeys[provider] == nil {
                Label(
                    settings.onDeviceFallback && onDevice.available
                        ? "No \(provider.displayName) key yet: translations run on this iPhone until one is saved."
                        : "No \(provider.displayName) key yet: 中 can't translate until one is saved.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
            Toggle("Translate on this iPhone as a fallback", isOn: model.binding(\.translation.onDeviceFallback))
            if settings.onDeviceFallback {
                LabeledContent("Apple Intelligence", value: onDevice.label)
                    .font(.footnote)
            }
        } header: {
            Text("Translator")
        } footer: {
            Text("Only the message's text goes to \(provider.displayName), with your own API key (plus any names and terms below that it mentions): never audio, and nothing else in the field. Without a key or a connection, Apple Intelligence translates on this iPhone instead and the bar says On-device (it's more literal with idioms). With the fallback off, your English stays as it is.")
        }
    }

    private var glossarySection: some View {
        Section {
            ForEach(settings.glossary) { entry in
                LabeledContent(entry.english, value: entry.chinese.isEmpty ? "Kept as written" : entry.chinese)
            }
            .onDelete { offsets in
                let ids = Set(offsets.compactMap { settings.glossary.indices.contains($0) ? settings.glossary[$0].id : nil })
                model.update { $0.translation.glossary.removeAll { ids.contains($0.id) } }
            }
            if settings.glossary.count < TranslationGlossaryEntry.maxEntries {
                HStack {
                    TextField("Name or term (Lily, Grandma)", text: $newEnglish)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                    TextField("Chinese (optional)", text: $newChinese)
                        .autocorrectionDisabled()
                    Button("Add", action: addGlossaryEntry)
                        .disabled(newEnglish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } header: {
            Text("Names & family terms")
        } footer: {
            Text("Keeps names and family words the same every time. Leave Chinese empty to keep a name as written, so Lily stays Lily; or give one, so Grandma is always 奶奶.")
        }
    }

    private func addGlossaryEntry() {
        guard let entry = TranslationGlossaryEntry(english: newEnglish, chinese: newChinese).cleaned else { return }
        model.update { prefs in
            prefs.translation.glossary.removeAll { $0.english.caseInsensitiveCompare(entry.english) == .orderedSame }
            prefs.translation.glossary.append(entry)
        }
        newEnglish = ""
        newChinese = ""
    }
}
// MARK: - Mic Calibration (CBT-75)

/// Compares the headset and iPhone microphones on the real keyboard, scoring every
/// sentence against what was shown. The keyboard's dictations land in a plain text field here, so
/// they go through exactly the capture path used everywhere else.
@MainActor
final class MicCalibrationModel: ObservableObject {
    enum Stage { case setup, running, finished }

    @Published var stage: Stage = .setup
    @Published var place: MicCalibrationPlace = .home
    @Published private(set) var report: MicCalibrationReport?
    @Published private(set) var roundIndex = 0
    @Published private(set) var sentenceIndex = 0
    @Published private(set) var keyboardIsUp = true
    @Published private(set) var lastClip: MicCalibrationClip?
    @Published private(set) var status: String?
    @Published var fieldText = ""

    private weak var dictationSession: PhoneDictationSessionService?
    private var timer: Timer?
    private var runStartedAt: Double = 0
    private var sessionSavedAt = Date.distantPast
    private var lifecycle: [NSObjectProtocol] = []

    init(session: PhoneDictationSessionService?) {
        dictationSession = session
    }

    var mode: MicCalibrationMode { MicCalibration.rounds[min(roundIndex, MicCalibration.rounds.count - 1)] }
    var sentence: String { MicCalibration.sentences[min(sentenceIndex, MicCalibration.sentences.count - 1)] }

    func start() {
        guard let headset = KeyboardMicrophoneSetting.connectedHeadset else { return }
        let run = UUID().uuidString
        runStartedAt = Date().timeIntervalSince1970
        report = MicCalibrationReport(run: run, place: place, headset: headset, startedAt: runStartedAt, rounds: [])
        lastClip = nil
        status = nil
        stage = .running
        MicCalibrationMarks.clear()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // Only while Afterword is in front: in any other app the keyboard dictates as every day,
        // and nothing there is tagged as a calibration sentence.
        let center = NotificationCenter.default
        lifecycle = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
                MicCalibrationSession.clear()
                KeyboardBridgeSignal.preferences.post()
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.stage == .running else { return }
                    self.saveSession()
                    KeyboardBridgeSignal.preferences.post()
                }
            },
        ]
        beginRound(0)
    }

    /// Stop the comparison and keep its results.
    func stop() {
        guard stage == .running else { return }
        finish()
    }

    /// The sentence didn't go in (cancelled, or the keyboard was elsewhere): counted as broken.
    func skipSentence() {
        record(MicCalibrationClip(sentence: sentenceIndex, text: "", errors: 0, words: MicCalibrationScoring.words(sentence).count,
                                  broken: "skipped", result: nil))
    }

    private func beginRound(_ index: Int) {
        guard stage == .running else { return }
        roundIndex = index
        sentenceIndex = 0
        report?.rounds.append(MicCalibrationRound(mode: mode))
        saveSession()
        // The keyboard reads the next round's setup from the App Group.
        KeyboardBridgeSignal.preferences.post()
        if dictationSession?.isWarm == true {
            // An open warm session would take the keyboard's dictation away from its own capture.
            dictationSession?.stopWarmSession(reason: "mic calibration")
        }
    }

    private func saveSession() {
        guard let report else { return }
        MicCalibrationSession(run: report.run, place: report.place, round: roundIndex + 1, mode: mode,
                              sentence: sentenceIndex, reference: sentence).save()
        sessionSavedAt = Date()
    }

    private var clipID: MicCalibrationClipID? {
        report.map { MicCalibrationClipID(run: $0.run, round: roundIndex + 1, sentence: sentenceIndex) }
    }

    private func poll() {
        guard stage == .running, let clipID else { return }
        // A long pause mustn't let the round's setup lapse in the keyboard.
        if Date().timeIntervalSince(sessionSavedAt) > 30 { saveSession() }
        keyboardIsUp = MicCalibrationMarks.keyboardIsUp(since: runStartedAt)
        guard let result = MicCalibrationResult.latest(), result.clip == clipID else { return }
        let counts = MicCalibrationScoring.wordErrors(reference: sentence, hypothesis: result.text)
        record(MicCalibrationClip(sentence: sentenceIndex, text: result.text, errors: counts.errors, words: counts.words,
                                  broken: MicCalibrationScoring.brokenReason(result, reference: sentence), result: result))
    }

    private func record(_ clip: MicCalibrationClip) {
        guard stage == .running else { return }
        report?.rounds[roundIndex].clips.append(clip)
        guard let current = report?.rounds[roundIndex] else { return }
        lastClip = clip
        // Publish the next clip synchronously so the poller cannot score the same result twice.
        if current.brokenCount >= MicCalibration.brokenClipsToStop {
            report?.rounds[roundIndex].captureProblem = true
            status = "Round \(roundIndex + 1) stopped because the recording failed."
            nextRound()
        } else if sentenceIndex + 1 >= MicCalibration.sentences.count {
            nextRound()
        } else {
            sentenceIndex += 1
            saveSession()
        }
    }

    private func nextRound() {
        if roundIndex + 1 >= MicCalibration.rounds.count {
            finish()
        } else {
            beginRound(roundIndex + 1)
        }
    }

    private func finish() {
        timer?.invalidate()
        timer = nil
        lifecycle.forEach(NotificationCenter.default.removeObserver)
        lifecycle = []
        report?.finishedAt = Date().timeIntervalSince1970
        report?.save()
        MicCalibrationSession.clear()
        MicCalibrationMarks.clear()
        // The keyboard resumes the everyday capture and cleanup policy.
        KeyboardBridgeSignal.preferences.post()
        stage = .finished
    }
}

struct MicCalibrationView: View {
    @StateObject private var model: MicCalibrationModel
    @State private var headset = KeyboardMicrophoneSetting.connectedHeadset

    init(session: PhoneDictationSessionService?) {
        _model = StateObject(wrappedValue: MicCalibrationModel(session: session))
    }

    var body: some View {
        Group {
            switch model.stage {
            case .setup: setup
            case .running: running
            case .finished: results
            }
        }
        .navigationTitle("Mic Calibration")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            headset = KeyboardMicrophoneSetting.connectedHeadset
            if model.stage == .running, headset != model.report?.headset { model.stop() }
        }
        .onDisappear { model.stop() }
    }

    private var setup: some View {
        Form {
            Section {
                Picker("Where", selection: $model.place) {
                    ForEach(MicCalibrationPlace.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Button("Start", systemImage: "play.fill") { model.start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(headset == nil)
            } footer: {
                if let headset {
                    Text("Keep \(headset) connected. Read the same \(MicCalibration.sentences.count) sentences twice, first with your headset mic and then with the iPhone mic. The location labels the test only. A clear iPhone win applies to this headset for five minutes.")
                } else {
                    Text("Connect a Bluetooth headset to compare its microphone with the iPhone mic.")
                }
            }
            if let headset, let report = MicCalibrationReport.latest(headset: headset) {
                Section("Last run · \(headset)") { summary(report) }
            }
        }
    }

    private var running: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Round \(model.roundIndex + 1) of \(MicCalibration.rounds.count) · \(model.mode.title)")
                .font(.headline)
            Text(model.mode.detail).font(.footnote).foregroundStyle(.secondary)
            Text("Sentence \(model.sentenceIndex + 1) of \(MicCalibration.sentences.count)")
                .font(.caption).foregroundStyle(.secondary)
            Text(model.sentence)
                .font(.title2.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Group {
                if !model.keyboardIsUp {
                    Label("Switch to the Afterword keyboard with the 🌐 key.", systemImage: "globe")
                        .foregroundStyle(.orange)
                } else {
                    Label("Tap Dictate and read it straight away.", systemImage: "mic")
                        .foregroundStyle(.secondary)
                }
            }
            if let status = model.status {
                Text(status).font(.footnote).foregroundStyle(.secondary)
            }
            if let clip = model.lastClip {
                Text(clipLine(clip)).font(.footnote).foregroundStyle(clip.broken == nil ? Color.secondary : Color.orange)
            }
            MicCalibrationField(text: $model.fieldText)
                .frame(height: 44)
            HStack {
                Button("Skip sentence") { model.skipSentence() }
                Spacer()
                Button("Stop", role: .destructive) { model.stop() }
            }
            .buttonStyle(.bordered)
            Spacer(minLength: 0)
        }
        .padding()
    }

    private var results: some View {
        Form {
            if let report = model.report {
                Section("This run · \(report.place.title)") { summary(report) }
                let choice = KeyboardMicrophoneSetting.choose(headset: report.headset)
                Section {
                    LabeledContent("Microphone with \(report.headset)", value: choice.preferIPhone ? "iPhone mic" : "Headset mic")
                } footer: {
                    Text(choice.preferIPhone
                        ? "The keyboard tries your headset again automatically."
                        : "The keyboard keeps your headset mic unless the iPhone mic is clearly more accurate in a complete comparison.")
                }
            }
            Section {
                Button("Run again", systemImage: "arrow.clockwise") { model.stage = .setup }
            }
        }
    }

    @ViewBuilder
    private func summary(_ report: MicCalibrationReport) -> some View {
        ForEach(Array(report.rounds.enumerated()), id: \.offset) { _, round in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(round.mode.title).font(.subheadline.weight(.semibold))
                    if report.winner == round.mode { Image(systemName: "star.fill").foregroundStyle(.yellow) }
                    Spacer()
                    Text(round.captureProblem ? "Capture problem" : round.wordErrorRate.map { String(format: "%.0f%% wrong", $0 * 100) } ?? "—")
                        .foregroundStyle(round.captureProblem ? Color.orange : Color.primary)
                }
                Text(roundDetail(round)).font(.caption).foregroundStyle(.secondary)
            }
        }
        if report.rounds.isEmpty {
            Text("Stopped before the first sentence.").foregroundStyle(.secondary)
        }
    }

    private func roundDetail(_ round: MicCalibrationRound) -> String {
        var parts = ["\(round.scored.count) of \(round.clips.count) sentences scored"]
        if let delay = round.medianStartDelayMs { parts.append(String(format: "starts in %.1f s", Double(delay) / 1_000)) }
        if let mic = round.micBySound { parts.append("sounds like \(mic == "airpods" ? "AirPods" : "iPhone mic")") }
        if let p90 = round.medianP90DBFS { parts.append(String(format: "%.0f dBFS", p90)) }
        return parts.joined(separator: " · ")
    }

    private func clipLine(_ clip: MicCalibrationClip) -> String {
        if let broken = clip.broken { return "Last sentence: \(broken)." }
        var line = "Last sentence: \(clip.errors) of \(clip.words) words wrong"
        if let delay = clip.result?.startDelayMs { line += String(format: " · started in %.1f s", Double(delay) / 1_000) }
        return line + "."
    }
}

/// A plain text field that stays focused, so the system shows the Afterword keyboard over it.
private struct MicCalibrationField: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.borderStyle = .roundedRect
        field.placeholder = "Dictated text appears here"
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        DispatchQueue.main.async { field.becomeFirstResponder() }
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        if field.text != text { field.text = text }
        if !field.isFirstResponder, field.window != nil { field.becomeFirstResponder() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    @MainActor
    final class Coordinator: NSObject {
        let text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ field: UITextField) { text.wrappedValue = field.text ?? "" }
    }
}

#if AFTERWORD_OWNER_BUILD
/// The terms the hub learned from the owner's dictations. Swipe one to ignore it on this iPhone.
private struct iPhoneAutoDomainTermsView: View {
    let manualTerms: [String]

    @State private var learned: [String] = []
    @State private var ignored = AutoDomainTermBlocklist.shared.terms

    private var terms: [String] {
        let known = Set((ignored + manualTerms).map { $0.lowercased() })
        return learned.filter { !known.contains($0.lowercased()) }
    }

    var body: some View {
        List {
            Section {
                ForEach(terms, id: \.self) { term in
                    Text(term).swipeActions {
                        Button("Ignore") {
                            AutoDomainTermBlocklist.shared.ignore(term)
                            ignored = AutoDomainTermBlocklist.shared.terms
                        }
                    }
                }
            } footer: {
                Text("Names and terms you use in several dictations. Cleanup uses them to fix what was misheard. Swipe one to ignore it.")
            }
            if !ignored.isEmpty {
                Section("Ignored") {
                    ForEach(ignored, id: \.self) { term in
                        LabeledContent(term) {
                            Button("Use Again") {
                                AutoDomainTermBlocklist.shared.restore(term)
                                ignored = AutoDomainTermBlocklist.shared.terms
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Learned Terms")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            learned = await HubContextClient.shared.fetch(endpoint: PhoneTrainingCapture.store?.hubEndpoint())?.autoDomainTerms ?? []
        }
    }
}
#endif
#endif
