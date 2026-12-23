#if os(iOS)
import AfterwordCore
import AfterwordKeyboardKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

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
    @Bindable var store: AfterwordStore
    @State private var showsTrash = false
    @State private var showsSettings = false
    @State private var showsKeyboardSetup = false
    @State private var showsAudioImporter = false
    @State private var showingPhotosPicker = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var isPreparingPhotoVideo = false
    @State private var photoImportError: String?
    @State private var pendingDeletion: StoredRecording?
    @State private var captureActionInProgress = false
    @State private var confirmsResumeSync = false
    @State private var libraryFilter = PhoneLibraryFilter()
    @State private var showsFilters = false
    /// The recordings opened on top of the list.
    @State private var path: [UUID] = []
    /// Why a dictation the keyboard handed over didn't start, until dismissed.
    @State private var handoffRefusal: String?

    private var recordings: [StoredRecording] {
        let base = showsTrash ? store.filteredTrashedRecordings : store.filteredLiveRecordings
        return base.filter { libraryFilter.matches($0.manifest) }
    }

    /// Month sections by recording date; simultaneous captures of one event fold into one row.
    private var sections: [LibraryMonthSection<StoredRecording>] {
        LibraryGrouping.byMonth(recordings) { $0.manifest }
    }

    @ViewBuilder
    private func recordingRow(_ recording: StoredRecording, paired: [StoredRecording]) -> some View {
        NavigationLink(value: recording.id) {
            PhoneRecordingRow(
                recording: recording,
                status: store.status(for: recording),
                isDownloading: store.downloadingAudioIDs.contains(recording.id),
                isQueued: store.transcription?.pendingManualRetries
                    .contains { $0.key.recordingId == recording.id } ?? false,
                preferredEngineID: store.resolvedDefaultEngineID,
                paired: paired
            )
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: !showsTrash) {
            if showsTrash {
                Button("Delete Permanently", systemImage: "trash.slash", role: .destructive) {
                    pendingDeletion = recording
                }
                Button("Restore", systemImage: "arrow.uturn.backward") {
                    Task { await store.restoreRecordings(ids: [recording.id]) }
                }
                .tint(libraryTint)
            } else {
                Button("Move to Trash", systemImage: "trash", role: .destructive) {
                    Task { await store.trashRecordings(ids: [recording.id]) }
                }
            }
        }
    }

    private var isImportingMedia: Bool {
        store.isImportingAudio || isPreparingPhotoVideo
    }

    private var showsFollowUp: Bool {
        store.capture.lastInterruptedRecordingID != nil && !store.capture.isRecording
    }

    /// The keyboard opened Afterword for a dictation, which is being recorded now.
    private var isRecordingHandoff: Bool {
        store.keyboardHandoffRequested && store.dictationSession?.state == .recording
    }

    var body: some View {
        let sections = self.sections
        NavigationStack(path: $path) {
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

                if store.bannerMessage != nil || photoImportError != nil
                    || store.capture.lastError != nil || showsFollowUp || isRecordingHandoff || handoffRefusal != nil
                    || store.transcription?.lastEnhancementFallback != nil
                    || store.syncStatus == .pausedAfterUserPurge {
                    Section {
                        notices
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }

                if libraryFilter.isActive {
                    Section {
                        Button {
                            showsFilters = true
                        } label: {
                            Label(libraryFilter.summary, systemImage: "line.3.horizontal.decrease.circle.fill")
                                .font(.subheadline)
                        }
                        .listRowBackground(Color.clear)
                    }
                }

                if sections.isEmpty {
                    Section {
                        emptyState
                            .listRowBackground(Color.clear)
                    }
                }
                ForEach(sections) { section in
                    Section {
                        ForEach(section.rows) { row in
                            recordingRow(row.primary, paired: row.paired)
                        }
                    } header: {
                        Text(section.monthStart.formatted(.dateTime.month(.wide).year()))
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
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button("Audio or Video from Files", systemImage: "folder") {
                            showsAudioImporter = true
                        }
                        Button("Video from Photos", systemImage: "photo.on.rectangle") {
                            showingPhotosPicker = true
                        }
                    } label: {
                        Group {
                            if isImportingMedia {
                                ProgressView()
                            } else {
                                Image(systemName: "square.and.arrow.down")
                            }
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    }
                    .disabled(isImportingMedia)
                    .accessibilityLabel("Import Audio or Video")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Filter", systemImage: libraryFilter.isActive
                           ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") {
                        showsFilters = true
                    }
                    PhoneSyncButton(store: store, compact: true)
                    Button("Settings", systemImage: "gearshape") { showsSettings = true }
                }
            }
            .fileImporter(
                isPresented: $showsAudioImporter,
                allowedContentTypes: [.audio, .movie, .audiovisualContent],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    Task {
                        var imported: UUID?
                        for url in urls {
                            imported = await store.importAudioFile(from: url) ?? imported
                        }
                        if let imported { showInLibrary(imported) }
                    }
                case .failure(let error):
                    store.log.error("iPhone media file importer failed: \(error)")
                }
            }
            .photosPicker(isPresented: $showingPhotosPicker, selection: $selectedPhotoItem, matching: .videos)
            .onChange(of: selectedPhotoItem) { _, item in
                guard let item, !isImportingMedia else { return }
                isPreparingPhotoVideo = true
                photoImportError = nil
                Task { await importPhotoVideo(item) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PhoneRecordDock(store: store, isBusy: captureActionInProgress || store.capture.isTransitioning) {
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
            .sheet(isPresented: $showsFilters) {
                PhoneFilterSheet(filter: $libraryFilter, counts: store.libraryCounts)
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showsSettings, onDismiss: {
                // Keyboard setup asked for while Settings was open shows once it's gone.
                if store.keyboardSetupRequested { showsKeyboardSetup = true }
            }) {
                PhoneSettingsView(store: store)
            }
            .sheet(isPresented: $showsKeyboardSetup, onDismiss: { store.keyboardSetupRequested = false }) {
                NavigationStack {
                    iPhoneKeyboardSettingsView(store: store)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showsKeyboardSetup = false }
                            }
                        }
                }
            }
            .onChange(of: store.dictationSession?.state, initial: true) { old, state in
                guard store.keyboardHandoffRequested else { return }
                if state == .failed {
                    handoffRefusal = store.dictationSession?.lastMessage
                    store.keyboardHandoffRequested = false
                } else if state == .recording {
                    handoffRefusal = nil
                } else if old == .transcribing {
                    store.keyboardHandoffRequested = false
                }
            }
            .onChange(of: store.keyboardSetupRequested, initial: true) { _, requested in
                guard requested, !showsKeyboardSetup else { return }
                // Only one sheet shows at a time: Settings steps aside for keyboard setup.
                if showsSettings {
                    showsSettings = false
                } else {
                    showsKeyboardSetup = true
                }
            }
            .confirmationDialog("Resume iCloud Sync?", isPresented: $confirmsResumeSync, titleVisibility: .visible) {
                Button("Resume and Re-upload Library") {
                    Task { await store.resumeCloudSyncAfterUserPurge() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Afterword will recreate its iCloud storage and upload this iPhone's recordings and transcripts again.")
            }
            .permanentDeletionAlert(recording: $pendingDeletion, store: store)
        }
        .tint(libraryTint)
        // Smart context autocorrect's typing model downloads by itself on Wi-Fi (the keyboard
        // never downloads anything); checked at launch and each time Afterword comes forward.
        .task { TypingModelDownload.shared.startAutomaticallyIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            TypingModelDownload.shared.startAutomaticallyIfNeeded()
        }
    }

    private func importPhotoVideo(_ item: PhotosPickerItem) async {
        defer {
            isPreparingPhotoVideo = false
            selectedPhotoItem = nil
        }

        do {
            guard let video = try await item.loadTransferable(type: ImportedVideoTransfer.self) else {
                photoImportError = "Photos couldn’t provide this video. Try selecting it again."
                return
            }
            defer { try? FileManager.default.removeItem(at: video.url.deletingLastPathComponent()) }

            if let imported = await store.importAudioFile(from: video.url) {
                showInLibrary(imported)
            }
        } catch {
            store.log.error("Photos video import failed: \(error)")
            photoImportError = "Couldn’t open the selected video. \(error.localizedDescription)"
        }
    }

    /// Opens a recording just imported: it is listed under the date it was made, which can be far down.
    private func showInLibrary(_ id: UUID) {
        showsTrash = false
        if path.isEmpty { path = [id] }
    }

    private var notices: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isRecordingHandoff {
                Label("Recording your dictation. Go back to the keyboard and tap Stop when you’re done.", systemImage: "mic.fill")
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(recordTint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
            }
            if let refusal = handoffRefusal {
                PhoneNotice("Dictation didn’t start: \(refusal)", symbol: "mic.slash", tint: .orange) { handoffRefusal = nil }
            }
            if let message = store.bannerMessage {
                PhoneNotice(message, symbol: "info.circle", tint: libraryTint) { store.dismissBanner() }
            }
            if let photoImportError {
                PhoneNotice(photoImportError, symbol: "exclamationmark.circle", tint: .orange) {
                    self.photoImportError = nil
                }
            }
            // Dismissing clears the error on the service, so the same error shows again if it recurs.
            if let error = store.capture.lastError {
                PhoneNotice(error, symbol: "exclamationmark.circle", tint: .orange) { store.capture.clearLastError() }
            }
            if let notice = store.transcription?.lastEnhancementFallback {
                PhoneNotice(notice.message, symbol: "waveform.badge.exclamationmark", tint: .orange) {
                    store.transcription?.clearEnhancementFallbackNotice()
                }
            }
            if store.syncStatus == .pausedAfterUserPurge {
                VStack(alignment: .leading, spacing: 8) {
                    Label("iCloud sync is paused", systemImage: "icloud.slash")
                        .font(.subheadline.weight(.semibold))
                    Text("Afterword's iCloud data was deleted, so sync is paused to protect the recordings on this iPhone.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Resume iCloud Sync…") {
                        confirmsResumeSync = true
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
            }
            if showsFollowUp {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Label("Recording interrupted", systemImage: "pause.circle")
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 8)
                        Button {
                            store.capture.dismissInterruptionBanner()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.footnote.weight(.semibold))
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Dismiss")
                        .padding(.vertical, -12)
                    }
                    Button("Start Follow-up") {
                        performCaptureAction { await store.startFollowUpAfterInterruption() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(captureActionInProgress || store.capture.isTransitioning)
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
        } else if libraryFilter.isActive, !(showsTrash ? store.trashedRecordings : store.liveRecordings).isEmpty {
            ContentUnavailableView {
                Label("Nothing matches this filter", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text(libraryFilter.summary)
            } actions: {
                Button("Clear Filter") { libraryFilter = PhoneLibraryFilter() }
            }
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
    let isQueued: Bool
    let preferredEngineID: String
    var paired: [StoredRecording] = []

    private var manifest: RecordingManifest { recording.manifest }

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
                HStack(spacing: 4) {
                    Text(AfterwordFormatters.displayTitle(for: manifest))
                        .font(.headline)
                        .foregroundStyle(.primary)
                    if manifest.isMarkedForTesting {
                        Image(systemName: "flask.fill")
                            .font(.caption)
                            .foregroundStyle(.teal)
                            .accessibilityLabel("Use for testing")
                    }
                }
                if manifest.origin != nil || !paired.isEmpty || !(manifest.tags ?? []).isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        if manifest.origin != nil {
                            Text(LibraryOriginDescription.line(for: manifest))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if !paired.isEmpty || !(manifest.tags ?? []).isEmpty {
                            HStack(spacing: 6) {
                                if !paired.isEmpty {
                                    PhoneTag("Paired", symbol: "rectangle.on.rectangle", tint: libraryTint)
                                }
                                ForEach(manifest.tags ?? [], id: \.self) { tag in
                                    Text("#\(tag)")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .lineLimit(1)
                        }
                    }
                }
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
                let preview = recording.preferredTranscript(preferredEngineID: preferredEngineID)?.excerpt(220) ?? ""
                if status == .transcribing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Transcribing…")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(libraryTint)
                } else if isQueued && !manifest.isTrashed {
                    PhoneTag("Queued", symbol: "clock.arrow.circlepath", tint: libraryTint)
                } else if !preview.isEmpty {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if !isDownloading && !manifest.isTrashed {
                    PhoneTag(
                        status == .waitingForMac ? "Not transcribed" : status.label,
                        symbol: status == .transcriptionFailed || status == .missingLanguageModel
                            ? "exclamationmark.triangle"
                            : "text.bubble",
                        tint: status == .transcriptionFailed || status == .missingLanguageModel ? .orange : .secondary
                    )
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
        } else if !recording.hasLocalAudio {
            PhoneTag("In iCloud", symbol: "icloud", tint: .indigo)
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
    let store: AfterwordStore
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
            RecordingClock(capture: store.capture) { elapsed in
                Text(elapsed)
                    .font(.title2.monospacedDigit().weight(.semibold))
                    .accessibilityLabel("Recording elapsed")
                    .accessibilityValue(elapsed)
            }
        }
    }

    private var meter: some View {
        let profile: [Double] = [0.25, 0.5, 0.35, 0.72, 0.52, 1, 0.65, 0.82, 0.44, 0.7, 0.36, 0.5, 0.25]
        return RecordingLevel(capture: store.capture) { level in
            HStack(spacing: 3) {
                ForEach(profile.indices, id: \.self) { index in
                    Capsule()
                        .fill(recordTint.opacity(0.42 + profile[index] * 0.50))
                        .frame(width: 3, height: 3 + Double(level) * profile[index] * 25)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: level)
        }
        .frame(minWidth: 75, maxWidth: .infinity, minHeight: 30)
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
    let store: AfterwordStore
    let id: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var selectedEngine: String?
    @State private var showsRename = false
    @State private var titleDraft = ""
    @State private var pendingDeletion: StoredRecording?
    @State private var copyFeedbackID: UUID?
    @State private var transcriptExportError: String?
    @State private var speakerToRename: PhoneSpeakerRenameTarget?
    @State private var speakerNameDraft = ""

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
        .onChange(of: recording == nil) { _, isGone in
            // Permanently deleted (here or on another device): leave the screen instead of showing a blank one.
            if isGone { dismiss() }
        }
        .alert("Rename Recording", isPresented: $showsRename) {
            TextField("Title", text: $titleDraft)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                Task { await store.renameRecording(id: id, title: titleDraft) }
            }
        }
        .alert("Rename Speaker", isPresented: Binding(
            get: { speakerToRename != nil },
            set: { if !$0 { speakerToRename = nil } }
        ), presenting: speakerToRename) { target in
            TextField("Speaker Name", text: $speakerNameDraft)
            Button("Save") { renameSpeaker(target, to: speakerNameDraft) }
                .disabled(speakerNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Reset to Default") { renameSpeaker(target, to: nil) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Couldn’t Export Transcript", isPresented: Binding(
            get: { transcriptExportError != nil },
            set: { if !$0 { transcriptExportError = nil } }
        ), presenting: transcriptExportError) { _ in
            Button("OK", role: .cancel) {}
        } message: { error in
            Text(error)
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
            VStack(alignment: .leading, spacing: 24) {
                if let message = store.bannerMessage {
                    PhoneNotice(message, symbol: "info.circle", tint: libraryTint) { store.dismissBanner() }
                }
                header(recording)
                pairedCaptures(recording)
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

    /// The other device's capture of the same event (folded into one row in the list) stays one tap away.
    @ViewBuilder
    private func pairedCaptures(_ recording: StoredRecording) -> some View {
        let paired = LibraryGrouping.pairedCaptures(of: recording.manifest, in: store.liveRecordings) { $0.manifest }
        if !paired.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("Also captured on", systemImage: "rectangle.on.rectangle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(paired) { other in
                    NavigationLink(value: other.id) {
                        HStack {
                            Text(other.manifest.captureDevice == .unknown
                                 ? LibraryOriginDescription.line(for: other.manifest)
                                 : other.manifest.captureDevice.displayName)
                            Spacer()
                            Text(AfterwordFormatters.duration(milliseconds: other.manifest.durationMs))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(12)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open the paired capture from \(other.manifest.captureDevice.displayName)")
                }
            }
        }
    }

    private func header(_ recording: StoredRecording) -> some View {
        let manifest = recording.manifest
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                Text(AfterwordFormatters.displayTitle(for: manifest))
                    .font(.largeTitle.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if !manifest.isTrashed {
                    Button("Rename", systemImage: "pencil") { beginRename(recording) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.circle)
                        .controlSize(.large)
                }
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

    private static let localeOptions: [(id: String?, label: String)] = [
        (nil, "Default Language"),
        // Explicit auto-detection, distinct from the Default language setting (not offered for Apple Speech).
        (TranscriptionCoordinator.automaticLocaleIdentifier, "Automatic (detect)"),
        ("en_US", "English (en_US)"),
        ("es_ES", "Spanish (es_ES)"),
        ("fr_FR", "French (fr_FR)"),
        ("de_DE", "German (de_DE)"),
        ("ja_JP", "Japanese (ja_JP)"),
    ]

    private var activeAttempt: TranscriptionAttempt? {
        guard let attempt = store.transcription?.activeAttempt, attempt.key.recordingId == id else {
            return nil
        }
        return attempt
    }

    private var isIdentifyingSpeakers: Bool {
        store.transcription?.activeDiarizationRecordingID == id
    }

    private var stageDescription: String {
        if let stage = store.transcription?.activeStageDescription { return stage }
        if isIdentifyingSpeakers { return "Identifying speakers…" }
        return "Transcribing…"
    }

    /// Locale used to check engine support for a menu option; "Automatic (detect)" passes as unrestricted.
    private static func filterLocale(_ id: String?) -> Locale? {
        guard let id, id != TranscriptionCoordinator.automaticLocaleIdentifier else { return nil }
        return Locale(identifier: id)
    }

    /// Queues a manual transcription and shows that engine's transcript once it exists.
    private func requestTranscription(recordingID: UUID, engineID: String, localeIdentifier: String? = nil) async {
        selectedEngine = engineID
        await store.requestRetranscription(recordingID: recordingID, engineID: engineID, localeIdentifier: localeIdentifier)
    }

    /// A failure only matters while there's no newer transcript from that engine.
    private func currentFailure(for recording: StoredRecording) -> TranscriptionFailureRecord? {
        (store.transcription?.failures ?? []).first { failure in
            guard failure.key.recordingId == recording.id else { return false }
            guard let transcript = recording.transcriptsByEngine[failure.key.engineId] else { return true }
            return transcript.completedAt < failure.failedAt
        }
    }

    private var appleSpeechSupported: Bool {
        store.transcription?.isAppleSpeechSupportedOnDevice == true
    }

    @ViewBuilder
    private func transcriptSection(_ recording: StoredRecording) -> some View {
        let engineIDs = recording.transcriptsByEngine.keys.sorted()
        let engineID = selectedEngine.flatMap { recording.transcriptsByEngine[$0] == nil ? nil : $0 }
            ?? recording.preferredTranscript(preferredEngineID: store.resolvedDefaultEngineID)?.engine
        let failure = currentFailure(for: recording)
        let queuedRetries = (store.transcription?.pendingManualRetries ?? []).filter {
            $0.key.recordingId == recording.id && $0.key != activeAttempt?.key
        }
        let isBusy = store.capture.isRecording || activeAttempt != nil || isIdentifyingSpeakers
            || store.downloadingAudioIDs.contains(recording.id)

        VStack(alignment: .leading, spacing: 12) {
            let transcript = engineID.flatMap { recording.transcriptsByEngine[$0] }
            ViewThatFits(in: .horizontal) {
                HStack {
                    transcriptHeading.fixedSize()
                    Spacer(minLength: 8)
                    transcriptHeaderActions(transcript, recording: recording).fixedSize()
                }

                VStack(alignment: .leading, spacing: 4) {
                    transcriptHeading
                    transcriptHeaderActions(transcript, recording: recording)
                }
            }

            if activeAttempt != nil || isIdentifyingSpeakers {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        if store.transcription?.activeStageProgress == nil {
                            ProgressView()
                        }
                        Text(stageDescription)
                            .font(.subheadline.weight(.medium))
                    }
                    if let progress = store.transcription?.activeStageProgress {
                        HStack(spacing: 8) {
                            ProgressView(value: progress)
                                .accessibilityLabel(stageDescription)
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("Running locally on this iPhone")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(libraryTint.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
            } else if let failure {
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        "\(AfterwordFormatters.engineDisplayName(for: failure.key.engineId)) failed",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                    Text(failure.message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !recording.manifest.isTrashed {
                        Button("Retry Transcription") {
                            Task {
                                await requestTranscription(
                                    recordingID: recording.id,
                                    engineID: failure.key.engineId,
                                    localeIdentifier: failure.localeIdentifier
                                )
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(isBusy)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
            }

            if !queuedRetries.isEmpty && activeAttempt == nil {
                Label(
                    "Queued: " + queuedRetries
                        .map { AfterwordFormatters.engineDisplayName(for: $0.key.engineId) }
                        .joined(separator: ", "),
                    systemImage: "clock.arrow.circlepath"
                )
                .font(.footnote.weight(.medium))
                .foregroundStyle(libraryTint)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(libraryTint.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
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
                    PhoneTranscriptText(store: store, recording: recording, transcript: transcript) { speaker, name in
                        speakerNameDraft = name
                        speakerToRename = PhoneSpeakerRenameTarget(engineID: transcript.engine, rawSpeaker: speaker)
                    }
                }
            } else if activeAttempt == nil {
                VStack(alignment: .leading, spacing: 12) {
                    Label(
                        recording.manifest.isTrashed ? "Restore to transcribe" : "No transcript yet",
                        systemImage: "text.bubble"
                    )
                    .font(.headline)

                    if !recording.manifest.isTrashed {
                        Text("Transcribe locally on this iPhone using built-in Parakeet, Whisper, or Apple Speech, or let your Mac hub sync one automatically.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                transcribeNowButton(recording)
                                transcribeMenu(recording, compact: false)
                            }
                            VStack(alignment: .leading, spacing: 10) {
                                transcribeNowButton(recording)
                                transcribeMenu(recording, compact: false)
                            }
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private var transcriptHeading: some View {
        Text("Transcript")
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func transcriptHeaderActions(_ transcript: Transcript?, recording: StoredRecording) -> some View {
        if let transcript {
            transcriptActions(transcript, recording: recording)
        } else if !recording.manifest.isTrashed {
            transcribeMenu(recording, compact: true)
        }
    }

    private func transcribeMenu(
        _ recording: StoredRecording,
        compact: Bool,
        selectedTranscript: Transcript? = nil
    ) -> some View {
        let parakeetVariant = store.settings.effectiveParakeetModelVariant
        let whisperVariant = store.settings.effectiveWhisperModelVariant
        let parakeetName = ParakeetModelCatalog.shortName(for: parakeetVariant)
        let whisperName = WhisperModelCatalog.shortName(for: whisperVariant)
        let parakeetLocales = Self.localeOptions.filter {
            ParakeetModelCatalog.supportsLocale(Self.filterLocale($0.id), for: parakeetVariant)
        }
        let whisperLocales = Self.localeOptions.filter {
            WhisperModelCatalog.supportsLocale(Self.filterLocale($0.id), for: whisperVariant)
        }
        let appleSpeechLocales = Self.localeOptions.filter { $0.id != TranscriptionCoordinator.automaticLocaleIdentifier }
        return Menu {
            Button {
                Task {
                    await requestTranscription(
                        recordingID: recording.id,
                        engineID: ParakeetModelCatalog.engineID
                    )
                }
            } label: {
                Label("Parakeet · \(parakeetName)", systemImage: "bolt.horizontal.circle")
            }

            Button {
                Task {
                    await requestTranscription(
                        recordingID: recording.id,
                        engineID: WhisperModelCatalog.engineID
                    )
                }
            } label: {
                Label("Whisper · \(whisperName)", systemImage: "waveform.badge.mic")
            }

            if appleSpeechSupported {
                Button {
                    Task {
                        await requestTranscription(
                            recordingID: recording.id,
                            engineID: AfterwordFormatters.appleSpeechEngineID
                        )
                    }
                } label: {
                    Label("Apple Speech", systemImage: "apple.logo")
                }
            }

            Divider()

            Button {
                Task {
                    await store.requestRetranscription(
                        recordingID: recording.id,
                        engineID: store.resolvedDefaultEngineID,
                        denoiseOverride: true
                    )
                }
            } label: {
                Label("Transcribe Again, Cleaning Noise First", systemImage: "waveform.badge.minus")
            }

            Divider()

            Menu("Parakeet Language Hint…", systemImage: "globe") {
                ForEach(parakeetLocales, id: \.label) { option in
                    Button(option.label) {
                        Task {
                            await requestTranscription(
                                recordingID: recording.id,
                                engineID: ParakeetModelCatalog.engineID,
                                localeIdentifier: option.id
                            )
                        }
                    }
                }
            }

            Menu("Whisper Language…", systemImage: "globe") {
                ForEach(whisperLocales, id: \.label) { option in
                    Button(option.label) {
                        Task {
                            await requestTranscription(
                                recordingID: recording.id,
                                engineID: WhisperModelCatalog.engineID,
                                localeIdentifier: option.id
                            )
                        }
                    }
                }
            }

            if appleSpeechSupported {
                Menu("Apple Speech Language…", systemImage: "globe") {
                    ForEach(appleSpeechLocales, id: \.label) { option in
                        Button(option.label) {
                            Task {
                                await requestTranscription(
                                    recordingID: recording.id,
                                    engineID: AfterwordFormatters.appleSpeechEngineID,
                                    localeIdentifier: option.id
                                )
                            }
                        }
                    }
                }
            }

            if let selectedTranscript {
                Divider()

                Button("Identify Speakers", systemImage: "person.2") {
                    Task {
                        await store.identifySpeakers(recordingID: recording.id, engineID: selectedTranscript.engine)
                    }
                }
                .disabled(
                    selectedTranscript.segments.isEmpty
                    || store.transcription?.activeDiarizationRecordingID != nil
                    || store.transcription?.activeAttempt != nil
                )
            }
        } label: {
            if compact {
                Label(
                    recording.transcriptsByEngine.isEmpty ? "Transcribe" : "Re-transcribe",
                    systemImage: "waveform.badge.magnifyingglass"
                )
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 10)
                .frame(minHeight: 36)
                .background(libraryTint.opacity(0.12), in: Capsule())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            } else {
                Text("Engine")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(libraryTint.opacity(0.14), in: Capsule())
            }
        }
        .disabled(recording.manifest.isTrashed || activeAttempt != nil || isIdentifyingSpeakers || store.capture.isRecording)
    }

    private func transcriptActions(_ transcript: Transcript, recording: StoredRecording) -> some View {
        let title = AfterwordFormatters.displayTitle(for: recording.manifest)
        let subject = Text(title)
        let date = recording.manifest.createdAt
        let device = recording.manifest.sourceDevice.displayName
        let engine = AfterwordFormatters.engineDisplayName(for: transcript.engine)
        let markdown: @Sendable () -> String = {
            transcript.markdownText(title: title, createdAt: date, deviceName: device, engineDisplayName: engine)
        }
        let json: @Sendable () throws -> String = {
            try transcript.exportedJSON(title: title, createdAt: date, deviceName: device, engineDisplayName: engine)
        }
        let plainFile = ExportedTranscriptFile(title: title, fileExtension: "txt") { transcript.plainText }
        let timestampedFile = ExportedTranscriptFile(title: "\(title) (Timestamped)", fileExtension: "txt") { transcript.timestampedText }
        let srtFile = ExportedTranscriptFile(title: title, fileExtension: "srt") { transcript.srtText }
        let vttFile = ExportedTranscriptFile(title: title, fileExtension: "vtt") { transcript.vttText }
        let markdownFile = ExportedTranscriptFile(title: title, fileExtension: "md", content: markdown)
        let jsonFile = ExportedTranscriptFile(title: title, fileExtension: "json", content: json)

        return HStack(spacing: 4) {
            if !recording.manifest.isTrashed {
                transcribeMenu(recording, compact: true, selectedTranscript: transcript)
            }

            Menu {
                Button("Copy Plain Text", systemImage: "doc.on.doc") { copy(transcript.plainText) }
                Button("Copy Timestamped", systemImage: "clock") { copy(transcript.timestampedText) }
                Button("Copy SRT Subtitles", systemImage: "captions.bubble") { copy(transcript.srtText) }
                Button("Copy WebVTT Subtitles", systemImage: "text.bubble") { copy(transcript.vttText) }
                Button("Copy Markdown (.md)", systemImage: "doc.text") { copy(markdown()) }
                Button("Copy JSON (.json)", systemImage: "curlybraces") {
                    do {
                        copy(try json())
                    } catch {
                        transcriptExportError = error.localizedDescription
                    }
                }
            } label: {
                Label(
                    copyFeedbackID == nil ? "Copy transcript" : "Copied",
                    systemImage: copyFeedbackID == nil ? "doc.on.doc" : "checkmark"
                )
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }

            Menu {
                ShareLink(item: plainFile, subject: subject, preview: SharePreview(plainFile.filename)) {
                    Label("Share Plain Text (.txt)", systemImage: "doc.text")
                }
                ShareLink(item: timestampedFile, subject: subject, preview: SharePreview(timestampedFile.filename)) {
                    Label("Share Timestamped (.txt)", systemImage: "clock")
                }
                ShareLink(item: srtFile, subject: subject, preview: SharePreview(srtFile.filename)) {
                    Label("Share SRT Subtitles (.srt)", systemImage: "captions.bubble")
                }
                ShareLink(item: vttFile, subject: subject, preview: SharePreview(vttFile.filename)) {
                    Label("Share WebVTT Subtitles (.vtt)", systemImage: "text.bubble")
                }
                ShareLink(item: markdownFile, subject: subject, preview: SharePreview(markdownFile.filename)) {
                    Label("Share Markdown (.md)", systemImage: "doc.text")
                }
                ShareLink(item: jsonFile, subject: subject, preview: SharePreview(jsonFile.filename)) {
                    Label("Share JSON (.json)", systemImage: "curlybraces")
                }
            } label: {
                Label("Share transcript", systemImage: "square.and.arrow.up")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
    }

    private func renameSpeaker(_ target: PhoneSpeakerRenameTarget, to name: String?) {
        Task {
            await store.renameSpeaker(recordingID: id, engineID: target.engineID, rawSpeaker: target.rawSpeaker, newName: name)
        }
    }

    @ViewBuilder
    private func recordingActions(_ recording: StoredRecording) -> some View {
        if !recording.manifest.isTrashed {
            Button("Rename", systemImage: "pencil") { beginRename(recording) }
        }
        if recording.hasLocalAudio, let audioURL = recording.audioURL {
            let title = AfterwordFormatters.displayTitle(for: recording.manifest)
            let audioFile = ExportedAudioFile(title: title, sourceURL: audioURL)
            ShareLink(item: audioFile, subject: Text(title), preview: SharePreview(audioFile.filename)) {
                Label("Share Audio", systemImage: "square.and.arrow.up")
            }
        } else if !recording.manifest.isTrashed && !store.downloadingAudioIDs.contains(recording.id) {
            Button("Download Audio", systemImage: "arrow.down.circle") {
                Task { await store.ensureLocalAudioDownloaded(for: recording.id) }
            }
        }
        if recording.manifest.isTrashed {
            Button("Restore", systemImage: "arrow.uturn.backward") {
                Task { await store.restoreRecordings(ids: [id]) }
            }
            Button("Delete Permanently", systemImage: "trash.slash", role: .destructive) {
                pendingDeletion = recording
            }
        } else {
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                Task { await store.trashRecordings(ids: [id]) }
            }
        }
    }

    private func beginRename(_ recording: StoredRecording) {
        // Start from the real title (empty for an untitled recording), not the generated "iPhone · date" label.
        titleDraft = recording.manifest.title ?? ""
        showsRename = true
    }

    private func transcribeNowButton(_ recording: StoredRecording) -> some View {
        Button {
            let engine = store.resolvedDefaultEngineID
            Task {
                await requestTranscription(recordingID: recording.id, engineID: engine)
            }
        } label: {
            Label("Transcribe Now", systemImage: "waveform.badge.mic")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .tint(libraryButtonFill)
        .buttonBorderShape(.capsule)
        .disabled(store.capture.isRecording)
    }

    private func copy(_ text: String) {
        store.copyToClipboard(text)
        copyFeedbackID = UUID()
    }
}

/// The transcript's speakers and segments, with the one being played highlighted. A view of its own, so moving the
/// highlight doesn't rebuild the recording's whole page.
private struct PhoneTranscriptText: View {
    let store: AfterwordStore
    let recording: StoredRecording
    let transcript: Transcript
    let renameSpeaker: (_ speaker: String, _ name: String) -> Void

    /// The segment being played.
    @State private var activeIndex: Int?

    var body: some View {
        let speakers = transcript.orderedSpeakers
        let ordinals = Dictionary(uniqueKeysWithValues: speakers.enumerated().map { ($0.element, $0.offset) })
        VStack(alignment: .leading, spacing: 12) {
            if !speakers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(speakers, id: \.self) { speakerPill($0, ordinal: ordinals[$0] ?? 0) }
                    }
                }
                .accessibilityLabel("Speakers")
            }
            // Lazy so long transcripts only build the rows on screen.
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(transcript.segments) { segment in
                    let rawSpeaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let speaker = rawSpeaker.flatMap { raw in ordinals[raw].map { speakerPill(raw, ordinal: $0) } }
                    segmentRow(segment, isActive: activeIndex == segment.index, speaker: speaker)
                }
            }
        }
        .background {
            ActiveSegmentTracker(
                playback: store.playback, transcript: transcript, recordingID: recording.id, activeIndex: $activeIndex
            )
        }
    }

    private func speakerPill(_ speaker: String, ordinal: Int) -> PhoneSpeakerPill {
        let name = transcript.displaySpeakerName(for: speaker)
        return PhoneSpeakerPill(name: name, color: AfterwordFormatters.speakerColor(forOrdinal: ordinal)) {
            renameSpeaker(speaker, name)
        }
    }

    private func segmentRow(
        _ segment: TranscriptSegment,
        isActive: Bool,
        speaker: PhoneSpeakerPill?
    ) -> some View {
        let play: () -> Void = {
            Task { await store.playOrToggle(recording: recording, seekToMilliseconds: segment.startMs) }
        }

        return VStack(alignment: .leading, spacing: 4) {
            if let speaker {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        segmentTimestampButton(segment, isActive: isActive, play: play)
                        speaker.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        segmentTimestampButton(segment, isActive: isActive, play: play)
                        speaker
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
            }

            Button(action: play) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    if speaker == nil {
                        segmentTimestamp(segment, isActive: isActive)
                    }
                    Text(segment.text)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 12)
                .padding(.top, speaker == nil ? 12 : 0)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isActive ? [.isSelected] : [])
            .accessibilityHint("Plays from \(segment.formattedStartTimestamp)")
        }
        .background {
            RoundedRectangle(cornerRadius: 14)
                .fill(isActive ? libraryTint.opacity(0.12) : Color(uiColor: .secondarySystemGroupedBackground))
        }
    }

    private func segmentTimestampButton(_ segment: TranscriptSegment, isActive: Bool, play: @escaping () -> Void) -> some View {
        Button(action: play) {
            segmentTimestamp(segment, isActive: isActive)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play from \(segment.formattedStartTimestamp)")
    }

    private func segmentTimestamp(_ segment: TranscriptSegment, isActive: Bool) -> some View {
        Text(segment.formattedStartTimestamp)
            .font(.footnote.monospacedDigit().weight(isActive ? .bold : .medium))
            .foregroundStyle(libraryTint)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(libraryTint.opacity(isActive ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct PhoneSpeakerRenameTarget {
    let engineID: String
    let rawSpeaker: String
}

private struct PhoneSpeakerPill: View {
    let name: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(name)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(color.opacity(0.16), in: Capsule())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Rename speaker \(name)")
    }
}

private struct PhoneAudioPlayer: View {
    let store: AfterwordStore
    let recording: StoredRecording

    @State private var playbackError: String?

    private var playback: AudioPlaybackService { store.playback }
    private var isLoaded: Bool { playback.loadedRecordingID == recording.id }
    private var isPlaying: Bool { isLoaded && playback.isPlaying }
    private var currentTime: TimeInterval { isLoaded ? playback.currentTimeSeconds : 0 }
    private var duration: TimeInterval { isLoaded ? playback.durationSeconds : recording.manifest.durationSeconds }

    private let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(recording.hasLocalAudio ? "Audio" : "Audio in iCloud",
                      systemImage: recording.hasLocalAudio ? "waveform" : "icloud")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if recording.hasLocalAudio, let audioURL = recording.audioURL {
                    let title = AfterwordFormatters.displayTitle(for: recording.manifest)
                    let audioFile = ExportedAudioFile(title: title, sourceURL: audioURL)
                    ShareLink(item: audioFile, subject: Text(title), preview: SharePreview(audioFile.filename)) {
                        Label("Share audio", systemImage: "square.and.arrow.up")
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                }
            }

            if recording.hasLocalAudio {
                controls
            } else {
                downloadControls
            }

            if let playbackError {
                PhoneNotice(playbackError, symbol: "exclamationmark.circle", tint: .orange) {
                    // Clear it on the service too, so the same error shows again if it recurs.
                    playback.clearLastError()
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
            PhoneScrubber(playback: playback, isLoaded: isLoaded, duration: duration, seek: seek)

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

/// The position moves ten times a second while playing, so what shows it is a view of its own.
private struct PhoneScrubber: View {
    let playback: AudioPlaybackService
    let isLoaded: Bool
    let duration: TimeInterval
    let seek: (TimeInterval) -> Void

    @State private var scrubTime: TimeInterval?

    private var currentTime: TimeInterval { isLoaded ? playback.currentTimeSeconds : 0 }

    var body: some View {
        VStack(spacing: 3) {
            Slider(
                value: Binding(
                    get: { min(max(0, scrubTime ?? currentTime), duration) },
                    set: { value in
                        if scrubTime == nil {
                            seek(value)
                        } else {
                            scrubTime = value
                        }
                    }
                ),
                in: 0...max(duration, 0.001),
                onEditingChanged: { editing in
                    if editing {
                        scrubTime = min(currentTime, duration)
                    } else if let value = scrubTime {
                        scrubTime = nil
                        seek(value)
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
    }
}

private struct ImportedVideoTransfer: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(received.file.lastPathComponent)
            do {
                try FileManager.default.copyItem(at: received.file, to: url)
                return Self(url: url)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
    }
}

private struct ExportedTranscriptFile: Transferable {
    let title: String
    let fileExtension: String
    let content: @Sendable () throws -> String

    var filename: String {
        AfterwordFormatters.sanitizedExportFilename(from: title, ext: fileExtension)
    }

    /// Exports are offered as plain text so the share sheet shows text-capable destinations (Notes, Mail,
    /// Files) instead of treating the transcript as opaque binary data.
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { file in
            let exportsRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("AfterwordExports", isDirectory: true)
            sweepStaleExports(in: exportsRoot)
            let exportDir = exportsRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let content = try file.content()
            try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            let url = exportDir.appendingPathComponent(file.filename)
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                try? FileManager.default.removeItem(at: exportDir)
                throw error
            }
            return SentTransferredFile(url)
        }
    }

    /// Exported copies are only needed while a share is in progress; drop ones older than an hour.
    fileprivate static func sweepStaleExports(in root: URL) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-3_600)
        let entries = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified < cutoff {
                try? fm.removeItem(at: entry)
            }
        }
    }
}

private struct ExportedAudioFile: Transferable {
    let title: String
    let sourceURL: URL

    var filename: String {
        let ext = sourceURL.pathExtension.isEmpty ? "aac" : sourceURL.pathExtension
        return AfterwordFormatters.sanitizedExportFilename(from: title, ext: ext)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .audio) { file in
            let exportsRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("AfterwordExports", isDirectory: true)
            ExportedTranscriptFile.sweepStaleExports(in: exportsRoot)
            let exportDir = exportsRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            let url = exportDir.appendingPathComponent(file.filename)
            do {
                try FileManager.default.copyItem(at: file.sourceURL, to: url)
            } catch {
                try? FileManager.default.removeItem(at: exportDir)
                throw error
            }
            return SentTransferredFile(url)
        }
    }
}

private struct PhoneSettingsView: View {
    let store: AfterwordStore
    @Environment(\.dismiss) private var dismiss

    @State private var showsLogs = false
    @State private var recentLogs: [String] = []
    @State private var isClearingCache = false
    @State private var confirmsResumeSync = false
    /// The keyboard's engine, or "Setup". Read from the App Group each time this page shows, also coming back to it.
    @State private var keyboardStatus = ""

    private static let localeOptions: [(id: String, label: String)] = [
        ("", "Automatic"),
        ("en_US", "English (en_US)"),
        ("es_ES", "Spanish (es_ES)"),
        ("fr_FR", "French (fr_FR)"),
        ("de_DE", "German (de_DE)"),
        ("ja_JP", "Japanese (ja_JP)"),
    ]

    private var watchStatus: String {
        guard store.watchTransfer?.isActivated == true else { return "Inactive" }
        return store.watchTransfer?.isCompanionReachable == true ? "Reachable" : "Currently unreachable"
    }

    private var keyboardStatusSummary: String {
        let bridge = store.dictationSession?.bridge ?? KeyboardBridge.shared()
        let prefs = bridge?.preferences ?? .default
        if bridge?.fullAccessReport?.isOn == true {
            return prefs.warmEngine.displayName
        }
        return "Setup"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        iPhoneKeyboardSettingsView(store: store)
                    } label: {
                        LabeledContent {
                            Text(keyboardStatus)
                                .foregroundStyle(.secondary)
                                .onAppear { keyboardStatus = keyboardStatusSummary }
                        } label: {
                            Label("Keyboard & Dictation", systemImage: "keyboard")
                        }
                    }
                } footer: {
                    Text("On-device dictation, personal dictionary, and smart autocorrect in any app.")
                }

                Section {
                    Picker("Default Engine", selection: Binding(
                        get: { store.settings.defaultEngineID },
                        set: { newValue in
                            store.settings.defaultEngineID = newValue
                            Task { await store.transcription?.refreshEngines() }
                        }
                    )) {
                        Text("Automatic (Best Installed)").tag(AfterwordSettings.automaticEngineID)
                        Divider()
                        Text("Parakeet (Built-in)").tag(ParakeetModelCatalog.engineID)
                        Text("Whisper (Built-in)").tag(WhisperModelCatalog.engineID)
                        if store.transcription?.isAppleSpeechSupportedOnDevice == true {
                            Text("Apple Speech").tag(AfterwordFormatters.appleSpeechEngineID)
                        }
                    }

                    if store.settings.defaultEngineID == AfterwordSettings.automaticEngineID {
                        LabeledContent("Active Engine", value: AfterwordFormatters.engineDisplayName(for: store.resolvedDefaultEngineID))
                    }

                    Picker("Default Language", selection: Binding(
                        get: { store.settings.defaultLocaleIdentifier },
                        set: { store.settings.defaultLocaleIdentifier = $0 }
                    )) {
                        ForEach(Self.localeOptions, id: \.id) { option in
                            Text(option.label).tag(option.id)
                        }
                        if !Self.localeOptions.contains(where: { $0.id == store.settings.defaultLocaleIdentifier }) {
                            Text(store.settings.defaultLocaleIdentifier).tag(store.settings.defaultLocaleIdentifier)
                        }
                    }

                    NavigationLink {
                        PhoneModelsView(store: store, settings: store.settings)
                    } label: {
                        LabeledContent("Models") {
                            Text(phoneInUseModel(store).shortName)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Recording Transcription")
                } footer: {
                    Text("Automatic picks the highest-accuracy model downloaded on this iPhone (Parakeet → Whisper → Apple Speech).")
                }

                PhoneAudioEnhancementSettings(store: store, settings: store.settings)

                Section {
                    LabeledContent("Sync Status", value: store.syncStatus.label)
                    if store.syncStatus == .pausedAfterUserPurge {
                        Button("Resume iCloud Sync…") {
                            confirmsResumeSync = true
                        }
                    } else {
                        PhoneSyncButton(store: store)
                    }
                    LabeledContent("Apple Watch", value: watchStatus)
                } header: {
                    Text("iCloud & Apple Watch")
                } footer: {
                    if store.syncStatus == .pausedAfterUserPurge {
                        Text("Afterword's iCloud data was deleted, so sync is paused to protect the recordings on this iPhone. Resuming recreates the iCloud storage and uploads this iPhone's library again.")
                    }
                }
                .confirmationDialog("Resume iCloud Sync?", isPresented: $confirmsResumeSync, titleVisibility: .visible) {
                    Button("Resume and Re-upload Library") {
                        Task { await store.resumeCloudSyncAfterUserPurge() }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Afterword will recreate its iCloud storage and upload this iPhone's recordings and transcripts again.")
                }

                Section {
                    LabeledContent("Cached Audio", value: AfterwordFormatters.byteSize(store.cachedAudioBytes))
                    Picker("Cache Limit", selection: Binding(
                        get: { store.settings.iPhoneAudioCacheLimitMB },
                        set: { limit in Task { await store.setAudioCacheLimit(megabytes: limit) } }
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

                Section("About & Diagnostics") {
                    NavigationLink {
                        ThirdPartyNoticesView()
                    } label: {
                        Label("Third-Party Notices", systemImage: "doc.text")
                    }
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
                        guard expanded else { return }
                        let log = store.log
                        Task {
                            // Read the log file off the main thread.
                            let lines = await Task.detached(priority: .userInitiated) {
                                log.recentLines()
                            }.value
                            recentLogs = Array(lines.reversed())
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
            .task {
                await store.transcription?.refreshEngines()
            }
        }
        .tint(libraryTint)
    }
}

private struct PhoneAudioEnhancementSettings: View {
    let store: AfterwordStore
    @Bindable var settings: AfterwordSettings

    var body: some View {
        let quality = settings.effectiveDenoiseQuality
        let transcription = store.transcription
        let showDenoiseDetails = store.transcription?.installedDenoiseQualities.isEmpty == false
            || transcription?.installedDenoiseQualities.isEmpty == false
            || transcription?.downloadingDenoiseQuality != nil
        let showDiarizerDetails = settings.diarizeDuringTranscription
            || transcription?.isDiarizerInstalled == true
            || transcription?.isDownloadingDiarizer == true

        Section("Audio Enhancement & Speakers") {
            if #available(iOS 26.0, *) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("High-Quality Bluetooth Recording", isOn: $settings.highQualityBluetoothRecording)
                    Text("Uses full-bandwidth AirPods and compatible Bluetooth headset recording on iOS 26+ (falling back to HFP if unsupported) and suppresses system-alert interruptions while recording.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Clean Background Noise", value: "Automatic")
                Text("Automatic: cleans a temporary copy before transcribing when the recording is noisy and the engine is Parakeet, the only one it measurably helps. Your original recording stays untouched.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if showDenoiseDetails {
                Picker("Noise Cleaner Quality", selection: $settings.denoiseQuality) {
                    ForEach(DenoiseQuality.allCases) { preset in
                        Text(preset.shortLabel).tag(preset.rawValue)
                    }
                }

                PhoneEnhancementModelRow(
                    title: "Noise Cleaner Model",
                    size: quality.approximateSizeLabel,
                    isInstalled: transcription?.installedDenoiseQualities.contains(quality) == true,
                    progress: transcription?.downloadingDenoiseQuality == quality ? transcription?.denoiseDownloadProgress : nil,
                    error: transcription?.denoiseDownloadError,
                    isActionDisabled: transcription == nil || transcription?.isDownloadingAnyModel == true,
                    onDownload: { Task { await transcription?.downloadDenoiseModel(quality: quality) } },
                    onRemove: { Task { await transcription?.removeDenoiseModel(quality: quality) } }
                )
            }

            Toggle("Identify Speakers", isOn: $settings.diarizeDuringTranscription)

            if showDiarizerDetails {
                PhoneEnhancementModelRow(
                    title: "Speaker Identification Model",
                    size: SpeakerDiarizationService.approximateModelSizeLabel,
                    isInstalled: transcription?.isDiarizerInstalled == true,
                    progress: transcription?.isDownloadingDiarizer == true ? transcription?.diarizerDownloadProgress : nil,
                    error: transcription?.diarizerDownloadError,
                    isActionDisabled: transcription == nil || transcription?.isDownloadingAnyModel == true,
                    onDownload: { Task { await transcription?.downloadDiarizerModels() } },
                    onRemove: { Task { await transcription?.removeDiarizerModels() } }
                )
            }
        }
    }
}

private struct PhoneEnhancementModelRow: View {
    let title: String
    let size: String
    let isInstalled: Bool
    let progress: Double?
    let error: String?
    let isActionDisabled: Bool
    let onDownload: () -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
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

            if let progress {
                ProgressView("Downloading \(title)", value: progress)
                    .font(.footnote)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Text(size)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var controls: some View {
        if progress == nil {
            HStack(spacing: 6) {
                if isInstalled {
                    PhoneTag("Ready", symbol: "checkmark.circle.fill", tint: libraryTint)
                    modelButton("Remove \(title)", symbol: "trash", role: .destructive, action: onRemove)
                } else {
                    modelButton("Download \(title)", symbol: "arrow.down.circle", action: onDownload)
                }
            }
        }
    }

    private func modelButton(_ label: String, symbol: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Label(label, systemImage: symbol)
                .labelStyle(.iconOnly)
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(isActionDisabled)
    }
}

/// The model new recordings use on this iPhone (Automatic resolved against installed models).
@MainActor
private func phoneInUseModel(_ store: AfterwordStore) -> ASRModelRef {
    switch store.resolvedDefaultEngineID {
    case ParakeetModelCatalog.engineID: return .parakeet(store.settings.effectiveParakeetModelVariant)
    case WhisperModelCatalog.engineID: return .whisper(store.settings.effectiveWhisperModelVariant)
    default: return .appleSpeech
    }
}

/// One list of every recording model on this iPhone (Parakeet, Whisper, Apple Speech) with the
/// Speed vs accuracy chart: recommended models first, the rest behind "Show all".
private struct PhoneModelsView: View {
    let store: AfterwordStore
    @Bindable var settings: AfterwordSettings

    private var transcription: TranscriptionCoordinator? { store.transcription }
    private var isAnyDownloadActive: Bool { transcription?.isDownloadingAnyModel == true }
    private var inUse: ASRModelRef { phoneInUseModel(store) }

    private var list: ModelChoiceList {
        // Apple Speech transcribes recordings only where the coordinator registers it (iOS 26+).
        let appleSpeech: [ASRModelRef] = transcription?.isAppleSpeechSupportedOnDevice == true ? [.appleSpeech] : []
        let models = ParakeetModelCatalog.presets.map { ASRModelRef.parakeet($0.id) }
            + WhisperModelCatalog.presets.map { .whisper($0.id) } + appleSpeech
        var pinned: Set<ASRModelRef> = [inUse]
        pinned.formUnion((transcription?.installedParakeetVariants ?? []).map { .parakeet($0) })
        pinned.formUnion((transcription?.installedWhisperVariants ?? []).map { .whisper($0) })
        if let variant = transcription?.downloadingParakeetVariant { pinned.insert(.parakeet(variant)) }
        if let variant = transcription?.downloadingWhisperVariant { pinned.insert(.whisper(variant)) }
        pinned.formUnion(store.modelsUsedByTranscripts)
        return ModelChoiceBuilder.build(
            job: .keyboard,
            models: models,
            device: ModelBenchmarks.bundled.device(platform: "iOS"),
            locale: settings.effectiveLocale,
            pinned: pinned,
            showAll: settings.showAllModels
        )
    }

    var body: some View {
        let list = list
        Form {
            Section {
                ModelFrontierChart(list: list, inUse: inUse)
            } header: {
                Text("Speed vs accuracy")
            } footer: {
                Text("Speed was measured inside the keyboard on short dictations; recordings run the same models in the app. Speeds under 100 ms count as a tie.")
            }

            Section {
                if let error = transcription?.parakeetDownloadError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                if let error = transcription?.whisperDownloadError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                ForEach(list.visible) { choice in
                    row(choice, list: list)
                }
                Toggle("Show all \(list.all.count) models", isOn: $settings.showAllModels)
            } header: {
                Text("Models")
            } footer: {
                Text("Choosing a model makes it the default for new recordings on this iPhone. Models in use, downloaded, or behind a transcript in your library always stay listed. Everything runs offline.")
            }
        }
        .navigationTitle("Models")
        .navigationBarTitleDisplayMode(.inline)
        .task { await transcription?.refreshEngines() }
    }

    @ViewBuilder
    private func row(_ choice: ModelChoice, list: ModelChoiceList) -> some View {
        let ref = choice.ref
        let variant = ref.variant ?? ""
        let verdict = choice.verdict.isFrontier || ref == .appleSpeech
            ? nil
            : ModelGuide.explanation(for: choice.verdict, job: list.job, deviceLabel: list.device?.label)
        switch ref.engine {
        case ParakeetModelCatalog.engineID:
            PhoneModelRow(
                title: ParakeetModelCatalog.displayName(for: variant),
                size: ParakeetModelCatalog.preset(for: variant)?.approximateSize ?? "",
                summary: ModelGuide.useWhen(ref),
                isSelected: inUse == ref,
                isInstalled: transcription?.installedParakeetVariants.contains(variant) == true,
                isDownloading: transcription?.downloadingParakeetVariant == variant,
                downloadProgress: transcription?.parakeetDownloadProgress ?? 0,
                isAnyDownloadActive: isAnyDownloadActive,
                onSelect: { use(ref) },
                onDownload: { Task { await transcription?.downloadParakeetModel(variant: variant) } },
                onRemove: { Task { await transcription?.removeParakeetModel(variant: variant) } },
                badge: modelFrontierBadge(choice),
                verdict: verdict
            )
        case WhisperModelCatalog.engineID:
            PhoneModelRow(
                title: WhisperModelCatalog.displayName(for: variant),
                size: WhisperModelCatalog.preset(for: variant)?.approximateSize ?? "",
                summary: ModelGuide.useWhen(ref),
                isSelected: inUse == ref,
                isInstalled: transcription?.installedWhisperVariants.contains(variant) == true,
                isDownloading: transcription?.downloadingWhisperVariant == variant,
                downloadProgress: transcription?.whisperDownloadProgress ?? 0,
                isAnyDownloadActive: isAnyDownloadActive,
                onSelect: { use(ref) },
                onDownload: { Task { await transcription?.downloadWhisperModel(variant: variant) } },
                onRemove: { Task { await transcription?.removeWhisperModel(variant: variant) } },
                badge: modelFrontierBadge(choice),
                verdict: verdict
            )
        default:
            PhoneModelRow(
                title: "Apple Speech",
                size: "Built in",
                summary: ModelGuide.useWhen(ref),
                isSelected: inUse == ref,
                isInstalled: false,
                isDownloading: false,
                downloadProgress: 0,
                isAnyDownloadActive: isAnyDownloadActive,
                onSelect: { use(ref) },
                onDownload: {},
                onRemove: {},
                badge: modelFrontierBadge(choice),
                verdict: nil,
                isBuiltIn: true
            )
        }
    }

    /// Makes `ref` the model new recordings use: its family's variant and, explicitly, its engine, so a
    /// later download can't make Automatic switch away from what the user picked.
    private func use(_ ref: ASRModelRef) {
        switch ref.engine {
        case ParakeetModelCatalog.engineID: settings.parakeetModelVariant = ref.variant ?? settings.parakeetModelVariant
        case WhisperModelCatalog.engineID: settings.whisperModelVariant = ref.variant ?? settings.whisperModelVariant
        default: break
        }
        settings.defaultEngineID = ref == .appleSpeech ? AfterwordFormatters.appleSpeechEngineID : ref.engine
        Task { await transcription?.refreshEngines() }
    }
}

private struct PhoneModelRow: View {
    let title: String
    let size: String
    let summary: String
    let isSelected: Bool
    let isInstalled: Bool
    let isDownloading: Bool
    let downloadProgress: Double
    let isAnyDownloadActive: Bool
    let onSelect: () -> Void
    let onDownload: () -> Void
    let onRemove: () -> Void
    /// "Recommended · fewest errors" when on the speed/accuracy frontier.
    var badge: String? = nil
    /// Why it isn't recommended, when it isn't.
    var verdict: String? = nil
    /// Apple Speech: nothing to download or remove.
    var isBuiltIn = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Button(action: onSelect) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? libraryTint : Color.secondary)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 3) {
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(title)
                                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: true, vertical: false)
                                    Text(size)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(title)
                                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(size)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let badge {
                                PhoneTag(badge, symbol: "star.fill", tint: libraryTint)
                            }
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let verdict {
                                Text(verdict)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if isInstalled {
                                PhoneTag("Installed", symbol: "checkmark.circle.fill", tint: libraryTint)
                                    .padding(.top, 2)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isBuiltIn {
                    EmptyView()
                } else if isDownloading {
                    ProgressView()
                        .frame(width: 44, height: 44)
                } else if isInstalled {
                    Button(role: .destructive, action: onRemove) {
                        Image(systemName: "trash")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isAnyDownloadActive)
                    .accessibilityLabel("Remove \(title)")
                } else {
                    Button(action: onDownload) {
                        Image(systemName: "arrow.down.circle")
                            .font(.title3)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isAnyDownloadActive)
                    .accessibilityLabel("Download \(title)")
                }
            }

            if isDownloading {
                HStack(spacing: 8) {
                    ProgressView(value: downloadProgress, total: 1.0)
                    Text("\(Int((downloadProgress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct PhoneSyncButton: View {
    let store: AfterwordStore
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

/// One filter sheet for the iPhone library: Source and Tag chips plus "Use for testing". Metadata only — filtering
/// never downloads audio.
struct PhoneLibraryFilter: Equatable {
    var sources: Set<LibrarySource> = []
    var tags: Set<String> = []
    var testingOnly = false

    var isActive: Bool { !sources.isEmpty || !tags.isEmpty || testingOnly }

    func matches(_ manifest: RecordingManifest) -> Bool {
        if !sources.isEmpty, !sources.contains(LibrarySource.of(manifest)) { return false }
        if !tags.isEmpty, !tags.isSubset(of: Set(manifest.tags ?? [])) { return false }
        if testingOnly, !manifest.isMarkedForTesting { return false }
        return true
    }

    var summary: String {
        var parts = sources.map(\.displayName).sorted()
        parts += tags.sorted().map { "#\($0)" }
        if testingOnly { parts.append("Use for testing") }
        return parts.joined(separator: " · ")
    }
}

private struct PhoneFilterSheet: View {
    @Binding var filter: PhoneLibraryFilter
    let counts: LibraryCounts
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Source") {
                    chips(counts.visibleSources.map { ($0.displayName, counts.bySource[$0] ?? 0, filter.sources.contains($0), $0) }) { source in
                        if filter.sources.contains(source) { filter.sources.remove(source) } else { filter.sources.insert(source) }
                    }
                }
                Section("Tags") {
                    if counts.tags.isEmpty {
                        Text("No tags yet. Tag recordings on your Mac.")
                            .foregroundStyle(.secondary)
                    } else {
                        chips(counts.tags.map { ("#\($0)", counts.byTag[$0] ?? 0, filter.tags.contains($0), $0) }) { tag in
                            if filter.tags.contains(tag) { filter.tags.remove(tag) } else { filter.tags.insert(tag) }
                        }
                    }
                }
                Section {
                    Toggle(isOn: $filter.testingOnly) {
                        Label("Use for testing (\(counts.testing))", systemImage: "flask")
                    }
                }
            }
            .navigationTitle("Filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear") { filter = PhoneLibraryFilter() }
                        .disabled(!filter.isActive)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func chips<Value: Hashable>(_ items: [(String, Int, Bool, Value)], toggle: @escaping (Value) -> Void) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items, id: \.3) { item in
                    Button {
                        toggle(item.3)
                    } label: {
                        Text("\(item.0) \(item.1)")
                            .font(.subheadline.weight(item.2 ? .semibold : .regular))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(item.2 ? libraryTint.opacity(0.18) : Color.secondary.opacity(0.10), in: Capsule())
                            .foregroundStyle(item.2 ? libraryTint : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(item.2 ? .isSelected : [])
                }
            }
            .padding(.vertical, 2)
        }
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
                Task { await store.deletePermanently(ids: [item.id]) }
            }
        } message: { item in
            Text("“\(AfterwordFormatters.displayTitle(for: item.manifest))” and its transcripts will be deleted from all devices.")
        }
    }
}
#endif
