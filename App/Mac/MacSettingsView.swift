#if os(macOS)
import AfterwordCore
import AppKit
import SwiftUI

enum MacSettingsTab: Hashable {
    case general
    case dictation
    case transcription
    case syncAndLogs
}

/// Lets other windows (the menu bar) open Settings on a specific tab.
@MainActor
final class MacSettingsNavigation: ObservableObject {
    static let shared = MacSettingsNavigation()

    /// Consumed by `MacSettingsView` as soon as it sees it.
    @Published var requestedTab: MacSettingsTab?
    /// Which Speed vs accuracy chart Transcription settings opens on ("Compare models" in Dictation).
    @Published var requestedFrontierJob: ASRJob?
}

struct MacSettingsView: View {
    @ObservedObject var store: AfterwordStore
    @State private var selectedTab: MacSettingsTab

    init(store: AfterwordStore, initialTab: MacSettingsTab = .general) {
        self.store = store
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("General", systemImage: "gearshape", value: MacSettingsTab.general) {
                MacGeneralSettings(loginItem: store.loginItem)
            }
            if let dictation = store.dictation {
                Tab("Dictation", systemImage: "mic", value: MacSettingsTab.dictation) {
                    MacDictationSettingsView(controller: dictation, transcription: store.transcription, settings: store.settings)
                }
            }
            Tab("Transcription", systemImage: "text.quote", value: MacSettingsTab.transcription) {
                MacTranscriptionSettings(store: store, settings: store.settings)
            }
            Tab("Sync & Logs", systemImage: "icloud", value: MacSettingsTab.syncAndLogs) {
                MacSyncLogsSettings(store: store)
            }
        }
        .scenePadding()
        // Resizable, with room for the Audio Enhancement section without clipping.
        .frame(minWidth: 580, idealWidth: 620, minHeight: 580, idealHeight: 640)
        // Fires on subscribe too, so a request made just before this window opened still lands.
        .onReceive(MacSettingsNavigation.shared.$requestedTab) { tab in
            guard let tab else { return }
            if tab != .dictation || store.dictation != nil {
                selectedTab = tab
            }
            // Cleared after this delivery, not re-entrantly inside it.
            Task { @MainActor in
                if MacSettingsNavigation.shared.requestedTab == tab {
                    MacSettingsNavigation.shared.requestedTab = nil
                }
            }
        }
    }
}

// MARK: - General

private struct MacGeneralSettings: View {
    @ObservedObject var loginItem: LoginItemService
    @State private var showsNotices = false

    private static var versionDescription: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "–"
        let build = info?["CFBundleVersion"] as? String ?? "–"
        return "\(version) (\(build))"
    }

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Launch at Login",
                    isOn: Binding(
                        get: { loginItem.isEnabled },
                        set: { loginItem.setEnabled($0) }
                    )
                )
                LabeledContent("Status") {
                    Text(loginItem.statusDescription)
                        .foregroundStyle(.secondary)
                }
                if let error = loginItem.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            } footer: {
                Text("Launch at login keeps a transcription hub Mac ready to sync and transcribe new recordings, even after a restart.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Version", value: Self.versionDescription)
                LabeledContent("Acknowledgements") {
                    Button("Third-Party Notices…") { showsNotices = true }
                }
            } header: {
                Text("About")
            } footer: {
                Text("Licenses and attributions for the open-source code Afterword includes and the models it downloads.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { loginItem.refreshStatus() }
        .sheet(isPresented: $showsNotices) {
            MacThirdPartyNoticesSheet()
        }
    }
}

private struct MacThirdPartyNoticesSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Third-Party Notices")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
            Divider()
            ThirdPartyNoticesView()
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 480, idealHeight: 620)
    }
}

// MARK: - Transcription

private struct MacTranscriptionSettings: View {
    @ObservedObject var store: AfterwordStore
    @ObservedObject var settings: AfterwordSettings

    @State private var isRefreshing = false
    @State private var needsAnotherRefresh = false
    @State private var frontierJob: ASRJob = .recordings

    private static let localeOptions: [(id: String, label: String)] = [
        ("", "Automatic"),
        ("en_US", "English (en_US)"),
        ("es_ES", "Spanish (es_ES)"),
        ("fr_FR", "French (fr_FR)"),
        ("de_DE", "German (de_DE)"),
        ("ja_JP", "Japanese (ja_JP)"),
    ]

    private var installedVariants: Set<String> {
        store.transcription?.installedWhisperVariants ?? []
    }

    private var downloadingVariant: String? {
        store.transcription?.downloadingWhisperVariant
    }

    private var downloadProgress: Double {
        store.transcription?.whisperDownloadProgress ?? 0
    }

    private var installedParakeetVariants: Set<String> {
        store.transcription?.installedParakeetVariants ?? []
    }

    private var downloadingParakeetVariant: String? {
        store.transcription?.downloadingParakeetVariant
    }

    private var parakeetDownloadProgress: Double {
        store.transcription?.parakeetDownloadProgress ?? 0
    }

    private var installedCohereVariants: Set<String> {
        store.transcription?.installedCohereVariants ?? []
    }

    private var cohereInstalledBackends: [String: CohereRuntimeBackend] {
        store.transcription?.cohereInstalledBackends ?? [:]
    }

    private var downloadingCohereVariant: String? {
        store.transcription?.downloadingCohereVariant
    }

    private var cohereDownloadProgress: Double {
        store.transcription?.cohereDownloadProgress ?? 0
    }

    private var isAnyDownloadActive: Bool {
        store.transcription?.isDownloadingAnyModel == true
    }

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Auto-transcribe on this Mac",
                    isOn: Binding(
                        get: { settings.autoTranscribeOnThisMac },
                        set: { store.setAutoTranscribeOnThisMac($0) }
                    )
                )
                Text("Automatically transcribe new and synced recordings in the background on this Mac. Best kept on for an always-on desktop Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Live transcription while recording", isOn: $settings.liveTranscriptionWhileRecording)
                Text("Shows live text on screen while recording on this Mac using Cohere 2.0, Cohere Nano, or Parakeet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Default engine", selection: Binding(
                    get: { settings.defaultEngineID },
                    set: { newValue in
                        settings.defaultEngineID = newValue
                        refreshEngines()
                        // On an auto-transcribing Mac, start transcribing with the new engine right away.
                        if settings.autoTranscribeOnThisMac {
                            store.transcription?.scheduleDrain()
                        }
                    }
                )) {
                    Text("Automatic (Best Installed)").tag(AfterwordSettings.automaticEngineID)
                    Divider()
                    Text("Cohere (Built-in)").tag(CohereModelCatalog.engineID)
                    Text("Parakeet (Built-in)").tag(ParakeetModelCatalog.engineID)
                    Text("Whisper (Built-in)").tag(WhisperModelCatalog.engineID)
                    Text("Apple Speech").tag(AfterwordFormatters.appleSpeechEngineID)
                }

                if settings.defaultEngineID == AfterwordSettings.automaticEngineID {
                    LabeledContent("Active engine") {
                        Text(AfterwordFormatters.engineDisplayName(for: store.resolvedDefaultEngineID))
                            .foregroundStyle(.secondary)
                    }
                }

                Picker("Default language", selection: $settings.defaultLocaleIdentifier) {
                    ForEach(Self.localeOptions, id: \.id) { option in
                        Text(option.label).tag(option.id)
                    }
                    if !Self.localeOptions.contains(where: { $0.id == settings.defaultLocaleIdentifier }) {
                        Text(settings.defaultLocaleIdentifier).tag(settings.defaultLocaleIdentifier)
                    }
                }
            } header: {
                Text("Engine & Language")
            } footer: {
                Text("Automatic picks the highest-accuracy model already downloaded on this Mac (Cohere → Parakeet → Whisper → Apple Speech).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Show speed for", selection: $frontierJob) {
                    Text("Recordings").tag(ASRJob.recordings)
                    Text("Push-to-talk").tag(ASRJob.pushToTalk)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                ModelFrontierChart(list: chartList, inUse: frontierJob == .recordings ? inUseRef : dictationInUseRef)
            } header: {
                Text("Speed vs accuracy")
            } footer: {
                Text("Recommended models are the ones no other model here beats on both speed and accuracy. Speed differences nobody notices (under \(frontierJob.speedUnit.format(frontierJob.instantThreshold, long: true))) count as a tie.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                if let error = store.transcription?.parakeetDownloadError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if let error = store.transcription?.cohereDownloadError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if let error = store.transcription?.whisperDownloadError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                let list = modelList
                ForEach(list.visible) { choice in
                    modelRow(choice, list: list)
                }
                Toggle("Show all \(list.all.count) models", isOn: $settings.showAllModels)
                    .help("Lists every model Afterword supports, including ones another model beats on both speed and accuracy. Hiding a model never deselects or deletes it.")
            } header: {
                HStack {
                    Text("On-Device Models")
                    Spacer()
                    Button {
                        refreshEngines()
                    } label: {
                        if isRefreshing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(isRefreshing)
                    .help("Rescan installed local models")
                }
            } footer: {
                Text("Choosing a model makes it the default engine for new transcriptions; choose Automatic above to go back. Models in use, downloaded, or behind a transcript in your library always stay listed. Everything runs offline. \(CohereModelCatalog.attributionNotice)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            enhancementSettings
        }
        .formStyle(.grouped)
        .task { refreshEngines() }
        .onReceive(MacSettingsNavigation.shared.$requestedFrontierJob) { job in
            guard let job else { return }
            frontierJob = job
            DispatchQueue.main.async { MacSettingsNavigation.shared.requestedFrontierJob = nil }
        }
    }

    @ViewBuilder
    private var enhancementSettings: some View {
        let quality = settings.effectiveDenoiseQuality
        let transcription = store.transcription
        let showDenoiseDetails = transcription?.installedDenoiseQualities.isEmpty == false
            || transcription?.downloadingDenoiseQuality != nil
        let showDiarizerDetails = settings.diarizeDuringTranscription
            || transcription?.isDiarizerInstalled == true
            || transcription?.isDownloadingDiarizer == true

        Section("Audio Enhancement & Speakers") {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Clean Background Noise", value: "Automatic")
                    .help(ModelGuide.Helper.noiseCleaner.useWhen)
                Text("Automatic: cleans a temporary copy before transcribing when the recording is noisy and the engine is Parakeet, the only one it measurably helps (Cohere 2B gained nothing; Nano and Whisper got worse). Your original recording stays untouched.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if showDenoiseDetails {
                Picker("Noise Cleaner Quality", selection: $settings.denoiseQuality) {
                    ForEach(DenoiseQuality.allCases) { preset in
                        Text(preset.displayName).tag(preset.rawValue)
                    }
                }

                enhancementModelRow(
                    "Noise Cleaner Model",
                    size: quality.approximateSizeLabel,
                    installed: transcription?.installedDenoiseQualities.contains(quality) == true,
                    progress: transcription?.downloadingDenoiseQuality == quality ? transcription?.denoiseDownloadProgress : nil,
                    error: transcription?.denoiseDownloadError,
                    download: { Task { await transcription?.downloadDenoiseModel(quality: quality) } },
                    remove: { Task { await transcription?.removeDenoiseModel(quality: quality) } }
                )
            }

            Toggle("Identify Speakers", isOn: $settings.diarizeDuringTranscription)
                .help(ModelGuide.Helper.speakerIdentification.useWhen)

            if showDiarizerDetails {
                enhancementModelRow(
                    "Speaker Identification Model",
                    size: SpeakerDiarizationService.approximateModelSizeLabel,
                    installed: transcription?.isDiarizerInstalled == true,
                    progress: transcription?.isDownloadingDiarizer == true ? transcription?.diarizerDownloadProgress : nil,
                    error: transcription?.diarizerDownloadError,
                    download: { Task { await transcription?.downloadDiarizerModels() } },
                    remove: { Task { await transcription?.removeDiarizerModels() } }
                )
            }
        }
    }

    private func enhancementModelRow(
        _ title: String,
        size: String,
        installed: Bool,
        progress: Double?,
        error: String?,
        download: @escaping () -> Void,
        remove: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(title)
                Text(size)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if progress == nil {
                    if installed {
                        MacPill(text: "Ready", symbol: "checkmark", tint: .green)
                        Button(role: .destructive, action: remove) {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(isAnyDownloadActive)
                        .accessibilityLabel("Remove \(title)")
                        .help("Remove \(title)")
                    } else {
                        Button("Download", action: download)
                            .controlSize(.small)
                            .disabled(store.transcription == nil || isAnyDownloadActive)
                            .accessibilityLabel("Download \(title)")
                    }
                }
            }
            if let progress {
                ProgressView("Downloading \(title)", value: progress)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }

    private var macDevice: ModelBenchmarks.Device? { ModelBenchmarks.bundled.device(platform: "macOS") }

    /// The model new transcriptions use now (Automatic resolved against installed models).
    private var inUseRef: ASRModelRef {
        switch store.resolvedDefaultEngineID {
        case CohereModelCatalog.engineID: return .cohere(settings.effectiveCohereModelVariant)
        case ParakeetModelCatalog.engineID: return .parakeet(settings.effectiveParakeetModelVariant)
        case WhisperModelCatalog.engineID: return .whisper(settings.effectiveWhisperModelVariant)
        default: return .appleSpeech
        }
    }

    /// The model push-to-talk uses now, for the push-to-talk chart.
    private var dictationInUseRef: ASRModelRef? {
        guard let resolved = store.dictation?.resolvedEngineChoice else { return nil }
        switch resolved.engine {
        case .cohere2B, .cohereNano: return resolved.engine.cohereVariantID.map { .cohere($0) }
        case .parakeet: return .parakeet(resolved.parakeetVariant)
        case .appleSpeech, .automatic: return .appleSpeech
        }
    }

    /// Always listed: in use, installed, downloading, or behind a transcript in the library.
    private var pinnedModels: Set<ASRModelRef> {
        var refs: Set<ASRModelRef> = [inUseRef]
        refs.formUnion(installedCohereVariants.map { .cohere($0) })
        refs.formUnion(installedParakeetVariants.map { .parakeet($0) })
        refs.formUnion(installedVariants.map { .whisper($0) })
        if let variant = downloadingCohereVariant { refs.insert(.cohere(variant)) }
        if let variant = downloadingParakeetVariant { refs.insert(.parakeet(variant)) }
        if let variant = downloadingVariant { refs.insert(.whisper(variant)) }
        refs.formUnion(store.modelsUsedByTranscripts)
        return refs
    }

    private var modelList: ModelChoiceList {
        ModelChoiceBuilder.build(
            job: .recordings,
            models: ASRModelRef.allShipped,
            device: macDevice,
            locale: settings.effectiveLocale,
            pinned: pinnedModels,
            showAll: settings.showAllModels
        )
    }

    private var chartList: ModelChoiceList {
        guard frontierJob == .pushToTalk else { return modelList }
        return ModelChoiceBuilder.build(
            job: .pushToTalk,
            models: ASRModelRef.allShipped,
            device: macDevice,
            locale: store.dictation.flatMap { $0.preferences.localeIdentifier.isEmpty ? nil : Locale(identifier: $0.preferences.localeIdentifier) },
            pinned: [],
            showAll: true,
            ineligible: { $0.engine == WhisperModelCatalog.engineID ? .notOffered : nil }
        )
    }

    @ViewBuilder
    private func modelRow(_ choice: ModelChoice, list: ModelChoiceList) -> some View {
        let variant = choice.ref.variant ?? ""
        switch choice.ref.engine {
        case CohereModelCatalog.engineID:
            if let preset = CohereModelCatalog.preset(for: variant) { coherePresetRow(preset, choice: choice, list: list) }
        case ParakeetModelCatalog.engineID:
            if let preset = ParakeetModelCatalog.preset(for: variant) { parakeetPresetRow(preset, choice: choice, list: list) }
        case WhisperModelCatalog.engineID:
            if let preset = WhisperModelCatalog.preset(for: variant) { whisperPresetRow(preset, choice: choice, list: list) }
        default:
            appleSpeechRow(choice: choice, list: list)
        }
    }

    /// Makes `ref` the model new transcriptions use: its family's variant and, explicitly, its engine, so a
    /// later download can't make Automatic switch away from what the user picked.
    private func useModel(_ ref: ASRModelRef) {
        switch ref.engine {
        case CohereModelCatalog.engineID: settings.cohereModelVariant = ref.variant ?? settings.cohereModelVariant
        case ParakeetModelCatalog.engineID: settings.parakeetModelVariant = ref.variant ?? settings.parakeetModelVariant
        case WhisperModelCatalog.engineID: settings.whisperModelVariant = ref.variant ?? settings.whisperModelVariant
        default: break
        }
        settings.defaultEngineID = ref == .appleSpeech ? AfterwordFormatters.appleSpeechEngineID : ref.engine
        refreshEngines()
    }

    private func selectButton(_ ref: ASRModelRef) -> some View {
        let isInUse = inUseRef == ref
        return Button {
            useModel(ref)
        } label: {
            Image(systemName: isInUse ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 16))
                .foregroundStyle(isInUse ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .help(isInUse ? "In use for new transcriptions" : "Use \(ref.displayName) for new transcriptions")
    }

    @ViewBuilder
    private func frontierPill(_ choice: ModelChoice) -> some View {
        if let badge = modelFrontierBadge(choice) {
            MacPill(text: badge, symbol: "star.fill", tint: .blue)
        }
    }

    private func appleSpeechRow(choice: ModelChoice, list: ModelChoiceList) -> some View {
        HStack(alignment: .center, spacing: 10) {
            selectButton(.appleSpeech)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Apple Speech")
                        .font(.body.weight(inUseRef == .appleSpeech ? .semibold : .medium))
                    Text("Built in")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    frontierPill(choice)
                }
                ModelChoiceCaption(choice: choice, list: list)
            }
            Spacer(minLength: 8)
        }
        .padding(.vertical, 2)
    }

    private func parakeetPresetRow(_ preset: ParakeetModelPreset, choice: ModelChoice, list: ModelChoiceList) -> some View {
        let isSelected = inUseRef == .parakeet(preset.id)
        let isInstalled = installedParakeetVariants.contains(preset.id)
        let isDownloading = downloadingParakeetVariant == preset.id

        return HStack(alignment: .center, spacing: 10) {
            selectButton(.parakeet(preset.id))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(preset.displayName)
                        .font(.body.weight(isSelected ? .semibold : .medium))
                    Text(preset.approximateSize)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if isInstalled {
                        MacPill(text: "Installed", symbol: "checkmark", tint: .green)
                    }
                    frontierPill(choice)
                }
                ModelChoiceCaption(choice: choice, list: list)

                if isDownloading {
                    HStack(spacing: 8) {
                        ProgressView(value: parakeetDownloadProgress, total: 1.0)
                            .progressViewStyle(.linear)
                        Text("\(Int((parakeetDownloadProgress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                    .padding(.top, 2)
                }
            }

            Spacer(minLength: 8)

            if isDownloading {
                ProgressView()
                    .controlSize(.small)
            } else if isInstalled {
                Button(role: .destructive) {
                    Task { await store.transcription?.removeParakeetModel(variant: preset.id) }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(isAnyDownloadActive)
                .help("Remove downloaded Parakeet model from this Mac")
            } else {
                Button("Download") {
                    Task { await store.transcription?.downloadParakeetModel(variant: preset.id) }
                }
                .controlSize(.small)
                .disabled(isAnyDownloadActive)
            }
        }
        .padding(.vertical, 2)
    }

    private func coherePresetRow(_ preset: CohereModelPreset, choice: ModelChoice, list: ModelChoiceList) -> some View {
        let isSelected = inUseRef == .cohere(preset.id)
        let isInstalled = installedCohereVariants.contains(preset.id)
        let backend = cohereInstalledBackends[preset.id]
        let isDownloading = downloadingCohereVariant == preset.id
        let supportsMetal = CohereMetalAvailability.isSupported
        let sizeText = (backend == .metal4 || (backend == nil && supportsMetal))
            ? preset.metalApproximateSize
            : preset.approximateSize

        return HStack(alignment: .center, spacing: 10) {
            selectButton(.cohere(preset.id))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(preset.displayName)
                        .font(.body.weight(isSelected ? .semibold : .medium))
                    Text(sizeText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if let backend {
                        MacPill(
                            text: backend.displayName,
                            symbol: backend == .metal4 ? "bolt.fill" : "checkmark",
                            tint: backend == .metal4 ? .blue : .green
                        )
                    }
                    frontierPill(choice)
                }
                ModelChoiceCaption(choice: choice, list: list)

                if isDownloading {
                    HStack(spacing: 8) {
                        ProgressView(value: cohereDownloadProgress, total: 1.0)
                            .progressViewStyle(.linear)
                        Text("\(Int((cohereDownloadProgress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                    .padding(.top, 2)
                }
            }

            Spacer(minLength: 8)

            if isDownloading {
                ProgressView()
                    .controlSize(.small)
            } else if isInstalled {
                if supportsMetal, backend == .coreML {
                    Button("Metal 4") {
                        Task { await store.transcription?.downloadCohereModel(variant: preset.id, forceMetal4: true) }
                    }
                    .controlSize(.small)
                    .disabled(isAnyDownloadActive)
                    .help("Download & convert Metal 4 GPU weights for 5–9× faster Cohere inference")
                }
                Button(role: .destructive) {
                    Task { await store.transcription?.removeCohereModel(variant: preset.id) }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(isAnyDownloadActive)
                .help("Remove downloaded Cohere model from this Mac")
            } else {
                Button("Download") {
                    Task { await store.transcription?.downloadCohereModel(variant: preset.id) }
                }
                .controlSize(.small)
                .disabled(isAnyDownloadActive)
            }
        }
        .padding(.vertical, 2)
    }

    private func whisperPresetRow(_ preset: WhisperModelPreset, choice: ModelChoice, list: ModelChoiceList) -> some View {
        let isSelected = inUseRef == .whisper(preset.id)
        let isInstalled = installedVariants.contains(preset.id)
        let isDownloading = downloadingVariant == preset.id

        return HStack(alignment: .center, spacing: 10) {
            selectButton(.whisper(preset.id))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(preset.displayName)
                        .font(.body.weight(isSelected ? .semibold : .medium))
                    Text(preset.approximateSize)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if isInstalled {
                        MacPill(text: "Installed", symbol: "checkmark", tint: .green)
                    }
                    frontierPill(choice)
                }
                ModelChoiceCaption(choice: choice, list: list)

                if isDownloading {
                    HStack(spacing: 8) {
                        ProgressView(value: downloadProgress, total: 1.0)
                            .progressViewStyle(.linear)
                        Text("\(Int((downloadProgress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                    .padding(.top, 2)
                }
            }

            Spacer(minLength: 8)

            if isDownloading {
                ProgressView()
                    .controlSize(.small)
            } else if isInstalled {
                Button(role: .destructive) {
                    Task { await store.transcription?.removeWhisperModel(variant: preset.id) }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(isAnyDownloadActive)
                .help("Remove downloaded model from this Mac")
            } else {
                Button("Download") {
                    Task { await store.transcription?.downloadWhisperModel(variant: preset.id) }
                }
                .controlSize(.small)
                .disabled(isAnyDownloadActive)
            }
        }
        .padding(.vertical, 2)
    }

    /// Coalesced: a change made while a refresh runs triggers exactly one more refresh afterwards.
    private func refreshEngines() {
        guard let transcription = store.transcription else { return }
        guard !isRefreshing else {
            needsAnotherRefresh = true
            return
        }
        isRefreshing = true
        Task {
            repeat {
                needsAnotherRefresh = false
                await transcription.refreshEngines()
            } while needsAnotherRefresh
            isRefreshing = false
        }
    }
}

// MARK: - Sync & Logs

private struct MacSyncLogsSettings: View {
    @ObservedObject var store: AfterwordStore

    @State private var logLines: [String] = []
    @State private var logRefreshID = 0
    @State private var didCopy = false
    @State private var confirmsResumeSync = false

    var body: some View {
        Form {
            Section("iCloud Sync") {
                LabeledContent("Status") {
                    MacSyncStatusPill(status: store.syncStatus)
                }
                if store.syncStatus == .pausedAfterUserPurge {
                    Text("Afterword's iCloud data was deleted, so sync is paused to protect the recordings on this Mac. Resuming recreates the iCloud storage and uploads this Mac's library again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    if store.syncStatus == .pausedAfterUserPurge {
                        Button("Resume iCloud Sync…") {
                            confirmsResumeSync = true
                        }
                    }
                    Button("Sync Now") {
                        Task { await store.syncNow() }
                    }
                    .disabled(store.syncStatus == .syncing || store.syncStatus == .pausedAfterUserPurge)
                }
            }

            Section("Local Library") {
                LabeledContent("Audio on this Mac", value: AfterwordFormatters.byteSize(store.cachedAudioBytes))
                LabeledContent("Recordings") {
                    Text("\(store.liveRecordings.count) in Library · \(store.trashedRecordings.count) Recently Deleted")
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Data folder") {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([store.rootURL])
                    }
                    .buttonStyle(.link)
                }
            }

            Section {
                ScrollViewReader { proxy in
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            if logLines.isEmpty {
                                Text("No log entries yet.")
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(Array(logLines.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .foregroundStyle(color(for: line))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .id(index)
                            }
                        }
                        .font(.system(size: 10.5, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 170)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .onChange(of: logRefreshID) { _, _ in
                        // Scroll on every refresh, even when the line count stays at its cap.
                        if !logLines.isEmpty { proxy.scrollTo(logLines.count - 1, anchor: .bottom) }
                    }
                }
            } header: {
                HStack {
                    Text("Recent Log")
                    Spacer()
                    Button {
                        loadLogs()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    Button {
                        store.copyToClipboard(logLines.joined(separator: "\n"))
                        didCopy = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            didCopy = false
                        }
                    } label: {
                        Label(didCopy ? "Copied" : "Copy Logs", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                    }
                    .disabled(logLines.isEmpty)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
        }
        .formStyle(.grouped)
        .task { loadLogs() }
        .confirmationDialog("Resume iCloud Sync?", isPresented: $confirmsResumeSync, titleVisibility: .visible) {
            Button("Resume and Re-upload Library") {
                Task { await store.resumeCloudSyncAfterUserPurge() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Afterword will recreate its iCloud storage and upload this Mac's recordings and transcripts again.")
        }
    }

    private func loadLogs() {
        let log = store.log
        Task {
            let lines = await Task.detached(priority: .userInitiated) {
                log.recentLines(maxLines: 300)
            }.value
            logLines = lines
            logRefreshID &+= 1
        }
    }

    private func color(for line: String) -> Color {
        if line.contains("[ERROR]") { return .red }
        if line.contains("[WARN]") { return .orange }
        return .primary
    }
}
#endif
