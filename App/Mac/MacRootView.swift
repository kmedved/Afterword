#if os(macOS)
import AfterwordCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Root

/// Which slice of the library the sidebar is showing: LIBRARY (All Recordings, Use for testing), SOURCES (automatic,
/// from each recording's origin), TAGS, and Trash.
enum MacLibraryScope: Hashable, Identifiable {
    case all
    case testing
    case source(LibrarySource)
    case tag(String)
    case recentlyDeleted

    var id: String {
        switch self {
        case .all: return "all"
        case .testing: return "testing"
        case .source(let source): return "source.\(source.rawValue)"
        case .tag(let tag): return "tag.\(tag)"
        case .recentlyDeleted: return "trash"
        }
    }

    var title: String {
        switch self {
        case .all: return "All Recordings"
        case .testing: return "Use for Testing"
        case .source(let source): return source.displayName
        case .tag(let tag): return "#\(tag)"
        case .recentlyDeleted: return "Trash"
        }
    }

    var symbol: String {
        switch self {
        case .all: return "waveform"
        case .testing: return "flask"
        case .source(let source): return source.symbol
        case .tag: return "number"
        case .recentlyDeleted: return "trash"
        }
    }

    var isTrash: Bool { self == .recentlyDeleted }

    var libraryScope: LibraryScope {
        switch self {
        case .all: return .all
        case .testing: return .testing
        case .source(let source): return .source(source)
        case .tag(let tag): return .tag(tag)
        case .recentlyDeleted: return .trash
        }
    }
}

struct MacRootView: View {
    @Bindable var store: AfterwordStore

    @State private var scope: MacLibraryScope = .all
    @State private var selection: Set<UUID> = []
    @State private var renameTarget: StoredRecording?
    @State private var pendingPermanentDelete: [StoredRecording] = []
    /// The last recording selected on its own (`followSelection`).
    @State private var lastSelected: UUID?
    @State private var showsAudioImporter = false
    @State private var tagTarget: MacTagTarget?

    /// Everything in the current scope (before search), including captures folded under a paired row.
    private var scopeRecordings: [StoredRecording] {
        let base = scope.isTrash ? store.trashedRecordings : store.liveRecordings
        return base.filter { scope.libraryScope.includes($0.manifest) }
    }

    private var visibleRecordings: [StoredRecording] {
        let base = scope.isTrash ? store.filteredTrashedRecordings : store.filteredLiveRecordings
        return base.filter { scope.libraryScope.includes($0.manifest) }
    }

    /// The part of the selection the current scope, filter, and search show. Every action (Trash, Tag, Use for
    /// testing, ⌘ shortcuts) uses only this, never a recording a search has hidden.
    private var actionableSelection: Set<UUID> {
        LibrarySelection.actionable(selection, visible: visibleRecordings.map(\.id))
    }

    /// What the list shows: a change to it moves the selection along (`followSelection`).
    private struct Listing: Equatable {
        let scope: MacLibraryScope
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
            scope: scope, query: store.searchQuery,
            recordings: visible.map(\.id), rows: sections.flatMap { $0.rows.map(\.id) }
        )
        NavigationSplitView {
            MacLibrarySidebar(
                store: store,
                scope: $scope,
                canTag: !selected.isEmpty && !scope.isTrash,
                onAddTag: { presentTagSheet() }
            )
            .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
        } content: {
            MacRecordingList(
                store: store,
                scope: scope,
                selection: $selection,
                recordings: visible,
                sections: sections,
                actions: actions
            )
            .navigationSplitViewColumnWidth(min: 300, ideal: 350, max: 520)
        } detail: {
            VStack(spacing: 0) {
                MacBannerStack(store: store)
                detailContent(visible: visible, selected: selected)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .searchable(text: $store.searchQuery, prompt: "Search, or source:jpr tag:meetings")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    presentTagSheet()
                } label: {
                    Label("Tag…", systemImage: "number")
                }
                .disabled(selected.isEmpty || scope.isTrash)
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .help("Tag the selected recordings (⇧⌘T)")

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
        .fileImporter(
            isPresented: $showsAudioImporter,
            allowedContentTypes: [.audio, .movie, .audiovisualContent],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task {
                    var lastImportedID: UUID?
                    for url in urls {
                        if let importedID = await store.importAudioFile(from: url) {
                            lastImportedID = importedID
                        }
                    }
                    if let lastImportedID {
                        showInLibrary(lastImportedID)
                    }
                }
            case .failure(let error):
                store.log.error("Media file importer failed: \(error)")
            }
        }
        .onAppear(perform: ensureValidSelection)
        .onChange(of: selection) { _, new in
            if new.count == 1 { lastSelected = new.first }
        }
        .onChange(of: listing, followSelection)
        .sheet(item: $renameTarget) { recording in
            MacRenameSheet(recording: recording) { newTitle in
                Task { await store.renameRecording(id: recording.id, title: newTitle) }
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
                    count: selected.count,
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
                case .recentlyDeleted:
                    MacTrashEmptyState()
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
                ContentUnavailableView.search(text: store.searchQuery)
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
                showInLibrary(id)
            },
            importAudio: { showsAudioImporter = true },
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
        guard old.scope == new.scope, old.query == new.query, selection.count <= 1,
              let gone = selection.first ?? lastSelected, !new.recordings.contains(gone),
              let index = old.rows.firstIndex(of: gone), let last = new.rows.indices.last else {
            return ensureValidSelection()
        }
        selection = [new.rows[min(index, last)]]
    }

    /// Explicit navigation to a library recording: clear a search that would hide it, then select it.
    private func showInLibrary(_ id: UUID) {
        if !store.searchQuery.isEmpty {
            store.searchQuery = ""
        }
        selection = [id]
        scope = .all
    }
}

/// Callbacks for actions that need root-level presentation state (sheets, alerts, selection).
struct MacRecordingActions {
    let rename: (StoredRecording) -> Void
    let requestPermanentDelete: ([StoredRecording]) -> Void
    let select: (UUID) -> Void
    let importAudio: () -> Void
    let tag: (Set<UUID>) -> Void
}

struct MacTagTarget: Identifiable {
    let id = UUID()
    let ids: Set<UUID>
}

// MARK: - Sidebar (Library / Sources / Tags / Trash)

private struct MacLibrarySidebar: View {
    let store: AfterwordStore
    @Binding var scope: MacLibraryScope
    let canTag: Bool
    let onAddTag: () -> Void

    var body: some View {
        let counts = store.libraryCounts
        List(selection: Binding<MacLibraryScope?>(get: { scope }, set: { if let value = $0 { scope = value } })) {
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
                row(.recentlyDeleted, count: store.trashedRecordings.count)
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ value: MacLibraryScope, count: Int) -> some View {
        Label(value.title, systemImage: value.symbol)
            .badge(count)
            .tag(value)
            .accessibilityLabel("\(value.title), \(count) recordings")
    }
}

// MARK: - Recording list (grouped by month of recording date)

private struct MacRecordingList: View {
    let store: AfterwordStore
    let scope: MacLibraryScope
    @Binding var selection: Set<UUID>
    let recordings: [StoredRecording]
    let sections: [LibraryMonthSection<StoredRecording>]
    let actions: MacRecordingActions

    var body: some View {
        List(selection: $selection) {
            ForEach(sections) { section in
                Section {
                    ForEach(section.rows) { row in
                        MacRecordingRow(
                            store: store,
                            recording: row.primary,
                            paired: row.paired,
                            isTrash: scope.isTrash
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
        }
        .listStyle(.inset)
        .navigationTitle(scope.title)
        .overlay {
            if recordings.isEmpty {
                emptyState
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MacSidebarFooter(store: store, onImportAudio: actions.importAudio)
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
        if !scope.isTrash {
            Button("Rename…", systemImage: "pencil") { actions.rename(recording) }
            Button("Tag…", systemImage: "number") { actions.tag(targets(recording)) }
            Button(
                recording.manifest.isMarkedForTesting ? "Don’t Use for Testing" : "Use for Testing",
                systemImage: "flask"
            ) {
                let ids = targets(recording)
                let mark = !recording.manifest.isMarkedForTesting
                Task { await store.setTesting(ids: ids, marked: mark) }
            }
            ForEach(paired) { other in
                Button("Show Paired Capture (\(other.manifest.captureDevice.displayName))", systemImage: "rectangle.on.rectangle") {
                    selection = [other.id]
                }
            }
            Button("Copy Transcript", systemImage: "doc.on.doc") {
                if let transcript { store.copyToClipboard(transcript.plainText) }
            }
            .disabled(transcript == nil)
            Divider()
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                let ids = targets(recording)
                Task { await store.trashRecordings(ids: ids) }
            }
        } else {
            Button("Restore", systemImage: "arrow.uturn.backward") {
                let ids = targets(recording)
                Task { await store.restoreRecordings(ids: ids) }
            }
            Button("Copy Transcript", systemImage: "doc.on.doc") {
                if let transcript { store.copyToClipboard(transcript.plainText) }
            }
            .disabled(transcript == nil)
            Divider()
            Button("Delete Permanently…", systemImage: "trash.slash", role: .destructive) {
                let ids = targets(recording)
                actions.requestPermanentDelete(recordings.filter { ids.contains($0.id) })
            }
        }
    }
}

private struct MacMultipleSelectionView: View {
    let count: Int
    let isTrash: Bool
    let onTag: () -> Void
    let onTesting: (Bool) -> Void
    let onTrash: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("\(count) Recordings Selected", systemImage: "square.stack")
        } description: {
            Text(isTrash ? "Restore or delete them from the list’s context menu." : "Tag them, mark them for testing, or move them to Trash.")
        } actions: {
            if !isTrash {
                HStack(spacing: 10) {
                    Button("Tag…", systemImage: "number", action: onTag)
                    Button("Use for Testing", systemImage: "flask") { onTesting(true) }
                    Button("Don’t Use for Testing") { onTesting(false) }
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

    private var manifest: RecordingManifest { recording.manifest }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: AfterwordFormatters.sfSymbol(for: manifest.sourceDevice))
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
                        MacPill(text: "Interrupted", symbol: "exclamationmark.triangle.fill", tint: .orange)
                    } else if manifest.endReason == .recovered {
                        MacPill(text: "Recovered", symbol: "arrow.counterclockwise", tint: .orange)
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
                            MacPill(
                                text: "Paired · " + paired.map(\.manifest.captureDevice.displayName).joined(separator: ", "),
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
            MacPill(
                text: days == 1 ? "1 day left" : "\(days) days left",
                symbol: "clock",
                tint: days <= 3 ? .red : .secondary
            )
        } else {
            let status = store.status(for: recording)
            switch status {
            case .transcribing:
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text("Transcribing…")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            case .downloadingAudio:
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text("Downloading audio…")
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
                if let snippet = previewSnippet {
                    Text(snippet)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                } else {
                    MacPill(text: "Empty transcript", symbol: "text.alignleft", tint: .secondary)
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
                    RecordingLevel(capture: store.capture) { MacLevelMeter(level: $0) }
                        .frame(height: 6)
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
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .help("Start recording on this Mac (⇧⌘R)")
                .transition(.opacity)
            }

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
    @State private var confirmsResumeSync = false

    var body: some View {
        VStack(spacing: 8) {
            if let message = store.bannerMessage {
                MacBanner(symbol: "info.circle.fill", tint: .accentColor, message: message) {
                    store.dismissBanner()
                }
            }
            // Dismissing clears the error on the service itself, so the same error shows again next time.
            if let error = store.capture.lastError {
                MacBanner(symbol: "exclamationmark.triangle.fill", tint: .red, message: error) {
                    store.capture.clearLastError()
                }
            }
            if let error = store.playback.lastError {
                MacBanner(symbol: "speaker.slash.fill", tint: .orange, message: error) {
                    store.playback.clearLastError()
                }
            }
            if let notice = store.transcription?.lastEnhancementFallback {
                MacBanner(symbol: "waveform.badge.exclamationmark", tint: .orange, message: notice.message) {
                    store.transcription?.clearEnhancementFallbackNotice()
                }
            }
            if store.syncStatus == .pausedAfterUserPurge {
                MacBanner(
                    symbol: "icloud.slash",
                    tint: .orange,
                    message: "Afterword's iCloud data was deleted, so sync is paused to protect the recordings on this Mac.",
                    // Reflects a state (sync stays paused until resumed), so there's no dismiss button.
                    onDismiss: nil
                ) {
                    Button("Resume iCloud Sync…") {
                        confirmsResumeSync = true
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
            }
            if store.capture.lastInterruptedRecordingID != nil, !store.capture.isRecording {
                MacBanner(
                    symbol: "waveform.badge.exclamationmark",
                    tint: .orange,
                    message: "Your last recording was interrupted. The audio up to that point was saved."
                ) {
                    store.capture.dismissInterruptionBanner()
                } accessory: {
                    Button("Record Follow-up") {
                        Task { await store.startFollowUpAfterInterruption() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, hasAnyBanner ? 12 : 0)
        .animation(.snappy(duration: 0.25), value: hasAnyBanner)
        .confirmationDialog(
            "Resume iCloud Sync?",
            isPresented: $confirmsResumeSync,
            titleVisibility: .visible
        ) {
            Button("Resume and Re-upload Library") {
                Task { await store.resumeCloudSyncAfterUserPurge() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Afterword will recreate its iCloud storage and upload this Mac's recordings and transcripts again.")
        }
    }

    private var hasAnyBanner: Bool {
        store.bannerMessage != nil
            || store.capture.lastError != nil
            || store.playback.lastError != nil
            || store.transcription?.lastEnhancementFallback != nil
            || store.syncStatus == .pausedAfterUserPurge
            || (store.capture.lastInterruptedRecordingID != nil && !store.capture.isRecording)
    }
}

private struct MacBanner<Accessory: View>: View {
    let symbol: String
    let tint: Color
    let message: String
    /// nil hides the close button (for banners that reflect state the user can't simply dismiss).
    let onDismiss: (() -> Void)?
    @ViewBuilder var accessory: () -> Accessory

    init(
        symbol: String,
        tint: Color,
        message: String,
        onDismiss: (() -> Void)?,
        @ViewBuilder accessory: @escaping () -> Accessory
    ) {
        self.symbol = symbol
        self.tint = tint
        self.message = message
        self.onDismiss = onDismiss
        self.accessory = accessory
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .font(.body)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            accessory()
            if let onDismiss {
                Button(action: onDismiss) {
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
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tint.opacity(0.25), lineWidth: 0.5)
        )
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

// MARK: - Detail

private enum MacTranscriptFormat: CaseIterable, Hashable {
    case plain
    case timestamped
    case srt
    case vtt
    case markdown
    case json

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
}

private struct MacRecordingDetailView: View {
    let store: AfterwordStore
    let recording: StoredRecording
    let isTrash: Bool
    let actions: MacRecordingActions

    @State private var selectedEngineID: String?
    @State private var isComparingEngines = false
    @State private var compareEngineID: String?
    @State private var copied: MacTranscriptFormat?
    @State private var exportError: String?
    @State private var copyResetTask: Task<Void, Never>?
    @State private var isHoveringTitle = false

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
                MacTranscriptReader(
                    store: store,
                    recording: recording,
                    transcript: selectedTranscript,
                    isTrash: isTrash
                )
            }
        }
        .onChange(of: transcripts.count) { _, newCount in
            if newCount < 2 { isComparingEngines = false }
        }
        .navigationTitle(AfterwordFormatters.displayTitle(for: manifest))
        .navigationSubtitle(manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
        .onDisappear { copyResetTask?.cancel() }
        .alert("Couldn’t Export Transcript", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        ), presenting: exportError) { _ in
            Button("OK", role: .cancel) {}
        } message: { error in
            Text(error)
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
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
                    }
                }
                .onHover { isHoveringTitle = $0 }

                Spacer(minLength: 12)
                headerActions
            }

            HStack(spacing: 8) {
                if manifest.origin != nil {
                    Label(LibraryOriginDescription.line(for: manifest), systemImage: LibrarySource.of(manifest).symbol)
                } else {
                    Label(manifest.sourceDevice.displayName, systemImage: AfterwordFormatters.sfSymbol(for: manifest.sourceDevice))
                }
                Text("·").foregroundStyle(.tertiary)
                Text(manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
                Text("·").foregroundStyle(.tertiary)
                Text(AfterwordFormatters.duration(milliseconds: manifest.durationMs)).monospacedDigit()
                Text("·").foregroundStyle(.tertiary)
                Text(AfterwordFormatters.byteSize(manifest.audioByteCount))
            }
            .font(.callout)
            .foregroundStyle(.secondary)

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
                    ForEach(MacTranscriptFormat.allCases, id: \.self) { format in
                        Button { copy(format) } label: {
                            Label(format.title, systemImage: format.symbol)
                        }
                    }
                }
                Section("Export File") {
                    ForEach(MacTranscriptFormat.allCases, id: \.self) { format in
                        Button { exportTranscript(format) } label: {
                            Label("\(format.title) (.\(format.fileExtension))…", systemImage: "square.and.arrow.up")
                        }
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

    private func copy(_ format: MacTranscriptFormat) {
        guard let payload = payload(for: format) else { return }
        store.copyToClipboard(payload)
        copied = format
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            copied = nil
        }
    }

    private func exportTranscript(_ format: MacTranscriptFormat) {
        guard let payload = payload(for: format) else { return }
        let title = AfterwordFormatters.displayTitle(for: manifest)
        let filenameTitle = format == .timestamped ? "\(title) (Timestamped)" : title
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = AfterwordFormatters.sanitizedExportFilename(from: filenameTitle, ext: format.fileExtension)
        panel.canCreateDirectories = true
        panel.allowsOtherFileTypes = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try payload.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                exportError = error.localizedDescription
                store.log.error("Failed exporting transcript to \(url.lastPathComponent): \(error)")
            }
        }
    }

    private func payload(for format: MacTranscriptFormat) -> String? {
        guard let transcript = selectedTranscript else { return nil }
        let title = AfterwordFormatters.displayTitle(for: manifest)
        let device = manifest.sourceDevice.displayName
        let engine = AfterwordFormatters.engineDisplayName(for: transcript.engine)

        switch format {
        case .plain: return transcript.plainText
        case .timestamped: return transcript.timestampedText
        case .srt: return transcript.srtText
        case .vtt: return transcript.vttText
        case .markdown:
            return transcript.markdownText(title: title, createdAt: manifest.createdAt, deviceName: device, engineDisplayName: engine)
        case .json:
            do {
                return try transcript.exportedJSON(title: title, createdAt: manifest.createdAt, deviceName: device, engineDisplayName: engine)
            } catch {
                exportError = error.localizedDescription
                return nil
            }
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
            Button {
                playback.skip(bySeconds: -15)
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.borderless)
            .disabled(!isLoaded)
            .accessibilityLabel("Back 15 seconds")
            .help("Back 15 seconds")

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

            Button {
                playback.skip(bySeconds: 15)
            } label: {
                Image(systemName: "goforward.15")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.borderless)
            .disabled(!isLoaded)
            .accessibilityLabel("Forward 15 seconds")
            .help("Forward 15 seconds")
        }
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
        if isScrubbing { return scrubSeconds }
        return isLoaded ? playback.currentTimeSeconds : 0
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

private struct MacLocaleOption: Identifiable, Hashable {
    let identifier: String?
    let label: String
    var id: String { identifier ?? "default" }

    static let all: [MacLocaleOption] = [
        MacLocaleOption(identifier: nil, label: "Default Language"),
        // Explicit auto-detection (Whisper/Parakeet), distinct from the Default language setting.
        MacLocaleOption(identifier: TranscriptionCoordinator.automaticLocaleIdentifier, label: "Automatic (detect)"),
        MacLocaleOption(identifier: "en_US", label: "English (en_US)"),
        MacLocaleOption(identifier: "es_ES", label: "Spanish (es_ES)"),
        MacLocaleOption(identifier: "fr_FR", label: "French (fr_FR)"),
        MacLocaleOption(identifier: "de_DE", label: "German (de_DE)"),
        MacLocaleOption(identifier: "ja_JP", label: "Japanese (ja_JP)"),
    ]
}

private struct MacTranscriptionBar: View {
    let store: AfterwordStore
    let recording: StoredRecording
    let isTrash: Bool
    let transcripts: [Transcript]
    let selectedTranscript: Transcript?
    @Binding var selectedEngineID: String?
    @Binding var isComparing: Bool

    private var appleSpeechID: String { AfterwordFormatters.appleSpeechEngineID }
    private var parakeetID: String { ParakeetModelCatalog.engineID }
    private var cohereID: String { CohereModelCatalog.engineID }
    private var whisperID: String { WhisperModelCatalog.engineID }
    private var selectedParakeetModelName: String {
        ParakeetModelCatalog.shortName(for: store.settings.effectiveParakeetModelVariant)
    }
    private var selectedCohereModelName: String {
        CohereModelCatalog.shortName(for: store.settings.effectiveCohereModelVariant)
    }
    private var selectedWhisperModelName: String {
        WhisperModelCatalog.shortName(for: store.settings.effectiveWhisperModelVariant)
    }

    private var activeAttempt: TranscriptionAttempt? {
        guard let attempt = store.transcription?.activeAttempt, attempt.key.recordingId == recording.id else {
            return nil
        }
        return attempt
    }

    private var isIdentifyingSpeakers: Bool {
        store.transcription?.activeDiarizationRecordingID == recording.id
    }

    private var stageDescription: String {
        if let stage = store.transcription?.activeStageDescription { return stage }
        if isIdentifyingSpeakers { return "Identifying speakers…" }
        return "Transcribing…"
    }

    /// A failure only matters while there's no newer transcript from that engine (a later success, or a
    /// transcript synced from another device, supersedes it).
    private var currentFailure: TranscriptionFailureRecord? {
        guard let failures = store.transcription?.failures else { return nil }
        return failures.first { failure in
            guard failure.key.recordingId == recording.id else { return false }
            guard let transcript = recording.transcriptsByEngine[failure.key.engineId] else { return true }
            return transcript.completedAt < failure.failedAt
        }
    }

    private var queuedRetries: [PendingManualRetry] {
        (store.transcription?.pendingManualRetries ?? []).filter {
            $0.key.recordingId == recording.id && $0.key != activeAttempt?.key
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                engineSwitcher
                Spacer(minLength: 8)
                primaryTranscribeButton
                retranscribeMenu
            }

            if activeAttempt != nil || isIdentifyingSpeakers {
                MacCallout(tint: .accentColor) {
                    ProgressView().controlSize(.small)
                } content: {
                    Text(stageDescription)
                        .font(.callout.weight(.medium))
                    if let progress = store.transcription?.activeStageProgress {
                        HStack(spacing: 8) {
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                                .accessibilityLabel(stageDescription)
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let activeAttempt {
                        Text(AfterwordFormatters.engineDisplayName(for: activeAttempt.key.engineId))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let failure = currentFailure {
                MacCallout(tint: .red) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red)
                } content: {
                    Text("\(AfterwordFormatters.engineDisplayName(for: failure.key.engineId)) couldn’t transcribe this recording")
                        .font(.callout.weight(.medium))
                    Text(failure.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } accessory: {
                    Button("Retry") {
                        Task {
                            await store.requestRetranscription(
                                recordingID: recording.id,
                                engineID: failure.key.engineId,
                                localeIdentifier: failure.localeIdentifier
                            )
                        }
                    }
                    .controlSize(.small)
                    .disabled(isTrash || store.capture.isRecording)
                }
            }

            if !queuedRetries.isEmpty {
                Label(
                    "Queued: " + queuedRetries
                        .map { AfterwordFormatters.engineDisplayName(for: $0.key.engineId) }
                        .joined(separator: ", "),
                    systemImage: "clock.arrow.circlepath"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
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

    @ViewBuilder
    private var primaryTranscribeButton: some View {
        let defaultID = store.resolvedDefaultEngineID
        let engineLabel = AfterwordFormatters.engineDisplayName(for: defaultID)
        let isEmpty = recording.transcriptsByEngine.isEmpty
        if isEmpty {
            Button {
                Task {
                    await store.requestRetranscription(
                        recordingID: recording.id,
                        engineID: defaultID,
                        localeIdentifier: nil
                    )
                }
            } label: {
                Label("Transcribe", systemImage: "waveform.badge.magnifyingglass")
            }
            .buttonStyle(.borderedProminent)
            .fixedSize()
            .disabled(isTrash || activeAttempt != nil || isIdentifyingSpeakers)
            .help("Transcribe immediately with \(engineLabel)")
        }
    }

    private var retranscribeMenu: some View {
        let defaultID = store.resolvedDefaultEngineID
        let defaultName = AfterwordFormatters.engineDisplayName(for: defaultID)
        return Menu {
            Button {
                Task {
                    await store.requestRetranscription(
                        recordingID: recording.id,
                        engineID: defaultID,
                        localeIdentifier: nil
                    )
                }
            } label: {
                Label("Transcribe with \(defaultName)", systemImage: "sparkles")
            }

            Divider()

            Button {
                Task {
                    await store.requestRetranscription(
                        recordingID: recording.id,
                        engineID: defaultID,
                        denoiseOverride: true
                    )
                }
            } label: {
                Label("Transcribe Again, Cleaning Noise First", systemImage: "waveform.badge.minus")
            }

            if let selectedTranscript {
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

            Divider()

            Menu {
                localeButtons(engineID: cohereID)
            } label: {
                Label("Cohere · \(selectedCohereModelName)", systemImage: "sparkles")
            }

            Menu {
                localeButtons(engineID: parakeetID)
            } label: {
                Label("Parakeet · \(selectedParakeetModelName)", systemImage: "bolt.horizontal.circle")
            }

            Menu {
                localeButtons(engineID: whisperID)
            } label: {
                Label("Whisper · \(selectedWhisperModelName)", systemImage: "waveform.badge.mic")
            }

            Menu {
                localeButtons(engineID: appleSpeechID)
            } label: {
                Label("Apple Speech", systemImage: "apple.logo")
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
        .disabled(isTrash || activeAttempt != nil || isIdentifyingSpeakers)
        .help(isTrash ? "Restore this recording to transcribe it" : "Choose an engine, language, noise cleaning, or speaker identification")
    }

    @ViewBuilder
    private func localeButtons(engineID: String) -> some View {
        let options = MacLocaleOption.all.filter { option in
            if option.identifier == TranscriptionCoordinator.automaticLocaleIdentifier {
                // Apple Speech can't detect the language itself.
                return engineID != appleSpeechID
            }
            let locale = option.identifier.map(Locale.init(identifier:))
            switch engineID {
            case ParakeetModelCatalog.engineID:
                return ParakeetModelCatalog.supportsLocale(locale, for: store.settings.effectiveParakeetModelVariant)
            case CohereModelCatalog.engineID:
                return CohereModelCatalog.supportsLocale(locale)
            case WhisperModelCatalog.engineID:
                return WhisperModelCatalog.supportsLocale(locale, for: store.settings.effectiveWhisperModelVariant)
            default:
                return true
            }
        }
        ForEach(options) { option in
            Button(option.label) {
                Task {
                    await store.requestRetranscription(
                        recordingID: recording.id,
                        engineID: engineID,
                        localeIdentifier: option.identifier
                    )
                }
            }
        }
    }

    private func caption(for transcript: Transcript) -> String {
        var parts: [String] = []
        if let model = transcript.model, !model.isEmpty { parts.append(model) }
        parts.append(transcript.localeIdentifier)
        parts.append(transcript.completedAt.formatted(date: .abbreviated, time: .shortened))
        return parts.joined(separator: " · ")
    }
}

// MARK: Transcript reader

private struct MacTranscriptReader: View {
    let store: AfterwordStore
    let recording: StoredRecording
    let transcript: Transcript?
    let isTrash: Bool

    @State private var speakerToRename: MacSpeakerRenameTarget?
    /// The segment being played.
    @State private var activeIndex: Int?

    var body: some View {
        if let transcript, !transcript.segments.isEmpty {
            let speakers = transcript.orderedSpeakers
            let ordinals = Dictionary(uniqueKeysWithValues: speakers.enumerated().map { ($0.element, $0.offset) })
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !speakers.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Click a speaker to rename")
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
                            let rawSpeaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
                            let speaker = rawSpeaker.flatMap { raw in
                                ordinals[raw].map { speakerPill(raw, ordinal: $0, transcript: transcript) }
                            }
                            MacSegmentRow(
                                segment: segment,
                                isActive: activeIndex == segment.index,
                                speaker: speaker
                            ) {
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
                    withAnimation(.easeInOut(duration: 0.3)) {
                        proxy.scrollTo(newValue, anchor: .center)
                    }
                }
            }
            .sheet(item: $speakerToRename) { target in
                MacSpeakerRenameSheet(name: target.displayName) { newName in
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
        return MacSpeakerPill(name: displayName, color: AfterwordFormatters.speakerColor(forOrdinal: ordinal)) {
            speakerToRename = MacSpeakerRenameTarget(
                engineID: transcript.engine,
                rawSpeaker: speaker,
                displayName: displayName
            )
        }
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
        } else if store.transcription?.failure(for: recording.id) != nil {
            ContentUnavailableView(
                "No Transcript",
                systemImage: "exclamationmark.bubble",
                description: Text("The last attempt failed. Retry above or choose a different engine.")
            )
        } else if isTrash {
            ContentUnavailableView(
                "No Transcript",
                systemImage: "text.quote",
                description: Text("Restore this recording to transcribe it.")
            )
        } else if store.isTranscribedAutomatically(recording) {
            ContentUnavailableView(
                "Waiting to Transcribe",
                systemImage: "hourglass",
                description: Text("This recording is queued for local transcription on this Mac.")
            )
        } else {
            ContentUnavailableView(
                "No Transcript Yet",
                systemImage: "text.quote",
                description: Text(
                    recording.manifest.isBulkImport
                        ? "Imported recordings aren’t transcribed automatically. Use Transcribe above to run it here now."
                        : "Auto-transcribe is off on this Mac, so your transcription hub will handle it. Use Transcribe above to run it here now."
                )
            )
        }
    }
}

private struct MacSegmentRow: View {
    let segment: TranscriptSegment
    let isActive: Bool
    let speaker: MacSpeakerPill?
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
                    Text(segment.text)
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
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Play from \(segment.formattedStartTimestamp)", systemImage: "play.fill", action: onActivate)
            Button("Copy Segment", systemImage: "doc.on.doc", action: onCopy)
        }
        .animation(.easeOut(duration: 0.15), value: isActive)
        .animation(.easeOut(duration: 0.1), value: isHovering)
    }
}

private struct MacSpeakerPill: View {
    let name: String
    let color: Color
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
        .accessibilityLabel("Rename speaker \(name)")
        .help("Rename speaker \(name)")
    }
}

private struct MacSpeakerRenameTarget: Identifiable {
    let engineID: String
    let rawSpeaker: String
    let displayName: String

    var id: String { rawSpeaker }
}

private struct MacSpeakerRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool
    @State private var name: String
    let onRename: (String?) -> Void

    init(name: String, onRename: @escaping (String?) -> Void) {
        _name = State(initialValue: name)
        self.onRename = onRename
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Speaker").font(.headline)
            TextField("Speaker Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit {
                    if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { finish(name) }
                }
            HStack {
                Button("Reset to Default") { finish(nil) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { finish(name) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { isFocused = true }
    }

    private func finish(_ name: String?) {
        onRename(name)
        dismiss()
    }
}

// MARK: - Rename sheet

private struct MacRenameSheet: View {
    let recording: StoredRecording
    let onRename: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Recording")
                .font(.headline)
            TextField(
                "Title",
                text: $title,
                prompt: Text(AfterwordFormatters.defaultTitle(
                    for: recording.manifest.createdAt,
                    device: recording.manifest.sourceDevice
                ))
            )
            .textFieldStyle(.roundedBorder)
            .focused($isFocused)
            .onSubmit(commit)
            Text("Leave empty to use the default title.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Rename", action: commit)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear {
            title = recording.manifest.title ?? ""
            isFocused = true
        }
    }

    private func commit() {
        onRename(title)
        dismiss()
    }
}

// MARK: - Empty states

private struct MacTrashEmptyState: View {
    var body: some View {
        ContentUnavailableView(
            "Recently Deleted is Empty",
            systemImage: "trash",
            description: Text("Recordings you delete stay here for 30 days, then they’re permanently removed from all your devices.")
        )
    }
}

// MARK: - Shared components (also used by the menu bar & settings)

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

struct MacPill: View {
    let text: String
    let symbol: String
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
            Text(text)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.12), in: Capsule())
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

private extension MacBanner where Accessory == EmptyView {
    init(symbol: String, tint: Color, message: String, onDismiss: @escaping () -> Void) {
        self.init(symbol: symbol, tint: tint, message: message, onDismiss: onDismiss) { EmptyView() }
    }
}

private extension MacCallout where Accessory == EmptyView {
    init(
        tint: Color,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(tint: tint, leading: leading, content: content) { EmptyView() }
    }
}

private struct MacCallout<Leading: View, Content: View, Accessory: View>: View {
    let tint: Color
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var content: () -> Content
    @ViewBuilder var accessory: () -> Accessory

    init(
        tint: Color,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder accessory: @escaping () -> Accessory
    ) {
        self.tint = tint
        self.leading = leading
        self.content = content
        self.accessory = accessory
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            leading()
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                content()
            }
            Spacer(minLength: 8)
            accessory()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 0.5)
        )
    }
}

/// Minimal wrapping layout for metadata chips.
private struct MacFlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(maxWidth: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.reduce(CGFloat(0)) { $0 + $1.height } + lineSpacing * CGFloat(max(0, rows.count - 1))
        let width = rows.map(\.width).max() ?? 0
        // An unbounded proposal (e.g. inside a horizontal stack) must not report an infinite width.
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
                Picker("Base", selection: $baseEngineID) {
                    ForEach(transcripts, id: \.engine) { tx in
                        Text(label(for: tx)).tag(tx.engine)
                    }
                }
                .labelsHidden()
                .fixedSize()

                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Compare", selection: $compareEngineID) {
                    ForEach(transcripts, id: \.engine) { tx in
                        Text(label(for: tx)).tag(tx.engine)
                    }
                }
                .labelsHidden()
                .fixedSize()

                Spacer(minLength: 8)

                if let diff = comparison?.diff {
                    if diff.isIdentical {
                        MacPill(text: "Identical", symbol: "checkmark", tint: .green)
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
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(md, forType: .string)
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

    private func label(for transcript: Transcript) -> String {
        let base = AfterwordFormatters.engineDisplayName(for: transcript.engine)
        guard let model = transcript.model, !model.isEmpty else { return base }
        switch transcript.engine {
        case ParakeetModelCatalog.engineID:
            return "\(base) (\(ParakeetModelCatalog.shortName(for: model)))"
        case CohereModelCatalog.engineID:
            return "\(base) (\(CohereModelCatalog.shortName(for: model)))"
        case WhisperModelCatalog.engineID:
            return "\(base) (\(WhisperModelCatalog.shortName(for: model)))"
        default:
            return base
        }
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
