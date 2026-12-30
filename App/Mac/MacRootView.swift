#if os(macOS)
import AfterwordCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Root

/// The slice of the library the sidebar shows: LIBRARY (All Recordings, Use for testing), SOURCES (automatic, from each
/// recording's origin), TAGS, and Trash.
private extension LibraryScope {
    var title: String {
        switch self {
        case .all: "All Recordings"
        case .testing: "Use for Testing"
        case .source(let source): source.displayName
        case .tag(let tag): "#\(tag)"
        case .trash: "Trash"
        }
    }

    var symbol: String {
        switch self {
        case .all: "waveform"
        case .testing: "flask"
        case .source(let source): source.symbol
        case .tag: "number"
        case .trash: "trash"
        }
    }

    var isTrash: Bool { self == .trash }
}

struct MacRootView: View {
    let library: AfterwordStore

    /// The Private section shows, in place of the library.
    @State private var isPrivate = false
    @State private var scope: LibraryScope = .all
    /// What shows of the notes, or nil while the recordings are shown.
    @State private var notesPlace: MacNotesPlace?
    @State private var openNote: UUID?
    @State private var selection: Set<UUID> = []
    @State private var renameTarget: StoredRecording?
    @State private var pendingPermanentDelete: [StoredRecording] = []
    /// The last recording selected on its own (`followSelection`).
    @State private var lastSelected: UUID?
    @State private var showsAudioImporter = false
    @State private var tagTarget: MacTagTarget?

    private var section: PrivateSection { library.privateSection }
    /// Whose recordings and notes show.
    private var store: AfterwordStore { isPrivate ? section.store ?? library : library }

    /// Everything in the current scope (before search), including captures folded under a paired row.
    private var scopeRecordings: [StoredRecording] {
        let base = scope.isTrash ? store.trashedRecordings : store.liveRecordings
        return base.filter { scope.includes($0.manifest) }
    }

    private var visibleRecordings: [StoredRecording] {
        let base = scope.isTrash ? store.filteredTrashedRecordings : store.filteredLiveRecordings
        return base.filter { scope.includes($0.manifest) }
    }

    /// The part of the selection the current scope, filter, and search show. Every action (Trash, Tag, Use for
    /// testing, ⌘ shortcuts) uses only this, never a recording a search has hidden.
    private var actionableSelection: Set<UUID> {
        LibrarySelection.actionable(selection, visible: visibleRecordings.map(\.id))
    }

    /// What the list shows: a change to it moves the selection along (`followSelection`).
    private struct Listing: Equatable {
        let isPrivate: Bool
        let scope: LibraryScope
        let query: String
        let recordings: [UUID]
        /// In the order on screen, paired captures folded under their row.
        let rows: [UUID]
    }

    var body: some View {
        // Worked out once and passed down: filtering a long library again for every use stalls the window.
        let visible = visibleRecordings
        let actionable = LibrarySelection.actionable(selection, visible: visible.map(\.id))
        let selected = visible.filter { actionable.contains($0.id) }
        let sections = LibraryGrouping.byMonth(visible) { $0.manifest }
        let listing = Listing(
            isPrivate: isPrivate, scope: scope, query: store.searchQuery,
            recordings: visible.map(\.id), rows: sections.flatMap { $0.rows.map(\.id) }
        )
        NavigationSplitView {
            MacLibrarySidebar(
                store: library,
                selection: Binding(
                    get: { MacSidebarItem(place: notesPlace.map { .notes($0) } ?? .recordings(scope), isPrivate: isPrivate) },
                    set: { item in
                        isPrivate = item.isPrivate
                        switch item.place {
                        case .recordings(let value): (scope, notesPlace) = (value, nil)
                        case .notes(let place): notesPlace = place
                        }
                    }
                ),
                canTag: !isPrivate && notesPlace == nil && !selected.isEmpty && !scope.isTrash,
                onAddTag: { presentTagSheet() },
                showPrivate: { Task { if await section.unlock() { (isPrivate, scope, notesPlace) = (true, .all, nil) } } }
            )
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
        } content: {
            Group {
                switch notesPlace {
                case nil:
                    MacRecordingList(
                        store: store,
                        scope: scope,
                        selection: $selection,
                        recordings: visible,
                        sections: sections,
                        actions: actions
                    )
                case .list(let filter)?: MacNotesList(store: store, filter: filter, open: $openNote)
                case .recentlyDeleted?: DeletedNotesList()
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // In Private it records straight into it.
                MacSidebarFooter(store: store, onImportAudio: { showsAudioImporter = true })
            }
            .navigationSplitViewColumnWidth(min: 300, ideal: 350, max: 520)
        } detail: {
            VStack(spacing: 0) {
                MacBannerStack(store: library, section: isPrivate ? section : nil)
                Group {
                    if notesPlace == nil {
                        detailContent(visible: visible, selected: selected)
                    } else if let openNote, store.notes.note(openNote) != nil {
                        MacNotePage(
                            store: store, noteID: openNote, openTopic: { notesPlace = .list(.topic($0)) },
                            onDeleted: { self.openNote = nil }
                        )
                        .id(openNote)
                    } else {
                        ContentUnavailableView(
                            "No Note Selected", systemImage: "note.text", description: Text("Choose a note from the list, or press ⌘N to write one.")
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .environment(store.notes)
        .searchable(
            text: Binding(get: { store.searchQuery }, set: { store.searchQuery = $0 }),
            prompt: isPrivate ? "Search Private" : notesPlace == nil ? "Search, or source:jpr tag:meetings" : "Search notes and recordings"
        )
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Note", systemImage: "square.and.pencil", action: createNote)
                    .keyboardShortcut("n", modifiers: [.command])
                    .help("New Note (⌘N)")
            }
            if notesPlace == nil {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        presentTagSheet()
                    } label: {
                        Label("Tag…", systemImage: "number")
                    }
                    .disabled(selected.isEmpty || scope.isTrash)
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                    .help("Tag the selected recordings (⇧⌘T)")
                }
            }
            if notesPlace == nil, !isPrivate {
                ToolbarItemGroup(placement: .primaryAction) {
                    let allMarked = !selected.isEmpty && selected.allSatisfy(\.manifest.isMarkedForTesting)
                    Button {
                        let ids = actionableSelection
                        Task { await store.setTesting(ids: ids, marked: !allMarked) }
                    } label: {
                        Label(allMarked ? "Don’t Use for Testing" : "Use for Testing", systemImage: allMarked ? "flask.fill" : "flask")
                    }
                    .disabled(selected.isEmpty || scope.isTrash)
                    .help("Mark the selected recordings as usable for test excerpts")

                    Button {
                        showsAudioImporter = true
                    } label: {
                        if store.isImportingAudio {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Import Audio or Video…", systemImage: "square.and.arrow.down")
                        }
                    }
                    .disabled(store.isImportingAudio)
                    .keyboardShortcut("i", modifiers: [.command])
                    .help("Import Audio or Video… (⌘I)")
                }
            }
        }
        .mediaImporter(isPresented: $showsAudioImporter, store: library) { show($0, inPrivate: false) }
        .privateSection(section, isInside: isPrivate)
        .onChange(of: isPrivate) { section.isShowing = isPrivate }
        .onChange(of: section.store == nil) { _, isLocked in
            guard isLocked, isPrivate else { return }
            (isPrivate, scope, notesPlace, openNote) = (false, .all, nil, nil)
            // What is asked about a private recording says what it is called.
            (renameTarget, tagTarget, pendingPermanentDelete) = (nil, nil, [])
        }
        .onAppear(perform: ensureValidSelection)
        .onChange(of: selection) { _, new in
            if new.count == 1 { lastSelected = new.first }
        }
        .onChange(of: listing, followSelection)
        .onChange(of: library.recordingToShow) { _, id in
            guard let id else { return }
            library.recordingToShow = nil
            show(id, inPrivate: false)
        }
        .onChange(of: section.store?.recordingToShow) { _, id in
            guard let id else { return }
            section.store?.recordingToShow = nil
            show(id, inPrivate: true)
        }
        .onChange(of: library.notes.noteToShow) { _, id in
            guard let id else { return }
            library.notes.noteToShow = nil
            showNote(id, inPrivate: false)
        }
        .onChange(of: section.store?.notes.noteToShow) { _, id in
            guard let id else { return }
            section.store?.notes.noteToShow = nil
            showNote(id, inPrivate: true)
        }
        .notesAlert(store.notes)
        .sheet(item: $renameTarget) { recording in
            MacRenameSheet(
                heading: "Rename Recording", field: "Title", prompt: AfterwordFormatters.defaultTitle(for: recording.manifest),
                note: "Leave empty to use the default title.", confirm: "Rename", name: recording.manifest.title ?? ""
            ) { title in
                Task { await store.renameRecording(id: recording.id, title: title ?? "") }
            }
        }
        .sheet(item: $tagTarget) { target in
            MacTagSheet(
                recordings: (store.liveRecordings + store.trashedRecordings).filter { target.ids.contains($0.id) },
                knownTags: store.libraryCounts.tags
            ) { adding, removing in
                Task { await store.updateTags(ids: target.ids, adding: adding, removing: removing) }
            }
        }
        .alert(
            "Delete Permanently?",
            isPresented: Binding(
                get: { !pendingPermanentDelete.isEmpty },
                set: { if !$0 { pendingPermanentDelete = [] } }
            ),
            presenting: pendingPermanentDelete
        ) { recordings in
            Button("Delete Permanently", role: .destructive) {
                Task { await store.deletePermanently(ids: Set(recordings.map(\.id))) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { recordings in
            let subject = recordings.count == 1
                ? "“\(AfterwordFormatters.displayTitle(for: recordings[0].manifest))” and its"
                : "\(recordings.count) recordings and their"
            Text("\(subject) audio and transcripts will be removed from all your devices. This can’t be undone.")
        }
    }

    @ViewBuilder
    private func detailContent(visible: [StoredRecording], selected: [StoredRecording]) -> some View {
        VStack(spacing: 0) {
            if store.capture.isRecording, let live = store.liveRecordingTranscriber,
               live.isActive || live.statusNote != nil {
                MacLiveRecordingPanel(live: live)
                Divider()
            }
            if selected.count == 1, let recording = selected.first {
                MacRecordingDetailView(
                    store: store,
                    recording: recording,
                    isTrash: scope.isTrash,
                    actions: actions
                )
                .id(recording.id)
            } else if selected.count > 1 {
                MacMultipleSelectionView(
                    store: store,
                    recordings: Set(selected.map(\.id)),
                    isTrash: scope.isTrash,
                    onTag: { presentTagSheet() },
                    onTesting: { marked in
                        let ids = actionableSelection
                        Task { await store.setTesting(ids: ids, marked: marked) }
                    },
                    onTrash: {
                        let ids = actionableSelection
                        selection.subtract(ids)
                        Task { await store.trashRecordings(ids: ids) }
                    }
                )
            } else if scopeRecordings.isEmpty {
                switch scope {
                case .all where isPrivate:
                    ContentUnavailableView(
                        "No Private Recordings",
                        systemImage: "lock",
                        description: Text("Record one here. To move one from your library, Control-click it there.")
                    )
                case .all:
                    ContentUnavailableView {
                        Label("No Recordings Yet", systemImage: "waveform")
                    } description: {
                        Text("Record on this Mac, your iPhone, or Apple Watch. Recordings sync here automatically and are transcribed locally.")
                    } actions: {
                        HStack(spacing: 10) {
                            Button {
                                Task { await store.startRecording() }
                            } label: {
                                Label("Start Recording", systemImage: "record.circle")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .disabled(store.capture.isRecording)

                            Button {
                                showsAudioImporter = true
                            } label: {
                                Label("Import Audio or Video…", systemImage: "square.and.arrow.down")
                            }
                            .disabled(store.isImportingAudio)
                        }
                    }
                case .trash:
                    ContentUnavailableView(
                        "Recently Deleted is Empty",
                        systemImage: "trash",
                        description: Text("Recordings you delete stay here for 30 days, then they’re permanently removed from all your devices.")
                    )
                case .testing:
                    ContentUnavailableView(
                        "Nothing Marked for Testing",
                        systemImage: "flask",
                        description: Text("Select recordings and choose Use for Testing. Imported recordings start unmarked.")
                    )
                case .source, .tag:
                    ContentUnavailableView(scope.title, systemImage: scope.symbol, description: Text("No recordings here."))
                }
            } else if visible.isEmpty {
                // The list may still show notes that match.
                ContentUnavailableView(
                    "No Recordings Found", systemImage: "magnifyingglass", description: Text("No recording matches “\(store.searchQuery)”.")
                )
            } else {
                ContentUnavailableView(
                    "No Recording Selected",
                    systemImage: "text.below.photo",
                    description: Text("Choose a recording from the list to play it and read its transcript.")
                )
            }
        }
    }

    private var actions: MacRecordingActions {
        MacRecordingActions(
            rename: { renameTarget = $0 },
            requestPermanentDelete: { pendingPermanentDelete = $0 },
            select: { id in
                if !store.liveRecordings.contains(where: { $0.id == id }) { return }
                show(id, inPrivate: isPrivate)
            },
            tag: { ids in tagTarget = MacTagTarget(ids: ids) }
        )
    }

    private func presentTagSheet() {
        let ids = actionableSelection
        guard !ids.isEmpty, !scope.isTrash else { return }
        tagTarget = MacTagTarget(ids: ids)
    }

    private func ensureValidSelection() {
        // Drop anything the scope, filter, or search hides, so nothing invisible stays selected.
        let valid = actionableSelection
        if !valid.isEmpty {
            if valid != selection { selection = valid }
            return
        }
        selection = visibleRecordings.first.map { [$0.id] } ?? []
    }

    /// When the one selected recording leaves the list (trashed, restored, deleted), selects the row now in its place, so
    /// a second click never acts on a recording far away from it. Any other change keeps what is still shown (also a
    /// selection made together with the scope change: Follow-up link, import).
    private func followSelection(from old: Listing, to new: Listing) {
        guard old.isPrivate == new.isPrivate, old.scope == new.scope, old.query == new.query, selection.count <= 1,
              let gone = selection.first ?? lastSelected, !new.recordings.contains(gone),
              let index = old.rows.firstIndex(of: gone), let last = new.rows.indices.last else {
            return ensureValidSelection()
        }
        selection = [new.rows[min(index, last)]]
    }

    /// Explicit navigation to a recording: clear a search that would hide it, then select it.
    private func show(_ id: UUID, inPrivate: Bool) {
        isPrivate = inPrivate
        if !store.searchQuery.isEmpty {
            store.searchQuery = ""
        }
        selection = [id]
        scope = .all
        notesPlace = nil
    }

    /// Opens a note, in the list that shows if it is there too, else in All Notes.
    private func showNote(_ id: UUID, inPrivate: Bool) {
        if isPrivate != inPrivate { (isPrivate, notesPlace) = (inPrivate, nil) }
        let binder = store.notes.binder
        if !store.searchQuery.isEmpty, !binder.search(store.searchQuery).contains(where: { $0.id == id }) {
            store.searchQuery = ""
        }
        let isListed = if case .list(let filter)? = notesPlace { binder.notes(filter).contains { $0.id == id } } else { false }
        // A sub-note opens beside whichever list shows.
        if !isListed, notesPlace == nil || binder.notes[id]?.parentID == nil { notesPlace = .list(.all) }
        openNote = id
    }

    /// A new note, in the topic that shows.
    private func createNote() {
        store.searchQuery = ""
        var topicID: UUID?
        if case .list(.topic(let id))? = notesPlace { topicID = id } else { notesPlace = .list(.all) }
        openNote = store.notes.createNote(inTopic: topicID)
    }
}

/// Callbacks for actions that need root-level presentation state (sheets, alerts, selection).
struct MacRecordingActions {
    let rename: (StoredRecording) -> Void
    let requestPermanentDelete: ([StoredRecording]) -> Void
    let select: (UUID) -> Void
    let tag: (Set<UUID>) -> Void
}

struct MacTagTarget: Identifiable {
    let id = UUID()
    let ids: Set<UUID>
}

// MARK: - Sidebar (Library / Sources / Tags / Trash)

private struct MacLibrarySidebar: View {
    let store: AfterwordStore
    @Binding var selection: MacSidebarItem
    let canTag: Bool
    let onAddTag: () -> Void
    let showPrivate: () -> Void

    var body: some View {
        let counts = store.libraryCounts
        List(selection: Binding<MacSidebarItem?>(get: { selection }, set: { if let item = $0 { selection = item } })) {
            Section("Library") {
                row(.all, count: counts.all)
                row(.testing, count: counts.testing)
            }
            Section("Sources") {
                ForEach(counts.visibleSources) { source in
                    row(.source(source), count: counts.bySource[source] ?? 0)
                }
            }
            Section {
                ForEach(counts.tags, id: \.self) { tag in
                    row(.tag(tag), count: counts.byTag[tag] ?? 0)
                }
            } header: {
                HStack {
                    Text("Tags")
                    Spacer()
                    Button(action: onAddTag) {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .disabled(!canTag)
                    .help(canTag ? "Tag the selected recordings" : "Select recordings to tag them")
                    .accessibilityLabel("Add Tag")
                }
            }
            Section {
                row(.trash, count: store.trashedRecordings.count)
            }
            MacNotesSidebarSection(notes: store.notes)
            MacPrivateSidebarSection(section: store.privateSection, show: showPrivate)
        }
        .listStyle(.sidebar)
    }

    private func row(_ value: LibraryScope, count: Int) -> some View {
        Label(value.title, systemImage: value.symbol)
            .badge(count)
            .tag(MacSidebarItem(place: .recordings(value)))
            .accessibilityLabel("\(value.title), \(count) recordings")
    }
}

// MARK: - Recording list (grouped by month of recording date)

private struct MacRecordingList: View {
    let store: AfterwordStore
    let scope: LibraryScope
    @Binding var selection: Set<UUID>
    let recordings: [StoredRecording]
    let sections: [LibraryMonthSection<StoredRecording>]
    let actions: MacRecordingActions

    var body: some View {
        let query = store.searchQuery
        let search = TranscriptSearch(query: query)
        let foundNotes = scope.isTrash || query.allSatisfy(\.isWhitespace) ? [] : store.notes.binder.search(query)
        List(selection: $selection) {
            ForEach(sections) { section in
                Section {
                    ForEach(section.rows) { row in
                        MacRecordingRow(
                            store: store,
                            recording: row.primary,
                            paired: row.paired,
                            isTrash: scope.isTrash,
                            search: search
                        )
                        .tag(row.primary.id)
                        .contextMenu { contextMenu(for: row.primary, paired: row.paired) }
                    }
                } header: {
                    Text(section.monthStart.formatted(.dateTime.month(.wide).year()))
                        .font(.caption.weight(.semibold))
                        .textCase(.uppercase)
                }
            }
            MacNoteResults(notes: store.notes, found: foundNotes, query: query)
        }
        .listStyle(.inset)
        .navigationTitle(!store.isPrivate ? scope.title : scope.isTrash ? "Deleted Private Recordings" : "Private Recordings")
        .overlay {
            if recordings.isEmpty, foundNotes.isEmpty {
                emptyState
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        let hasQuery = !store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(spacing: 6) {
            Image(systemName: hasQuery ? "magnifyingglass" : scope.symbol)
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text(hasQuery ? "No Matches" : (scope.isTrash ? "Nothing Deleted" : "No Recordings"))
                .font(.headline)
                .foregroundStyle(.secondary)
            if scope.isTrash && !hasQuery {
                Text("Deleted recordings stay here for 30 days.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .multilineTextAlignment(.center)
        .padding()
    }

    /// Acts on the visible part of the selection when the clicked row is in it, else on the clicked row.
    private func targets(_ recording: StoredRecording) -> Set<UUID> {
        selection.contains(recording.id)
            ? LibrarySelection.actionable(selection, visible: recordings.map(\.id))
            : [recording.id]
    }

    @ViewBuilder
    private func contextMenu(for recording: StoredRecording, paired: [StoredRecording]) -> some View {
        let transcript = recording.preferredTranscript(preferredEngineID: store.resolvedDefaultEngineID)
        let copyTranscript = Button("Copy Transcript", systemImage: "doc.on.doc") {
            if let transcript { store.copyToClipboard(transcript.plainText) }
        }
        .disabled(transcript == nil)
        if !scope.isTrash {
            Button("Rename…", systemImage: "pencil") { actions.rename(recording) }
            if let transcript, !transcript.segments.isEmpty {
                Button("Generate Title", systemImage: "sparkles") {
                    store.generateTitle(recordingID: recording.id, engineID: transcript.engine)
                }
                .disabled(store.titleJob(for: recording.id)?.isRunning == true)
            }
            Button("Tag…", systemImage: "number") { actions.tag(targets(recording)) }
            if !store.isPrivate {
                Button(
                    recording.manifest.isMarkedForTesting ? "Don’t Use for Testing" : "Use for Testing",
                    systemImage: "flask"
                ) {
                    let ids = targets(recording)
                    let mark = !recording.manifest.isMarkedForTesting
                    Task { await store.setTesting(ids: ids, marked: mark) }
                }
            }
            ForEach(paired) { other in
                Button("Show Paired Capture (\(other.manifest.captureDevice.displayName))", systemImage: "rectangle.on.rectangle") {
                    selection = [other.id]
                }
            }
            copyTranscript
            Divider()
            MoveAcrossButton(store: store, recordings: targets(recording))
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                let ids = targets(recording)
                Task { await store.trashRecordings(ids: ids) }
            }
        } else {
            Button("Restore", systemImage: "arrow.uturn.backward") {
                let ids = targets(recording)
                Task { await store.restoreRecordings(ids: ids) }
            }
            copyTranscript
            Divider()
            Button("Delete Permanently…", systemImage: "trash.slash", role: .destructive) {
                let ids = targets(recording)
                actions.requestPermanentDelete(recordings.filter { ids.contains($0.id) })
            }
        }
    }
}

private struct MacMultipleSelectionView: View {
    let store: AfterwordStore
    let recordings: Set<UUID>
    let isTrash: Bool
    let onTag: () -> Void
    let onTesting: (Bool) -> Void
    let onTrash: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("\(recordings.count) Recordings Selected", systemImage: "square.stack")
        } description: {
            Text(isTrash ? "Restore or delete them from the list’s context menu." : "Tag them, or move them.")
        } actions: {
            if !isTrash {
                HStack(spacing: 10) {
                    Button("Tag…", systemImage: "number", action: onTag)
                    if !store.isPrivate {
                        Button("Use for Testing", systemImage: "flask") { onTesting(true) }
                        Button("Don’t Use for Testing") { onTesting(false) }
                    }
                    MoveAcrossButton(store: store, recordings: recordings)
                    Button("Move to Trash", systemImage: "trash", role: .destructive, action: onTrash)
                }
            }
        }
    }
}

/// Add or remove tags on one or more recordings. A tag shown checked is on every selected recording; a dash
/// means some have it.
private struct MacTagSheet: View {
    let recordings: [StoredRecording]
    let knownTags: [String]
    let onSave: (_ adding: [String], _ removing: [String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var newTag = ""
    @State private var states: [String: Bool?] = [:]

    private var allTags: [String] {
        Array(Set(knownTags).union(states.keys)).sorted()
    }

    private func initialState(_ tag: String) -> Bool? {
        let having = recordings.filter { ($0.manifest.tags ?? []).contains(tag) }.count
        if having == 0 { return false }
        return having == recordings.count ? true : nil
    }

    private func state(_ tag: String) -> Bool? {
        if let explicit = states[tag] { return explicit }
        return initialState(tag)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(recordings.count == 1 ? "Tags" : "Tags for \(recordings.count) Recordings")
                .font(.headline)
            HStack {
                TextField("New tag", text: $newTag)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addNewTag)
                Button("Add", action: addNewTag)
                    .disabled(RecordingTags.normalize(newTag) == nil)
            }
            if allTags.isEmpty {
                Text("No tags yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(allTags, id: \.self) { tag in
                            Toggle(isOn: Binding(
                                get: { state(tag) ?? false },
                                set: { states[tag] = .some($0) }
                            )) {
                                HStack(spacing: 4) {
                                    Text("#\(tag)")
                                    if state(tag) == nil {
                                        Text("(some)").foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    addNewTag()
                    var adding: [String] = []
                    var removing: [String] = []
                    for (tag, value) in states {
                        guard let value, value != initialState(tag) else { continue }
                        if value { adding.append(tag) } else { removing.append(tag) }
                    }
                    onSave(adding, removing)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func addNewTag() {
        guard let tag = RecordingTags.normalize(newTag) else { return }
        states[tag] = .some(true)
        newTag = ""
    }
}

private struct MacRecordingRow: View {
    let store: AfterwordStore
    let recording: StoredRecording
    var paired: [StoredRecording] = []
    let isTrash: Bool
    let search: TranscriptSearch?

    private var manifest: RecordingManifest { recording.manifest }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: AfterwordFormatters.sfSymbol(for: manifest))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(AfterwordFormatters.displayTitle(for: manifest))
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if manifest.isMarkedForTesting {
                        Image(systemName: "flask.fill")
                            .font(.caption2)
                            .foregroundStyle(.teal)
                            .help("Use for testing")
                    }
                    Spacer(minLength: 4)
                    Text(AfterwordFormatters.duration(milliseconds: manifest.durationMs))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    Text(dateText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Text(LibraryOriginDescription.line(for: manifest))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if manifest.endReason == .interrupted {
                        Pill("Interrupted", symbol: "exclamationmark.triangle.fill", tint: .orange)
                    } else if manifest.endReason == .recovered {
                        Pill("Recovered", symbol: "arrow.counterclockwise", tint: .orange)
                            .help("Saved after the app stopped unexpectedly while recording")
                    }
                    if manifest.continuationOf != nil {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .help("Follow-up recording")
                    }
                }

                if !paired.isEmpty || !(manifest.tags ?? []).isEmpty {
                    HStack(spacing: 4) {
                        if !paired.isEmpty {
                            Pill("Paired · " + paired.map(\.manifest.captureDevice.displayName).joined(separator: ", "),
                                symbol: "rectangle.on.rectangle",
                                tint: .accentColor
                            )
                            .help("The same event, also captured on another device (kept as its own recording)")
                        }
                        ForEach(manifest.tags ?? [], id: \.self) { tag in
                            Text("#\(tag)")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary.opacity(0.6), in: Capsule())
                        }
                    }
                    .lineLimit(1)
                }

                statusLine
            }
        }
        .padding(.vertical, 4)
    }

    /// "Dec 12" in the current year, "Mar 3, 2025" otherwise; the month header already groups by month.
    private var dateText: String {
        let calendar = Calendar.current
        if calendar.isDate(manifest.createdAt, equalTo: Date(), toGranularity: .year) {
            return manifest.createdAt.formatted(.dateTime.month(.abbreviated).day())
        }
        return manifest.createdAt.formatted(.dateTime.month(.abbreviated).day().year())
    }

    @ViewBuilder
    private var statusLine: some View {
        if isTrash, let trashedAt = manifest.trashedAt {
            let days = AfterwordFormatters.daysRemainingInTrash(trashedAt: trashedAt)
            Pill(days == 1 ? "1 day left" : "\(days) days left",
                symbol: "clock",
                tint: days <= 3 ? .red : .secondary
            )
        } else {
            let status = store.status(for: recording)
            switch status {
            case .transcribing, .downloadingAudio:
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text(status == .transcribing ? "Transcribing…" : "Downloading audio…")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            case .transcriptionFailed, .missingLanguageModel:
                HStack(spacing: 5) {
                    Circle().fill(.red).frame(width: 6, height: 6)
                    Text(status.label)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            case .transcriptReady:
                if let search, let match = search.firstMatch(in: recording, preferredEngineID: store.resolvedDefaultEngineID) {
                    SearchMatchText(search: search, match: match)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if let snippet = previewSnippet {
                    Text(snippet)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                } else {
                    Pill("Empty transcript", symbol: "text.alignleft", tint: .secondary)
                }
            default:
                if !recording.hasLocalAudio {
                    Label("In iCloud", systemImage: "icloud")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else if store.isTranscribedAutomatically(recording) {
                    Label("Queued to transcribe", systemImage: "hourglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(manifest.isBulkImport ? "Imported · no Afterword transcript yet" : "No transcript")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var previewSnippet: String? {
        let text = recording.preferredTranscript(preferredEngineID: store.resolvedDefaultEngineID)?.excerpt(220)
        return text?.isEmpty == false ? text : nil
    }
}

private struct MacSidebarFooter: View {
    let store: AfterwordStore
    let onImportAudio: () -> Void

    private var isSyncing: Bool { store.syncStatus == .syncing }

    var body: some View {
        VStack(spacing: 10) {
            if store.capture.isRecording {
                HStack(spacing: 10) {
                    MacRecordingDot()
                    RecordingClock(capture: store.capture) { elapsed in
                        Text(elapsed)
                            .font(.system(.body, design: .monospaced).weight(.medium))
                            .contentTransition(.numericText())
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
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(store.capture.isTransitioning)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .help("Stop recording (⇧⌘R)")
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else {
                MacRecordButton(store: store)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .help("Start recording on this Mac (⇧⌘R)")
                if let calls = store.calls, calls.available != nil {
                    MacRecordCallButton(store: store, calls: calls)
                }
            }

            if !store.isPrivate {
                HStack(spacing: 6) {
                    MacSyncStatusIcon(status: store.syncStatus)
                    Text(store.syncStatus.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(store.syncStatus.label)
                    Spacer(minLength: 4)
                    Button(action: onImportAudio) {
                        if store.isImportingAudio {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "square.and.arrow.down")
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(store.isImportingAudio)
                    .accessibilityLabel("Import Audio or Video")
                    .help("Import Audio or Video… (⌘I)")

                    Button {
                        Task { await store.syncNow() }
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isSyncing)
                    .accessibilityLabel("Sync Now")
                    .help("Sync Now")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .animation(.snappy(duration: 0.25), value: store.capture.isRecording)
    }
}

// MARK: - Banners

private struct MacBannerStack: View {
    let store: AfterwordStore
    /// The Private section, while it shows.
    let section: PrivateSection?
    @State private var confirmsResumeSync = false

    var body: some View {
        let notices = store.notices(resumeSync: { confirmsResumeSync = true }) {
            Task { await store.startFollowUpAfterInterruption() }
        } + (section?.notices ?? [])
        VStack(spacing: 8) {
            ForEach(notices) { MacBanner(notice: $0) }
        }
        .padding(.horizontal, 16)
        .padding(.top, notices.isEmpty ? 0 : 12)
        .animation(.snappy(duration: 0.25), value: notices.isEmpty)
        .resumeSyncDialog(isPresented: $confirmsResumeSync, store: store)
    }
}

private struct MacBanner: View {
    let notice: AppNotice

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: notice.symbol)
                .foregroundStyle(notice.tint)
                .font(.body)
            Text(notice.message ?? "")
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            if let action = notice.action {
                Button(action.label, action: action.run)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(notice.tint)
            }
            if let dismiss = notice.dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
                .help("Dismiss")
            }
        }
        .tintedCard(notice.tint)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

private extension View {
    /// The box a banner or a transcription's progress sits in.
    func tintedCard(_ tint: Color) -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tint.opacity(0.25), lineWidth: 0.5)
            )
    }
}

// MARK: - Detail

private struct MacRecordingDetailView: View {
    let store: AfterwordStore
    let recording: StoredRecording
    let isTrash: Bool
    let actions: MacRecordingActions

    @State private var selectedEngineID: String?
    @State private var isComparingEngines = false
    @State private var compareEngineID: String?
    /// Where the library's search found its words in this transcript.
    @State private var matches: TranscriptMatches?
    @State private var copied: TranscriptExportFormat?
    @State private var exportError: String?
    @State private var copyResetTask: Task<Void, Never>?
    @State private var isHoveringTitle = false
    @State private var savingToNote: RecordingExcerpt?

    private var manifest: RecordingManifest { recording.manifest }

    /// Other recordings of the same event (same capture group), e.g. the Watch and iPhone halves of one meeting.
    private var pairedCaptures: [StoredRecording] {
        LibraryGrouping.pairedCaptures(of: manifest, in: store.liveRecordings) { $0.manifest }
    }

    private var transcripts: [Transcript] {
        recording.transcriptsByEngine.values.sorted {
            AfterwordFormatters.engineDisplayName(for: $0.engine)
                < AfterwordFormatters.engineDisplayName(for: $1.engine)
        }
    }

    private var selectedTranscript: Transcript? {
        if let selectedEngineID, let exact = recording.transcriptsByEngine[selectedEngineID] {
            return exact
        }
        return recording.preferredTranscript(preferredEngineID: store.resolvedDefaultEngineID)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                header
                MacPlayerBar(store: store, recording: recording)
                MacTranscriptionBar(
                    store: store,
                    recording: recording,
                    isTrash: isTrash,
                    transcripts: transcripts,
                    selectedTranscript: selectedTranscript,
                    selectedEngineID: Binding(
                        get: { selectedTranscript?.engine },
                        set: { selectedEngineID = $0 }
                    ),
                    isComparing: $isComparingEngines
                )
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Divider()

            if isComparingEngines, transcripts.count >= 2, let base = selectedTranscript {
                let resolvedOther = transcripts.first { $0.engine == compareEngineID && $0.engine != base.engine }
                    ?? transcripts.first { $0.engine != base.engine }
                    ?? base
                MacTranscriptDiffView(
                    store: store,
                    transcripts: transcripts,
                    baseEngineID: Binding(
                        get: { base.engine },
                        set: { selectedEngineID = $0 }
                    ),
                    compareEngineID: Binding(
                        get: { resolvedOther.engine },
                        set: { compareEngineID = $0 }
                    ),
                    baseTranscript: base,
                    compareTranscript: resolvedOther
                )
            } else {
                if matches != nil {
                    TranscriptMatchBar(store: store, recording: recording, matches: $matches)
                        .controlSize(.small)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 8)
                    Divider()
                }
                MacTranscriptReader(
                    store: store,
                    recording: recording,
                    transcript: selectedTranscript,
                    matches: matches,
                    isTrash: isTrash
                )
            }
        }
        .findsLibrarySearch(
            store: store, recording: recording, transcript: selectedTranscript,
            selectedEngineID: $selectedEngineID, matches: $matches
        )
        .onChange(of: transcripts.count) { _, newCount in
            if newCount < 2 { isComparingEngines = false }
        }
        .navigationTitle(AfterwordFormatters.displayTitle(for: manifest))
        .navigationSubtitle(manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
        .onDisappear { copyResetTask?.cancel() }
        .exportErrorAlert($exportError)
        .notePicker($savingToNote, store: store)
    }

    // MARK: Header

    private var header: some View {
        let titleJob = store.titleJob(for: recording.id)
        let hasCustomTitle = !(manifest.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(AfterwordFormatters.displayTitle(for: manifest))
                        .font(.title2.weight(.semibold))
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .onTapGesture(count: 2) {
                            if !isTrash { actions.rename(recording) }
                        }
                    if !isTrash {
                        Button {
                            actions.rename(recording)
                        } label: {
                            Image(systemName: "pencil")
                                .font(.callout)
                        }
                        .buttonStyle(.borderless)
                        .opacity(isHoveringTitle ? 0.95 : 0.35)
                        .help("Rename")

                        if hasCustomTitle, titleJob?.isRunning != true,
                           let transcript = selectedTranscript, !transcript.segments.isEmpty {
                            Button("Generate Title", systemImage: "sparkles") {
                                store.generateTitle(recordingID: recording.id, engineID: transcript.engine)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .opacity(isHoveringTitle ? 0.95 : 0.4)
                            .help("Generate Title from Transcript")
                        }
                    }
                }
                .onHover { isHoveringTitle = $0 }

                Spacer(minLength: 12)
                headerActions
            }

            if let error = titleJob?.error {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Dismiss") { store.dismissTitleError(recordingID: recording.id) }
                        .controlSize(.small)
                }
                .tintedCard(.orange)
            }

            MacFlowLayout(spacing: 10) {
                HStack(spacing: 8) {
                    let origin = AfterwordFormatters.origin(of: manifest)
                    Label(origin.text, systemImage: origin.symbol)
                    Text("·").foregroundStyle(.tertiary)
                    Text(manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
                    Text("·").foregroundStyle(.tertiary)
                    Text(AfterwordFormatters.duration(milliseconds: manifest.durationMs)).monospacedDigit()
                    Text("·").foregroundStyle(.tertiary)
                    Text(AfterwordFormatters.byteSize(manifest.audioByteCount))
                }
                .font(.callout)
                .foregroundStyle(.secondary)

                if !isTrash {
                    if titleJob?.isRunning == true {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text("Generating title…").foregroundStyle(.secondary)
                            Button("Cancel") { store.cancelTitleGeneration(recordingID: recording.id) }
                                .buttonStyle(.borderless)
                        }
                        .font(.caption)
                        .fixedSize()
                    } else if !hasCustomTitle, let transcript = selectedTranscript, !transcript.segments.isEmpty {
                        Button("Generate Title", systemImage: "sparkles") {
                            store.generateTitle(recordingID: recording.id, engineID: transcript.engine)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        .help("Generate a short topic title from the transcript")
                    }
                }
            }

            if manifest.endReason != .userStopped || manifest.continuationOf != nil || !recording.hasLocalAudio
                || !(manifest.tags ?? []).isEmpty || manifest.isMarkedForTesting || !pairedCaptures.isEmpty {
                MacFlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(manifest.tags ?? [], id: \.self) { tag in
                        MacChip(text: "#\(tag)", symbol: "number")
                    }
                    if manifest.isMarkedForTesting {
                        MacChip(text: "Use for testing", symbol: "flask.fill", tint: .teal)
                    }
                    ForEach(pairedCaptures) { other in
                        Button {
                            actions.select(other.id)
                        } label: {
                            MacChip(text: "Paired capture · \(other.manifest.captureDevice.displayName)", symbol: "rectangle.on.rectangle", tint: .accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Show the same event captured on another device")
                    }
                    switch manifest.endReason {
                    case .interrupted:
                        MacChip(text: "Interrupted", symbol: "exclamationmark.triangle.fill", tint: .orange)
                    case .recovered:
                        MacChip(text: "Recovered after crash", symbol: "bandage.fill", tint: .orange)
                    case .userStopped:
                        EmptyView()
                    }
                    if let parentID = manifest.continuationOf {
                        let parentExists = store.liveRecordings.contains { $0.id == parentID }
                        Button {
                            actions.select(parentID)
                        } label: {
                            MacChip(
                                text: parentExists ? "Follow-up · Show original" : "Follow-up recording",
                                symbol: "arrow.turn.down.right",
                                tint: .accentColor
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(!parentExists)
                        .help(parentExists ? "Show the recording this continues" : "Continues an earlier recording")
                    }
                    if !recording.hasLocalAudio {
                        MacChip(text: "Audio in iCloud", symbol: "icloud")
                    }
                }
            }

            if isTrash, let trashedAt = manifest.trashedAt {
                let days = AfterwordFormatters.daysRemainingInTrash(trashedAt: trashedAt)
                Label(
                    days == 0
                        ? "This recording will be permanently deleted soon."
                        : "This recording will be permanently deleted in \(days) \(days == 1 ? "day" : "days").",
                    systemImage: "clock.badge.exclamationmark"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var headerActions: some View {
        let hasText = !(selectedTranscript?.segments.isEmpty ?? true)
        HStack(spacing: 8) {
            Button {
                copy(.plain)
            } label: {
                Label(
                    copied == .plain ? "Copied" : "Copy",
                    systemImage: copied == .plain ? "checkmark" : "doc.on.doc"
                )
            }
            .buttonStyle(.bordered)
            .fixedSize()
            .disabled(!hasText)
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .help("Copy plain text transcript (⇧⌘C)")
            .animation(.snappy(duration: 0.2), value: copied)

            Menu {
                Section("Copy As") {
                    ForEach(TranscriptExportFormat.allCases, id: \.self) { format in
                        Button(format.title, systemImage: format.symbol) { copy(format) }
                    }
                }
                Section("Export File") {
                    ForEach(TranscriptExportFormat.allCases, id: \.self) { format in
                        Button("\(format.title) (.\(format.fileExtension))…", systemImage: "square.and.arrow.up") { export(format) }
                    }
                }
            } label: {
                Label(
                    (copied != nil && copied != .plain) ? "Copied" : "Export",
                    systemImage: (copied != nil && copied != .plain) ? "checkmark" : "square.and.arrow.up"
                )
            }
            .menuStyle(.borderedButton)
            .fixedSize()
            .disabled(!hasText)
            .help("Copy formatted text or save as SRT, VTT, Markdown, or JSON")
            .animation(.snappy(duration: 0.2), value: copied)

            if isTrash {
                Button {
                    Task { await store.restoreRecordings(ids: [recording.id]) }
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                .help("Restore to Library")
                Button(role: .destructive) {
                    actions.requestPermanentDelete([recording])
                } label: {
                    Label("Delete Permanently", systemImage: "trash.slash")
                }
                .tint(.red)
                .help("Delete permanently from all devices")
            } else {
                Menu {
                    SaveToNoteButtons(store: store, excerpt: { RecordingExcerpt(recording, transcript: selectedTranscript) }, choosing: $savingToNote)
                } label: {
                    Label("Save to Note", systemImage: "note.text.badge.plus")
                }
                .menuStyle(.borderedButton)
                .fixedSize()
                .help("Save the transcript and audio to a note")

                // No ⌘⌫ shortcut here: it would fire while editing the search field and trash the selection.
                Button(role: .destructive) {
                    Task { await store.trashRecordings(ids: [recording.id]) }
                } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("Move to Trash")
                .help("Move to Trash")
            }
        }
    }

    private func copy(_ format: TranscriptExportFormat) {
        guard let text = text(as: format) else { return }
        store.copyToClipboard(text)
        copied = format
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            copied = nil
        }
    }

    private func export(_ format: TranscriptExportFormat) {
        guard let text = text(as: format) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = format.filename(for: manifest)
        panel.canCreateDirectories = true
        panel.allowsOtherFileTypes = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                exportError = error.localizedDescription
                store.log.error("Failed exporting transcript to \(url.lastPathComponent): \(error)")
            }
        }
    }

    private func text(as format: TranscriptExportFormat) -> String? {
        do {
            return try selectedTranscript.map { try format.text(of: $0, manifest: manifest) }
        } catch {
            exportError = error.localizedDescription
            return nil
        }
    }
}

// MARK: Player

private struct MacPlayerBar: View {
    let store: AfterwordStore
    let recording: StoredRecording

    private static let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    private var playback: AudioPlaybackService { store.playback }
    private var isLoaded: Bool { playback.loadedRecordingID == recording.id }
    private var isPlaying: Bool { isLoaded && playback.isPlaying }
    private var isDownloading: Bool { store.downloadingAudioIDs.contains(recording.id) }

    var body: some View {
        HStack(spacing: 14) {
            transportControls

            if !recording.hasLocalAudio && !isLoaded {
                downloadPrompt
            } else {
                MacScrubber(store: store, recording: recording, isDisabled: store.capture.isRecording || isDownloading)
            }

            ratePicker
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator, lineWidth: 0.5)
        )
    }

    private var transportControls: some View {
        HStack(spacing: 6) {
            skipButton("Back 15 seconds", symbol: "gobackward.15", seconds: -15)

            Button {
                Task { await store.playOrToggle(recording: recording) }
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 34, height: 34)
                    if isDownloading {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: isPlaying ? 0 : 1)
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(store.capture.isRecording || isDownloading)
            .accessibilityLabel(isPlaying ? "Pause" : "Play")
            .help(store.capture.isRecording ? "Stop recording to play audio" : (isPlaying ? "Pause" : "Play"))

            skipButton("Forward 15 seconds", symbol: "goforward.15", seconds: 15)
        }
    }

    private func skipButton(_ label: String, symbol: String, seconds: Double) -> some View {
        Button {
            playback.skip(bySeconds: seconds)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 26, height: 26)
        }
        .buttonStyle(.borderless)
        .disabled(!isLoaded)
        .accessibilityLabel(label)
        .help(label)
    }

    private var downloadPrompt: some View {
        HStack(spacing: 10) {
            Image(systemName: "icloud")
                .foregroundStyle(.secondary)
            Text(isDownloading ? "Downloading audio from iCloud…" : "Audio is stored in iCloud.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if isDownloading {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button {
                    Task { await store.ensureLocalAudioDownloaded(for: recording.id) }
                } label: {
                    Label("Download Audio", systemImage: "icloud.and.arrow.down")
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var ratePicker: some View {
        Picker(
            "Speed",
            selection: Binding(
                get: { Self.rates.min(by: { abs($0 - playback.playbackRate) < abs($1 - playback.playbackRate) }) ?? 1.0 },
                set: { playback.setPlaybackRate($0) }
            )
        ) {
            ForEach(Self.rates, id: \.self) { rate in
                Text(Self.rateLabel(rate)).tag(rate)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .help("Playback speed")
    }

    private static func rateLabel(_ rate: Float) -> String {
        let text = rate == rate.rounded() ? String(format: "%.1f", rate) : String(format: "%g", rate)
        return "\(text)×"
    }
}

/// The position moves ten times a second while playing, so what shows it is a view of its own.
private struct MacScrubber: View {
    let store: AfterwordStore
    let recording: StoredRecording
    let isDisabled: Bool

    @State private var isScrubbing = false
    @State private var scrubSeconds: Double = 0

    private var playback: AudioPlaybackService { store.playback }
    private var isLoaded: Bool { playback.loadedRecordingID == recording.id }

    private var totalSeconds: Double {
        if isLoaded, playback.durationSeconds > 0 { return playback.durationSeconds }
        return max(0, recording.manifest.durationSeconds)
    }

    private var displayedSeconds: Double {
        isScrubbing ? scrubSeconds : store.playheadSeconds(of: recording.id)
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(AfterwordFormatters.duration(seconds: displayedSeconds))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 52, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { min(displayedSeconds, max(totalSeconds, 0.001)) },
                    set: { newValue in
                        scrubSeconds = newValue
                        if !isScrubbing { commitSeek(to: newValue) }
                    }
                ),
                in: 0...max(totalSeconds, 0.001),
                onEditingChanged: { editing in
                    if editing {
                        scrubSeconds = displayedSeconds
                        isScrubbing = true
                    } else {
                        commitSeek(to: scrubSeconds)
                        isScrubbing = false
                    }
                }
            )
            .controlSize(.small)
            .disabled(isDisabled)
            .accessibilityLabel("Playback position")

            Text(AfterwordFormatters.duration(seconds: totalSeconds))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 52, alignment: .leading)
        }
    }

    private func commitSeek(to seconds: Double) {
        if isLoaded {
            playback.seek(toSeconds: seconds)
        } else {
            // Scrubbing a recording that isn't loaded positions it without starting playback.
            Task { await store.seek(recording: recording, toMilliseconds: Int(seconds * 1_000), autoPlay: false) }
        }
    }
}

// MARK: Transcription bar

private struct MacTranscriptionBar: View {
    let store: AfterwordStore
    let recording: StoredRecording
    let isTrash: Bool
    let transcripts: [Transcript]
    let selectedTranscript: Transcript?
    @Binding var selectedEngineID: String?
    @Binding var isComparing: Bool

    private var work: RecordingWork { store.work(on: recording) }

    var body: some View {
        let work = self.work
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                engineSwitcher
                Spacer(minLength: 8)
                if recording.transcriptsByEngine.isEmpty {
                    let engineID = store.resolvedDefaultEngineID
                    Button("Transcribe", systemImage: "waveform.badge.magnifyingglass") { transcribe(engineID) }
                        .buttonStyle(.borderedProminent)
                        .fixedSize()
                        .disabled(isTrash || work.isActive)
                        .help("Transcribe immediately with \(AfterwordFormatters.engineDisplayName(for: engineID))")
                }
                retranscribeMenu
            }

            if work.isActive {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(work.stage)
                            .font(.callout.weight(.medium))
                        if let progress = store.transcription?.activeStageProgress {
                            PercentProgress(value: progress).accessibilityLabel(work.stage)
                        }
                        if let attempt = work.attempt {
                            Text(AfterwordFormatters.engineDisplayName(for: attempt.key.engineId)).caption()
                        }
                    }
                    Spacer(minLength: 8)
                }
                .tintedCard(.accentColor)
            } else if let failure = work.failure {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(AfterwordFormatters.engineDisplayName(for: failure.key.engineId)) couldn’t transcribe this recording")
                            .font(.callout.weight(.medium))
                        Text(failure.message).caption().textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    Button("Retry") { transcribe(failure.key.engineId, language: failure.localeIdentifier) }
                        .controlSize(.small)
                        .disabled(isTrash || store.capture.isRecording)
                }
                .tintedCard(.red)
            }

            if !work.queued.isEmpty {
                Label(work.queuedLabel, systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func transcribe(_ engineID: String, language: String? = nil, denoise: Bool? = nil) {
        Task {
            await store.requestRetranscription(
                recordingID: recording.id, engineID: engineID, localeIdentifier: language, denoiseOverride: denoise
            )
        }
    }

    @ViewBuilder
    private var engineSwitcher: some View {
        HStack(spacing: 10) {
            if transcripts.count > 1 {
                Picker("Engine", selection: $selectedEngineID) {
                    ForEach(transcripts, id: \.engine) { transcript in
                        Text(AfterwordFormatters.engineDisplayName(for: transcript.engine))
                            .tag(Optional(transcript.engine))
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()

                Toggle(isOn: $isComparing) {
                    Label("Compare", systemImage: "arrow.left.arrow.right")
                }
                .toggleStyle(.button)
                .controlSize(.small)
                .fixedSize()
                .help("Compare word-level differences between two engines")
            } else if let selectedTranscript {
                Label(
                    AfterwordFormatters.engineDisplayName(for: selectedTranscript.engine),
                    systemImage: "text.quote"
                )
                .font(.callout.weight(.medium))
            } else {
                Label("No transcript", systemImage: "text.quote")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let selectedTranscript {
                Text(caption(for: selectedTranscript))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(caption(for: selectedTranscript))
            }
        }
    }

    private var retranscribeMenu: some View {
        let defaultID = store.resolvedDefaultEngineID
        return Menu {
            Button("Transcribe with \(AfterwordFormatters.engineDisplayName(for: defaultID))", systemImage: "sparkles") {
                transcribe(defaultID)
            }

            Divider()

            Button("Transcribe Again, Cleaning Noise First", systemImage: "waveform.badge.minus") {
                transcribe(defaultID, denoise: true)
            }
            IdentifySpeakersButton(
                store: store, recordingID: recording.id, transcript: selectedTranscript, isCall: recording.manifest.isCall
            )

            Divider()

            ForEach(store.recordingEngines) { engine in
                Menu(engine.title, systemImage: engine.symbol) {
                    ForEach(engine.languages, id: \.label) { language in
                        Button(language.label) { transcribe(engine.id, language: language.id) }
                    }
                }
            }
        } label: {
            if recording.transcriptsByEngine.isEmpty {
                Image(systemName: "ellipsis.circle")
            } else {
                Label("Re-transcribe", systemImage: "arrow.clockwise")
            }
        }
        .menuStyle(.borderedButton)
        .fixedSize()
        .disabled(isTrash || work.isActive)
        .help(isTrash ? "Restore this recording to transcribe it" : "Choose an engine, language, noise cleaning, or speaker identification")
    }

    private func caption(for transcript: Transcript) -> String {
        var parts: [String] = []
        if let model = transcript.model, !model.isEmpty { parts.append(model) }
        parts.append(transcript.localeIdentifier)
        parts.append(transcript.completedAt.formatted(date: .abbreviated, time: .shortened))
        if recording.manifest.isCall, transcript.audioLayout == nil {
            parts.append("live preview, without speakers")
        } else if transcript.isLivePreview == true {
            parts.append("live preview")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: Transcript reader

private struct MacTranscriptReader: View {
    let store: AfterwordStore
    let recording: StoredRecording
    let transcript: Transcript?
    let matches: TranscriptMatches?
    let isTrash: Bool

    @State private var speakerToRename: MacSpeakerRenameTarget?
    @State private var segmentToAssignSpeaker: MacSegmentSpeakerTarget?
    /// The segment being played.
    @State private var activeIndex: Int?
    /// Off once a search goes to a line other than the one playing, until a line is played from here.
    @State private var followsPlayback = true

    var body: some View {
        if let transcript, !transcript.segments.isEmpty {
            let speakers = transcript.orderedSpeakers
            let ordinals = Dictionary(uniqueKeysWithValues: speakers.enumerated().map { ($0.element, $0.offset) })
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        RecordingSummaryCard(store: store, recording: recording, transcript: transcript)
                            .padding(.horizontal, 10)
                            .padding(.bottom, 12)

                        if !speakers.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Click a speaker to rename; right-click it to merge, or right-click a line to change its speaker")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                MacFlowLayout(spacing: 6, lineSpacing: 6) {
                                    ForEach(speakers, id: \.self) { speaker in
                                        speakerPill(speaker, ordinal: ordinals[speaker] ?? 0, transcript: transcript)
                                    }
                                }
                            }
                            .padding(.leading, 10)
                            .padding(.bottom, 8)
                        }

                        ForEach(transcript.segments) { segment in
                            let speaker = transcript.speaker(of: segment).flatMap { label in
                                ordinals[label].map { speakerPill(label, ordinal: $0, transcript: transcript) }
                            }
                            MacSegmentRow(
                                segment: segment,
                                isActive: activeIndex == segment.index,
                                search: matches?.search,
                                isMatch: matches?.current.index == segment.index,
                                speaker: speaker,
                                speakerMenu: transcript.isLivePreview == true ? nil : SegmentSpeakerMenu(
                                    store: store,
                                    recordingID: recording.id,
                                    transcript: transcript,
                                    segment: segment,
                                    onChooseOther: {
                                        let currentLabel = transcript.speaker(of: segment)
                                        let currentName = currentLabel.map { transcript.displaySpeakerName(for: $0) } ?? ""
                                        segmentToAssignSpeaker = MacSegmentSpeakerTarget(
                                            engineID: transcript.engine,
                                            segmentIndex: segment.index,
                                            expectedStartMs: segment.startMs,
                                            expectedText: segment.text,
                                            currentDisplayName: currentName,
                                            isReassigned: transcript.isReassigned(segment)
                                        )
                                    }
                                )
                            ) {
                                followsPlayback = true
                                Task {
                                    await store.playOrToggle(recording: recording, seekToMilliseconds: segment.startMs)
                                }
                            } onCopy: {
                                store.copyToClipboard(segment.text)
                            }
                            .id(segment.index)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(maxWidth: 820, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .background {
                    ActiveSegmentTracker(
                        playback: store.playback, transcript: transcript, recordingID: recording.id, activeIndex: $activeIndex
                    )
                }
                .onChange(of: activeIndex) { _, newValue in
                    guard let newValue, store.playback.isPlaying else { return }
                    if matches == nil || newValue == matches?.current.index { followsPlayback = true }
                    guard followsPlayback else { return }
                    withAnimation(.easeInOut(duration: 0.3)) {
                        proxy.scrollTo(newValue, anchor: .center)
                    }
                }
                .scrollsToMatch(matches, proxy)
                .onChange(of: matches) { _, matches in
                    if let matches, activeIndex != nil, activeIndex != matches.current.index { followsPlayback = false }
                }
            }
            .sheet(item: $speakerToRename) { target in
                MacRenameSheet(
                    heading: "Rename Speaker",
                    field: "Speaker Name",
                    confirm: "Save",
                    canReset: true,
                    allowsEmpty: false,
                    suggestionsProvider: { query in
                        store.speakerNameSuggestions(
                            matching: query == target.displayName ? "" : query, excluding: [target.displayName]
                        )
                    },
                    name: target.displayName
                ) { newName in
                    Task {
                        await store.renameSpeaker(
                            recordingID: recording.id,
                            engineID: target.engineID,
                            rawSpeaker: target.rawSpeaker,
                            newName: newName
                        )
                    }
                }
            }
            .sheet(item: $segmentToAssignSpeaker) { target in
                MacRenameSheet(
                    heading: "Assign Speaker",
                    field: "Speaker Name",
                    prompt: "Me or speaker name",
                    confirm: "Assign",
                    canReset: target.isReassigned,
                    resetLabel: "Original Speaker",
                    allowsEmpty: false,
                    suggestionsProvider: { query in
                        store.speakerNameSuggestions(
                            matching: query == target.currentDisplayName ? "" : query, excluding: [target.currentDisplayName]
                        )
                    },
                    name: target.currentDisplayName
                ) { newSpeaker in
                    Task {
                        await store.reassignSegment(
                            recordingID: recording.id,
                            engineID: target.engineID,
                            segmentIndex: target.segmentIndex,
                            to: newSpeaker,
                            expectedStartMs: target.expectedStartMs,
                            expectedText: target.expectedText
                        )
                    }
                }
            }
        } else if transcript != nil {
            ContentUnavailableView(
                "Empty Transcript",
                systemImage: "text.badge.xmark",
                description: Text("The engine didn’t detect any speech in this recording.")
            )
        } else {
            emptyState
        }
    }

    private func speakerPill(_ speaker: String, ordinal: Int, transcript: Transcript) -> MacSpeakerPill {
        let displayName = transcript.displaySpeakerName(for: speaker)
        let rename = {
            speakerToRename = MacSpeakerRenameTarget(
                engineID: transcript.engine,
                rawSpeaker: speaker,
                displayName: displayName
            )
        }
        return MacSpeakerPill(
            name: displayName,
            color: AfterwordFormatters.speakerColor(forOrdinal: ordinal),
            menu: SpeakerPillMenuItems(
                store: store, recordingID: recording.id, transcript: transcript, speaker: speaker, rename: rename
            ),
            action: rename
        )
    }

    @ViewBuilder
    private var emptyState: some View {
        if store.transcription?.activeAttempt?.key.recordingId == recording.id {
            ContentUnavailableView {
                ProgressView()
                    .controlSize(.large)
            } description: {
                Text("Transcribing locally on this Mac…")
            }
        } else {
            let (title, symbol, explanation) = whyEmpty
            ContentUnavailableView(title, systemImage: symbol, description: Text(explanation))
        }
    }

    private var whyEmpty: (title: String, symbol: String, explanation: String) {
        if store.transcription?.failure(for: recording.id) != nil {
            ("No Transcript", "exclamationmark.bubble", "The last attempt failed. Retry above or choose a different engine.")
        } else if isTrash {
            ("No Transcript", "text.quote", "Restore this recording to transcribe it.")
        } else if store.isTranscribedAutomatically(recording) {
            ("Waiting to Transcribe", "hourglass", "This recording is queued for local transcription on this Mac.")
        } else if recording.manifest.isBulkImport {
            ("No Transcript Yet", "text.quote", "Imported recordings aren’t transcribed automatically. Use Transcribe above to run it here now.")
        } else {
            ("No Transcript Yet", "text.quote", "Auto-transcribe is off on this Mac, so your transcription hub will handle it. Use Transcribe above to run it here now.")
        }
    }
}

private struct MacSegmentRow: View {
    let segment: TranscriptSegment
    let isActive: Bool
    let search: TranscriptSearch?
    /// The match a search is on.
    let isMatch: Bool
    let speaker: MacSpeakerPill?
    let speakerMenu: SegmentSpeakerMenu?
    let onActivate: () -> Void
    let onCopy: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(segment.formattedStartTimestamp)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .frame(width: 70, alignment: .trailing)
                .contentShape(Rectangle())
                .onTapGesture(perform: onActivate)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                if let speaker { speaker }
                Button(action: onActivate) {
                    Text(segment.text, marking: search)
                        .font(.system(size: 15))
                        .lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .accessibilityHint("Plays from \(segment.formattedStartTimestamp)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                    isActive
                        ? Color.accentColor.opacity(0.14)
                        : (isHovering ? Color.primary.opacity(0.05) : Color.clear)
                )
        )
        .overlay(alignment: .leading) {
            if isActive {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 3)
                    .padding(.vertical, 6)
            }
        }
        .overlay {
            if isMatch {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.yellow, lineWidth: 2)
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Play from \(segment.formattedStartTimestamp)", systemImage: "play.fill", action: onActivate)
            Button("Copy Segment", systemImage: "doc.on.doc", action: onCopy)
            if let speakerMenu {
                Divider()
                speakerMenu
            }
        }
        .animation(.easeOut(duration: 0.15), value: isActive)
        .animation(.easeOut(duration: 0.1), value: isHovering)
    }
}

private struct MacSpeakerPill: View {
    let name: String
    let color: Color
    let menu: SpeakerPillMenuItems
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(name)
                    .foregroundStyle(.primary)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.15), in: Capsule())
        }
        .buttonStyle(.plain)
        .contextMenu { menu }
        .accessibilityLabel("Rename speaker \(name)")
        .help("Rename speaker \(name); right-click to merge")
    }
}

private struct MacSpeakerRenameTarget: Identifiable {
    let engineID: String
    let rawSpeaker: String
    let displayName: String

    var id: String { rawSpeaker }
}

private struct MacSegmentSpeakerTarget: Identifiable {
    let engineID: String
    let segmentIndex: Int
    let expectedStartMs: Int
    let expectedText: String
    let currentDisplayName: String
    let isReassigned: Bool

    var id: String { "\(engineID)-\(segmentIndex)" }
}

// MARK: - Rename sheet

private struct MacRenameSheet: View {
    let heading: String
    let field: String
    var prompt: String?
    var note: String?
    let confirm: String
    /// Offers the default name, instead of leaving the field empty for it.
    var canReset = false
    var resetLabel = "Reset to Default"
    /// True for recording rename (empty clears custom title); false for speaker rename/assign.
    var allowsEmpty = true
    /// Optional 1-tap autocomplete suggestions filtered by the current input.
    var suggestionsProvider: ((String) -> [String])? = nil
    @State var name: String
    /// nil for the default name.
    let onRename: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool

    private var isIncomplete: Bool { !allowsEmpty && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(heading).font(.headline)
            TextField(field, text: $name, prompt: prompt.map { Text($0) })
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit { if !isIncomplete { finish(name) } }
            if let suggestionsProvider {
                SpeakerAutocompleteChips(suggestions: suggestionsProvider(name)) { picked in
                    finish(picked)
                }
            }
            if let note { Text(note).caption() }
            HStack {
                if canReset { Button(resetLabel) { finish(nil) } }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(confirm) { finish(name) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isIncomplete)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { isFocused = true }
    }

    private func finish(_ name: String?) {
        onRename(name)
        dismiss()
    }
}

// MARK: - Shared components (also used by the menu bar & settings)

struct MacRecordButton: View {
    let store: AfterwordStore

    var body: some View {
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
        .transition(.opacity)
    }
}

struct MacRecordingDot: View {
    var body: some View {
        Image(systemName: "circle.fill")
            .font(.system(size: 9))
            .foregroundStyle(.red)
            .symbolEffect(.pulse, options: .repeating)
            .accessibilityLabel("Recording")
    }
}

/// Smoothly animated horizontal input-level meter.
struct MacLevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { proxy in
            let fraction = CGFloat(min(max(level, 0), 1))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.1))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [.green, .yellow, .red],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .mask(alignment: .leading) {
                        Capsule()
                            .frame(width: max(proxy.size.height, proxy.size.width * fraction))
                    }
            }
        }
        .animation(.easeOut(duration: 0.12), value: level)
        .accessibilityLabel("Input level")
        .accessibilityValue("\(Int(min(max(level, 0), 1) * 100)) percent")
    }
}

struct MacSyncStatusIcon: View {
    let status: CloudSyncStatus

    var body: some View {
        switch status {
        case .syncing:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 14, height: 14)
        default:
            Image(systemName: Self.symbol(for: status))
                .foregroundStyle(Self.tint(for: status))
                .frame(width: 14, height: 14)
        }
    }

    static func symbol(for status: CloudSyncStatus) -> String {
        switch status {
        case .idle: return "icloud"
        case .syncing: return "arrow.triangle.2.circlepath.icloud"
        case .synced: return "checkmark.icloud"
        case .noAccount: return "icloud.slash"
        case .quotaExceeded: return "exclamationmark.icloud"
        case .accountChanged: return "person.crop.circle.badge.exclamationmark"
        case .pausedAfterUserPurge: return "pause.circle"
        case .error: return "exclamationmark.icloud"
        }
    }

    static func tint(for status: CloudSyncStatus) -> Color {
        switch status {
        case .idle, .syncing: return .secondary
        case .synced: return .green
        case .noAccount, .quotaExceeded, .accountChanged, .pausedAfterUserPurge: return .orange
        case .error: return .red
        }
    }
}

struct MacSyncStatusPill: View {
    let status: CloudSyncStatus

    var body: some View {
        HStack(spacing: 5) {
            MacSyncStatusIcon(status: status)
                .font(.caption)
            Text(status.label)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(MacSyncStatusIcon.tint(for: status).opacity(0.12), in: Capsule())
        .foregroundStyle(.secondary)
        .help(status.label)
    }
}

private struct MacChip: View {
    let text: String
    let symbol: String
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .imageScale(.small)
            Text(text)
                .font(.callout)
        }
        .foregroundStyle(tint == .secondary ? Color.secondary : tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            (tint == .secondary ? Color.primary.opacity(0.06) : tint.opacity(0.12)),
            in: Capsule()
        )
    }
}

typealias MacFlowLayout = WrapFlowLayout

// MARK: - Live Recording Panel & Multi-Engine Transcript Diff

private struct MacLiveRecordingPanel: View {
    let live: MacLiveRecordingTranscriber

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(live.isActive ? Color.red : Color.secondary)
                    .frame(width: 8, height: 8)
                Text(live.engineLabel ?? "Live Transcription")
                    .font(.callout.weight(.semibold))
                Spacer()
                Text("Streaming locally · .aac archive untouched")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let note = live.statusNote {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if live.committedText.isEmpty && live.partialText.isEmpty {
                Text("Listening for speech…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .italic()
            } else {
                ScrollView {
                    HStack(alignment: .top, spacing: 0) {
                        Text(attributedLiveText)
                            .font(.body)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxHeight: 110)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(Color.red.opacity(0.05))
    }

    private var attributedLiveText: AttributedString {
        var result = AttributedString()
        if !live.committedText.isEmpty {
            result.append(AttributedString(live.committedText))
        }
        if !live.partialText.isEmpty {
            if !result.characters.isEmpty {
                result.append(AttributedString(" "))
            }
            var partial = AttributedString(live.partialText)
            partial.foregroundColor = .secondary
            partial.inlinePresentationIntent = .emphasized
            result.append(partial)
        }
        return result
    }
}

private struct MacTranscriptDiffView: View {
    let store: AfterwordStore
    let transcripts: [Transcript]
    @Binding var baseEngineID: String
    @Binding var compareEngineID: String
    let baseTranscript: Transcript
    let compareTranscript: Transcript

    @State private var copiedDiff = false
    /// Compared once per pair of transcripts and off the main thread: an hour of speech takes a while.
    @State private var comparison: (diff: TranscriptDiffResult, text: AttributedString)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                enginePicker("Base", selection: $baseEngineID)
                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                enginePicker("Compare", selection: $compareEngineID)

                Spacer(minLength: 8)

                if let diff = comparison?.diff {
                    if diff.isIdentical {
                        Pill("Identical", symbol: "checkmark", tint: .green)
                    } else {
                        Text("-\(diff.removedWords) / +\(diff.addedWords) words · \(String(format: "%.1f%%", diff.changePercentage)) diff")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    guard let diff = comparison?.diff else { return }
                    let md = diff.markdownSummary(
                        baseLabel: label(for: baseTranscript),
                        compareLabel: label(for: compareTranscript)
                    )
                    store.copyToClipboard(md)
                    copiedDiff = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedDiff = false
                    }
                } label: {
                    Label(copiedDiff ? "Copied" : "Copy Diff", systemImage: copiedDiff ? "checkmark" : "doc.on.doc")
                }
                .controlSize(.small)
                .fixedSize()
                .disabled(comparison == nil)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(.quaternary.opacity(0.35))

            Divider()

            ScrollView {
                if let comparison {
                    if comparison.diff.spans.isEmpty {
                        ContentUnavailableView(
                            "Empty Transcripts",
                            systemImage: "doc.text",
                            description: Text("Neither engine produced text for this recording.")
                        )
                        .padding(.vertical, 48)
                    } else {
                        Text(comparison.text)
                            .font(.system(size: 14))
                            .lineSpacing(5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(24)
                    }
                } else {
                    ProgressView()
                        .padding(48)
                }
            }
        }
        .task(id: [baseTranscript, compareTranscript].map { "\($0.engine) \($0.completedAt.timeIntervalSince1970)" }) {
            let (base, other) = (baseTranscript, compareTranscript)
            let result = await Task.detached(priority: .userInitiated) {
                let diff = TranscriptDiff.compare(base: base, other: other)
                return (diff: diff, text: Self.attributedDiff(from: diff))
            }.value
            if !Task.isCancelled { comparison = result }
        }
    }

    private func enginePicker(_ title: String, selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            ForEach(transcripts, id: \.engine) { Text(label(for: $0)).tag($0.engine) }
        }
        .labelsHidden()
        .fixedSize()
    }

    private func label(for transcript: Transcript) -> String {
        let base = AfterwordFormatters.engineDisplayName(for: transcript.engine)
        guard let model = transcript.model, !model.isEmpty else { return base }
        return ASRModelRef(engine: transcript.engine, variant: model).catalog.map { "\(base) (\($0.shortName(for: model)))" } ?? base
    }

    private nonisolated static func attributedDiff(from result: TranscriptDiffResult) -> AttributedString {
        var out = AttributedString()
        for (idx, span) in result.spans.enumerated() {
            if idx > 0 {
                out.append(AttributedString(" "))
            }
            var piece = AttributedString(span.text)
            switch span.kind {
            case .equal:
                break
            case .removed:
                piece.foregroundColor = .red
                piece.backgroundColor = Color.red.opacity(0.12)
                piece.strikethroughStyle = .single
            case .added:
                piece.foregroundColor = .green
                piece.backgroundColor = Color.green.opacity(0.14)
            }
            out.append(piece)
        }
        return out
    }
}
#endif
