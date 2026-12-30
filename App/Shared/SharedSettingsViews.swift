import AfterwordCore
import SwiftUI

// What the Mac's and the iPhone's Settings have in common.

extension View {
    /// Small secondary text that explains the control above it.
    func caption() -> some View {
        #if os(macOS)
        let font = Font.caption
        #else
        let font = Font.footnote
        #endif
        return self.font(font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    /// The control with what it does underneath.
    func explained(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            self
            Text(text).caption()
        }
    }

    /// Asks before sync starts again after the owner deleted Afterword's iCloud data.
    func resumeSyncDialog(isPresented: Binding<Bool>, store: AfterwordStore) -> some View {
        confirmationDialog("Resume iCloud Sync?", isPresented: isPresented, titleVisibility: .visible) {
            Button("Resume and Re-upload Library") {
                Task { await store.resumeCloudSyncAfterUserPurge() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Afterword will recreate its iCloud storage and upload this \(AfterwordStore.deviceName)'s recordings and transcripts again.")
        }
    }
}

extension AfterwordStore {
    #if os(macOS)
    static let deviceName = "Mac"
    #else
    static let deviceName = "iPhone"
    #endif
}

struct ErrorLabel: View {
    let message: String

    init(_ message: String) { self.message = message }

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            #if os(macOS)
            .font(.callout)
            #else
            .font(.footnote)
            #endif
            .foregroundStyle(.red)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A small tinted label: "Installed", "Interrupted", "3 days left".
struct Pill: View {
    let text: String
    let symbol: String
    let tint: Color

    init(_ text: String, symbol: String, tint: Color = .secondary) {
        self.text = text
        self.symbol = symbol
        self.tint = tint
    }

    var body: some View {
        #if os(macOS)
        content(spacing: 3)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
        #else
        content(spacing: 4)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        #endif
    }

    private func content(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text)
        }
        .foregroundStyle(tint)
    }
}

/// A provider's API keys in the order they're asked. One key is one row and a button to add a backup; the field shows only
/// without a key, or to enter a backup or a replacement.
struct CloudKeyList: View {
    let provider: DictationCloudProvider
    let keys: [CloudAPIKey]
    /// The backed-off ones, which are passed over.
    var failures: [CloudAPIKey.ID: CloudCleanupFailure] = [:]
    /// Saved keys can be replaced and removed here, and backups added.
    var allowsChanges = true
    let edit: @MainActor (ProviderKeyEdit) async -> Bool
    var retry: (CloudAPIKey) -> Void = { _ in }

    private enum Entry: Equatable {
        case backup
        case replacement(CloudAPIKey)
    }

    @State private var entry: Entry?
    @State private var draft = ""
    @State private var isSaving = false
    @State private var saveFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(keys) { row($0) }
            if keys.isEmpty || entry != nil {
                field
            } else if allowsChanges, keys.count < ProviderKeyStore.maxKeys {
                Button("Add Backup Key") { entry = .backup }
            }
            if saveFailed {
                Label("Couldn’t update API keys in Keychain. Try again.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .disabled(isSaving)
        #if os(macOS)
        .controlSize(.small)
        #else
        .font(.footnote)
        // Otherwise a tap anywhere in the row presses every button in it.
        .buttonStyle(.borderless)
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        #endif
    }

    private func row(_ key: CloudAPIKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label {
                    Text("\(key == keys.first ? provider.displayName : "Backup") key \(key.masked)")
                } icon: {
                    Image(systemName: "key.fill").foregroundStyle(.tint)
                }
                Spacer(minLength: 0)
                if allowsChanges {
                    Button("Replace") { entry = .replacement(key) }
                    Button("Remove", role: .destructive) { submit(.remove(key)) }
                }
            }
            if let failure = failures[key.id] {
                HStack(spacing: 8) {
                    Pill(failure.badge, symbol: "pause.circle", tint: .orange)
                    Button("Retry Now") { retry(key) }
                }
            }
        }
    }

    private var field: some View {
        HStack(spacing: 8) {
            SecureField(prompt, text: $draft)
                .autocorrectionDisabled()
                #if os(macOS)
                .textFieldStyle(.roundedBorder)
                #else
                .textInputAutocapitalization(.never)
                #endif
            Button("Save") {
                if case .replacement(let key)? = entry { submit(.replace(key, with: draft)) } else { submit(.add(draft)) }
            }
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if entry != nil { Button("Cancel", action: end) }
        }
    }

    private var prompt: String {
        switch entry {
        case nil: provider.keyPlaceholder
        case .backup: "Backup \(provider.keyPlaceholder)"
        case .replacement(let key): "New key for \(key.masked)"
        }
    }

    private func end() {
        entry = nil
        draft = ""
        saveFailed = false
    }

    private func submit(_ change: ProviderKeyEdit) {
        isSaving = true
        saveFailed = false
        Task {
            let saved = await edit(change)
            if saved { end() }
            saveFailed = !saved
            isSaving = false
        }
    }
}

/// A progress bar with "42%" after it.
struct PercentProgress: View {
    let value: Double

    var body: some View {
        HStack(spacing: 8) {
            ProgressView(value: min(max(value, 0), 1)).progressViewStyle(.linear)
            Text(value, format: .percent.precision(.fractionLength(0)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 34, alignment: .trailing)
        }
    }
}

// MARK: - Engine & language

/// The engine and language new transcriptions use.
struct DefaultEnginePickers: View {
    let store: AfterwordStore
    @Bindable var settings: AfterwordSettings
    let engineChanged: () -> Void

    #if os(macOS)
    private static let titles = (engine: "Default engine", active: "Active engine", language: "Default language")
    #else
    private static let titles = (engine: "Default Engine", active: "Active Engine", language: "Default Language")
    #endif

    var body: some View {
        Picker(Self.titles.engine, selection: Binding(
            get: { settings.defaultEngineID },
            set: { newValue in
                settings.defaultEngineID = newValue
                engineChanged()
            }
        )) {
            Text("Automatic (Best Installed)").tag(AfterwordSettings.automaticEngineID)
            Divider()
            #if os(macOS)
            Text("Cohere (Built-in)").tag(CohereModelCatalog.engineID)
            #endif
            Text("Parakeet (Built-in)").tag(ParakeetModelCatalog.engineID)
            Text("Whisper (Built-in)").tag(WhisperModelCatalog.engineID)
            if store.transcription?.isAppleSpeechSupportedOnDevice == true {
                Text("Apple Speech").tag(AfterwordFormatters.appleSpeechEngineID)
            }
        }

        if settings.defaultEngineID == AfterwordSettings.automaticEngineID {
            LabeledContent(Self.titles.active, value: AfterwordFormatters.engineDisplayName(for: store.resolvedDefaultEngineID))
        }

        Picker(Self.titles.language, selection: $settings.defaultLocaleIdentifier) {
            Text("Automatic").tag("")
            ForEach(TranscriptionLanguage.offered) { Text($0.label).tag($0.id) }
            if !settings.defaultLocaleIdentifier.isEmpty,
               !TranscriptionLanguage.offered.contains(where: { $0.id == settings.defaultLocaleIdentifier }) {
                Text(settings.defaultLocaleIdentifier).tag(settings.defaultLocaleIdentifier)
            }
        }
    }
}

// MARK: - Models

extension TranscriptionCoordinator {
    /// Speech models on this device, and the one being downloaded: always listed in Settings.
    var listedModels: Set<ASRModelRef> {
        Set(installedModels.union(downloadingModel.map { [$0] } ?? []).compactMap { model in
            if case .speech(let ref) = model { ref } else { nil }
        })
    }

    /// How far along `model`'s download is, while it is the one being downloaded.
    func downloadProgress(of model: LocalModel) -> Double? {
        downloadingModel == model ? downloadProgress : nil
    }
}

extension AfterwordStore {
    /// The model new recordings are transcribed with (Automatic resolved against installed models).
    var recordingModelInUse: ASRModelRef { modelInUse(resolvedDefaultEngineID) }

    /// Every model that transcribes recordings on this device, the ones worth choosing first. Those in use, installed,
    /// downloading, or behind a transcript in the library always stay listed.
    var recordingModels: ModelChoiceList {
        #if os(macOS)
        let job = ASRJob.recordings, platform = "macOS"
        let models = ASRModelRef.allShipped
        #else
        // Speed was measured in the keyboard. Apple Speech transcribes recordings only where the coordinator registers
        // it (iOS 26+).
        let job = ASRJob.keyboard, platform = "iOS"
        let models = ASRModelRef.allShipped.filter {
            $0.engine != CohereModelCatalog.engineID && ($0 != .appleSpeech || transcription?.isAppleSpeechSupportedOnDevice == true)
        }
        #endif
        return ModelChoiceBuilder.build(
            job: job,
            models: models,
            device: ModelBenchmarks.bundled.device(platform: platform),
            locale: settings.effectiveLocale,
            pinned: modelsUsedByTranscripts.union(transcription?.listedModels ?? []).union([recordingModelInUse]),
            showAll: settings.showAllModels
        )
    }
}

/// Why the last download or removal of a speech model failed, one line per engine.
struct SpeechModelErrors: View {
    let transcription: TranscriptionCoordinator?

    var body: some View {
        ForEach(TranscriptionCoordinator.downloadedEngineIDs, id: \.self) { engineID in
            if let error = transcription?.modelErrors[.engine(engineID)] { ErrorLabel(error) }
        }
    }
}

// MARK: - Audio enhancement & speakers

struct AudioEnhancementSection: View {
    let transcription: TranscriptionCoordinator?
    @Bindable var settings: AfterwordSettings

    #if os(macOS)
    private static let cleaningNote = "the only one it measurably helps (Cohere 2B gained nothing; Nano and Whisper got worse)"
    #else
    private static let cleaningNote = "the only one it measurably helps"
    #endif

    private func isPresent(_ family: LocalModel.Family) -> Bool {
        transcription?.downloadingModel?.family == family || transcription?.installedModels.contains { $0.family == family } == true
    }

    var body: some View {
        Section("Audio Enhancement & Speakers") {
            #if os(iOS)
            if #available(iOS 26.0, *) {
                Toggle("High-Quality Bluetooth Recording", isOn: $settings.highQualityBluetoothRecording)
                    .explained("Uses full-bandwidth AirPods and compatible Bluetooth headset recording on iOS 26+ (falling back to HFP if unsupported) and suppresses system-alert interruptions while recording.")
            }
            #endif
            LabeledContent("Clean Background Noise", value: "Automatic")
                .help(ModelGuide.Helper.noiseCleaner.useWhen)
                .explained("Automatic: cleans a temporary copy before transcribing when the recording is noisy and the engine is Parakeet, \(Self.cleaningNote). Your original recording stays untouched.")

            if isPresent(.noiseCleaner) {
                Picker("Noise Cleaner Quality", selection: $settings.denoiseQuality) {
                    ForEach(DenoiseQuality.allCases) { preset in
                        #if os(macOS)
                        Text(preset.displayName).tag(preset.rawValue)
                        #else
                        Text(preset.shortLabel).tag(preset.rawValue)
                        #endif
                    }
                }
                EnhancementModelRow(
                    title: "Noise Cleaner Model", size: settings.effectiveDenoiseQuality.approximateSizeLabel,
                    model: .noiseCleaner(settings.effectiveDenoiseQuality), transcription: transcription
                )
            }

            Toggle("Identify Speakers", isOn: $settings.diarizeDuringTranscription)
                .help(ModelGuide.Helper.speakerIdentification.useWhen)

            if settings.diarizeDuringTranscription || isPresent(.speakers) {
                EnhancementModelRow(
                    title: "Speaker Identification Model", size: SpeakerDiarizationService.approximateModelSizeLabel,
                    model: .speakers, transcription: transcription
                )
                if let transcription {
                    Toggle("Tag My Voice as Me", isOn: Binding(
                        get: { settings.tagMyVoiceAsMe },
                        set: { transcription.setTagsMyVoiceAsMe($0) }
                    ))
                    .explained(voiceNote(transcription.ownerVoice))
                }
            }
        }
    }

    #if AFTERWORD_OWNER_BUILD
    private static let voiceSources = "your dictations, your side of recorded calls and speakers you named Me"
    #else
    private static let voiceSources = "your side of recorded calls and speakers you named Me"
    #endif

    private func voiceNote(_ voice: OwnerVoice) -> String {
        guard settings.tagMyVoiceAsMe else {
            return "Names a speaker Me when the voice is clearly yours. It learns your voice from \(Self.voiceSources), on this device only, and never from Private."
        }
        if voice.isLearning { return "Learning your voice…" }
        if let voiceprint = voice.voiceprint {
            return "Learned from \(voiceprint.clipCount) clips, on this device only. Turning this off deletes your voiceprint."
        }
        if voice.needsMoreSpeech {
            return "Not enough of your voice here yet. Name yourself Me in a recording or two, and it is learned the next time speakers are identified."
        }
        return "Your voice is learned the next time speakers are identified."
    }
}

private struct EnhancementModelRow: View {
    let title: String
    let size: String
    let model: LocalModel
    let transcription: TranscriptionCoordinator?

    private var progress: Double? { transcription?.downloadProgress(of: model) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            #if os(macOS)
            HStack(spacing: 8) {
                Text(title)
                sizeLabel
                Spacer()
                controls
            }
            #else
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    details.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    controls.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 2) {
                    details
                    controls
                }
            }
            #endif
            if let progress {
                ProgressView("Downloading \(title)", value: progress)
                    #if os(macOS)
                    .controlSize(.small)
                    #else
                    .font(.footnote)
                    #endif
            }
            if let error = transcription?.modelErrors[model.family] { ErrorLabel(error) }
        }
    }

    private var sizeLabel: some View {
        Text(size)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
    }

    #if os(iOS)
    private var details: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            sizeLabel
        }
    }
    #endif

    @ViewBuilder
    private var controls: some View {
        if progress == nil {
            let isInstalled = transcription?.installedModels.contains(model) == true
            HStack(spacing: 6) {
                if isInstalled {
                    #if os(macOS)
                    Pill("Ready", symbol: "checkmark", tint: .green)
                    #else
                    Pill("Ready", symbol: "checkmark.circle.fill", tint: libraryTint)
                    #endif
                }
                ModelActionButton(name: title, model: model, isInstalled: isInstalled, transcription: transcription)
            }
        }
    }
}

/// Downloads a model, or removes one that is installed.
struct ModelActionButton: View {
    let name: String
    let model: LocalModel
    let isInstalled: Bool
    let transcription: TranscriptionCoordinator?

    var body: some View {
        Group {
            #if os(macOS)
            if isInstalled {
                Button("Remove \(name)", systemImage: "trash", role: .destructive, action: act)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Remove \(name) from this Mac")
            } else {
                Button("Download", action: act)
                    .controlSize(.small)
                    .accessibilityLabel("Download \(name)")
            }
            #else
            Button(role: isInstalled ? .destructive : nil, action: act) {
                Label(isInstalled ? "Remove \(name)" : "Download \(name)", systemImage: isInstalled ? "trash" : "arrow.down.circle")
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            #endif
        }
        .disabled(transcription == nil || transcription?.isDownloadingAnyModel == true)
    }

    private func act() {
        Task {
            if isInstalled { await transcription?.remove(model) } else { await transcription?.download(model) }
        }
    }
}
