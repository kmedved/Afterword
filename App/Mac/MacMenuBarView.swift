#if os(macOS)
import AfterwordCore
import AppKit
import SwiftUI

struct MacMenuBarView: View {
    @ObservedObject var store: AfterwordStore
    @Environment(\.openWindow) private var openWindow

    private var isSyncing: Bool { store.syncStatus == .syncing }
    private var activeRecordingID: UUID? {
        store.transcription?.activeDiarizationRecordingID ?? store.transcription?.activeAttempt?.key.recordingId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            recordControl
            captureNotices
            queueCard
            autoTranscribeToggle
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 310)
        .animation(.snappy(duration: 0.25), value: store.capture.isRecording)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.tint)
            Text("Afterword")
                .font(.headline)
            Spacer(minLength: 8)
            MacSyncStatusPill(status: store.syncStatus)
                .frame(maxWidth: 170, alignment: .trailing)
        }
    }

    // MARK: Record / Stop

    @ViewBuilder
    private var recordControl: some View {
        if store.capture.isRecording {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    MacRecordingDot()
                    Text("Recording")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text(AfterwordFormatters.duration(seconds: store.capture.elapsedSeconds))
                        .font(.system(.title3, design: .monospaced).weight(.medium))
                        .contentTransition(.numericText())
                }
                MacLevelMeter(level: store.capture.normalizedLevel)
                    .frame(height: 6)
                Button {
                    Task { await store.stopRecording() }
                } label: {
                    Label("Stop Recording", systemImage: "stop.fill")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
                .disabled(store.capture.isTransitioning)
            }
            .padding(12)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.red.opacity(0.25), lineWidth: 0.5)
            )
            .transition(.opacity)
        } else {
            Button {
                Task { await store.startRecording() }
            } label: {
                Label("Record", systemImage: "record.circle")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .disabled(store.capture.isTransitioning)
            .help("Start recording on this Mac")
            .transition(.opacity)
        }
    }

    // MARK: Capture errors / interruptions

    /// Recording errors and the interrupted-recording follow-up, shown here too because recordings are often
    /// started from the menu bar with no library window open.
    @ViewBuilder
    private var captureNotices: some View {
        if let error = store.capture.lastError {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(error)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button {
                    store.capture.clearLastError()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss")
            }
            .padding(8)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        if store.capture.lastInterruptedRecordingID != nil, !store.capture.isRecording {
            HStack(spacing: 8) {
                Image(systemName: "waveform.badge.exclamationmark")
                    .foregroundStyle(.orange)
                Text("Last recording was interrupted.")
                    .font(.caption)
                Spacer(minLength: 4)
                Button("Follow-up") {
                    Task { await store.startFollowUpAfterInterruption() }
                }
                .controlSize(.small)
                .disabled(store.capture.isTransitioning)
                Button {
                    store.capture.dismissInterruptionBanner()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss")
            }
            .padding(8)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: Transcription queue

    private var queueCard: some View {
        HStack(alignment: .center, spacing: 10) {
            queueIcon
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                queueTitle
                queueSubtitle
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private var queueIcon: some View {
        if activeRecordingID != nil || store.transcription?.isDownloadingAnyModel == true {
            ProgressView().controlSize(.small)
        } else if failureCount > 0 {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        } else {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var queueTitle: some View {
        if let activeRecordingID {
            Text(title(for: activeRecordingID))
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
        } else if store.transcription?.isDownloadingAnyModel == true {
            Text("Preparing Model")
                .font(.callout.weight(.medium))
        } else if store.transcription == nil {
            Text("Transcription unavailable")
                .font(.callout.weight(.medium))
        } else {
            Text("Queue idle")
                .font(.callout.weight(.medium))
        }
    }

    @ViewBuilder
    private var queueSubtitle: some View {
        let parts = subtitleParts
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var subtitleParts: [String] {
        var parts: [String] = []
        if let transcription = store.transcription {
            if let stage = transcription.activeStageDescription, activeRecordingID != nil {
                parts.append(stage)
            } else if transcription.activeDiarizationRecordingID != nil {
                parts.append("Identifying speakers…")
            } else if let attempt = transcription.activeAttempt {
                parts.append("Transcribing with \(AfterwordFormatters.engineDisplayName(for: attempt.key.engineId))")
            }

            if let quality = transcription.downloadingDenoiseQuality {
                let pct = Int((transcription.denoiseDownloadProgress * 100).rounded())
                parts.append("Downloading noise cleaner (\(quality.shortLabel), \(pct)%)")
            } else if transcription.isDownloadingDiarizer {
                let pct = Int((transcription.diarizerDownloadProgress * 100).rounded())
                parts.append("Downloading speaker model (\(pct)%)")
            } else if let downloading = transcription.downloadingParakeetVariant {
                let pct = Int((transcription.parakeetDownloadProgress * 100).rounded())
                parts.append("Downloading \(ParakeetModelCatalog.displayName(for: downloading)) (\(pct)%)")
            } else if let downloading = transcription.downloadingWhisperVariant {
                let pct = Int((transcription.whisperDownloadProgress * 100).rounded())
                parts.append("Downloading \(WhisperModelCatalog.displayName(for: downloading)) (\(pct)%)")
            }
        }
        let queued = store.transcription?.pendingManualRetries.count ?? 0
        if queued > 0 {
            parts.append("\(queued) queued")
        }
        if failureCount > 0 {
            parts.append(failureCount == 1 ? "1 failed" : "\(failureCount) failed")
        }
        if parts.isEmpty, store.transcription != nil {
            parts.append(store.settings.autoTranscribeOnThisMac ? "Waiting for new recordings" : "Auto-transcribe is off")
        }
        return parts
    }

    private var failureCount: Int {
        store.transcription?.failures.count ?? 0
    }

    private func title(for recordingID: UUID) -> String {
        let all = store.liveRecordings + store.trashedRecordings
        guard let recording = all.first(where: { $0.id == recordingID }) else {
            return "Recording"
        }
        return AfterwordFormatters.displayTitle(for: recording.manifest)
    }

    // MARK: Auto-transcribe

    private var autoTranscribeToggle: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle(
                "Auto-transcribe on this Mac",
                isOn: Binding(
                    get: { store.settings.autoTranscribeOnThisMac },
                    set: { store.setAutoTranscribeOnThisMac($0) }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            Text("Keep on for always-on Macs; off for laptops.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                openWindow(id: "library")
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Label("Open Afterword", systemImage: "macwindow")
            }
            .keyboardShortcut("o", modifiers: [.command])

            Spacer(minLength: 4)

            Button {
                Task { await store.syncNow() }
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            .disabled(isSyncing)
            .help("Sync Now")

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
            }
            .keyboardShortcut("q", modifiers: [.command])
            .help("Quit Afterword")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
    }
}
#endif
