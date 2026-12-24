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

    var body: some View {
        if let transcript {
            Button("Identify Speakers", systemImage: "person.2") {
                Task { await store.identifySpeakers(recordingID: recordingID, engineID: transcript.engine) }
            }
            .disabled(
                transcript.segments.isEmpty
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
    /// `followUp` starts a recording that continues the interrupted one.
    func notices(resumeSync: @escaping () -> Void, followUp: @escaping () -> Void) -> [AppNotice] {
        #if os(macOS)
        let infoTint = Color.accentColor, infoSymbol = "info.circle.fill"
        let errorTint = Color.red, errorSymbol = "exclamationmark.triangle.fill"
        #else
        let infoTint = libraryTint, infoSymbol = "info.circle"
        let errorTint = Color.orange, errorSymbol = "exclamationmark.circle"
        #endif
        var notices: [AppNotice] = []
        if let message = bannerMessage {
            notices.append(AppNotice(id: "banner", symbol: infoSymbol, tint: infoTint, message: message, dismiss: dismissBanner))
        }
        // Dismissing clears an error on the service itself, so the same error shows again next time.
        if let error = capture.lastError {
            notices.append(AppNotice(id: "capture", symbol: errorSymbol, tint: errorTint, message: error, dismiss: capture.clearLastError))
        }
        #if os(macOS)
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

/// The recording's AI summary for the chosen preset: make one on demand, see when it's out of date, copy it.
struct RecordingSummaryCard: View {
    let store: AfterwordStore
    let recording: StoredRecording
    /// The transcript a new summary is made from (the one on screen).
    let transcript: Transcript?

    @State private var preset: SummaryPreset = .concise
    @State private var copied = false

    var body: some View {
        let summary = recording.summaries[preset]
        let job = store.summaryJob(for: recording.id, preset: preset)
        let canGenerate = recording.manifest.isLive && !(transcript?.segments.isEmpty ?? true)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label("Summary", systemImage: "sparkles")
                    .font(.headline)
                Spacer(minLength: 8)
                providerMenu
            }
            Picker("Summary preset", selection: $preset) {
                ForEach(SummaryPreset.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if let job, job.isRunning {
                HStack(spacing: 8) {
                    if let progress = job.progress, progress > 0 {
                        ProgressView(value: progress).frame(maxWidth: 120)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text("Summarizing with \(job.providerName)…").font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("Cancel") { store.cancelSummary(recordingID: recording.id, preset: preset) }
                        .controlSize(.small)
                }
            } else if let error = job?.error {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Dismiss") { store.dismissSummaryError(recordingID: recording.id, preset: preset) }
                        .controlSize(.small)
                }
                .padding(10)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }

            if let summary {
                let isStale = summary.isStale(in: recording)
                SummaryText(markdown: summary.text)
                HStack(spacing: 6) {
                    Text("\(summary.providerName) · \(summary.generatedAt.formatted(date: .abbreviated, time: .shortened)) · \(AfterwordFormatters.engineDisplayName(for: summary.sourceEngine))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if isStale {
                        Label("Out of date", systemImage: "exclamationmark.arrow.circlepath")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                            .help("The transcript changed (re-transcribed, renamed or speakers fixed) since this summary was made")
                    }
                }
                HStack(spacing: 8) {
                    Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        store.copyToClipboard(summary.text)
                        copied = true
                    }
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
            if store.settings.summaryProvider.isCloud, canGenerate {
                Text("Sends this transcript's text (never audio) to \(store.settings.summaryProvider.displayName) with your API key.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
        .animation(.snappy(duration: 0.2), value: job)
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

// MARK: - Speaker fix-ups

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

/// A "Speaker" submenu for one segment: move it to Me or another speaker, or back to who diarization said.
struct SegmentSpeakerMenu: View {
    let store: AfterwordStore
    let recordingID: UUID
    let transcript: Transcript
    let segment: TranscriptSegment

    var body: some View {
        let current = transcript.speaker(of: segment)
        Menu("Speaker", systemImage: "person.crop.circle.badge.questionmark") {
            ForEach(SpeakerChoices.all(in: transcript), id: \.self) { choice in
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
            if transcript.isReassigned(segment) {
                Divider()
                Button("Original Speaker", systemImage: "arrow.uturn.backward") { assign(nil) }
            }
        }
    }

    private func assign(_ speaker: String?) {
        Task {
            await store.reassignSegment(recordingID: recordingID, engineID: transcript.engine, segmentIndex: segment.index, to: speaker)
        }
    }
}

private enum SpeakerChoices {
    /// Me first, then the transcript's speakers in order.
    static func all(in transcript: Transcript) -> [String] {
        [Transcript.meSpeakerLabel] + transcript.orderedSpeakers.filter { $0 != Transcript.meSpeakerLabel }
    }
}
