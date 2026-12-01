#if os(iOS)
import AfterwordCore
import SwiftUI

private let libraryTint = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.34, green: 0.85, blue: 0.80, alpha: 1.0)
        : UIColor(red: 0.03, green: 0.45, blue: 0.42, alpha: 1.0)
})
private let libraryButtonFill = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.07, green: 0.50, blue: 0.47, alpha: 1.0)
        : UIColor(red: 0.03, green: 0.46, blue: 0.43, alpha: 1.0)
})
private let recordTint = Color(red: 0.78, green: 0.14, blue: 0.20)

struct iPhoneRootView: View {
    @ObservedObject var store: AfterwordStore
    @State private var showsTrash = false
    @State private var showsSettings = false
    @State private var pendingDeletion: StoredRecording?
    @State private var captureActionInProgress = false
    @State private var hidesCaptureError = false

    private var recordings: [StoredRecording] {
        showsTrash ? store.filteredTrashedRecordings : store.filteredLiveRecordings
    }

    private var showsFollowUp: Bool {
        store.capture.lastInterruptedRecordingID != nil && !store.capture.isRecording
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Recordings", selection: $showsTrash) {
                        Text("Library (\(store.liveRecordings.count))").tag(false)
                        Text("Trash (\(store.trashedRecordings.count))").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(Color.clear)
                }

                if store.bannerMessage != nil || (store.capture.lastError != nil && !hidesCaptureError) || showsFollowUp {
                    Section {
                        notices
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                Section {
                    if recordings.isEmpty {
                        emptyState
                            .listRowBackground(Color.clear)
                    }
                    ForEach(recordings) { recording in
                        NavigationLink(value: recording.id) {
                            PhoneRecordingRow(
                                recording: recording,
                                status: store.status(for: recording),
                                isDownloading: store.downloadingAudioIDs.contains(recording.id)
                            )
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: !showsTrash) {
                            if showsTrash {
                                Button("Delete Permanently", systemImage: "trash.slash", role: .destructive) {
                                    pendingDeletion = recording
                                }
                                Button("Restore", systemImage: "arrow.uturn.backward") {
                                    Task { await store.restoreRecording(id: recording.id) }
                                }
                                .tint(libraryTint)
                            } else {
                                Button("Move to Trash", systemImage: "trash", role: .destructive) {
                                    Task { await store.trashRecording(id: recording.id) }
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(16)
            .contentMargins(.top, 4, for: .scrollContent)
            .navigationTitle("Afterword")
            .toolbarTitleDisplayMode(.inlineLarge)
            .searchable(
                text: $store.searchQuery,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search recordings & transcripts"
            )
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    PhoneSyncButton(store: store, compact: true)
                    Button("Settings", systemImage: "gearshape") { showsSettings = true }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PhoneRecordDock(store: store, isBusy: captureActionInProgress) {
                    if store.capture.isRecording {
                        performCaptureAction { await store.stopRecording() }
                    } else {
                        performCaptureAction { await store.startRecording() }
                    }
                }
            }
            .navigationDestination(for: UUID.self) { id in
                PhoneRecordingDetail(store: store, id: id)
            }
            .sheet(isPresented: $showsSettings) {
                PhoneSettingsView(store: store)
            }
            .onChange(of: store.capture.lastError) { _, _ in hidesCaptureError = false }
            .permanentDeletionAlert(recording: $pendingDeletion, store: store)
        }
        .tint(libraryTint)
    }

    private var notices: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let message = store.bannerMessage {
                PhoneNotice(message, symbol: "info.circle", tint: libraryTint) { store.dismissBanner() }
            }
            if let error = store.capture.lastError, !hidesCaptureError {
                PhoneNotice(error, symbol: "exclamationmark.circle", tint: .orange) { hidesCaptureError = true }
            }
            if showsFollowUp {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Recording interrupted", systemImage: "pause.circle")
                        .font(.subheadline.weight(.semibold))
                    Button("Start Follow-up") {
                        performCaptureAction { await store.startFollowUpAfterInterruption() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(captureActionInProgress)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView.search(text: store.searchQuery)
        } else if showsTrash {
            ContentUnavailableView("Trash is empty", systemImage: "trash")
        } else {
            ContentUnavailableView {
                Label("No recordings yet", systemImage: "waveform")
            } description: {
                Text("Tap Record to start your first recording.")
            }
        }
    }

    private func performCaptureAction(_ action: @escaping @MainActor () async -> Void) {
        guard !captureActionInProgress else { return }
        captureActionInProgress = true
        Task {
            await action()
            captureActionInProgress = false
        }
    }
}

private struct PhoneRecordingRow: View {
    let recording: StoredRecording
    let status: RecordingStatus
    let isDownloading: Bool

    private var manifest: RecordingManifest { recording.manifest }

    private var excerpt: String {
        guard let transcript = recording.preferredTranscript() else { return "" }
        return transcript.segments.lazy
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(2)
            .joined(separator: " ")
    }

    private var deviceTint: Color {
        switch manifest.sourceDevice {
        case .iPhone: libraryTint
        case .appleWatch: .orange
        case .mac: .indigo
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: AfterwordFormatters.sfSymbol(for: manifest.sourceDevice))
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(deviceTint)
                .frame(width: 42, height: 42)
                .background(deviceTint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel(manifest.sourceDevice.displayName)

            VStack(alignment: .leading, spacing: 6) {
                Text(AfterwordFormatters.displayTitle(for: manifest))
                    .font(.headline)
                    .foregroundStyle(.primary)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        date.fixedSize()
                        endReasonBadge
                        Spacer(minLength: 8)
                        duration.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            date
                            endReasonBadge
                        }
                        duration
                    }
                }
                let preview = excerpt
                if !preview.isEmpty {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if !isDownloading && !manifest.isTrashed {
                    PhoneTag(status.label, symbol: "text.bubble")
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        audioLocation
                        trashRetention
                    }
                    .fixedSize()
                    VStack(alignment: .leading, spacing: 6) {
                        audioLocation
                        trashRetention
                    }
                }
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var endReasonBadge: some View {
        if manifest.endReason == .interrupted {
            HStack(spacing: 3) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text("Interrupted")
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.orange)
            .fixedSize()
        } else if manifest.endReason == .recovered {
            HStack(spacing: 3) {
                Image(systemName: "arrow.counterclockwise")
                Text("Recovered")
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.orange)
            .fixedSize()
        }
    }

    private var date: some View {
        Text(manifest.createdAt, format: .relative(presentation: .named))
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private var duration: some View {
        Text(AfterwordFormatters.duration(milliseconds: manifest.durationMs))
            .font(.footnote.monospacedDigit().weight(.medium))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var audioLocation: some View {
        if isDownloading {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Downloading audio")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if recording.hasLocalAudio {
            PhoneTag("Audio on iPhone", symbol: "checkmark.circle", tint: libraryTint)
        } else {
            PhoneTag("Audio in iCloud", symbol: "icloud", tint: .indigo)
        }
    }

    @ViewBuilder
    private var trashRetention: some View {
        if let trashedAt = manifest.trashedAt {
            let days = AfterwordFormatters.daysRemainingInTrash(trashedAt: trashedAt)
            Text(days == 1 ? "1 day left" : "\(days) days left")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct PhoneRecordDock: View {
    @ObservedObject var store: AfterwordStore
    let isBusy: Bool
    let toggleCapture: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if store.capture.isRecording {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        elapsed.fixedSize()
                        meter
                        stopButton.fixedSize()
                    }
                    HStack(spacing: 10) {
                        elapsed.fixedSize()
                        Spacer(minLength: 0)
                        stopButton.fixedSize()
                    }
                    VStack(spacing: 8) {
                        elapsed
                        stopButton
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        recordButton.fixedSize()
                        Spacer(minLength: 0)
                        syncStatus.lineLimit(1).fixedSize()
                    }
                    VStack(spacing: 8) {
                        recordButton
                        syncStatus
                    }
                }
            }
        }
        .padding(10)
        .padding(.horizontal, 6)
        .frame(maxWidth: 500)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 30))
        .overlay {
            RoundedRectangle(cornerRadius: 30).strokeBorder(.primary.opacity(0.08))
        }
        .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .sensoryFeedback(trigger: store.capture.isRecording) { _, isRecording in
            isRecording ? .start : .stop
        }
    }

    private var recordButton: some View {
        Button(action: toggleCapture) {
            Label("Record", systemImage: "mic.fill")
                .font(.headline)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .tint(recordTint)
        .disabled(isBusy)
    }

    private var stopButton: some View {
        Button(action: toggleCapture) {
            Label("Stop", systemImage: "stop.fill")
                .font(.headline)
                .padding(.horizontal, 8)
                .frame(minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .tint(recordTint)
        .disabled(isBusy)
    }

    private var elapsed: some View {
        HStack(spacing: 7) {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(recordTint)
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
                .accessibilityHidden(true)
            Text(AfterwordFormatters.duration(seconds: store.capture.elapsedSeconds))
                .font(.title2.monospacedDigit().weight(.semibold))
        }
        .accessibilityLabel("Recording elapsed")
        .accessibilityValue(AfterwordFormatters.duration(seconds: store.capture.elapsedSeconds))
    }

    private var meter: some View {
        let profile: [Double] = [0.25, 0.5, 0.35, 0.72, 0.52, 1, 0.65, 0.82, 0.44, 0.7, 0.36, 0.5, 0.25]
        let level = Double(store.capture.normalizedLevel)
        return HStack(spacing: 3) {
            ForEach(profile.indices, id: \.self) { index in
                Capsule()
                    .fill(recordTint.opacity(0.42 + profile[index] * 0.50))
                    .frame(width: 3, height: 3 + level * profile[index] * 25)
            }
        }
        .frame(minWidth: 75, maxWidth: .infinity, minHeight: 30)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: level)
        .accessibilityHidden(true)
    }

    private var syncStatus: some View {
        Label(store.syncStatus.label, systemImage: "icloud")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }
}

private struct PhoneRecordingDetail: View {
    @ObservedObject var store: AfterwordStore
    let id: UUID

    @State private var selectedEngine: String?
    @State private var showsRename = false
    @State private var titleDraft = ""
    @State private var pendingDeletion: StoredRecording?
    @State private var copyFeedbackID: UUID?

    private var recording: StoredRecording? {
        store.liveRecordings.first { $0.id == id } ?? store.trashedRecordings.first { $0.id == id }
    }

    var body: some View {
        Group {
            if let recording {
                recordingContent(recording)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu("Recording actions", systemImage: "ellipsis") {
                                recordingActions(recording)
                            }
                        }
                    }
            } else {
                ContentUnavailableView("Recording unavailable", systemImage: "waveform.slash")
            }
        }
        .navigationTitle("Recording")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Rename Recording", isPresented: $showsRename) {
            TextField("Title", text: $titleDraft)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                Task { await store.renameRecording(id: id, title: titleDraft) }
            }
        }
        .permanentDeletionAlert(recording: $pendingDeletion, store: store)
        .task(id: copyFeedbackID) {
            guard copyFeedbackID != nil else { return }
            do {
                try await Task.sleep(for: .seconds(1.5))
                copyFeedbackID = nil
            } catch {
                // A newer copy action restarts its own feedback.
            }
        }
    }

    private func recordingContent(_ recording: StoredRecording) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if let message = store.bannerMessage {
                    PhoneNotice(message, symbol: "info.circle", tint: libraryTint) { store.dismissBanner() }
                }
                header(recording)
                PhoneAudioPlayer(store: store, recording: recording)
                transcriptSection(recording)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private func header(_ recording: StoredRecording) -> some View {
        let manifest = recording.manifest
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                Text(AfterwordFormatters.displayTitle(for: manifest))
                    .font(.largeTitle.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button("Rename", systemImage: "pencil") { beginRename(recording) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    deviceTag(manifest)
                    dateTag(manifest)
                }
                VStack(alignment: .leading, spacing: 6) {
                    deviceTag(manifest)
                    dateTag(manifest)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { technicalTags(manifest) }
                VStack(alignment: .leading, spacing: 6) { technicalTags(manifest) }
            }
            if let trashedAt = manifest.trashedAt {
                let days = AfterwordFormatters.daysRemainingInTrash(trashedAt: trashedAt)
                PhoneTag(days == 1 ? "In Trash · 1 day left" : "In Trash · \(days) days left", symbol: "trash")
            }
        }
    }

    private func deviceTag(_ manifest: RecordingManifest) -> some View {
        PhoneTag(manifest.sourceDevice.displayName, symbol: AfterwordFormatters.sfSymbol(for: manifest.sourceDevice), tint: libraryTint)
    }

    private func dateTag(_ manifest: RecordingManifest) -> some View {
        PhoneTag(manifest.createdAt.formatted(date: .abbreviated, time: .shortened), symbol: "calendar")
    }

    @ViewBuilder
    private func technicalTags(_ manifest: RecordingManifest) -> some View {
        PhoneTag(AfterwordFormatters.duration(milliseconds: manifest.durationMs), symbol: "clock")
            .monospacedDigit()
        PhoneTag(AfterwordFormatters.byteSize(manifest.audioByteCount), symbol: "doc")
        if manifest.endReason == .interrupted {
            PhoneTag("Interrupted", symbol: "pause.circle", tint: .orange)
        }
        if manifest.endReason == .recovered {
            PhoneTag("Recovered", symbol: "arrow.counterclockwise", tint: .orange)
        }
        if manifest.continuationOf != nil {
            PhoneTag("Follow-up", symbol: "arrow.turn.down.right", tint: libraryTint)
        }
    }

    @ViewBuilder
    private func transcriptSection(_ recording: StoredRecording) -> some View {
        let engineIDs = recording.transcriptsByEngine.keys.sorted()
        let engineID = selectedEngine.flatMap { recording.transcriptsByEngine[$0] == nil ? nil : $0 }
            ?? recording.preferredTranscript()?.engine

        LazyVStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Transcript")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let engineID, let transcript = recording.transcriptsByEngine[engineID] {
                    transcriptActions(transcript, recording: recording)
                }
            }

            if engineIDs.count > 1 {
                Picker("Transcription engine", selection: Binding(
                    get: { engineID },
                    set: { selectedEngine = $0 }
                )) {
                    ForEach(engineIDs, id: \.self) { id in
                        Text(AfterwordFormatters.engineDisplayName(for: id)).tag(Optional(id))
                    }
                }
                .pickerStyle(.segmented)
            }

            if let engineID, let transcript = recording.transcriptsByEngine[engineID] {
                Text([AfterwordFormatters.engineDisplayName(for: engineID), transcript.model]
                    .compactMap { $0 }
                    .joined(separator: " · "))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if transcript.segments.isEmpty {
                    Text("No speech was detected.")
                        .foregroundStyle(.secondary)
                } else {
                    let activeIndex = store.playback.activeSegmentIndex(in: transcript, for: recording.id)
                    ForEach(transcript.segments) { segment in
                        segmentRow(segment, recording: recording, isActive: activeIndex == segment.index)
                    }
                }
            } else {
                Label("Waiting for Mac transcription", systemImage: "text.bubble")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private func transcriptActions(_ transcript: Transcript, recording: StoredRecording) -> some View {
        HStack(spacing: 4) {
            Menu {
                Button("Copy Plain Text", systemImage: "doc.on.doc") { copy(transcript.plainText) }
                Button("Copy Timestamped", systemImage: "clock") { copy(transcript.timestampedText) }
            } label: {
                if copyFeedbackID != nil {
                    Label("Copied!", systemImage: "checkmark")
                } else {
                    Label("Copy transcript", systemImage: "doc.on.doc")
                        .labelStyle(.iconOnly)
                }
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 5)

            ShareLink(item: transcript.plainText, subject: Text(AfterwordFormatters.displayTitle(for: recording.manifest))) {
                Label("Share transcript", systemImage: "square.and.arrow.up")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
            }
        }
    }

    private func segmentRow(_ segment: TranscriptSegment, recording: StoredRecording, isActive: Bool) -> some View {
        Button {
            Task { await store.playOrToggle(recording: recording, seekToMilliseconds: segment.startMs) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(segment.formattedStartTimestamp)
                    .font(.footnote.monospacedDigit().weight(isActive ? .bold : .medium))
                    .foregroundStyle(libraryTint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(libraryTint.opacity(isActive ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 6))
                Text(segment.text)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 14)
                    .fill(isActive ? libraryTint.opacity(0.12) : Color(uiColor: .secondarySystemGroupedBackground))
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityHint("Plays audio from this timestamp")
    }

    @ViewBuilder
    private func recordingActions(_ recording: StoredRecording) -> some View {
        Button("Rename", systemImage: "pencil") { beginRename(recording) }
        if recording.manifest.isTrashed {
            Button("Restore", systemImage: "arrow.uturn.backward") {
                Task { await store.restoreRecording(id: id) }
            }
            Button("Delete Permanently", systemImage: "trash.slash", role: .destructive) {
                pendingDeletion = recording
            }
        } else {
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                Task { await store.trashRecording(id: id) }
            }
        }
    }

    private func beginRename(_ recording: StoredRecording) {
        titleDraft = AfterwordFormatters.displayTitle(for: recording.manifest)
        showsRename = true
    }

    private func copy(_ text: String) {
        store.copyToClipboard(text)
        copyFeedbackID = UUID()
    }
}

private struct PhoneAudioPlayer: View {
    @ObservedObject var store: AfterwordStore
    let recording: StoredRecording

    @State private var scrubTime: TimeInterval?
    @State private var playbackError: String?

    private var playback: AudioPlaybackService { store.playback }
    private var isLoaded: Bool { playback.loadedRecordingID == recording.id }
    private var isPlaying: Bool { isLoaded && playback.isPlaying }
    private var currentTime: TimeInterval { isLoaded ? playback.currentTimeSeconds : 0 }
    private var duration: TimeInterval { isLoaded ? playback.durationSeconds : recording.manifest.durationSeconds }

    private let rates: [Float] = [1, 1.25, 1.5, 2, 0.75]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(recording.hasLocalAudio ? "Audio" : "Audio in iCloud",
                  systemImage: recording.hasLocalAudio ? "waveform" : "icloud")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            if recording.hasLocalAudio {
                controls
            } else {
                downloadControls
            }

            if let playbackError {
                PhoneNotice(playbackError, symbol: "exclamationmark.circle", tint: .orange) {
                    self.playbackError = nil
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
        .onChange(of: playback.lastError) { _, error in playbackError = error }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            VStack(spacing: 3) {
                Slider(
                    value: Binding(
                        get: { min(max(0, scrubTime ?? currentTime), duration) },
                        set: { value in
                            if scrubTime == nil {
                                seek(to: value)
                            } else {
                                scrubTime = value
                            }
                        }
                    ),
                    in: 0...max(1, duration),
                    onEditingChanged: { editing in
                        if editing {
                            scrubTime = min(currentTime, duration)
                        } else if let value = scrubTime {
                            scrubTime = nil
                            seek(to: value)
                        }
                    }
                )
                .accessibilityLabel("Playback position")

                HStack {
                    Text(AfterwordFormatters.duration(seconds: scrubTime ?? currentTime))
                    Spacer()
                    Text(AfterwordFormatters.duration(seconds: duration))
                }
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }

            ViewThatFits(in: .horizontal) {
                HStack {
                    transportControls.fixedSize()
                    Spacer(minLength: 8)
                    speedButton.fixedSize()
                }
                VStack(spacing: 8) {
                    transportControls
                    speedButton
                }
            }
        }
        .disabled(store.capture.isRecording)
    }

    private var transportControls: some View {
        HStack(spacing: 8) {
            Button {
                seek(to: currentTime - 15)
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.title3)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Back 15 seconds")

            Button {
                Task { await store.playOrToggle(recording: recording) }
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.borderedProminent)
            .tint(libraryButtonFill)
            .buttonBorderShape(.circle)
            .accessibilityLabel(isPlaying ? "Pause" : "Play")

            Button {
                seek(to: currentTime + 15)
            } label: {
                Image(systemName: "goforward.15")
                    .font(.title3)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Forward 15 seconds")
        }
    }

    private var speedButton: some View {
        let label = playback.playbackRate.formatted(.number.precision(.fractionLength(1...2))) + "×"
        return Menu {
            ForEach(rates, id: \.self) { rate in
                Button {
                    playback.setPlaybackRate(rate)
                } label: {
                    let rateLabel = rate.formatted(.number.precision(.fractionLength(1...2))) + "×"
                    if abs(playback.playbackRate - rate) < 0.01 {
                        Label(rateLabel, systemImage: "checkmark")
                    } else {
                        Text(rateLabel)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(label)
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .foregroundStyle(libraryTint)
            .background(libraryTint.opacity(0.14), in: Capsule())
        }
        .accessibilityLabel("Playback speed")
        .accessibilityValue(label)
    }

    @ViewBuilder
    private var downloadControls: some View {
        Text(AfterwordFormatters.byteSize(recording.manifest.audioByteCount))
            .font(.subheadline)
            .foregroundStyle(.secondary)
        if store.downloadingAudioIDs.contains(recording.id) {
            HStack(spacing: 10) {
                ProgressView()
                Text("Downloading audio…").font(.subheadline)
            }
        } else {
            Button {
                Task { await store.ensureLocalAudioDownloaded(for: recording.id) }
            } label: {
                Label("Download from iCloud", systemImage: "arrow.down.circle")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .tint(libraryButtonFill)
            .buttonBorderShape(.capsule)
        }
    }

    private func seek(to seconds: TimeInterval) {
        guard !store.capture.isRecording, let audioURL = recording.audioURL else { return }
        let clampedTime = min(max(0, seconds), duration)
        if isLoaded {
            playback.seek(toSeconds: clampedTime)
        } else {
            playback.seek(
                toMilliseconds: Int((clampedTime * 1_000).rounded()),
                recordingID: recording.id,
                audioURL: audioURL,
                knownDurationMs: recording.manifest.durationMs,
                autoPlay: false
            )
        }
    }
}

private struct PhoneSettingsView: View {
    @ObservedObject var store: AfterwordStore
    @Environment(\.dismiss) private var dismiss

    @State private var showsLogs = false
    @State private var recentLogs: [String] = []
    @State private var isClearingCache = false

    private var watchStatus: String {
        guard store.watchTransfer?.isActivated == true else { return "Inactive" }
        return store.watchTransfer?.isCompanionReachable == true ? "Reachable" : "Currently unreachable"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("iCloud") {
                    LabeledContent("Sync Status", value: store.syncStatus.label)
                    PhoneSyncButton(store: store)
                }

                Section("Apple Watch") {
                    LabeledContent("Connection", value: watchStatus)
                }

                Section {
                    LabeledContent("Cached Audio", value: AfterwordFormatters.byteSize(store.cachedAudioBytes))
                    Picker("Cache Limit", selection: Binding(
                        get: { store.settings.iPhoneAudioCacheLimitMB },
                        set: { store.settings.iPhoneAudioCacheLimitMB = $0 }
                    )) {
                        Text("250 MB").tag(250)
                        Text("500 MB").tag(500)
                        Text("1 GB").tag(1_024)
                        Text("2 GB").tag(2_048)
                    }
                    Button("Remove Downloaded Audio", systemImage: "trash") {
                        isClearingCache = true
                        Task {
                            await store.clearEvictableAudioCache()
                            isClearingCache = false
                        }
                    }
                    .disabled(isClearingCache)
                } header: {
                    Text("Local Audio Cache")
                } footer: {
                    Text("Recordings that haven’t uploaded to iCloud stay on this iPhone. Changing the cache limit applies immediately.")
                }

                Section("Diagnostics") {
                    DisclosureGroup("Recent Logs", isExpanded: $showsLogs) {
                        if recentLogs.isEmpty {
                            Text("No recent logs").foregroundStyle(.secondary)
                        } else {
                            ForEach(recentLogs.indices, id: \.self) { index in
                                Text(recentLogs[index])
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .onChange(of: showsLogs) { _, expanded in
                        if expanded {
                            recentLogs = Array(store.log.recentLines().reversed())
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(libraryTint)
    }
}

private struct PhoneSyncButton: View {
    @ObservedObject var store: AfterwordStore
    var compact = false
    @State private var isSyncRequested = false

    private var syncing: Bool { isSyncRequested || store.syncStatus == .syncing }

    var body: some View {
        Button {
            isSyncRequested = true
            Task {
                await store.syncNow()
                isSyncRequested = false
            }
        } label: {
            if compact {
                Group {
                    if syncing {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.trianglehead.clockwise")
                    }
                }
                .accessibilityLabel(syncing ? "Syncing" : "Sync Now")
            } else if syncing {
                HStack {
                    Text("Syncing…")
                    Spacer()
                    ProgressView()
                }
            } else {
                Label("Sync Now", systemImage: "arrow.trianglehead.clockwise")
            }
        }
        .disabled(syncing)
    }
}

private struct PhoneNotice: View {
    let message: String
    let symbol: String
    let tint: Color
    let dismiss: () -> Void

    init(_ message: String, symbol: String, tint: Color, dismiss: @escaping () -> Void) {
        self.message = message
        self.symbol = symbol
        self.tint = tint
        self.dismiss = dismiss
    }

    var body: some View {
        HStack(spacing: 8) {
            Label(message, systemImage: symbol)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss message", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.borderless)
        .padding(.leading, 12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct PhoneTag: View {
    let title: String
    let symbol: String
    let tint: Color

    init(_ title: String, symbol: String, tint: Color = .secondary) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(title)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }
}

private extension View {
    func permanentDeletionAlert(recording: Binding<StoredRecording?>, store: AfterwordStore) -> some View {
        alert(
            "Delete Recording Permanently?",
            isPresented: Binding(
                get: { recording.wrappedValue != nil },
                set: { if !$0 { recording.wrappedValue = nil } }
            ),
            presenting: recording.wrappedValue
        ) { item in
            Button("Cancel", role: .cancel) {}
            Button("Delete Permanently", role: .destructive) {
                Task { await store.deletePermanently(id: item.id) }
            }
        } message: { item in
            Text("“\(AfterwordFormatters.displayTitle(for: item.manifest))” and its transcripts will be deleted from all devices.")
        }
    }
}
#endif
