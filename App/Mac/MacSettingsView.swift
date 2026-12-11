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
                    MacDictationSettingsView(controller: dictation, transcription: store.transcription)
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
    @State private var showParakeetModels = false
    @State private var showCohereModels = false
    @State private var showWhisperModels = false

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

                DisclosureGroup(isExpanded: $showParakeetModels) {
                    ForEach(ParakeetModelCatalog.presets) { preset in
                        parakeetPresetRow(preset)
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Parakeet Models")
                                .font(.body.weight(.medium))
                            Text("Active: \(ParakeetModelCatalog.shortName(for: settings.effectiveParakeetModelVariant)) · \(installedParakeetVariants.count) installed")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if downloadingParakeetVariant != nil {
                            Text("Downloading \(Int((parakeetDownloadProgress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else if installedParakeetVariants.contains(settings.effectiveParakeetModelVariant) {
                            MacPill(text: "Ready", symbol: "checkmark", tint: .green)
                        }
                    }
                }

                DisclosureGroup(isExpanded: $showCohereModels) {
                    ForEach(CohereModelCatalog.presets) { preset in
                        coherePresetRow(preset)
                    }
                    Text(CohereModelCatalog.attributionNotice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Cohere Models")
                                .font(.body.weight(.medium))
                            Text("Active: \(CohereModelCatalog.shortName(for: settings.effectiveCohereModelVariant)) · \(installedCohereVariants.count) installed")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if downloadingCohereVariant != nil {
                            Text("Downloading \(Int((cohereDownloadProgress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else if installedCohereVariants.contains(settings.effectiveCohereModelVariant) {
                            MacPill(text: "Ready", symbol: "checkmark", tint: .green)
                        }
                    }
                }

                DisclosureGroup(isExpanded: $showWhisperModels) {
                    ForEach(WhisperModelCatalog.presets) { preset in
                        whisperPresetRow(preset)
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Whisper Models")
                                .font(.body.weight(.medium))
                            Text("Active: \(WhisperModelCatalog.shortName(for: settings.effectiveWhisperModelVariant)) · \(installedVariants.count) installed")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if downloadingVariant != nil {
                            Text("Downloading \(Int((downloadProgress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else if installedVariants.contains(settings.effectiveWhisperModelVariant) {
                            MacPill(text: "Ready", symbol: "checkmark", tint: .green)
                        }
                    }
                }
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
                Text("Parakeet (Neural Engine), Cohere Transcribe 2 (Metal 4 GPU on macOS 26+ with 8-bit Core ML fallback), and Whisper (Core ML) all run completely offline with zero external apps. Selecting a model downloads it automatically on first use, or expand above to pre-download or remove models.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            enhancementSettings
        }
        .formStyle(.grouped)
        .task { refreshEngines() }
    }

    @ViewBuilder
    private var enhancementSettings: some View {
        let quality = settings.effectiveDenoiseQuality
        let transcription = store.transcription
        let showDenoiseDetails = settings.denoiseBeforeTranscription
            || transcription?.installedDenoiseQualities.isEmpty == false
            || transcription?.downloadingDenoiseQuality != nil
        let showDiarizerDetails = settings.diarizeDuringTranscription
            || transcription?.isDiarizerInstalled == true
            || transcription?.isDownloadingDiarizer == true

        Section("Audio Enhancement & Speakers") {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Clean Background Noise", isOn: $settings.denoiseBeforeTranscription)
                Text("Reduces wind, fan, and room noise on a temporary copy before transcribing. Your original recording stays untouched.")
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

    private func parakeetPresetRow(_ preset: ParakeetModelPreset) -> some View {
        let isSelected = settings.effectiveParakeetModelVariant == preset.id
        let isInstalled = installedParakeetVariants.contains(preset.id)
        let isDownloading = downloadingParakeetVariant == preset.id

        return HStack(alignment: .center, spacing: 10) {
            Button {
                settings.parakeetModelVariant = preset.id
                refreshEngines()
            } label: {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(isSelected ? "Active Parakeet model" : "Select \(preset.displayName)")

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
                }
                Text(preset.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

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

    private func coherePresetRow(_ preset: CohereModelPreset) -> some View {
        let isSelected = settings.effectiveCohereModelVariant == preset.id
        let isInstalled = installedCohereVariants.contains(preset.id)
        let backend = cohereInstalledBackends[preset.id]
        let isDownloading = downloadingCohereVariant == preset.id
        let supportsMetal = CohereMetalAvailability.isSupported
        let sizeText = (backend == .metal4 || (backend == nil && supportsMetal))
            ? preset.metalApproximateSize
            : preset.approximateSize

        return HStack(alignment: .center, spacing: 10) {
            Button {
                settings.cohereModelVariant = preset.id
                refreshEngines()
            } label: {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(isSelected ? "Active Cohere model" : "Select \(preset.displayName)")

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
                }
                Text(preset.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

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

    private func whisperPresetRow(_ preset: WhisperModelPreset) -> some View {
        let isSelected = settings.effectiveWhisperModelVariant == preset.id
        let isInstalled = installedVariants.contains(preset.id)
        let isDownloading = downloadingVariant == preset.id

        return HStack(alignment: .center, spacing: 10) {
            Button {
                settings.whisperModelVariant = preset.id
                refreshEngines()
            } label: {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(isSelected ? "Active Whisper model" : "Select \(preset.displayName)")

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
                }
                Text(preset.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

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
