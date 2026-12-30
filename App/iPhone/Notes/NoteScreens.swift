#if os(iOS)
import AfterwordCore
import SwiftUI

// MARK: - Binder

/// The first screen of Notes: search, pinned pages, the binder's sections and the latest pages.
struct BinderScreen: View {
    @Environment(NotesStore.self) private var notes
    @Environment(NotesNavigator.self) private var navigator
    let store: AfterwordStore
    let close: (() -> Void)?

    @State private var query = ""
    @State private var collapsed: Set<UUID> = []
    @State private var editingTopic: TopicEditorView.Target?
    @State private var deletingTopic: UUID?
    @State private var deletingNote: UUID?

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespaces).isEmpty { binder } else { results }
        }
        .binderList()
        .overlay(alignment: .bottomTrailing) { NewNoteButtons(topicID: nil) }
        .notesSearch($query, prompt: notes.isPrivate ? "Search private notes" : "Search notes and recordings")
        .navigationTitle(notes.isPrivate ? "Private" : "Notes")
        .notesSubtitle(NotesStore.counted(notes.noteCount(.all)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let close {
                ToolbarItem(placement: .topBarLeading) { Button("Done", action: close) }
                ToolbarItem(placement: .topBarTrailing) { PrivateLockButton(section: store.privateSection, close: close) }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("New Topic", systemImage: "folder.badge.plus") { editingTopic = .new(parent: nil) }
            }
        }
        .sheet(item: $editingTopic) { TopicEditorView(target: $0).environment(notes) }
        .deleteTopicDialog($deletingTopic, model: notes)
        .deleteNoteDialog($deletingNote, model: notes)
    }

    // MARK: Search

    @ViewBuilder
    private var results: some View {
        let found = notes.binder.search(query)
        let recordings = store.recordings(matching: query)
        let words = notes.binder.parseSearch(query).words
        BinderHeading(title: found.isEmpty ? "No Notes Found" : NotesStore.counted(found.count))
        ForEach(found) { NoteLink(note: $0, showsContext: true, highlight: words, deleting: $deletingNote) }
        if !recordings.isEmpty {
            BinderHeading(title: NotesStore.counted(recordings.count, "recording"))
            ForEach(recordings.prefix(20)) { recording in
                Button { store.recordingToShow = recording.id } label: { RecordingResultRow(recording: recording) }
                    .buttonStyle(.plain)
                    .binderRow()
            }
        }
        if found.isEmpty { SearchTips(query: $query).binderRow() }
    }

    // MARK: Sections

    @ViewBuilder
    private var binder: some View {
        let pinned = notes.binder.notes.values.filter(\.isPinned).sorted { $0.modifiedAt > $1.modifiedAt }
        if !pinned.isEmpty {
            BinderHeading(title: "Pinned")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(pinned) { note in
                        Button { navigator.open(note.id) } label: { PinnedPageCard(note: note) }
                            .buttonStyle(.plain)
                            .contextMenu { NoteActionButtons(note: note, deleting: $deletingNote) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }
            .binderRow(EdgeInsets(top: 2, leading: 0, bottom: 10, trailing: 0))
        }

        ForEach(notes.flatTopics(collapsed: collapsed), content: topicRow)
        listRow("All Notes", color: libraryTint, count: notes.noteCount(.all), route: .list(.all))
        let unfiled = notes.noteCount(.unfiled)
        if unfiled > 0, !notes.binder.topics.isEmpty {
            listRow("Quick Notes", color: BinderPalette.quickNoteTab, count: unfiled, route: .list(.unfiled))
        }
        let deleted = notes.recentlyDeleted.count
        if deleted > 0 {
            listRow("Recently Deleted", color: .secondary.opacity(0.6), count: deleted, route: .recentlyDeleted)
        }
        if !notes.isPrivate {
            PrivateRow(section: store.privateSection, page: .notes)
                .frame(minHeight: 40)
                .binderRow(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        }

        let recent = notes.binder.notes.values.filter { !$0.isPinned }.sorted { $0.modifiedAt > $1.modifiedAt }.prefix(40)
        if !recent.isEmpty {
            BinderHeading(title: "Recent")
            ForEach(recent) { NoteLink(note: $0, showsContext: true, deleting: $deletingNote) }
        } else if pinned.isEmpty, notes.isLoaded {
            ContentUnavailableView("No Notes Yet", systemImage: "note.text", description: Text("Tap + to write your first note."))
                .binderRow(EdgeInsets(top: 40, leading: 16, bottom: 0, trailing: 16))
        }
    }

    private func listRow(_ title: String, color: Color, count: Int, route: NotesRoute) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: 16) {
                SectionTabGlyph(color: color)
                rowTitle(title, count: count)
            }
        }
        .navigationLinkIndicatorVisibility(.hidden)
        .binderRow(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 16))
    }

    private func rowTitle(_ title: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 17)).lineLimit(1)
            Spacer(minLength: 8)
            if count > 0 { Text("\(count)").font(.footnote.monospacedDigit()).foregroundStyle(.tertiary) }
        }
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }

    private func topicRow(_ node: TopicNode) -> some View {
        HStack(spacing: 0) {
            if !node.children.isEmpty {
                let isOpen = !collapsed.contains(node.id)
                Button {
                    withAnimation(.snappy(duration: 0.22)) { collapsed.formSymmetricDifference([node.id]) }
                    Haptics.selection()
                } label: {
                    HStack(spacing: 6) {
                        SectionGroupTabGlyph()
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                    }
                    .padding(.trailing, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(isOpen ? "Collapse" : "Expand") \(node.topic.name)")
            }
            NavigationLink(value: NotesRoute.list(.topic(node.id))) {
                HStack(spacing: 16) {
                    if node.children.isEmpty { SectionTabGlyph(color: node.color, isNested: node.depth > 0) }
                    rowTitle(node.topic.name, count: node.count)
                }
            }
            .navigationLinkIndicatorVisibility(.hidden)
        }
        .binderRow(EdgeInsets(top: 2, leading: CGFloat(node.depth) * 20, bottom: 2, trailing: 16))
        .contextMenu {
            Button("Edit Topic…", systemImage: "pencil") { editingTopic = .edit(node.id) }
            Button("New Topic Inside…", systemImage: "plus") { editingTopic = .new(parent: node.id) }
            Button("Delete Topic…", systemImage: "trash", role: .destructive) { deletingTopic = node.id }
        }
    }
}

private struct PinnedPageCard: View {
    @Environment(NotesStore.self) private var notes
    let note: StoredNote

    var body: some View {
        let accent = notes.primaryTopicColor(of: note) ?? libraryTint
        let preview = NoteHighlight.plain(note.preview)
        HStack(spacing: 0) {
            Rectangle().fill(accent).frame(width: 4)
            VStack(alignment: .leading, spacing: 4) {
                Text(note.title.isEmpty ? "New Note" : note.title).font(.subheadline.weight(.medium)).lineLimit(1)
                if !preview.isEmpty { Text(preview).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    if let topic = notes.topic(notes.binder.effectiveTopicIDs(note).first) {
                        Text(topic.name).foregroundStyle(accent).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(note.modifiedAt.compactRelative).monospacedDigit().foregroundStyle(.tertiary)
                }
                .font(.caption2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
        }
        .frame(width: 176, height: 96, alignment: .topLeading)
        .background(BinderPalette.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(BinderPalette.cardBorder, lineWidth: 0.75))
    }
}

// MARK: - Lists

/// All notes, quick notes, or a section: the sections beside and inside it, then its pages, as a list or a table.
struct NotesListScreen: View {
    @Environment(NotesStore.self) private var notes
    @Environment(NotesNavigator.self) private var navigator
    @Environment(\.dismiss) private var dismiss
    let store: AfterwordStore
    /// Changes when a section beside it is chosen.
    @State var filter: NoteFilter

    @State private var query = ""
    @State private var options = NoteListOptions()
    /// Shows the sub-notes of every page here, instead of the pages.
    @State private var showsEntries = false
    @State private var editingTopic: TopicEditorView.Target?
    @State private var deletingTopic: UUID?
    @State private var deletingNote: UUID?
    @State private var width: CGFloat = 390

    private var topicID: UUID? {
        if case .topic(let id) = filter { id } else { nil }
    }
    private var topic: NoteTopic? { notes.topic(topicID) }

    private var title: String {
        switch filter {
        case .all: "All Notes"
        case .unfiled: "Quick Notes"
        case .topic: topic?.name ?? "Topic"
        }
    }

    private var subtitle: String {
        if let parent = notes.topic(topic?.parentID) { return notes.binder.topicPath(parent.id) }
        return NotesStore.counted(notes.noteCount(filter))
    }

    private var entryLabel: String {
        let label = topic?.template?.entryLabel?.trimmingCharacters(in: .whitespaces) ?? ""
        return label.isEmpty ? "Sub-notes" : label
    }

    var body: some View {
        let fields = topicID.map { notes.listFields(forTopic: $0, entries: showsEntries) } ?? []
        let entries = topicID.map { notes.binder.entries(inTopic: $0) } ?? []
        let hasEntries = !entries.isEmpty || topic?.template.map { $0.entryLabel != nil || !$0.entryFields.isEmpty } == true
        let list = listed
        let inside = query.isEmpty && !showsEntries ? topicID.map { notes.binder.childTopics(of: $0) } ?? [] : []
        let isTable = topicID.map { notes.tableTopics.contains($0) } ?? false

        List {
            ForEach(inside) { topic in
                NavigationLink(value: NotesRoute.list(.topic(topic.id))) {
                    HStack(spacing: 16) {
                        SectionTabGlyph(color: TopicStyle.color(topic.color), isNested: true)
                        Text(topic.name).font(.system(size: 17)).lineLimit(1)
                        Spacer(minLength: 8)
                        Text("\(notes.noteCount(.topic(topic.id)))").font(.footnote.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 40)
                }
                .navigationLinkIndicatorVisibility(.hidden)
                .binderRow(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 16))
            }
            if !list.isEmpty || hasEntries || !options.filters.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(showsEntries ? "All \(entryLabel)" : "Pages").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        Spacer()
                        SortMenu(options: $options, fields: fields).foregroundStyle(options.filters.isEmpty ? Color.secondary : libraryTint)
                    }
                    if hasEntries {
                        Picker("Show", selection: $showsEntries) {
                            Text("Pages").tag(false)
                            Text("All \(entryLabel)").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    FilterChips(options: $options, fields: fields)
                }
                .binderRow(EdgeInsets(top: 10, leading: 16, bottom: 6, trailing: 16))
            }
            if isTable, !list.isEmpty {
                let columns = NoteTable.columns(fields, width: width)
                Section {
                    ForEach(list) { note in
                        NoteTableRow(note: note, columns: columns, showsParent: showsEntries)
                            .binderRow(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16), selected: navigator.sidePage == note.id)
                            .noteActions(note, deleting: $deletingNote)
                    }
                } header: {
                    NoteTableHeader(columns: columns, hidden: fields.count - columns.count, options: $options)
                        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
                }
            } else {
                let words = query.isEmpty ? [] : notes.binder.parseSearch(query).words
                ForEach(list) { note in
                    if topicID == nil || showsEntries || !query.isEmpty {
                        NoteLink(note: note, showsContext: filter == .all || showsEntries, highlight: words, deleting: $deletingNote)
                    } else {
                        PageRows(note: note, deleting: $deletingNote)
                    }
                }
            }
        }
        .binderList()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let siblings = topic?.parentID.map({ notes.binder.childTopics(of: $0) }), siblings.count > 1 {
                SectionTabStrip(topics: siblings, selected: topicID) { filter = .topic($0) }
            }
        }
        .overlay {
            if list.isEmpty, inside.isEmpty { emptyState }
        }
        .overlay(alignment: .bottomTrailing) { NewNoteButtons(topicID: topicID) }
        .notesSearch($query, prompt: "Search \(title)")
        .navigationTitle(title)
        .notesSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: filter) { showsEntries = false }
        .onChange(of: fields) { options.dropFields() }
        .toolbar {
            if let topicID {
                if !fields.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(isTable ? "Show as List" : "Show as Table", systemImage: isTable ? "list.bullet" : "tablecells") {
                            notes.tableTopics.formSymmetricDifference([topicID])
                            Haptics.selection()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Topic Options", systemImage: "ellipsis") {
                        Button("Edit Topic…", systemImage: "pencil") { editingTopic = .edit(topicID) }
                        Button("New Topic Inside…", systemImage: "plus") { editingTopic = .new(parent: topicID) }
                        Button("Delete Topic…", systemImage: "trash", role: .destructive) { deletingTopic = topicID }
                    }
                }
            }
        }
        .sheet(item: $editingTopic) { TopicEditorView(target: $0).environment(notes) }
        .deleteTopicDialog($deletingTopic, model: notes) { _ in dismiss() }
        .deleteNoteDialog($deletingNote, model: notes)
    }

    private var listed: [StoredNote] {
        if showsEntries, let topicID {
            return notes.binder.entries(
                inTopic: topicID, matching: query, sort: options.sort, ascending: options.ascending, fieldFilters: options.filters
            )
        }
        return notes.binder.notes(filter, matching: query, sort: options.sort, ascending: options.ascending, fieldFilters: options.filters)
    }

    @ViewBuilder
    private var emptyState: some View {
        if !query.isEmpty {
            ContentUnavailableView.search(text: query)
        } else if !options.filters.isEmpty {
            ContentUnavailableView("Nothing Matches", systemImage: "line.3.horizontal.decrease.circle", description: Text("Remove a filter to see more."))
        } else if showsEntries {
            ContentUnavailableView(
                "No \(entryLabel) Yet", systemImage: "list.bullet.indent", description: Text("Open a page here and add \(entryLabel.lowercased()) to it.")
            )
        } else {
            ContentUnavailableView("No Pages", systemImage: "note.text", description: Text("Tap + to start one."))
        }
    }
}

/// A page, and the pages under it once it is unfolded.
private struct PageRows: View {
    @Environment(NotesStore.self) private var notes
    @Environment(NotesNavigator.self) private var navigator
    let note: StoredNote
    @Binding var deleting: UUID?

    var body: some View {
        let subNotes = notes.binder.subNotes(of: note.id)
        let isOpen = notes.expandedParentNotes.contains(note.id)
        HStack(spacing: 8) {
            PageLink(id: note.id) { NoteRow(note: note, showsPreview: false, showsSubNoteCount: false) }
            if !subNotes.isEmpty {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { notes.expandedParentNotes.formSymmetricDifference([note.id]) }
                    Haptics.selection()
                } label: {
                    HStack(spacing: 3) {
                        Text("\(subNotes.count)").font(.caption.monospacedDigit())
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(BinderPalette.cardFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(isOpen ? "Hide" : "Show") \(NotesStore.counted(subNotes.count, "sub-note"))")
            }
        }
        .binderRow(selected: navigator.sidePage == note.id)
        .noteActions(note, deleting: $deleting)

        if isOpen {
            ForEach(subNotes) { subNote in
                PageLink(id: subNote.id) {
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill((notes.primaryTopicColor(of: note) ?? libraryTint).opacity(0.7))
                            .frame(width: 2, height: 22)
                        NoteRow(note: subNote, showsPreview: false)
                    }
                }
                .binderRow(EdgeInsets(top: 7, leading: 32, bottom: 7, trailing: 16), selected: navigator.sidePage == subNote.id)
                .noteActions(subNote, deleting: $deleting)
            }
        }
    }
}

/// The sections beside this one, to change between with one tap.
private struct SectionTabStrip: View {
    let topics: [NoteTopic]
    let selected: UUID?
    let select: (UUID) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(topics) { topic in
                        let isSelected = topic.id == selected, tint = TopicStyle.color(topic.color)
                        Button {
                            Haptics.selection()
                            select(topic.id)
                        } label: {
                            HStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 2).fill(tint).frame(width: 4, height: 16)
                                Text(topic.name)
                                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? .primary : .secondary)
                                    .lineLimit(1)
                            }
                            .padding(.leading, 8)
                            .padding(.trailing, 12)
                            .frame(height: 32)
                            .background(isSelected ? tint.opacity(0.2) : BinderPalette.cardFill, in: Capsule())
                            .overlay(Capsule().strokeBorder(isSelected ? tint.opacity(0.65) : BinderPalette.cardBorder))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(BinderPalette.listCanvas)
            .onAppear { proxy.scrollTo(selected, anchor: .center) }
        }
    }
}

// MARK: - Table

/// A topic's fields as columns beside the titles.
private enum NoteTable {
    static let spacing: CGFloat = 10

    static func width(_ type: NoteFieldType) -> CGFloat {
        switch type {
        case .rating: 64
        case .number: 54
        case .date: 64
        case .bool: 30
        case .select: 82
        case .text: 92
        }
    }

    /// As many fields as fit, in the topic's order.
    static func columns(_ fields: [NoteFieldDefinition], width: CGFloat) -> [NoteFieldDefinition] {
        var left = width - 32 - 112
        return Array(fields.prefix { field in
            left -= self.width(field.type) + spacing
            return left >= 0
        })
    }

    static func alignment(_ type: NoteFieldType) -> Alignment {
        switch type {
        case .number: .trailing
        case .bool: .center
        default: .leading
        }
    }
}

/// Column titles. Tapping one sorts by it, tapping it again turns the order around.
private struct NoteTableHeader: View {
    let columns: [NoteFieldDefinition]
    /// Fields there was no room for.
    let hidden: Int
    @Binding var options: NoteListOptions

    var body: some View {
        HStack(spacing: NoteTable.spacing) {
            title("Title", sort: .title).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(columns) { field in
                title(field.type == .bool ? String(field.name.prefix(3)) : field.name, sort: .field(field.id))
                    .frame(width: NoteTable.width(field.type), alignment: NoteTable.alignment(field.type))
            }
            if hidden > 0 {
                Text("+\(hidden)").font(.caption2).foregroundStyle(.tertiary).accessibilityLabel("\(hidden) more fields don’t fit")
            }
        }
        .font(.caption.weight(.semibold))
        .textCase(nil)
    }

    private func title(_ title: String, sort: NoteSort) -> some View {
        Button {
            if options.sort == sort { options.ascending.toggle() } else { (options.sort, options.ascending) = (sort, false) }
            Haptics.selection()
        } label: {
            HStack(spacing: 2) {
                Text(title).lineLimit(1)
                if options.sort == sort { Image(systemName: options.ascending ? "chevron.up" : "chevron.down").font(.caption2.weight(.bold)) }
            }
            .foregroundStyle(options.sort == sort ? libraryTint : .secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Sort by \(title)")
    }
}

private struct NoteTableRow: View {
    @Environment(NotesStore.self) private var notes
    let note: StoredNote
    let columns: [NoteFieldDefinition]
    let showsParent: Bool

    var body: some View {
        PageLink(id: note.id) {
            HStack(spacing: NoteTable.spacing) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 4) {
                        if note.isPinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.orange) }
                        Text(note.title.isEmpty ? "New Note" : note.title).font(.callout.weight(.medium)).lineLimit(1)
                    }
                    if showsParent, let parent = notes.note(note.parentID) {
                        Text(parent.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ForEach(columns) { field in
                    cell(note.manifest.field(field.id)?.data)
                        .lineLimit(1)
                        .frame(width: NoteTable.width(field.type), alignment: NoteTable.alignment(field.type))
                }
            }
        }
    }

    @ViewBuilder
    private func cell(_ data: NoteFieldData?) -> some View {
        switch data {
        case nil: Text("–").font(.footnote).foregroundStyle(.quaternary)
        case .rating?: Text(data?.displayText ?? "").font(.caption2).foregroundStyle(.yellow)
        case .bool(let yes)?: Image(systemName: yes ? "checkmark" : "xmark").font(.caption.weight(.semibold)).foregroundStyle(yes ? .green : .secondary)
        case .date(let day)?: Text(NoteFieldFormat.date(from: day)?.shortDay ?? day).font(.footnote).foregroundStyle(.secondary)
        case let data?: Text(NoteFieldFormat.display(data)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Page

/// One page, on paper that scrolls with its title, its fields and what is under it.
struct NotePageScreen: View {
    @Environment(NotesStore.self) private var notes
    @Environment(NotesNavigator.self) private var navigator
    @Environment(\.dismiss) private var dismiss
    let store: AfterwordStore
    let id: UUID

    @State private var editing: NoteEditing?

    var body: some View {
        Group {
            if let note = notes.note(id), let editing {
                NoteEditor(
                    page: editing.page, note: note, editing: editing, settings: notes.settings,
                    startsIn: note.text.isEmpty ? (editing.page.picker == nil ? .title : nil) : editing.page.title.isEmpty ? .body : nil
                )
                .ignoresSafeArea(.container, edges: .bottom)
                .notePageSheets(editing.page, store: store) { if !navigator.isSplit { dismiss() } }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu("Note Options", systemImage: "ellipsis") { NotePageMenu(page: editing.page, note: note) }
                    }
                }
            } else {
                ContentUnavailableView("Note Not Found", systemImage: "questionmark.folder").opacity(editing == nil ? 0 : 1)
            }
        }
        .background(BinderPalette.pageCanvas.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        // The page takes the whole screen, unless its list is beside it.
        .toolbar(navigator.isSplit ? .automatic : .hidden, for: .tabBar)
        .onAppear {
            guard editing == nil else { return }
            let page = NotePage(model: notes, noteID: id)
            page.openNote = { navigator.push($0) }
            page.openTopic = { navigator.openTopic($0) }
            page.openRecording = { store.showRecording($0) }
            if let pending = notes.pickerToShow, pending.noteID == id {
                notes.pickerToShow = nil
                page.picker = pending.picker
            }
            editing = NoteEditing(page: page)
        }
        .onDisappear {
            // Still there under another page, or behind the other tab: a page without anything on it yet stays.
            if navigator.path.contains(.page(id)) { notes.saveTyping() } else { notes.finishEditing(id) }
        }
    }
}
#endif
