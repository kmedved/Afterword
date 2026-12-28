#if os(macOS)
import AfterwordCore
import AppKit
import SwiftUI

enum MacSettingsTab: Hashable {
    case general
    case dictation
    case calls
    case transcription
    case notes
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
    let store: AfterwordStore
    @State private var selectedTab = MacSettingsTab.general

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
            if let calls = store.calls {
                Tab("Calls", systemImage: "phone", value: MacSettingsTab.calls) {
                    MacCallSettings(calls: calls)
                }
            }
            Tab("Transcription", systemImage: "text.quote", value: MacSettingsTab.transcription) {
                MacTranscriptionSettings(store: store, settings: store.settings)
            }
            Tab("Notes", systemImage: "note.text", value: MacSettingsTab.notes) {
                MacNotesSettings(store: store)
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
                LabeledContent("Status", value: loginItem.statusDescription)
                if let error = loginItem.lastError { ErrorLabel(error) }
            } footer: {
                Text("Launch at login keeps a transcription hub Mac ready to sync and transcribe new recordings, even after a restart.")
                    .caption()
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
                    .caption()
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
    let store: AfterwordStore
    @Bindable var settings: AfterwordSettings

    @State private var isRefreshing = false
    @State private var needsAnotherRefresh = false
    @State private var frontierJob: ASRJob = .recordings

    var body: some View {
        let models = store.recordingModels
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
                    .caption()

                Toggle("Live transcription while recording", isOn: $settings.liveTranscriptionWhileRecording)
                Text("Shows live text on screen while recording on this Mac using Cohere 2.0, Cohere Nano, or Parakeet.")
                    .caption()

                Toggle(
                    "Auto-title new recordings",
                    isOn: Binding(
                        get: { settings.autoTitleNewRecordings },
                        set: { settings.setAutoTitleNewRecordings($0) }
                    )
                )
                Text("Generates a short topic title for newly finished recordings once transcribed, using your selected summary model. Existing and imported recordings aren’t changed.")
                    .caption()
            }

            Section {
                DefaultEnginePickers(store: store, settings: settings) {
                    refreshEngines()
                    // On an auto-transcribing Mac, start transcribing with the new engine right away.
                    if settings.autoTranscribeOnThisMac {
                        store.transcription?.scheduleDrain()
                    }
                }
            } header: {
                Text("Engine & Language")
            } footer: {
                Text("Automatic picks the highest-accuracy model already downloaded on this Mac (Cohere → Parakeet → Whisper → Apple Speech).")
                    .caption()
            }

            Section {
                Picker("Show speed for", selection: $frontierJob) {
                    Text("Recordings").tag(ASRJob.recordings)
                    Text("Push-to-talk").tag(ASRJob.pushToTalk)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if frontierJob == .pushToTalk {
                    ModelFrontierChart(list: pushToTalkModels, inUse: store.dictation?.dictationModel.ref)
                } else {
                    ModelFrontierChart(list: models, inUse: store.recordingModelInUse)
                }
            } header: {
                Text("Speed vs accuracy")
            } footer: {
                Text("Recommended models are the ones no other model here beats on both speed and accuracy. Speed differences nobody notices (under \(frontierJob.speedUnit.format(frontierJob.instantThreshold, long: true))) count as a tie.")
                    .caption()
            }

            Section {
                SpeechModelErrors(transcription: store.transcription)
                ForEach(models.visible) { choice in
                    MacModelRow(
                        choice: choice, list: models, isInUse: choice.ref == store.recordingModelInUse, transcription: store.transcription
                    ) {
                        settings.use(choice.ref)
                        refreshEngines()
                    }
                }
                Toggle("Show all \(models.all.count) models", isOn: $settings.showAllModels)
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
                    .caption()
            }

            AudioEnhancementSection(transcription: store.transcription, settings: settings)
        }
        .formStyle(.grouped)
        .task { refreshEngines() }
        .onReceive(MacSettingsNavigation.shared.$requestedFrontierJob) { job in
            guard let job else { return }
            frontierJob = job
            DispatchQueue.main.async { MacSettingsNavigation.shared.requestedFrontierJob = nil }
        }
    }

    private var pushToTalkModels: ModelChoiceList {
        ModelChoiceBuilder.build(
            job: .pushToTalk,
            models: ASRModelRef.allShipped,
            device: ModelBenchmarks.bundled.device(platform: "macOS"),
            locale: store.dictation.flatMap { $0.preferences.localeIdentifier.isEmpty ? nil : Locale(identifier: $0.preferences.localeIdentifier) },
            pinned: [],
            showAll: true,
            ineligible: { $0.engine == WhisperModelCatalog.engineID ? .notOffered : nil }
        )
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

/// One model: pick it, download it, remove it.
private struct MacModelRow: View {
    let choice: ModelChoice
    let list: ModelChoiceList
    let isInUse: Bool
    let transcription: TranscriptionCoordinator?
    let use: () -> Void

    private var ref: ASRModelRef { choice.ref }

    var body: some View {
        let isInstalled = transcription?.installedModels.contains(.speech(ref)) == true
        let progress = transcription?.downloadProgress(of: .speech(ref))
        HStack(alignment: .center, spacing: 10) {
            Button(action: use) {
                Image(systemName: isInUse ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(isInUse ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(isInUse ? "In use for new transcriptions" : "Use \(ref.displayName) for new transcriptions")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(ref.displayName)
                        .font(.body.weight(isInUse ? .semibold : .medium))
                    Text(ref.preset?.approximateSize ?? "Built in")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if isInstalled, ref.engine == CohereModelCatalog.engineID {
                        Pill(CohereModelCatalog.backendName, symbol: "bolt.fill", tint: .blue)
                    } else if isInstalled {
                        Pill("Installed", symbol: "checkmark", tint: .green)
                    }
                    if let badge = modelFrontierBadge(choice) {
                        Pill(badge, symbol: "star.fill", tint: .blue)
                    }
                }
                ModelChoiceCaption(choice: choice, list: list)
                if let progress { PercentProgress(value: progress).padding(.top, 2) }
            }

            Spacer(minLength: 8)

            if progress != nil {
                ProgressView().controlSize(.small)
            } else if ref != .appleSpeech {
                ModelActionButton(name: ref.displayName, model: .speech(ref), isInstalled: isInstalled, transcription: transcription)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Sync & Logs

private struct MacSyncLogsSettings: View {
    let store: AfterwordStore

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
                        .caption()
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
                LabeledContent(
                    "Recordings",
                    value: "\(store.liveRecordings.count) in Library · \(store.trashedRecordings.count) Recently Deleted"
                )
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
        .resumeSyncDialog(isPresented: $confirmsResumeSync, store: store)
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
