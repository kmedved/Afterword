#if os(macOS)
import AfterwordCore
import SwiftUI

/// What the Notes part of the sidebar can show.
enum MacNotesPlace: Hashable {
    case list(NoteFilter)
    case recentlyDeleted
}

/// A row of the sidebar.
enum MacSidebarItem: Hashable {
    case recordings(LibraryScope)
    case notes(MacNotesPlace)
}

/// The sidebar's Notes: every note, quick notes, the binder's topics, and what was deleted.
struct MacNotesSidebarSection: View {
    let notes: NotesStore

    @State private var editingTopic: TopicEditorView.Target?
    @State private var deletingTopic: UUID?

    var body: some View {
        Section {
            row("All Notes", "note.text", count: notes.noteCount(.all), .list(.all))
            if !notes.binder.topics.isEmpty { row("Quick Notes", "bolt", count: notes.noteCount(.unfiled), .list(.unfiled)) }
            OutlineGroup(notes.topicTree(), children: \.outline) { node in
                Label { Text(node.topic.name) } icon: {
                    Image(systemName: TopicStyle.icon(node.topic.icon)).foregroundStyle(node.color)
                }
                .badge(node.count)
                .tag(MacSidebarItem.notes(.list(.topic(node.id))))
                .contextMenu {
                    Button("Edit Topic…", systemImage: "pencil") { editingTopic = .edit(node.id) }
                    Button("New Topic Inside…", systemImage: "plus") { editingTopic = .new(parent: node.id) }
                    Button("Delete Topic…", systemImage: "trash", role: .destructive) { deletingTopic = node.id }
                }
            }
            let deleted = notes.recentlyDeleted.count
            if deleted > 0 { row("Recently Deleted", "trash", count: deleted, .recentlyDeleted) }
        } header: {
            HStack {
                Text("Notes")
                Spacer()
                Button("New Topic", systemImage: "plus") { editingTopic = .new(parent: nil) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("New topic")
            }
        }
        .sheet(item: $editingTopic) { TopicEditorView(target: $0).environment(notes) }
        .deleteTopicDialog($deletingTopic, model: notes)
    }

    private func row(_ title: String, _ symbol: String, count: Int, _ place: MacNotesPlace) -> some View {
        Label(title, systemImage: symbol)
            .badge(count)
            .tag(MacSidebarItem.notes(place))
            .accessibilityLabel("\(title), \(NotesStore.counted(count))")
    }
}

/// The notes in one place, or everything that matches a search, recordings too.
struct MacNotesList: View {
    @Environment(NotesStore.self) private var notes
    @Bindable var store: AfterwordStore
    let filter: NoteFilter
    @Binding var open: UUID?

    @State private var options = NoteListOptions()
    @State private var deleting: UUID?

    private var topicID: UUID? {
        if case .topic(let id) = filter { id } else { nil }
    }

    private var title: String {
        switch filter {
        case .all: "All Notes"
        case .unfiled: "Quick Notes"
        case .topic(let id): notes.topic(id)?.name ?? "Topic"
        }
    }

    /// A note, and the sub-notes unfolded under it.
    private struct Row: Identifiable {
        let note: StoredNote
        var isSubNote = false
        var id: UUID { note.id }
    }

    var body: some View {
        let query = store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = topicID.map { notes.listFields(forTopic: $0, entries: false) } ?? []
        let found = query.isEmpty
            ? notes.binder.notes(filter, sort: options.sort, ascending: options.ascending, fieldFilters: options.filters)
            : notes.binder.search(query)
        let rows = found.flatMap { note in
            [Row(note: note)] + (query.isEmpty && notes.expandedParentNotes.contains(note.id)
                ? notes.binder.subNotes(of: note.id).map { Row(note: $0, isSubNote: true) } : [])
        }
        let recordings = query.isEmpty ? [] : store.recordings(matching: query)
        let words = query.isEmpty ? [] : notes.binder.parseSearch(query).words

        List(selection: $open) {
            Section {
                ForEach(rows) { row in
                    HStack(spacing: 8) {
                        if row.isSubNote {
                            RoundedRectangle(cornerRadius: 1).fill(notes.primaryTopicColor(of: row.note) ?? .accentColor).frame(width: 2, height: 22)
                        }
                        NoteRow(
                            note: row.note, showsContext: !query.isEmpty || filter == .all && !row.isSubNote, highlight: words,
                            showsSubNoteCount: false
                        )
                        if query.isEmpty, !row.isSubNote { disclosure(row.note) }
                    }
                    .padding(.vertical, 4)
                    .padding(.leading, row.isSubNote ? 14 : 0)
                    .tag(row.id)
                    .contextMenu { NoteActionButtons(note: row.note, deleting: $deleting) }
                }
            } header: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(query.isEmpty ? NotesStore.counted(rows.count { !$0.isSubNote }) : "\(NotesStore.counted(found.count)) found")
                        Spacer()
                        if query.isEmpty { SortMenu(options: $options, fields: fields).buttonStyle(.borderless) }
                    }
                    FilterChips(options: $options, fields: fields)
                }
            }
            if !recordings.isEmpty {
                Section(NotesStore.counted(recordings.count, "recording")) {
                    ForEach(recordings.prefix(20)) { recording in
                        Button { store.showRecording(recording.id) } label: { RecordingResultRow(recording: recording) }
                            .buttonStyle(.plain)
                            .selectionDisabled()
                    }
                }
            }
            if !query.isEmpty, found.isEmpty { SearchTips(query: $store.searchQuery).selectionDisabled() }
        }
        .listStyle(.inset)
        .navigationTitle(title)
        .overlay {
            if rows.isEmpty, query.isEmpty, notes.isLoaded {
                ContentUnavailableView(
                    options.filters.isEmpty ? "No Notes" : "Nothing Matches", systemImage: "note.text",
                    description: Text(options.filters.isEmpty ? "Press ⌘N to write one." : "Remove a filter to see more.")
                )
            }
        }
        .onDeleteCommand { deleting = open }
        .onChange(of: filter) { options.dropFields() }
        .deleteNoteDialog($deleting, model: notes) { if $0 == open { open = nil } }
    }

    @ViewBuilder
    private func disclosure(_ note: StoredNote) -> some View {
        let count = notes.binder.subNoteCount(note.id)
        if count > 0 {
            let isOpen = notes.expandedParentNotes.contains(note.id)
            Button { notes.expandedParentNotes.formSymmetricDifference([note.id]) } label: {
                HStack(spacing: 3) {
                    Text("\(count)").font(.caption.monospacedDigit())
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(BinderPalette.fill, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(isOpen ? "Hide" : "Show") \(NotesStore.counted(count, "sub-note"))")
        }
    }
}

/// The notes a search of the recordings also finds.
struct MacNoteResults: View {
    let notes: NotesStore
    let found: [StoredNote]
    let query: String

    var body: some View {
        if !found.isEmpty {
            let words = notes.binder.parseSearch(query).words
            Section(NotesStore.counted(found.count)) {
                ForEach(found.prefix(20)) { note in
                    Button { notes.noteToShow = note.id } label: { NoteRow(note: note, showsContext: true, highlight: words) }
                        .buttonStyle(.plain)
                        .selectionDisabled()
                }
            }
            .environment(notes)
        }
    }
}
#endif
