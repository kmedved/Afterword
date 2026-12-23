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
