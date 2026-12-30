#if os(iOS)
import AfterwordCore
import SwiftUI

/// The way into the Private section, at the bottom of the recordings and of the notes.
struct PrivateRow: View {
    let section: PrivateSection
    let page: PrivateSection.Page

    var body: some View {
        Button {
            Task { if await section.unlock() { section.openPage = page } }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "lock").foregroundStyle(.secondary).frame(width: 24)
                Text("Private").foregroundStyle(.primary)
                Spacer(minLength: 8)
                if section.isUnlocking { ProgressView() }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(section.isUnlocking)
        .accessibilityIdentifier("private")
    }
}

/// The Private section over the rest of Afterword: its recordings and its notes.
struct PrivateTabs: View {
    let section: PrivateSection
    @State var page: PrivateSection.Page
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let store = section.store {
                TabView(selection: $page) {
                    Tab("Recordings", systemImage: "waveform", value: .recordings) {
                        PrivateRecordingsScreen(section: section, store: store) { dismiss() }
                    }
                    Tab("Notes", systemImage: "note.text", value: .notes) {
                        NotesTab(store: store, notes: store.notes) { dismiss() }
                    }
                }
                .onChange(of: store.recordingToShow) { _, id in
                    if id != nil { page = .recordings }
                }
                .onChange(of: store.notes.noteToShow) { _, id in
                    if id != nil { page = .notes }
                }
            } else {
                NavigationStack {
                    PrivateLockedView(section: section)
                        .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } } }
                }
            }
        }
        // Locked with a file open in Quick Look, the page would show what lies under it.
        .background(Color(.systemBackground).ignoresSafeArea())
        .tint(libraryTint)
        .privateSection(section, isInside: true)
    }
}

private struct PrivateRecordingsScreen: View {
    let section: PrivateSection
    @Bindable var store: AfterwordStore
    let close: () -> Void

    @State private var showsTrash = false
    @State private var path: [UUID] = []
    @State private var pendingDeletion: StoredRecording?

    var body: some View {
        let recordings = showsTrash ? store.filteredTrashedRecordings : store.filteredLiveRecordings
        let notices = [store.captureNotice].compactMap(\.self) + section.notices
        NavigationStack(path: $path) {
            List {
                if !store.trashedRecordings.isEmpty || showsTrash {
                    Picker("Recordings", selection: $showsTrash) {
                        Text("Recordings (\(store.liveRecordings.count))").tag(false)
                        Text("Trash (\(store.trashedRecordings.count))").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(Color.clear)
                }
                if !notices.isEmpty {
                    VStack(alignment: .leading, spacing: 8) { ForEach(notices) { PhoneNotice($0) } }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                ForEach(LibraryGrouping.byMonth(recordings) { $0.manifest }) { month in
                    Section(month.monthStart.formatted(.dateTime.month(.wide).year())) {
                        ForEach(month.rows) { row in
                            PhoneRecordingLink(store: store, recording: row.primary, paired: row.paired, pendingDeletion: $pendingDeletion)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(16)
            .overlay {
                if recordings.isEmpty {
                    if !store.searchQuery.allSatisfy(\.isWhitespace) {
                        ContentUnavailableView.search(text: store.searchQuery)
                    } else if showsTrash {
                        ContentUnavailableView("Trash is empty", systemImage: "trash")
                    } else {
                        ContentUnavailableView(
                            "No Private Recordings", systemImage: "lock",
                            description: Text("Record one here. To move one from your library, touch and hold it there.")
                        )
                    }
                }
            }
            .navigationTitle("Private")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $store.searchQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search private recordings")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done", action: close) }
                ToolbarItem(placement: .topBarTrailing) { PrivateLockButton(section: section, close: close) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PhoneRecordDock(store: store, isBusy: store.capture.isTransitioning) {
                    Task {
                        if store.capture.isRecording { await store.stopRecording() } else { await store.startRecording() }
                    }
                }
            }
            .navigationDestination(for: UUID.self) { PhoneRecordingDetail(store: store, id: $0) }
            .onChange(of: store.recordingToShow, initial: true) { _, id in
                guard let id else { return }
                store.recordingToShow = nil
                showsTrash = false
                path = [id]
            }
            .permanentDeletionAlert(recording: $pendingDeletion, store: store)
        }
    }
}

/// Locks the section now and leaves it.
struct PrivateLockButton: View {
    let section: PrivateSection
    let close: () -> Void

    var body: some View {
        Button("Lock", systemImage: "lock") {
            close()
            section.lock()
        }
        .accessibilityLabel("Lock Private")
    }
}
#endif
