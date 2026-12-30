import AfterwordCore
import SwiftUI
import UniformTypeIdentifiers

// What the Mac's and the iPhone's library screens have in common.

// MARK: - Transcribing one recording

/// What the transcription queue is doing with one recording.
struct RecordingWork {
    var attempt: TranscriptionAttempt?
    var isIdentifyingSpeakers = false
    var stage = ""
    /// Only while no newer transcript from that engine exists: a later success, or a transcript synced from another
    /// device, supersedes a failure.
    var failure: TranscriptionFailureRecord?
    var queued: [PendingManualRetry] = []

    var isActive: Bool { attempt != nil || isIdentifyingSpeakers }
    var queuedLabel: String {
        "Queued: " + queued.map { AfterwordFormatters.engineDisplayName(for: $0.key.engineId) }.joined(separator: ", ")
    }
}

extension AfterwordStore {
    func work(on recording: StoredRecording) -> RecordingWork {
        guard let transcription else { return RecordingWork() }
        let attempt = transcription.activeAttempt.flatMap { $0.key.recordingId == recording.id ? $0 : nil }
        let isIdentifyingSpeakers = transcription.activeDiarizationRecordingID == recording.id
        return RecordingWork(
            attempt: attempt,
            isIdentifyingSpeakers: isIdentifyingSpeakers,
            stage: transcription.activeStageDescription ?? (isIdentifyingSpeakers ? "Identifying speakers…" : "Transcribing…"),
            failure: transcription.failures.first { failure in
                guard failure.key.recordingId == recording.id else { return false }
                guard let transcript = recording.transcriptsByEngine[failure.key.engineId] else { return true }
                return transcript.completedAt < failure.failedAt
            },
            queued: transcription.pendingManualRetries.filter { $0.key.recordingId == recording.id && $0.key != attempt?.key }
        )
    }

    /// The engines offered for one recording.
    var recordingEngines: [RecordingEngine] {
        let appleSpeech = transcription?.isAppleSpeechSupportedOnDevice == true ? [AfterwordFormatters.appleSpeechEngineID] : []
        return (TranscriptionCoordinator.downloadedEngineIDs + appleSpeech).map { RecordingEngine(model: modelInUse($0)) }
    }
}

struct RecordingEngine: Identifiable {
    let model: ASRModelRef

    var id: String { model.engine }
    var name: String { AfterwordFormatters.engineDisplayName(for: model.engine) }
    /// "Parakeet · Ultra"
    var title: String { model.preset.map { "\(name) · \($0.shortName)" } ?? name }
    var symbol: String {
        switch model.engine {
        case CohereModelCatalog.engineID: "sparkles"
        case ParakeetModelCatalog.engineID: "bolt.horizontal.circle"
        case WhisperModelCatalog.engineID: "waveform.badge.mic"
        default: "apple.logo"
        }
    }

    /// The languages it can be asked for; a nil `id` is the default from Settings.
    var languages: [(id: String?, label: String)] {
        // Apple Speech can't detect the language itself.
        let automatic: [(id: String?, label: String)] = model == .appleSpeech
            ? [] : [(TranscriptionCoordinator.automaticLocaleIdentifier, "Automatic (detect)")]
        return [(nil, "Default Language")] + automatic
            + TranscriptionLanguage.offered.filter { model.supportsLocale(Locale(identifier: $0.id)) }.map { ($0.id, $0.label) }
    }
}

/// Tells the speakers apart in a transcript that is already there.
struct IdentifySpeakersButton: View {
    let store: AfterwordStore
    let recordingID: UUID
    let transcript: Transcript?
    var isCall: Bool = false

    var body: some View {
        if let transcript {
            let isPreview = transcript.isLivePreview == true || (isCall && transcript.audioLayout != .stereoMeOthers)
            Button("Identify Speakers", systemImage: "person.2") {
                Task { await store.identifySpeakers(recordingID: recordingID, engineID: transcript.engine) }
            }
            .disabled(
                isPreview
                || transcript.segments.isEmpty
                || store.transcription?.activeDiarizationRecordingID != nil
                || store.transcription?.activeAttempt != nil
            )
        }
    }
}

struct TranscriptionLanguage: Identifiable {
    let id: String
    let label: String

    static let offered = [
        TranscriptionLanguage(id: "en_US", label: "English (en_US)"),
        TranscriptionLanguage(id: "es_ES", label: "Spanish (es_ES)"),
        TranscriptionLanguage(id: "fr_FR", label: "French (fr_FR)"),
        TranscriptionLanguage(id: "de_DE", label: "German (de_DE)"),
        TranscriptionLanguage(id: "ja_JP", label: "Japanese (ja_JP)"),
    ]
}

// MARK: - Import & export

extension View {
    /// Imports the audio and video files picked, then shows the last one.
    func mediaImporter(isPresented: Binding<Bool>, store: AfterwordStore, show: @escaping (UUID) -> Void) -> some View {
        fileImporter(
            isPresented: isPresented, allowedContentTypes: [.audio, .movie, .audiovisualContent], allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task {
                    var last: UUID?
                    for url in urls { last = await store.importAudioFile(from: url) ?? last }
                    if let last { show(last) }
                }
            case .failure(let error):
                store.log.error("Media file importer failed: \(error)")
            }
        }
    }
}

/// The formats a transcript is copied, shared and exported in.
enum TranscriptExportFormat: CaseIterable {
    case plain, timestamped, srt, vtt, markdown, json

    var title: String {
        switch self {
        case .plain: "Plain Text"
        case .timestamped: "With Timestamps"
        case .srt: "SRT Subtitles"
        case .vtt: "WebVTT Subtitles"
        case .markdown: "Markdown"
        case .json: "JSON"
        }
    }

    var symbol: String {
        switch self {
        case .plain: "doc.on.doc"
        case .timestamped: "clock"
        case .srt: "captions.bubble"
        case .vtt: "text.bubble"
        case .markdown: "doc.text"
        case .json: "curlybraces"
        }
    }

    var fileExtension: String {
        switch self {
        case .plain, .timestamped: "txt"
        case .srt: "srt"
        case .vtt: "vtt"
        case .markdown: "md"
        case .json: "json"
        }
    }

    var contentType: UTType {
        switch self {
        case .plain, .timestamped: .plainText
        case .json: .json
        default: UTType(filenameExtension: fileExtension) ?? .plainText
        }
    }

    func filename(for manifest: RecordingManifest) -> String {
        let title = AfterwordFormatters.displayTitle(for: manifest)
        return AfterwordFormatters.sanitizedExportFilename(
            from: self == .timestamped ? "\(title) (Timestamped)" : title, ext: fileExtension
        )
    }

    func text(of transcript: Transcript, manifest: RecordingManifest) throws -> String {
        let title = AfterwordFormatters.displayTitle(for: manifest)
        let device = AfterwordFormatters.deviceLabel(for: manifest)
        let engine = AfterwordFormatters.engineDisplayName(for: transcript.engine)
        return switch self {
        case .plain: transcript.plainText
        case .timestamped: transcript.timestampedText
        case .srt: transcript.srtText
        case .vtt: transcript.vttText
        case .markdown: transcript.markdownText(title: title, createdAt: manifest.createdAt, deviceName: device, engineDisplayName: engine)
        case .json: try transcript.exportedJSON(title: title, createdAt: manifest.createdAt, deviceName: device, engineDisplayName: engine)
        }
    }
}

extension View {
    func exportErrorAlert(_ error: Binding<String?>) -> some View {
        alert("Couldn’t Export Transcript", isPresented: Binding(isPresent: error), presenting: error.wrappedValue) { _ in
            Button("OK", role: .cancel) {}
        } message: { error in
            Text(error)
        }
    }
}

extension Binding where Value == Bool {
    /// Whether `item` has a value; dismissing what it presents clears it.
    init<Item: Sendable>(isPresent item: Binding<Item?>) {
        self.init(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }
}

// MARK: - Notices

/// Something the library says above its recordings.
struct AppNotice: Identifiable {
    let id: String
    let symbol: String
    let tint: Color
    var title: String?
    var message: String?
    var action: (label: String, run: () -> Void)?
    /// A Discard button beside `action`, on iPhone.
    var discard: (() -> Void)?
    /// nil for what stays true until it is acted on.
    var dismiss: (() -> Void)?
}

extension AfterwordStore {
    #if os(macOS)
    static let othersAreSilentMessage =
        "Nothing has been heard from the other side of this call yet. If someone is talking, turn on System Audio Recording for Afterword."
    #endif

    /// Why the last recording didn't start, or ended by itself. Dismissing clears it on the service itself, so the same
    /// error shows again next time.
    var captureNotice: AppNotice? {
        #if os(macOS)
        let (symbol, tint) = ("exclamationmark.triangle.fill", Color.red)
        #else
        let (symbol, tint) = ("exclamationmark.circle", Color.orange)
        #endif
        return capture.lastError.map { AppNotice(id: "capture", symbol: symbol, tint: tint, message: $0, dismiss: capture.clearLastError) }
    }

    /// `followUp` starts a recording that continues the interrupted one.
    func notices(resumeSync: @escaping () -> Void, followUp: @escaping () -> Void) -> [AppNotice] {
        #if os(macOS)
        let infoTint = Color.accentColor, infoSymbol = "info.circle.fill"
        #else
        let infoTint = libraryTint, infoSymbol = "info.circle"
        #endif
        var notices: [AppNotice] = []
        if let message = bannerMessage {
            notices.append(AppNotice(id: "banner", symbol: infoSymbol, tint: infoTint, message: message, dismiss: dismissBanner))
        }
        if let captureNotice { notices.append(captureNotice) }
        #if os(macOS)
        if calls?.othersAreSilent == true {
            notices.append(AppNotice(
                id: "call", symbol: "speaker.slash.fill", tint: .orange, message: Self.othersAreSilentMessage,
                action: ("Open Privacy Settings…", { MacDictationPermissions.openSystemAudioSettings() })
            ))
        }
        // On iPhone the player shows it.
        if let error = playback.lastError {
            notices.append(AppNotice(id: "playback", symbol: "speaker.slash.fill", tint: .orange, message: error, dismiss: playback.clearLastError))
        }
        #endif
        if let transcription, let notice = transcription.lastEnhancementFallback {
            notices.append(AppNotice(
                id: "enhancement", symbol: "waveform.badge.exclamationmark", tint: .orange, message: notice.message,
                dismiss: transcription.clearEnhancementFallbackNotice
            ))
        }
        if syncStatus == .pausedAfterUserPurge {
            var notice = AppNotice(
                id: "sync", symbol: "icloud.slash", tint: .orange,
                message: "Afterword's iCloud data was deleted, so sync is paused to protect the recordings on this \(Self.deviceName).",
                action: ("Resume iCloud Sync…", resumeSync)
            )
            #if os(iOS)
            notice.title = "iCloud sync is paused"
            #endif
            notices.append(notice)
        }
        if capture.lastInterruptedRecordingID != nil, !capture.isRecording {
            #if os(macOS)
            notices.append(AppNotice(
                id: "interrupted", symbol: "waveform.badge.exclamationmark", tint: .orange,
                message: "Your last recording was interrupted. The audio up to that point was saved.",
                action: ("Record Follow-up", followUp), dismiss: capture.dismissInterruptionBanner
            ))
            #else
            notices.append(AppNotice(
                id: "interrupted", symbol: "pause.circle", tint: .orange, title: "Recording interrupted",
                action: ("Start Follow-up", followUp), dismiss: capture.dismissInterruptionBanner
            ))
            #endif
        }
        return notices
    }
}

// MARK: - Summaries

/// The recording's AI summary for the chosen preset, a one-off custom prompt ("Ask about this recording"), and
/// 1-tap Copy Markdown (title + date + summary + optional speaker-fixed transcript).
struct RecordingSummaryCard: View {
    let store: AfterwordStore
    let recording: StoredRecording
    /// The transcript a new summary is made from (the one on screen).
    let transcript: Transcript?

    @State private var preset: SummaryPreset = .concise
    @State private var copied = false
    @State private var copiedMarkdown = false
    @State private var customPrompt = ""
    @State private var copiedCustom = false
    @State private var copiedCustomMarkdown = false
    @State private var savingToNote: RecordingExcerpt?

    var body: some View {
        let summary = recording.summaries[preset]
        let job = store.summaryJob(for: recording.id, preset: preset)
        let customJob = store.customSummaryJob(for: recording.id)
        let customAnswer = store.customSummaryAnswer(for: recording.id)
        let canGenerate = recording.manifest.isLive && !(transcript?.segments.isEmpty ?? true)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label("Summary", systemImage: "sparkles")
                    .font(.headline)
                Spacer(minLength: 8)
                // Private recordings are summarized on this device, whatever is chosen for the others.
                if !store.isPrivate { providerMenu }
            }
            Picker("Summary preset", selection: $preset) {
                ForEach(SummaryPreset.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if let job, job.isRunning {
                runningRow(
                    text: "Summarizing with \(job.providerName)…",
                    progress: job.progress,
                    cancel: { store.cancelSummary(recordingID: recording.id, preset: preset) }
                )
            } else if let error = job?.error {
                errorBanner(error) { store.dismissSummaryError(recordingID: recording.id, preset: preset) }
            }

            if let summary {
                let isStale = summary.isStale(in: recording)
                SummaryText(markdown: summary.text)
                summaryMetadataRow(
                    providerName: summary.providerName,
                    generatedAt: summary.generatedAt,
                    sourceEngine: summary.sourceEngine,
                    isStale: isStale
                )
                WrapFlowLayout(spacing: 8, lineSpacing: 6) {
                    Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        store.copyToClipboard(summary.text)
                        copied = true
                    }
                    .buttonStyle(.bordered)

                    copyMarkdownControl(isCopied: copiedMarkdown) { includeTranscript in
                        copyMarkdown(
                            summaryTitle: "\(summary.preset.title) Summary",
                            summaryText: summary.text,
                            providerName: summary.providerName,
                            generatedAt: summary.generatedAt,
                            sourceEngine: summary.sourceEngine,
                            includeTranscript: includeTranscript
                        )
                        copiedMarkdown = true
                    }

                    if recording.manifest.isLive { saveToNote(summary.text, named: "\(summary.preset.title) Summary") }

                    if canGenerate {
                        Button("Regenerate", systemImage: "arrow.clockwise") { generate() }
                            .disabled(job?.isRunning == true)
                            .modifier(ProminentWhen(isProminent: isStale))
                    }
                }
                .controlSize(.small)
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
                .task(id: copiedMarkdown) {
                    guard copiedMarkdown else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedMarkdown = false
                }
            } else if job?.isRunning != true {
                if canGenerate {
                    Button("Generate \(preset.title) Summary", systemImage: "sparkles") { generate() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                } else {
                    Text(recording.manifest.isLive ? "Transcribe this recording to summarize it." : "Restore this recording to summarize it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if canGenerate || customAnswer != nil || customJob != nil {
                Divider()
                    .padding(.vertical, 2)
                customPromptSection(canGenerate: canGenerate, job: customJob, answer: customAnswer)
            }

            if store.summaryProvider.isCloud, canGenerate {
                Text("Sends this transcript's text (never audio) to \(store.summaryProvider.displayName) with your API key.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
        .notePicker($savingToNote, store: store)
        .animation(.snappy(duration: 0.2), value: job)
        .animation(.snappy(duration: 0.2), value: customJob)
    }

    @ViewBuilder
    private func customPromptSection(
        canGenerate: Bool,
        job: SummaryJob?,
        answer: CustomSummaryAnswer?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if canGenerate {
                HStack(spacing: 8) {
                    #if os(macOS)
                    TextField("Ask about this recording…", text: $customPrompt)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(askCustom)
                        .disabled(job?.isRunning == true)
                    #else
                    TextField("Ask about this recording…", text: $customPrompt)
                        .textFieldStyle(.plain)
                        .submitLabel(.send)
                        .onSubmit(askCustom)
                        .disabled(job?.isRunning == true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
                    #endif
                    Button("Ask", systemImage: "arrow.up.circle.fill", action: askCustom)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(
                            job?.isRunning == true
                            || customPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                }
            }

            if let job, job.isRunning {
                runningRow(
                    text: "Answering with \(job.providerName)…",
                    progress: job.progress,
                    cancel: { store.cancelCustomSummary(recordingID: recording.id) }
                )
            } else if let error = job?.error {
                errorBanner(error) { store.dismissCustomSummaryError(recordingID: recording.id) }
            }

            if let answer {
                let isStale = answer.isStale(in: recording)
                VStack(alignment: .leading, spacing: 6) {
                    Label(answer.prompt, systemImage: "text.bubble")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    SummaryText(markdown: answer.text)
                    summaryMetadataRow(
                        providerName: answer.providerName,
                        generatedAt: answer.generatedAt,
                        sourceEngine: answer.sourceEngine,
                        isStale: isStale
                    )
                    WrapFlowLayout(spacing: 8, lineSpacing: 6) {
                        Button(copiedCustom ? "Copied" : "Copy", systemImage: copiedCustom ? "checkmark" : "doc.on.doc") {
                            store.copyToClipboard(answer.text)
                            copiedCustom = true
                        }
                        .buttonStyle(.bordered)

                        copyMarkdownControl(isCopied: copiedCustomMarkdown) { includeTranscript in
                            copyMarkdown(
                                summaryTitle: "Answer: \(answer.prompt)",
                                summaryText: answer.text,
                                providerName: answer.providerName,
                                generatedAt: answer.generatedAt,
                                sourceEngine: answer.sourceEngine,
                                includeTranscript: includeTranscript
                            )
                            copiedCustomMarkdown = true
                        }

                        if recording.manifest.isLive { saveToNote(answer.text, named: answer.prompt) }

                        Button("Clear", systemImage: "xmark") {
                            store.clearCustomSummary(recordingID: recording.id)
                        }
                        .buttonStyle(.bordered)
                    }
                    .controlSize(.small)
                    .task(id: copiedCustom) {
                        guard copiedCustom else { return }
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedCustom = false
                    }
                    .task(id: copiedCustomMarkdown) {
                        guard copiedCustomMarkdown else { return }
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedCustomMarkdown = false
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func runningRow(text: String, progress: Double?, cancel: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            if let progress, progress > 0 {
                ProgressView(value: progress).frame(maxWidth: 120)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(text).font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Cancel", action: cancel)
                .controlSize(.small)
        }
    }

    private func errorBanner(_ error: String, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(error).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Dismiss", action: dismiss)
                .controlSize(.small)
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private func summaryMetadataRow(providerName: String, generatedAt: Date, sourceEngine: String, isStale: Bool) -> some View {
        HStack(spacing: 6) {
            Text("\(providerName) · \(generatedAt.formatted(date: .abbreviated, time: .shortened)) · \(AfterwordFormatters.engineDisplayName(for: sourceEngine))")
                .font(.caption)
                .foregroundStyle(.secondary)
            if isStale {
                Label("Out of date", systemImage: "exclamationmark.arrow.circlepath")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .help("The transcript changed (re-transcribed, renamed or speakers fixed) since this summary was made")
            }
        }
    }

    private func saveToNote(_ text: String, named name: String) -> some View {
        Menu("Save to Note", systemImage: "note.text.badge.plus") {
            SaveToNoteButtons(store: store, excerpt: { RecordingExcerpt(recording, summary: text, named: name) }, choosing: $savingToNote)
        }
        #if os(macOS)
        .menuStyle(.borderedButton)
        #else
        .buttonStyle(.bordered)
        #endif
        .fixedSize()
    }

    /// 1-tap copies Title + Date + Summary + Speaker-fixed Transcript as Markdown; menu also offers Summary Only.
    private func copyMarkdownControl(isCopied: Bool, perform: @escaping (_ includeTranscript: Bool) -> Void) -> some View {
        #if os(macOS)
        HStack(spacing: 3) {
            Button {
                perform(true)
            } label: {
                copyMarkdownLabel(isCopied: isCopied)
            }
            .buttonStyle(.bordered)

            Menu {
                copyMarkdownOptions(perform)
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderedButton)
            .menuIndicator(.hidden)
            .accessibilityLabel("Copy Markdown options")
        }
        .fixedSize()
        #else
        Menu {
            copyMarkdownOptions(perform)
        } label: {
            copyMarkdownLabel(isCopied: isCopied)
        } primaryAction: {
            perform(true)
        }
        .buttonStyle(.bordered)
        .fixedSize()
        #endif
    }

    private func copyMarkdownLabel(isCopied: Bool) -> some View {
        Label(isCopied ? "Copied Markdown" : "Copy Markdown", systemImage: isCopied ? "checkmark" : "doc.richtext")
    }

    @ViewBuilder
    private func copyMarkdownOptions(_ perform: @escaping (Bool) -> Void) -> some View {
        Button("Summary + Transcript", systemImage: "doc.text") { perform(true) }
        Button("Summary Only", systemImage: "text.alignleft") { perform(false) }
    }

    private func copyMarkdown(
        summaryTitle: String,
        summaryText: String,
        providerName: String,
        generatedAt: Date,
        sourceEngine: String,
        includeTranscript: Bool
    ) {
        let sourceTranscript = recording.transcriptsByEngine[sourceEngine]
        let engineName = AfterwordFormatters.engineDisplayName(for: sourceTranscript?.engine ?? sourceEngine)
        let meta = "\(providerName) · \(generatedAt.formatted(date: .abbreviated, time: .shortened)) · \(engineName)"
        let markdown = SummaryMarkdown.format(
            title: AfterwordFormatters.displayTitle(for: recording.manifest),
            createdAt: recording.manifest.createdAt,
            deviceName: AfterwordFormatters.deviceLabel(for: recording.manifest),
            summaryTitle: summaryTitle,
            summaryText: summaryText,
            summaryMeta: meta,
            transcript: sourceTranscript,
            engineDisplayName: engineName,
            includeTranscript: includeTranscript
        )
        store.copyToClipboard(markdown)
    }

    private var providerMenu: some View {
        let selected = store.settings.summaryProvider
        return Menu {
            Picker("Summary Model", selection: Binding(get: { selected }, set: { store.settings.summaryProvider = $0 })) {
                Text(SummaryProvider.appleIntelligence.displayName + " (on device)").tag(SummaryProvider.appleIntelligence)
                #if os(macOS)
                Text(SummaryProvider.localLLM.displayName + " (this Mac)").tag(SummaryProvider.localLLM)
                #endif
                Section("Cloud (your API key)") {
                    ForEach(SummaryProvider.cloudModels) { model in
                        Text(SummaryProvider.cloud(model).displayName).tag(SummaryProvider.cloud(model))
                    }
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(selected.displayName, systemImage: selected.isCloud ? "cloud" : "cpu")
                .font(.caption)
        }
        .fixedSize()
        .help("The model that writes summaries on this device")
    }

    private var cardBackground: Color {
        #if os(macOS)
        Color.primary.opacity(0.04)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    private func generate() {
        guard let transcript else { return }
        store.generateSummary(recordingID: recording.id, preset: preset, engineID: transcript.engine)
    }

    private func askCustom() {
        guard let transcript else { return }
        let trimmed = customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.askAboutRecording(recordingID: recording.id, engineID: transcript.engine, prompt: trimmed)
    }
}

/// Wraps its children onto as many lines as needed (shared by Mac and iPhone for chips and summary actions).
struct WrapFlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(maxWidth: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.reduce(CGFloat(0)) { $0 + $1.height } + lineSpacing * CGFloat(max(0, rows.count - 1))
        let width = rows.map(\.width).max() ?? 0
        let proposed = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        return CGSize(width: proposed ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for index in row.indices {
                let natural = subviews[index].sizeThatFits(.unspecified)
                let size = CGSize(width: min(natural.width, max(0, bounds.width)), height: natural.height)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                    proposal: ProposedViewSize(size)
                )
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let proposedWidth = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if proposedWidth > maxWidth, !current.indices.isEmpty {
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

private struct ProminentWhen: ViewModifier {
    let isProminent: Bool

    func body(content: Content) -> some View {
        if isProminent {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

/// A summary's Markdown, line by line: headings, checklists and bullets, with inline emphasis.
private struct SummaryText: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(markdown.components(separatedBy: .newlines).enumerated()), id: \.offset) { _, rawLine in
                line(rawLine.trimmingCharacters(in: .whitespaces))
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func line(_ line: String) -> some View {
        if line.isEmpty {
            Color.clear.frame(height: 2)
        } else if line.hasPrefix("#") {
            inline(String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces))
                .font(.subheadline.weight(.semibold))
                .padding(.top, 4)
        } else if let rest = Self.stripping(["- [ ] ", "* [ ] "], from: line) {
            bullet("☐", rest)
        } else if let rest = Self.stripping(["- [x] ", "- [X] ", "* [x] "], from: line) {
            bullet("☑", rest)
        } else if let rest = Self.stripping(["- ", "* ", "• "], from: line) {
            bullet("•", rest)
        } else {
            inline(line)
        }
    }

    private func bullet(_ mark: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(mark).foregroundStyle(.secondary)
            inline(text)
        }
    }

    private func inline(_ text: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return Text((try? AttributedString(markdown: text, options: options)) ?? AttributedString(text))
    }

    private static func stripping(_ prefixes: [String], from line: String) -> String? {
        prefixes.first(where: line.hasPrefix).map { String(line.dropFirst($0.count)) }
    }
}

// MARK: - Speaker fix-ups & autocomplete memory

/// 1-tap autocomplete chips of remembered speaker names (`Me` + real names in recency order).
struct SpeakerAutocompleteChips: View {
    let suggestions: [String]
    let onSelect: (String) -> Void

    private var chipTint: Color {
        #if os(iOS)
        libraryTint
        #else
        .accentColor
        #endif
    }

    var body: some View {
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Recent Speakers")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                WrapFlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button {
                            onSelect(suggestion)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: suggestion == Transcript.meSpeakerLabel ? "person.fill" : "person")
                                    .font(.caption2)
                                Text(suggestion)
                                    .font(.callout.weight(.medium))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(chipTint.opacity(0.12), in: Capsule())
                            .foregroundStyle(chipTint)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Use speaker name \(suggestion)")
                    }
                }
            }
        }
    }
}

/// Context-menu items for a speaker pill: rename, merge into another speaker, separate what was merged into it.
struct SpeakerPillMenuItems: View {
    let store: AfterwordStore
    let recordingID: UUID
    let transcript: Transcript
    let speaker: String
    let rename: () -> Void

    var body: some View {
        Button("Rename…", systemImage: "pencil", action: rename)
        let targets = SpeakerChoices.all(in: transcript).filter { $0 != speaker }
        if !targets.isEmpty {
            Menu("Merge Into", systemImage: "arrow.triangle.merge") {
                ForEach(targets, id: \.self) { target in
                    Button(transcript.displaySpeakerName(for: target)) {
                        Task { await store.mergeSpeaker(recordingID: recordingID, engineID: transcript.engine, speaker: speaker, into: target) }
                    }
                }
            }
        }
        let merged = transcript.mergedSpeakers(into: speaker)
        if !merged.isEmpty {
            Button("Separate \(merged.map { transcript.displaySpeakerName(for: $0) }.joined(separator: ", "))", systemImage: "arrow.triangle.branch") {
                Task { await store.unmergeSpeakers(recordingID: recordingID, engineID: transcript.engine, into: speaker) }
            }
        }
    }
}

/// A "Speaker" submenu for one segment: move it to Me, another speaker in this recording, a recently used speaker
/// from another recording, a custom speaker (with 1-tap chips), or back to who diarization said.
struct SegmentSpeakerMenu: View {
    let store: AfterwordStore
    let recordingID: UUID
    let transcript: Transcript
    let segment: TranscriptSegment
    var onChooseOther: (() -> Void)? = nil

    var body: some View {
        let current = transcript.speaker(of: segment)
        let inRecording = SpeakerChoices.all(in: transcript)
        let existingDisplayNames = Set(inRecording.map { transcript.displaySpeakerName(for: $0) })
        let recent = store.speakerNameSuggestions(excluding: existingDisplayNames, includeMe: false, limit: 6)

        Menu("Speaker", systemImage: "person.crop.circle.badge.questionmark") {
            ForEach(inRecording, id: \.self) { choice in
                Button {
                    assign(choice)
                } label: {
                    if choice == current {
                        Label(transcript.displaySpeakerName(for: choice), systemImage: "checkmark")
                    } else {
                        Text(transcript.displaySpeakerName(for: choice))
                    }
                }
            }
            if !recent.isEmpty {
                Section("Recent Speakers") {
                    ForEach(recent, id: \.self) { name in
                        Button(name) { assign(name) }
                    }
                }
            }
            if let onChooseOther {
                Divider()
                Button("Other Speaker…", systemImage: "person.badge.plus", action: onChooseOther)
            }
            if transcript.isReassigned(segment) {
                Divider()
                Button("Original Speaker", systemImage: "arrow.uturn.backward") { assign(nil) }
            }
        }
    }

    private func assign(_ speaker: String?) {
        Task {
            await store.reassignSegment(
                recordingID: recordingID,
                engineID: transcript.engine,
                segmentIndex: segment.index,
                to: speaker,
                expectedStartMs: segment.startMs,
                expectedText: segment.text
            )
        }
    }
}

private enum SpeakerChoices {
    /// Me first, then the transcript's speakers in order.
    static func all(in transcript: Transcript) -> [String] {
        let speakers = transcript.orderedSpeakers
        // A speaker who is named Me, by the user or by voice, is that one.
        let me = speakers.first { transcript.displaySpeakerName(for: $0) == Transcript.meSpeakerLabel } ?? Transcript.meSpeakerLabel
        return [me] + speakers.filter { $0 != me }
    }
}
