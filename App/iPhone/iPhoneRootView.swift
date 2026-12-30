#if os(iOS)
import AfterwordCore
import AfterwordKeyboardKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

let libraryTint = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.34, green: 0.85, blue: 0.80, alpha: 1.0)
        : UIColor(red: 0.03, green: 0.45, blue: 0.42, alpha: 1.0)
})
private let libraryButtonFill = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.07, green: 0.50, blue: 0.47, alpha: 1.0)
        : UIColor(red: 0.03, green: 0.46, blue: 0.43, alpha: 1.0)
})
let recordTint = Color(red: 0.78, green: 0.14, blue: 0.20)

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

    private var isImportingMedia: Bool {
        store.isImportingAudio || isPreparingPhotoVideo
    }

    /// The keyboard opened Afterword for a dictation, which is being recorded now.
    private var isRecordingHandoff: Bool {
        store.keyboardHandoffRequested && store.dictationSession?.state == .recording
    }

    var body: some View {
        let sections = self.sections
        let notices = self.notices
        // The notes a search also finds.
        let foundNotes = showsTrash || store.searchQuery.allSatisfy(\.isWhitespace) ? [] : store.notes.binder.search(store.searchQuery)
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

                if !notices.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(notices) { PhoneNotice($0) }
                        }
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

                if sections.isEmpty, foundNotes.isEmpty {
                    Section {
                        emptyState
                            .listRowBackground(Color.clear)
                    }
                }
                ForEach(sections) { section in
                    Section {
                        ForEach(section.rows) { row in
                            PhoneRecordingLink(store: store, recording: row.primary, paired: row.paired, pendingDeletion: $pendingDeletion)
                        }
                    } header: {
                        Text(section.monthStart.formatted(.dateTime.month(.wide).year()))
                    }
                }
                if !foundNotes.isEmpty {
                    let words = store.notes.binder.parseSearch(store.searchQuery).words
                    Section(NotesStore.counted(foundNotes.count)) {
                        ForEach(foundNotes.prefix(20)) { note in
                            Button { store.notes.noteToShow = note.id } label: { NoteRow(note: note, showsContext: true, highlight: words) }
                                .buttonStyle(.plain)
                        }
                    }
                    .environment(store.notes)
                }
                if !showsTrash, !libraryFilter.isActive, store.searchQuery.allSatisfy(\.isWhitespace) {
                    Section { PrivateRow(section: store.privateSection, page: .recordings) }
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
                prompt: "Search recordings, summaries & transcripts"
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
            .mediaImporter(isPresented: $showsAudioImporter, store: store, show: showInLibrary)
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
                    // One that was recorded and is kept here has its own notice.
                    if old != .transcribing || store.dictationSession?.recovery.kept.isEmpty != false {
                        handoffRefusal = store.dictationSession?.lastMessage
                    }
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
            .onChange(of: store.quickCaptureStarts) {
                // A recording started from outside the app: show its clock and Stop button, whatever was open.
                path = []
                showsSettings = false
                showsKeyboardSetup = false
                showsFilters = false
            }
            .onChange(of: store.recordingToShow, initial: true) { _, id in
                guard let id else { return }
                store.recordingToShow = nil
                showsTrash = false
                path = [id]
            }
            .resumeSyncDialog(isPresented: $confirmsResumeSync, store: store)
            .permanentDeletionAlert(recording: $pendingDeletion, store: store)
        }
        .tint(libraryTint)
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

    private var notices: [AppNotice] {
        var notices: [AppNotice] = []
        if isRecordingHandoff {
            notices.append(AppNotice(
                id: "handoff", symbol: "mic.fill", tint: recordTint,
                message: "Recording your dictation. Go back to the keyboard and tap Stop when you’re done."
            ))
        }
        if let refusal = handoffRefusal {
            notices.append(AppNotice(
                id: "refusal", symbol: "mic.slash", tint: .orange, message: "Dictation didn’t start: \(refusal)",
                dismiss: { handoffRefusal = nil }
            ))
        }
        if let session = store.dictationSession, let kept = session.recovery.kept.first {
            notices.append(keptDictationNotice(kept, session: session))
        }
        if let photoImportError {
            notices.append(AppNotice(
                id: "photo", symbol: "exclamationmark.circle", tint: .orange, message: photoImportError,
                dismiss: { self.photoImportError = nil }
            ))
        }
        return notices + store.notices(resumeSync: { confirmsResumeSync = true }) {
            performCaptureAction { await store.startFollowUpAfterInterruption() }
        }
    }

    /// A keyboard dictation only Afterword can try again (`WarmDictationRecovery`), oldest first.
    private func keptDictationNotice(_ kept: WarmDictationRecovery.Kept, session: PhoneDictationSessionService) -> AppNotice {
        var notice = AppNotice(id: "dictation", symbol: "waveform.badge.exclamationmark", tint: .orange)
        if let text = kept.text {
            notice.title = "Your dictation"
            notice.message = text
            notice.action = ("Copy", {
                UIPasteboard.general.string = text
                session.recovery.finish(kept.record, as: .delivered)
            })
        } else if kept.isRetrying {
            notice.title = "Transcribing your dictation…"
            return notice
        } else {
            notice.title = kept.isSaved ? "Dictation kept to try again" : "Dictation couldn’t be saved"
            notice.message = kept.problem + (kept.isSaved ? ". Afterword keeps it for a day." : ". Try again now: it’s lost when Afterword closes.")
            notice.action = ("Try Again", { session.tryAgain(kept) })
        }
        notice.discard = { session.recovery.finish(kept.record, as: .cancelled) }
        return notice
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

/// A recording's row, with what a swipe and a long press offer.
struct PhoneRecordingLink: View {
    let store: AfterwordStore
    let recording: StoredRecording
    let paired: [StoredRecording]
    @Binding var pendingDeletion: StoredRecording?

    var body: some View {
        let isTrashed = recording.manifest.isTrashed
        NavigationLink(value: recording.id) {
            PhoneRecordingRow(
                recording: recording,
                status: store.status(for: recording),
                isDownloading: store.downloadingAudioIDs.contains(recording.id),
                isQueued: store.transcription?.pendingManualRetries
                    .contains { $0.key.recordingId == recording.id } ?? false,
                preferredEngineID: store.resolvedDefaultEngineID,
                paired: paired,
                search: TranscriptSearch(query: store.searchQuery)
            )
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: !isTrashed) {
            if isTrashed {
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
        .contextMenu {
            if !isTrashed { MoveAcrossButton(store: store, recordings: [recording.id]) }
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
    let search: TranscriptSearch?

    private var manifest: RecordingManifest { recording.manifest }

    private var deviceTint: Color {
        switch manifest.captureDevice {
        case .iPhone: libraryTint
        case .appleWatch: .orange
        case .mac: .indigo
        case .unknown: .secondary
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: AfterwordFormatters.sfSymbol(for: manifest))
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(deviceTint)
                .frame(width: 42, height: 42)
                .background(deviceTint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel(manifest.captureDevice.displayName)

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
                                    Pill("Paired", symbol: "rectangle.on.rectangle", tint: libraryTint)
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
                    Pill("Queued", symbol: "clock.arrow.circlepath", tint: libraryTint)
                } else if let search, let match = search.firstMatch(in: recording, preferredEngineID: preferredEngineID) {
                    SearchMatchText(search: search, match: match)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if !preview.isEmpty {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if !isDownloading && !manifest.isTrashed {
                    Pill(
                        status == .waitingForMac ? "Not transcribed" : status.label,
                        symbol: status == .transcriptionFailed || status == .missingLanguageModel
                            ? "exclamationmark.triangle"
                            : "text.bubble",
                        tint: status == .transcriptionFailed || status == .missingLanguageModel ? .orange : .secondary
                    )
                }

                FitStack {
                    audioLocation
                    trashRetention
                }
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var endReasonBadge: some View {
        if manifest.endReason != .userStopped {
            let isInterrupted = manifest.endReason == .interrupted
            HStack(spacing: 3) {
                Image(systemName: isInterrupted ? "exclamationmark.triangle.fill" : "arrow.counterclockwise")
                Text(isInterrupted ? "Interrupted" : "Recovered")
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
            Pill("In iCloud", symbol: "icloud", tint: .indigo)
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

struct PhoneRecordDock: View {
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
            } else if store.isPrivate {
                recordButton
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

    private var recordButton: some View { captureButton("Record", symbol: "mic.fill", padding: 12) }
    private var stopButton: some View { captureButton("Stop", symbol: "stop.fill", padding: 8) }

    private func captureButton(_ title: String, symbol: String, padding: CGFloat) -> some View {
        Button(action: toggleCapture) {
            Label(title, systemImage: symbol)
                .font(.headline)
                .padding(.horizontal, padding)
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

struct PhoneRecordingDetail: View {
    let store: AfterwordStore
    let id: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var selectedEngine: String?
    /// Where the library's search found its words in this transcript.
    @State private var matches: TranscriptMatches?
    @State private var showsRename = false
    @State private var titleDraft = ""
    @State private var pendingDeletion: StoredRecording?
    @State private var copyFeedbackID: UUID?
    @State private var transcriptExportError: String?
    @State private var savingToNote: RecordingExcerpt?
    @State private var speakerSheetTarget: PhoneSpeakerSheetTarget?

    private var recording: StoredRecording? {
        store.liveRecordings.first { $0.id == id } ?? store.trashedRecordings.first { $0.id == id }
    }

    private func activeTranscript(for recording: StoredRecording) -> Transcript? {
        let engineID = selectedEngine.flatMap { recording.transcriptsByEngine[$0] == nil ? nil : $0 }
            ?? recording.preferredTranscript(preferredEngineID: store.resolvedDefaultEngineID)?.engine
        return engineID.flatMap { recording.transcriptsByEngine[$0] }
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
        .sheet(item: $speakerSheetTarget) { target in
            PhoneSpeakerSheet(store: store, target: target) { chosen in
                switch target {
                case .renameSpeaker(let engineID, let rawSpeaker, _):
                    renameSpeaker(engineID: engineID, rawSpeaker: rawSpeaker, to: chosen)
                case .assignSegment(let engineID, let segmentIndex, let expectedStartMs, let expectedText, _, _):
                    Task {
                        await store.reassignSegment(
                            recordingID: id,
                            engineID: engineID,
                            segmentIndex: segmentIndex,
                            to: chosen,
                            expectedStartMs: expectedStartMs,
                            expectedText: expectedText
                        )
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .exportErrorAlert($transcriptExportError)
        .notePicker($savingToNote, store: store)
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
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let message = store.bannerMessage {
                        PhoneNotice(message, symbol: "info.circle", tint: libraryTint) { store.dismissBanner() }
                    }
                    header(recording)
                    pairedCaptures(recording)
                    PhoneAudioPlayer(store: store, recording: recording)
                    summarySection(recording)
                    transcriptSection(recording)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
            .scrollsToMatch(matches, proxy)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if matches != nil {
                TranscriptMatchBar(store: store, recording: recording, matches: $matches)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(.primary.opacity(0.08)) }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
        }
        .findsLibrarySearch(
            store: store, recording: recording, transcript: activeTranscript(for: recording),
            selectedEngineID: $selectedEngine, matches: $matches
        )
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
        let transcript = activeTranscript(for: recording)
        let titleJob = store.titleJob(for: recording.id)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Text(AfterwordFormatters.displayTitle(for: manifest))
                    .font(.largeTitle.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if !manifest.isTrashed {
                    HStack(spacing: 8) {
                        if let titleJob, titleJob.isRunning {
                            Button {
                                store.cancelTitleGeneration(recordingID: recording.id)
                            } label: {
                                ProgressView()
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .accessibilityLabel("Cancel generating title")
                        } else if let transcript, !transcript.segments.isEmpty {
                            Button("Generate Title", systemImage: "sparkles") {
                                store.generateTitle(recordingID: recording.id, engineID: transcript.engine)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                        }

                        Button("Rename", systemImage: "pencil") { beginRename(recording) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                    }
                }
            }
            if let error = titleJob?.error {
                PhoneNotice(error, symbol: "exclamationmark.triangle.fill", tint: .orange) {
                    store.dismissTitleError(recordingID: recording.id)
                }
            }
            FitStack(spacing: 6) {
                let origin = AfterwordFormatters.origin(of: manifest)
                Pill(origin.text, symbol: origin.symbol, tint: libraryTint)
                Pill(manifest.createdAt.formatted(date: .abbreviated, time: .shortened), symbol: "calendar")
            }
            FitStack(spacing: 6) { technicalTags(manifest) }
            if let trashedAt = manifest.trashedAt {
                let days = AfterwordFormatters.daysRemainingInTrash(trashedAt: trashedAt)
                Pill(days == 1 ? "In Trash · 1 day left" : "In Trash · \(days) days left", symbol: "trash")
            }
        }
    }

    @ViewBuilder
    private func technicalTags(_ manifest: RecordingManifest) -> some View {
        Pill(AfterwordFormatters.duration(milliseconds: manifest.durationMs), symbol: "clock")
            .monospacedDigit()
        Pill(AfterwordFormatters.byteSize(manifest.audioByteCount), symbol: "doc")
        if manifest.endReason == .interrupted {
            Pill("Interrupted", symbol: "pause.circle", tint: .orange)
        }
        if manifest.endReason == .recovered {
            Pill("Recovered", symbol: "arrow.counterclockwise", tint: .orange)
        }
        if manifest.continuationOf != nil {
            Pill("Follow-up", symbol: "arrow.turn.down.right", tint: libraryTint)
        }
    }

    /// Queues a manual transcription and shows that engine's transcript once it exists.
    private func transcribe(_ recordingID: UUID, engineID: String, language: String? = nil) {
        selectedEngine = engineID
        Task { await store.requestRetranscription(recordingID: recordingID, engineID: engineID, localeIdentifier: language) }
    }

    @ViewBuilder
    private func transcriptSection(_ recording: StoredRecording) -> some View {
        let engineIDs = recording.transcriptsByEngine.keys.sorted()
        let engineID = selectedEngine.flatMap { recording.transcriptsByEngine[$0] == nil ? nil : $0 }
            ?? recording.preferredTranscript(preferredEngineID: store.resolvedDefaultEngineID)?.engine
        let work = store.work(on: recording)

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

            if work.isActive {
                let progress = store.transcription?.activeStageProgress
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        if progress == nil { ProgressView() }
                        Text(work.stage)
                            .font(.subheadline.weight(.medium))
                    }
                    if let progress { PercentProgress(value: progress).accessibilityLabel(work.stage) }
                    Text("Running locally on this iPhone")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(libraryTint.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
            } else if let failure = work.failure {
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        "\(AfterwordFormatters.engineDisplayName(for: failure.key.engineId)) failed",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                    Text(failure.message).caption()
                    if !recording.manifest.isTrashed {
                        Button("Retry Transcription") {
                            transcribe(recording.id, engineID: failure.key.engineId, language: failure.localeIdentifier)
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.capture.isRecording || store.downloadingAudioIDs.contains(recording.id))
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
            }

            if !work.queued.isEmpty && work.attempt == nil {
                Label(work.queuedLabel, systemImage: "clock.arrow.circlepath")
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
                    .caption()

                if transcript.segments.isEmpty {
                    Text("No speech was detected.")
                        .foregroundStyle(.secondary)
                } else {
                    PhoneTranscriptText(
                        store: store,
                        recording: recording,
                        transcript: transcript,
                        matches: matches,
                        renameSpeaker: { speaker, name in
                            speakerSheetTarget = .renameSpeaker(
                                engineID: transcript.engine,
                                rawSpeaker: speaker,
                                currentName: name
                            )
                        },
                        assignSegmentSpeaker: { segment in
                            let currentLabel = transcript.speaker(of: segment)
                            let currentName = currentLabel.map { transcript.displaySpeakerName(for: $0) } ?? ""
                            speakerSheetTarget = .assignSegment(
                                engineID: transcript.engine,
                                segmentIndex: segment.index,
                                expectedStartMs: segment.startMs,
                                expectedText: segment.text,
                                currentName: currentName,
                                isReassigned: transcript.isReassigned(segment)
                            )
                        }
                    )
                }
            } else if work.attempt == nil {
                VStack(alignment: .leading, spacing: 12) {
                    Label(
                        recording.manifest.isTrashed ? "Restore to transcribe" : "No transcript yet",
                        systemImage: "text.bubble"
                    )
                    .font(.headline)

                    if !recording.manifest.isTrashed {
                        Text("Transcribe locally on this iPhone using built-in Parakeet, Whisper, or Apple Speech\(store.isPrivate ? "." : ", or let your Mac hub sync one automatically.")")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        FitStack(spacing: 10, stackedSpacing: 10) {
                            transcribeNowButton(recording)
                            transcribeMenu(recording, compact: false)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    /// Shown once there is a transcript to summarize (or a summary from another device).
    @ViewBuilder
    private func summarySection(_ recording: StoredRecording) -> some View {
        let transcript = activeTranscript(for: recording)
        if !(transcript?.segments.isEmpty ?? true) || !recording.summaries.isEmpty {
            RecordingSummaryCard(store: store, recording: recording, transcript: transcript)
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
        let engines = store.recordingEngines
        return Menu {
            ForEach(engines) { engine in
                Button(engine.title, systemImage: engine.symbol) { transcribe(recording.id, engineID: engine.id) }
            }

            Divider()

            Button("Transcribe Again, Cleaning Noise First", systemImage: "waveform.badge.minus") {
                Task {
                    await store.requestRetranscription(
                        recordingID: recording.id, engineID: store.resolvedDefaultEngineID, denoiseOverride: true
                    )
                }
            }

            Divider()

            ForEach(engines) { engine in
                // Parakeet takes a language as a hint only.
                Menu("\(engine.name) \(engine.id == ParakeetModelCatalog.engineID ? "Language Hint" : "Language")…", systemImage: "globe") {
                    ForEach(engine.languages, id: \.label) { language in
                        Button(language.label) { transcribe(recording.id, engineID: engine.id, language: language.id) }
                    }
                }
            }

            if let selectedTranscript {
                Divider()
                IdentifySpeakersButton(
                    store: store, recordingID: recording.id, transcript: selectedTranscript, isCall: recording.manifest.isCall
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
        .disabled(recording.manifest.isTrashed || store.work(on: recording).isActive || store.capture.isRecording)
    }

    private func transcriptActions(_ transcript: Transcript, recording: StoredRecording) -> some View {
        HStack(spacing: 4) {
            if !recording.manifest.isTrashed {
                transcribeMenu(recording, compact: true, selectedTranscript: transcript)
            }

            Menu {
                ForEach(TranscriptExportFormat.allCases, id: \.self) { format in
                    Button("Copy \(format.title)", systemImage: format.symbol) {
                        do {
                            store.copyToClipboard(try format.text(of: transcript, manifest: recording.manifest))
                            copyFeedbackID = UUID()
                        } catch {
                            transcriptExportError = error.localizedDescription
                        }
                    }
                }
            } label: {
                Label(
                    copyFeedbackID == nil ? "Copy transcript" : "Copied",
                    systemImage: copyFeedbackID == nil ? "doc.on.doc" : "checkmark"
                )
                .iconButton()
            }

            Menu {
                ForEach(TranscriptExportFormat.allCases, id: \.self) { format in
                    let file = ExportedTranscriptFile(
                        format: format, transcript: transcript, manifest: recording.manifest, folder: store.temporaryFolder
                    )
                    ShareLink(
                        item: file, subject: Text(AfterwordFormatters.displayTitle(for: recording.manifest)),
                        preview: SharePreview(file.filename)
                    ) {
                        Label("Share \(format.title) (.\(format.fileExtension))", systemImage: format.symbol)
                    }
                }
            } label: {
                Label("Share transcript", systemImage: "square.and.arrow.up").iconButton()
            }
        }
    }

    private func renameSpeaker(engineID: String, rawSpeaker: String, to name: String?) {
        Task {
            await store.renameSpeaker(recordingID: id, engineID: engineID, rawSpeaker: rawSpeaker, newName: name)
        }
    }

    @ViewBuilder
    private func recordingActions(_ recording: StoredRecording) -> some View {
        if !recording.manifest.isTrashed {
            Button("Rename", systemImage: "pencil") { beginRename(recording) }
            if let transcript = activeTranscript(for: recording), !transcript.segments.isEmpty {
                Button("Generate Title", systemImage: "sparkles") {
                    store.generateTitle(recordingID: recording.id, engineID: transcript.engine)
                }
                .disabled(store.titleJob(for: recording.id)?.isRunning == true)
            }
            Menu("Save to Note", systemImage: "note.text.badge.plus") {
                SaveToNoteButtons(
                    store: store, excerpt: { RecordingExcerpt(recording, transcript: activeTranscript(for: recording)) }, choosing: $savingToNote
                )
            }
        }
        if let audio = ExportedAudioFile(recording, in: store) {
            ShareLink(item: audio, subject: Text(audio.title), preview: SharePreview(audio.filename)) {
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
            MoveAcrossButton(store: store, recordings: [id])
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
            transcribe(recording.id, engineID: store.resolvedDefaultEngineID)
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
}

/// The transcript's speakers and segments, with the one being played highlighted. A view of its own, so moving the
/// highlight doesn't rebuild the recording's whole page.
private struct PhoneTranscriptText: View {
    let store: AfterwordStore
    let recording: StoredRecording
    let transcript: Transcript
    let matches: TranscriptMatches?
    let renameSpeaker: (_ speaker: String, _ name: String) -> Void
    let assignSegmentSpeaker: (_ segment: TranscriptSegment) -> Void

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
                    let speaker = transcript.speaker(of: segment).flatMap { label in ordinals[label].map { speakerPill(label, ordinal: $0) } }
                    segmentRow(segment, isActive: activeIndex == segment.index, speaker: speaker)
                        .id(segment.index)
                        .contextMenu {
                            if transcript.isLivePreview != true {
                                SegmentSpeakerMenu(
                                    store: store,
                                    recordingID: recording.id,
                                    transcript: transcript,
                                    segment: segment,
                                    onChooseOther: { assignSegmentSpeaker(segment) }
                                )
                            }
                        }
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
        return PhoneSpeakerPill(
            name: name,
            color: AfterwordFormatters.speakerColor(forOrdinal: ordinal),
            menu: SpeakerPillMenuItems(
                store: store, recordingID: recording.id, transcript: transcript, speaker: speaker,
                rename: { renameSpeaker(speaker, name) }
            )
        ) {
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
                FitStack(stackedSpacing: 2) {
                    segmentTimestampButton(segment, isActive: isActive, play: play)
                    speaker
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
            }

            Button(action: play) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    if speaker == nil {
                        segmentTimestamp(segment, isActive: isActive)
                    }
                    Text(segment.text, marking: matches?.search)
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
        .overlay {
            if matches?.current.index == segment.index {
                RoundedRectangle(cornerRadius: 14).strokeBorder(.yellow, lineWidth: 2)
            }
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

private enum PhoneSpeakerSheetTarget: Identifiable {
    case renameSpeaker(engineID: String, rawSpeaker: String, currentName: String)
    case assignSegment(
        engineID: String,
        segmentIndex: Int,
        expectedStartMs: Int,
        expectedText: String,
        currentName: String,
        isReassigned: Bool
    )

    var id: String {
        switch self {
        case .renameSpeaker(let engineID, let rawSpeaker, _): "rename|\(engineID)|\(rawSpeaker)"
        case .assignSegment(let engineID, let index, _, _, _, _): "assign|\(engineID)|\(index)"
        }
    }

    var heading: String {
        switch self {
        case .renameSpeaker: "Rename Speaker"
        case .assignSegment: "Assign Speaker"
        }
    }

    var initialName: String {
        switch self {
        case .renameSpeaker(_, _, let name), .assignSegment(_, _, _, _, let name, _): name
        }
    }

    var resetTitle: String? {
        switch self {
        case .renameSpeaker: "Reset to Default"
        case .assignSegment(_, _, _, _, _, let isReassigned): isReassigned ? "Original Speaker" : nil
        }
    }
}

private struct PhoneSpeakerSheet: View {
    let store: AfterwordStore
    let target: PhoneSpeakerSheetTarget
    let onCommit: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool
    @State private var name: String

    init(store: AfterwordStore, target: PhoneSpeakerSheetTarget, onCommit: @escaping (String?) -> Void) {
        self.store = store
        self.target = target
        self.onCommit = onCommit
        _name = State(initialValue: target.initialName)
    }

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TextField("Speaker Name", text: $name)
                        .textFieldStyle(.plain)
                        .submitLabel(.done)
                        .focused($isFocused)
                        .onSubmit {
                            if !trimmed.isEmpty { finish(trimmed) }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))

                    SpeakerAutocompleteChips(
                        suggestions: store.speakerNameSuggestions(
                            matching: name == target.initialName ? "" : name, excluding: [target.initialName]
                        )
                    ) { picked in
                        finish(picked)
                    }

                    if let resetTitle = target.resetTitle {
                        Button(resetTitle, role: .destructive) {
                            finish(nil)
                        }
                        .font(.subheadline)
                        .padding(.top, 4)
                    }
                }
                .padding(20)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(target.heading)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { finish(trimmed) }
                        .disabled(trimmed.isEmpty)
                }
            }
            .onAppear { isFocused = true }
        }
        .tint(libraryTint)
    }

    private func finish(_ value: String?) {
        onCommit(value)
        dismiss()
    }
}

private struct PhoneSpeakerPill: View {
    let name: String
    let color: Color
    let menu: SpeakerPillMenuItems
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
        .contextMenu { menu }
        .accessibilityLabel("Rename speaker \(name)")
        .accessibilityHint("Touch and hold to merge with another speaker")
    }
}

private struct PhoneAudioPlayer: View {
    let store: AfterwordStore
    let recording: StoredRecording

    @State private var playbackError: String?

    private var playback: AudioPlaybackService { store.playback }
    private var isLoaded: Bool { playback.loadedRecordingID == recording.id }
    private var isPlaying: Bool { isLoaded && playback.isPlaying }
    private var currentTime: TimeInterval { store.playheadSeconds(of: recording.id) }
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
                if let audio = ExportedAudioFile(recording, in: store) {
                    ShareLink(item: audio, subject: Text(audio.title), preview: SharePreview(audio.filename)) {
                        Label("Share audio", systemImage: "square.and.arrow.up").iconButton()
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
            PhoneScrubber(store: store, recordingID: recording.id, duration: duration, seek: seek)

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
            Button { seek(to: currentTime - 15) } label: {
                Label("Back 15 seconds", systemImage: "gobackward.15").iconButton().font(.title3)
            }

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

            Button { seek(to: currentTime + 15) } label: {
                Label("Forward 15 seconds", systemImage: "goforward.15").iconButton().font(.title3)
            }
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
        guard !store.capture.isRecording else { return }
        let clampedTime = min(max(0, seconds), duration)
        if isLoaded {
            playback.seek(toSeconds: clampedTime)
        } else {
            Task { await store.seek(recording: recording, toMilliseconds: Int((clampedTime * 1_000).rounded())) }
        }
    }
}

/// The position moves ten times a second while playing, so what shows it is a view of its own.
private struct PhoneScrubber: View {
    let store: AfterwordStore
    let recordingID: UUID
    let duration: TimeInterval
    let seek: (TimeInterval) -> Void

    @State private var scrubTime: TimeInterval?

    private var currentTime: TimeInterval { store.playheadSeconds(of: recordingID) }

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
    let format: TranscriptExportFormat
    let transcript: Transcript
    let manifest: RecordingManifest
    /// Where the copy is made.
    let folder: URL

    var filename: String { format.filename(for: manifest) }

    /// Exports are offered as plain text so the share sheet shows text-capable destinations (Notes, Mail,
    /// Files) instead of treating the transcript as opaque binary data.
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { file in
            let text = try file.format.text(of: file.transcript, manifest: file.manifest)
            return try SentTransferredFile(temporaryExport(named: file.filename, in: file.folder) { url in
                try text.write(to: url, atomically: true, encoding: .utf8)
            })
        }
    }
}

private struct ExportedAudioFile: Transferable {
    let title: String
    let sourceURL: URL
    private let recording: StoredRecording
    private let repository: FileRecordingRepository
    /// Where the copy is made.
    private let folder: URL

    /// nil unless the audio is on this iPhone.
    init?(_ recording: StoredRecording, in store: AfterwordStore) {
        guard recording.hasLocalAudio, let audioURL = recording.audioURL else { return nil }
        title = AfterwordFormatters.displayTitle(for: recording.manifest)
        sourceURL = audioURL
        (self.recording, repository, folder) = (recording, store.repository, store.temporaryFolder)
    }

    var filename: String {
        let ext = sourceURL.pathExtension.isEmpty ? "aac" : sourceURL.pathExtension
        return AfterwordFormatters.sanitizedExportFilename(from: title, ext: ext)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .audio) { file in
            try SentTransferredFile(temporaryExport(named: file.filename, in: file.folder) { url in
                let audio = try file.repository.openAudio(of: file.recording, in: file.folder)
                if audio == file.sourceURL {
                    try FileManager.default.copyItem(at: audio, to: url)
                } else {
                    try FileManager.default.moveItem(at: audio, to: url)
                }
            })
        }
    }
}

/// A file for the share sheet, in a folder of its own that goes away when writing fails. Exported copies are only needed
/// while a share is in progress, so ones older than an hour go too.
private func temporaryExport(named filename: String, in folder: URL, write: (URL) throws -> Void) throws -> URL {
    let fm = FileManager.default
    let root = folder.appendingPathComponent("AfterwordExports", isDirectory: true)
    let cutoff = Date().addingTimeInterval(-3_600)
    for entry in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
        let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        if modified < cutoff { try? fm.removeItem(at: entry) }
    }
    let export = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: export, withIntermediateDirectories: true)
    let url = export.appendingPathComponent(filename)
    do {
        try write(url)
    } catch {
        try? fm.removeItem(at: export)
        throw error
    }
    return url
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
                    DefaultEnginePickers(store: store, settings: store.settings) {
                        Task { await store.transcription?.refreshEngines() }
                    }

                    NavigationLink {
                        PhoneModelsView(store: store, settings: store.settings)
                    } label: {
                        LabeledContent("Models", value: store.recordingModelInUse.shortName)
                    }

                    Toggle(
                        "Auto-title new recordings",
                        isOn: Binding(
                            get: { store.settings.autoTitleNewRecordings },
                            set: { store.settings.setAutoTitleNewRecordings($0) }
                        )
                    )
                } header: {
                    Text("Recording Transcription")
                } footer: {
                    Text("Automatic picks the highest-accuracy model downloaded on this iPhone (Parakeet → Whisper → Apple Speech). Auto-title names newly finished recordings once transcribed without changing existing or imported recordings.")
                }

                AudioEnhancementSection(transcription: store.transcription, settings: store.settings)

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
                .resumeSyncDialog(isPresented: $confirmsResumeSync, store: store)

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

/// One list of every recording model on this iPhone (Parakeet, Whisper, Apple Speech) with the
/// Speed vs accuracy chart: recommended models first, the rest behind "Show all".
private struct PhoneModelsView: View {
    let store: AfterwordStore
    @Bindable var settings: AfterwordSettings

    private var transcription: TranscriptionCoordinator? { store.transcription }

    var body: some View {
        let list = store.recordingModels
        Form {
            Section {
                ModelFrontierChart(list: list, inUse: store.recordingModelInUse)
            } header: {
                Text("Speed vs accuracy")
            } footer: {
                Text("Speed was measured inside the keyboard on short dictations; recordings run the same models in the app. Speeds under 100 ms count as a tie.")
            }

            Section {
                SpeechModelErrors(transcription: transcription)
                ForEach(list.visible) { choice in
                    PhoneModelRow(
                        choice: choice, list: list, isSelected: choice.ref == store.recordingModelInUse, transcription: transcription
                    ) {
                        settings.use(choice.ref)
                        Task { await transcription?.refreshEngines() }
                    }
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

}

private struct PhoneModelRow: View {
    let choice: ModelChoice
    let list: ModelChoiceList
    let isSelected: Bool
    let transcription: TranscriptionCoordinator?
    let onSelect: () -> Void

    private var ref: ASRModelRef { choice.ref }

    var body: some View {
        let isInstalled = transcription?.installedModels.contains(.speech(ref)) == true
        let progress = transcription?.downloadProgress(of: .speech(ref))
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Button(action: onSelect) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? libraryTint : Color.secondary)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 3) {
                            FitStack(alignment: .firstTextBaseline, spacing: 6, stackedSpacing: 2) {
                                Text(ref.displayName)
                                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                    .foregroundStyle(.primary)
                                Text(ref.preset?.approximateSize ?? "Built in")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let badge = modelFrontierBadge(choice) {
                                Pill(badge, symbol: "star.fill", tint: libraryTint)
                            }
                            ModelChoiceCaption(choice: choice, list: list)
                            if isInstalled {
                                Pill("Installed", symbol: "checkmark.circle.fill", tint: libraryTint)
                                    .padding(.top, 2)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if progress != nil {
                    ProgressView()
                        .frame(width: 44, height: 44)
                } else if ref != .appleSpeech {
                    ModelActionButton(name: ref.displayName, model: .speech(ref), isInstalled: isInstalled, transcription: transcription)
                }
            }

            if let progress { PercentProgress(value: progress) }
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

struct PhoneNotice: View {
    let notice: AppNotice

    init(_ notice: AppNotice) { self.notice = notice }

    init(_ message: String, symbol: String, tint: Color, dismiss: @escaping () -> Void) {
        notice = AppNotice(id: symbol, symbol: symbol, tint: tint, message: message, dismiss: dismiss)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label(notice.title ?? notice.message ?? "", systemImage: notice.symbol)
                    .font(notice.title == nil ? .subheadline : .subheadline.weight(.semibold))
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let dismiss = notice.dismiss {
                    Button("Dismiss message", systemImage: "xmark", action: dismiss)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .frame(width: 44, height: 44)
                }
            }
            if notice.title != nil, let message = notice.message {
                Text(message).caption().padding(.bottom, 8)
            }
            if let action = notice.action {
                HStack {
                    Button(action.label, action: action.run)
                    if let discard = notice.discard {
                        Button("Discard", role: .destructive, action: discard)
                    }
                }
                .buttonStyle(.bordered)
                .padding(.bottom, 12)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, notice.dismiss == nil ? 12 : 0)
        .background(notice.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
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

/// Its parts side by side where they fit, one under another where they don't (large text sizes).
struct FitStack<Content: View>: View {
    var alignment = VerticalAlignment.center
    var spacing: CGFloat = 8
    var stackedSpacing: CGFloat = 6
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: alignment, spacing: spacing) { content }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: stackedSpacing) { content }
        }
    }
}

extension View {
    /// A 44-point square around an icon that a button or menu shows alone.
    func iconButton() -> some View {
        labelStyle(.iconOnly)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    func permanentDeletionAlert(recording: Binding<StoredRecording?>, store: AfterwordStore) -> some View {
        alert(
            "Delete Recording Permanently?",
            isPresented: Binding(isPresent: recording),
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
