#if os(macOS)
import AfterwordCore
import AppKit
import SwiftUI

/// The menu bar item: a view of its own, so only it is redrawn when a recording or a call starts or stops.
struct MacMenuBarLabel: View {
    let store: AfterwordStore

    var body: some View {
        let hasCall = store.calls?.available != nil
        Label(
            store.capture.isRecording ? "Recording" : hasCall ? "Afterword, call not being recorded" : "Afterword",
            systemImage: store.capture.isRecording ? "record.circle.fill" : hasCall ? "phone.badge.waveform" : "waveform"
        )
    }
}

struct MacMenuBarView: View {
    let store: AfterwordStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    private var isSyncing: Bool { store.syncStatus == .syncing }
    private var activeRecordingID: UUID? {
        store.transcription?.activeDiarizationRecordingID ?? store.transcription?.activeAttempt?.key.recordingId
    }

    private var showsQueueCard: Bool {
        activeRecordingID != nil
            || store.transcription?.isDownloadingAnyModel == true
            || (store.transcription?.pendingManualRetries.isEmpty == false)
            || failureCount > 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            recordControl
            captureNotices
            if let dictation = store.dictation {
                MacMenuBarDictationSection(controller: dictation, openDictationSettings: openDictationSettings)
            }
            if showsQueueCard {
                queueCard
            }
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
                    Text(store.capture.activeCall.map { "Recording \($0.label)" } ?? "Recording")
                        .font(.callout.weight(.medium))
                    Spacer()
                    RecordingClock(capture: store.capture) { elapsed in
                        Text(elapsed)
                            .font(.system(.title3, design: .monospaced).weight(.medium))
                            .contentTransition(.numericText())
                    }
                }
                if store.capture.activeCall != nil {
                    MacCallLevels(capture: store.capture)
                } else {
                    RecordingLevel(capture: store.capture) { MacLevelMeter(level: $0) }
                        .frame(height: 6)
                }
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
            MacRecordButton(store: store)
                .help("Start recording on this Mac")
            if let calls = store.calls { MacRecordCallButton(store: store, calls: calls) }
        }
    }

    // MARK: Capture errors / interruptions

    /// Recording errors and the interrupted-recording follow-up, shown here too because recordings are often
    /// started from the menu bar with no library window open.
    @ViewBuilder
    private var captureNotices: some View {
        if let error = store.capture.lastError {
            notice(error, symbol: "exclamationmark.triangle.fill", tint: .red, dismiss: store.capture.clearLastError)
        }
        if store.calls?.othersAreSilent == true {
            notice(AfterwordStore.othersAreSilentMessage, symbol: "speaker.slash.fill", tint: .orange, dismiss: nil) {
                Button("Settings…", action: MacDictationPermissions.openSystemAudioSettings)
                    .controlSize(.small)
            }
        }
        if store.capture.lastInterruptedRecordingID != nil, !store.capture.isRecording {
            notice("Last recording was interrupted.", symbol: "waveform.badge.exclamationmark", tint: .orange) {
                store.capture.dismissInterruptionBanner()
            } action: {
                Button("Follow-up") {
                    Task { await store.startFollowUpAfterInterruption() }
                }
                .controlSize(.small)
                .disabled(store.capture.isTransitioning)
            }
        }
    }

    private func notice(
        _ message: String, symbol: String, tint: Color, dismiss: (() -> Void)?,
        @ViewBuilder action: () -> some View = { EmptyView() }
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            Text(message)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            action()
            if let dismiss {
                Button("Dismiss", systemImage: "xmark", action: dismiss)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
        .padding(8)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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
        } else {
            Text("Queue idle")
                .font(.callout.weight(.medium))
        }
    }

    @ViewBuilder
    private var queueSubtitle: some View {
        let parts = subtitleParts
        if !parts.isEmpty { Text(parts.joined(separator: " · ")).caption() }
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

            if let model = transcription.downloadingModel {
                let percent = "\(Int((transcription.downloadProgress * 100).rounded()))%"
                switch model {
                case .speech(let ref): parts.append("Downloading \(ref.displayName) (\(percent))")
                case .noiseCleaner(let quality): parts.append("Downloading noise cleaner (\(quality.shortLabel), \(percent))")
                case .speakers: parts.append("Downloading speaker model (\(percent))")
                }
            }
        }
        let queued = store.transcription?.pendingManualRetries.count ?? 0
        if queued > 0 {
            parts.append("\(queued) queued")
        }
        if failureCount > 0 {
            parts.append(failureCount == 1 ? "1 failed" : "\(failureCount) failed")
        }
        return parts
    }

    private var failureCount: Int { store.failedRecordingCount }

    private func title(for recordingID: UUID) -> String {
        let all = store.liveRecordings + store.trashedRecordings
        guard let recording = all.first(where: { $0.id == recordingID }) else {
            return "Recording"
        }
        return AfterwordFormatters.displayTitle(for: recording.manifest)
    }

    // MARK: Dictation

    private func openDictationSettings() {
        MacSettingsNavigation.shared.requestedTab = .dictation
        openSettings()
        NSApp.activate()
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

/// Push-to-talk status and quick actions. Observes the controller on its own so its level updates
/// redraw only this card.
private struct MacMenuBarDictationSection: View {
    @ObservedObject var controller: MacDictationController
    let openDictationSettings: () -> Void

    var body: some View {
        let status = MacDictationStatusSummary(controller: controller)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: status.symbol)
                    .foregroundStyle(status.tint)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text("Dictation")
                            .font(.callout.weight(.medium))
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(status.title)
                            .font(.callout)
                            .foregroundStyle(status.isReady ? Color.secondary : status.tint)
                            .lineLimit(1)
                    }
                    Text(subtitle(status))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(action: openDictationSettings) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Dictation Settings")
                .accessibilityLabel("Dictation Settings")
            }

            if let lastText = controller.lastDictation?.text.trimmingCharacters(in: .whitespacesAndNewlines),
               !lastText.isEmpty,
               controller.lastPrivateDictation == nil,
               controller.phase != .listening,
               controller.phase != .transcribing {
                Text("“\(lastText)”")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if controller.preferences.isEnabled, let warning = controller.cloudCleanupFailureWarning ?? controller.cleanupProblem {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !controller.permissions.accessibility, controller.preferences.isEnabled {
                Button {
                    controller.requestAccessibility()
                } label: {
                    Label("Grant Accessibility…", systemImage: "lock.open")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else if (controller.permissions.microphone == .denied || controller.permissions.microphone == .restricted),
                      controller.preferences.isEnabled {
                Button {
                    MacDictationPermissions.openMicrophoneSettings()
                } label: {
                    Label("Allow Microphone…", systemImage: "mic.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else {
                HStack(spacing: 8) {
                    Button { controller.toggleDictationFromMenu() } label: {
                        Label(primaryTitle, systemImage: primarySymbol)
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!canToggle)

                    Button { controller.pasteLastDictation() } label: {
                        HStack(spacing: 5) {
                            Text("Paste Last")
                            if controller.preferences.pasteLastShortcutEnabled {
                                Text(controller.pasteLastShortcutDisplay)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(controller.lastDictation == nil && controller.lastPrivateDictation == nil)
                    .help("Paste your most recent dictation into the focused app")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if controller.lastEditUndo != nil {
                    Button { controller.copyLastEditOriginal() } label: {
                        Label("Copy Pre-Edit Text", systemImage: "arrow.uturn.backward")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Copy the exact text replaced by your last Edit Mode rewrite (⌘Z also undoes in the target app)")
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func subtitle(_ status: MacDictationStatusSummary) -> String {
        switch controller.phase {
        case .listening:
            return controller.targetAppName.map { "Dictating into \($0)" } ?? "Dictating"
        case .transcribing:
            return "Inserting your text…"
        default:
            return status.detail ?? MacDictationStatusSummary.howToUse(controller.preferences)
        }
    }

    private var primaryTitle: String {
        switch controller.phase {
        case .listening: "Stop Dictation"
        case .transcribing: "Transcribing…"
        default: "Start Dictation"
        }
    }

    private var primarySymbol: String {
        controller.phase == .listening ? "stop.fill" : "mic.fill"
    }

    /// Stopping always works; starting needs what a dictation needs to reach the focused app
    /// (the hotkey itself isn't involved, so secure input doesn't block it).
    private var canToggle: Bool {
        switch controller.phase {
        case .listening:
            return true
        case .off, .unavailable, .transcribing:
            return false
        case .idle, .inserted, .edited, .notInserted, .failed:
            let permissions = controller.permissions
            return controller.ownershipProblem == nil
                && permissions.accessibility
                && permissions.microphone != .denied
                && permissions.microphone != .restricted
        }
    }
}
#endif
