#if os(iOS) || os(macOS)
import AfterwordCore
import SwiftUI

// What the lists of notes on iPhone and Mac are made of.

/// A topic and the topics in it, for an outline.
struct TopicNode: Identifiable, Hashable {
    let topic: NoteTopic
    let depth: Int
    /// Notes in it.
    let count: Int
    let children: [TopicNode]

    var id: UUID { topic.id }
    /// Nil without any, so an outline shows no triangle.
    var outline: [TopicNode]? { children.isEmpty ? nil : children }
    var color: Color { TopicStyle.color(topic.color) }
}

extension NotesStore {
    func topicTree(under parent: UUID? = nil, depth: Int = 0) -> [TopicNode] {
        guard depth < 20 else { return [] }
        return binder.childTopics(of: parent).map { topic in
            TopicNode(topic: topic, depth: depth, count: noteCount(.topic(topic.id)), children: topicTree(under: topic.id, depth: depth + 1))
        }
    }

    /// Every topic in outline order, without what is inside the `collapsed` ones.
    func flatTopics(collapsed: Set<UUID> = []) -> [TopicNode] {
        func flat(_ nodes: [TopicNode]) -> [TopicNode] {
            nodes.flatMap { [$0] + (collapsed.contains($0.id) ? [] : flat($0.children)) }
        }
        return flat(topicTree())
    }

    func noteCount(_ filter: NoteFilter) -> Int { binder.notes(filter).count }

    /// The fields a list can be sorted and filtered by, and shown as columns.
    func listFields(forTopic id: UUID, entries: Bool) -> [NoteFieldDefinition] {
        let template = topic(id)?.template
        return (entries ? template?.entryFields : template?.noteFields) ?? []
    }

    /// The color of the first topic a note is in.
    func primaryTopicColor(of note: StoredNote) -> Color? {
        topic(binder.effectiveTopicIDs(note).first).map { TopicStyle.color($0.color) }
    }

    static func counted(_ count: Int, _ noun: String = "note") -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }
}

// MARK: - Rows

/// A note in a list: its title, then where it is, its fields and how it goes on.
struct NoteRow: View {
    @Environment(NotesStore.self) private var model
    let note: StoredNote
    /// Shows the topic (or the note) it belongs to.
    var showsContext = false
    /// Search words to mark.
    var highlight: [String] = []
    /// Shows how the text goes on.
    var showsPreview = true
    var showsSubNoteCount = true

    @State private var thumbnail: PlatformImage?

    var body: some View {
        let subNotes = showsSubNoteCount ? model.binder.subNoteCount(note.id) : 0
        let picture = note.attachments.first { AttachmentFormat.isImage($0) && note.localAttachmentIDs.contains($0.id) }
        HStack(spacing: 10) {
            if showsContext, let color = model.primaryTopicColor(of: note) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(color).frame(width: 3, height: 24)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if note.isPinned {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.orange).accessibilityLabel("Pinned")
                    }
                    Text(NoteHighlight.marked(note.title.isEmpty ? "New Note" : note.title, words: highlight))
                        .font(Self.titleFont)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !note.attachments.isEmpty {
                        count("paperclip", note.attachments.count)
                            .accessibilityLabel(NotesStore.counted(note.attachments.count, "attachment"))
                    }
                    if subNotes > 0 {
                        count("list.bullet.indent", subNotes).accessibilityLabel(NotesStore.counted(subNotes, "sub-note"))
                    }
                    Spacer(minLength: 6)
                    if showsContext || !highlight.isEmpty {
                        Text(note.modifiedAt.compactRelative)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                if let detail {
                    detail.font(Self.detailFont).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let thumbnail {
                Image(platform: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .contentShape(Rectangle())
        .task(id: picture?.id) {
            thumbnail = if let picture { await model.thumbnail(for: picture, of: note.id) } else { nil }
        }
    }

    #if os(iOS)
    private static let titleFont = Font.system(size: 17)
    private static let detailFont = Font.footnote
    #else
    private static let titleFont = Font.body.weight(.medium)
    private static let detailFont = Font.callout
    #endif

    private func count(_ symbol: String, _ count: Int) -> some View {
        Text("\(Image(systemName: symbol)) \(count)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
    }

    private var detail: Text? {
        var parts: [Text] = []
        if showsContext {
            if let parent = model.note(note.parentID) {
                parts.append(Text("\(Image(systemName: "arrow.turn.down.right")) \(parent.title.isEmpty ? "New Note" : parent.title)"))
            } else {
                let topics = model.binder.effectiveTopicIDs(note)
                if let first = model.topic(topics.first) {
                    let more = topics.count > 1 ? " +\(topics.count - 1)" : ""
                    parts.append(Text("\(first.name)\(more)").foregroundStyle(TopicStyle.color(first.color)))
                }
            }
        }
        parts += note.fields.prefix(3).map(NoteFieldFormat.inline)
        if !highlight.isEmpty, let snippet = NoteHighlight.snippet(of: note, words: highlight) {
            parts.append(Text(NoteHighlight.marked(NoteHighlight.plain(snippet), words: highlight)))
        } else if showsPreview {
            let preview = NoteHighlight.plain(note.preview)
            if !preview.isEmpty { parts.append(Text(preview)) }
        }
        return NoteFieldFormat.line(parts)
    }
}

/// Marking search words, and Markdown as it reads in a one-line summary.
enum NoteHighlight {
    static func marked(_ text: String, words: [String]) -> AttributedString {
        var marked = AttributedString(text)
        for range in NoteSearchQuery.ranges(of: words, in: text) {
            guard let lower = AttributedString.Index(range.lowerBound, within: marked),
                  let upper = AttributedString.Index(range.upperBound, within: marked) else { continue }
            marked[lower..<upper].foregroundColor = BinderPalette.tint
            marked[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
        }
        return marked
    }

    static func snippet(of note: StoredNote, words: [String]) -> String? {
        NoteSearchQuery(words.joined(separator: " ")).snippet(of: note.text)
    }

    /// "☐ eggs", "☑ milk", and link titles without their brackets.
    static func plain(_ line: String) -> String {
        rules.reduce(line) { text, rule in
            rule.pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: rule.template)
        }
    }

    private static let rules: [(pattern: NSRegularExpression, template: String)] = [
        ("[-*+] \\[[xX]\\] ", "☑ "), ("[-*+] \\[ \\] ", "☐ "), ("\\[\\[([^\\[\\]\\n]+)\\]\\]", "$1"), ("\\*\\*|__|`", ""),
        ("(^|\\s)(#{1,6}|[-*+]|>)[ \\t]+", "$1"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }
}

extension View {
    /// Asks before deleting the note in `deleting`, and says how many sub-notes go with it.
    func deleteNoteDialog(_ deleting: Binding<UUID?>, model: NotesStore, onDeleted: @escaping (UUID) -> Void = { _ in }) -> some View {
        let count = deleting.wrappedValue.map(model.binder.subNoteCount) ?? 0
        return confirmationDialog(
            count > 0 ? "Delete this note and its \(NotesStore.counted(count, "sub-note"))?" : "Delete this note?",
            isPresented: Binding(isPresent: deleting), titleVisibility: .visible, presenting: deleting.wrappedValue
        ) { id in
            Button("Delete", role: .destructive) {
                model.deleteNote(id)
                onDeleted(id)
            }
        } message: { _ in
            Text("You can restore it from Recently Deleted for \(NotesStore.recentlyDeletedDays) days.")
        }
    }

    func deleteTopicDialog(_ deleting: Binding<UUID?>, model: NotesStore, onDeleted: @escaping (UUID) -> Void = { _ in }) -> some View {
        confirmationDialog(
            "Delete “\(model.topic(deleting.wrappedValue)?.name ?? "")”?",
            isPresented: Binding(isPresent: deleting), titleVisibility: .visible, presenting: deleting.wrappedValue
        ) { id in
            Button("Delete Topic", role: .destructive) {
                model.deleteTopic(id)
                onDeleted(id)
            }
        } message: { _ in
            Text("Its notes aren’t deleted. They just leave this topic, and topics inside it move up a level.")
        }
    }

    func notesAlert(_ model: NotesStore) -> some View {
        alert(
            model.alert?.title ?? "",
            isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }), presenting: model.alert
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0.message) }
    }
}

/// Pin, move and delete, on a row's swipe and in its menu.
struct NoteActionButtons: View {
    @Environment(NotesStore.self) private var model
    let note: StoredNote
    @Binding var deleting: UUID?

    var body: some View {
        Button(note.isPinned ? "Unpin" : "Pin", systemImage: note.isPinned ? "pin.slash" : "pin") {
            model.togglePinned(note.id)
            Haptics.tap()
        }
        // A sub-note goes with its parent.
        if model.note(note.parentID) == nil {
            Button(model.isPrivate ? "Move Out of Private…" : "Move to Private…", systemImage: model.isPrivate ? "lock.open" : "lock") {
                model.askToMove([note.id])
            }
        }
        Button("Delete", systemImage: "trash", role: .destructive) { deleting = note.id }
    }
}

// MARK: - Searching

/// Examples of what search understands, from the notes' own fields and topics. Choosing one puts it in the search field.
struct SearchTips: View {
    @Environment(NotesStore.self) private var model
    @Binding var query: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Search Tips").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            ForEach(tips, id: \.example) { tip in
                Button { query = tip.example + " " } label: {
                    HStack(spacing: 8) {
                        Text(tip.example).font(.callout.monospaced()).foregroundStyle(BinderPalette.tint)
                        Spacer(minLength: 6)
                        Text(tip.meaning).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Text("Plain words search a note’s text, fields and attachment names. Everything you type has to match.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var tips: [(example: String, meaning: String)] {
        let fields = model.binder.sortedTopics.compactMap(\.template).flatMap { $0.noteFields + $0.entryFields }
        func token(_ name: String) -> String { NoteSearchQuery.normalize(name) }
        var tips: [(example: String, meaning: String)] = []
        if let rating = fields.first(where: { $0.type == .rating }) {
            tips.append(("\(token(rating.name))>=4", "\(rating.name) 4 stars or more"))
        }
        if let number = fields.first(where: { $0.type == .number }) {
            tips.append(("\(token(number.name))<20", "\(number.name) under 20"))
        }
        if let date = fields.first(where: { $0.type == .date }) {
            tips.append(("\(token(date.name))>=\(NoteFieldFormat.dateString(.now).prefix(7))", "\(date.name) this month or later"))
        }
        if let choice = fields.first(where: { $0.type == .select && !$0.options.isEmpty }) {
            tips.append(("\(token(choice.name)):\(choice.options[0].lowercased().filter { !$0.isWhitespace })", "\(choice.name) is \(choice.options[0])"))
        }
        if let topic = model.binder.sortedTopics.first {
            tips.append(("#\(token(topic.name))", "In \(topic.name) or a topic inside it"))
        }
        return tips + [("is:pinned", "Pinned notes")]
    }
}

// MARK: - Sorting and filtering

/// How a list is sorted, and which fields it is narrowed by.
struct NoteListOptions: Equatable {
    var sort = NoteSort.modified
    var ascending = false
    var filters: [NoteFieldFilter] = []

    mutating func set(_ filter: NoteFieldFilter) {
        filters.removeAll { $0.fieldID == filter.fieldID }
        filters.append(filter)
    }

    /// For a list with other fields.
    mutating func dropFields() {
        filters = []
        if case .field = sort { sort = .modified }
    }
}

struct SortMenu: View {
    @Binding var options: NoteListOptions
    let fields: [NoteFieldDefinition]

    /// A number filter waiting for its number.
    @State private var numberPrompt: (field: NoteFieldDefinition, isMinimum: Bool)?
    @State private var number = ""

    var body: some View {
        Menu {
            Picker("Sort By", selection: $options.sort) {
                Text("Last Edited").tag(NoteSort.modified)
                Text("Created").tag(NoteSort.created)
                Text("Title").tag(NoteSort.title)
                ForEach(fields.filter { $0.type != .text }) { Text($0.name).tag(NoteSort.field($0.id)) }
            }
            .pickerStyle(.inline)
            Picker("Order", selection: $options.ascending) {
                Text(options.sort == .title ? "A to Z" : "Highest or Newest First").tag(false)
                Text(options.sort == .title ? "Z to A" : "Lowest or Oldest First").tag(true)
            }
            .pickerStyle(.inline)
            if !fields.isEmpty {
                Section("Show Only") {
                    ForEach(fields) { filterMenu($0) }
                    if !options.filters.isEmpty {
                        Button("Clear Filters", systemImage: "xmark.circle", role: .destructive) { options.filters = [] }
                    }
                }
            }
        } label: {
            Label("Sort and Filter", systemImage: "line.3.horizontal.decrease.circle")
                .labelStyle(.iconOnly)
                .symbolVariant(options.filters.isEmpty ? .none : .fill)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Sort and filter")
        .alert(
            numberPrompt.map { "\($0.field.name) \($0.isMinimum ? "at least" : "at most")" } ?? "",
            isPresented: Binding(get: { numberPrompt != nil }, set: { if !$0 { numberPrompt = nil } }), presenting: numberPrompt
        ) { prompt in
            TextField("Number", text: $number)
                #if os(iOS)
                .keyboardType(.decimalPad)
                #endif
            Button("Filter") {
                if case .number(let text)? = NoteFieldFormat.normalized(.number(number)), let value = NoteFieldFormat.decimal(text) {
                    options.set(prompt.isMinimum ? .numberAtLeast(prompt.field.id, value) : .numberAtMost(prompt.field.id, value))
                }
                number = ""
            }
            Button("Cancel", role: .cancel) { number = "" }
        }
    }

    private func filterMenu(_ field: NoteFieldDefinition) -> some View {
        Menu(field.name) {
            switch field.type {
            case .rating:
                ForEach((1...5).reversed(), id: \.self) { stars in
                    Button(stars == 5 ? "5 stars" : "\(stars)+ stars") { options.set(.ratingAtLeast(field.id, stars)) }
                }
            case .bool:
                Button("Yes") { options.set(.isYes(field.id)) }
                Button("No") { options.set(.isNo(field.id)) }
            case .select:
                ForEach(field.options, id: \.self) { option in
                    Button(option) { options.set(.equals(field.id, option)) }
                }
            case .number:
                Button("At Least…") { numberPrompt = (field, true) }
                Button("At Most…") { numberPrompt = (field, false) }
            case .date:
                Button("Last 7 Days") { options.set(.dateOnOrAfter(field.id, Self.day(daysAgo: 7))) }
                Button("Last 30 Days") { options.set(.dateOnOrAfter(field.id, Self.day(daysAgo: 30))) }
                Button("This Year") { options.set(.dateOnOrAfter(field.id, "\(NoteFieldFormat.dateString(.now).prefix(4))-01-01")) }
            case .text:
                EmptyView()
            }
            Divider()
            Button("Has a Value") { options.set(.hasValue(field.id)) }
            Button("Missing") { options.set(.noValue(field.id)) }
        }
    }

    private static func day(daysAgo: Int) -> String {
        NoteFieldFormat.dateString(Calendar.current.date(byAdding: .day, value: -daysAgo, to: .now) ?? .now)
    }
}

/// The filters a list is narrowed by. Choosing one drops it.
struct FilterChips: View {
    @Binding var options: NoteListOptions
    let fields: [NoteFieldDefinition]

    var body: some View {
        if !options.filters.isEmpty {
            WrapFlowLayout {
                ForEach(options.filters, id: \.self) { filter in
                    Button { options.filters.removeAll { $0 == filter } } label: {
                        Chip(text: describe(filter), systemImage: "xmark.circle.fill", tint: BinderPalette.tint)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// "Rating 4+★", "Price ≤ 20", "Visited since Nov 7".
    private func describe(_ filter: NoteFieldFilter) -> String {
        let name = fields.first { $0.id == filter.fieldID }?.name ?? "Field"
        return switch filter {
        case .ratingAtLeast(_, let stars): "\(name) \(stars)+★"
        case .isYes: "\(name): Yes"
        case .isNo: "\(name): No"
        case .equals(_, let option): "\(name): \(option)"
        case .numberAtLeast(_, let value): "\(name) ≥ \(value.formatted())"
        case .numberAtMost(_, let value): "\(name) ≤ \(value.formatted())"
        case .dateOnOrAfter(_, let day): "\(name) since \(NoteFieldFormat.date(from: day)?.shortDay ?? day)"
        case .hasValue: "Has \(name)"
        case .noValue: "No \(name)"
        }
    }
}

// MARK: - Recently Deleted

/// Notes deleted in the last 30 days, with the sub-notes deleted along with them.
struct DeletedNotesList: View {
    @Environment(NotesStore.self) private var model
    @State private var previewing: StoredNote?
    @State private var erasing: [StoredNote] = []

    var body: some View {
        let rows = model.recentlyDeleted
        List {
            ForEach(rows, id: \.note.id) { row in
                Button { previewing = row.note } label: { self.row(row.note, subNotes: row.subNotes.count) }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .leading) {
                        Button("Restore", systemImage: "arrow.uturn.backward") { restore(row.note) }.tint(BinderPalette.tint)
                    }
                    .swipeActions(edge: .trailing) {
                        // Not `.destructive`, which would slide the row away before the question is answered.
                        Button("Delete", systemImage: "trash.slash") { erasing = [row.note] }.tint(.red)
                    }
                    .contextMenu {
                        Button("Restore", systemImage: "arrow.uturn.backward") { restore(row.note) }
                        Button("Delete Permanently…", systemImage: "trash.slash", role: .destructive) { erasing = [row.note] }
                    }
            }
        }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView(
                    "No Deleted Notes", systemImage: "trash",
                    description: Text("Notes you delete stay here for \(NotesStore.recentlyDeletedDays) days.")
                )
            }
        }
        .navigationTitle("Recently Deleted")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Delete All", role: .destructive) { erasing = rows.map(\.note) }.disabled(rows.isEmpty)
            }
        }
        .sheet(item: $previewing) { note in
            DeletedNotePreview(note: note, restore: { restore(note) })
                .environment(model)
        }
        .alert(
            erasing.count == 1 ? "Delete Permanently?" : "Delete All Permanently?",
            isPresented: Binding(get: { !erasing.isEmpty }, set: { if !$0 { erasing = [] } }), presenting: erasing
        ) { notes in
            Button("Delete Permanently", role: .destructive) {
                model.erase(notes)
                Haptics.warning()
            }
            Button("Cancel", role: .cancel) {}
        } message: { notes in
            Text("\(notes.count == 1 ? "This note" : "These notes"), with sub-notes and attachments, will be removed from all your devices. This can’t be undone.")
        }
    }

    private func row(_ note: StoredNote, subNotes: Int) -> some View {
        let days = model.daysUntilErased(note)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(note.title.isEmpty ? "New Note" : note.title).font(.callout.weight(.medium)).lineLimit(1)
                if subNotes > 0 {
                    Text("\(Image(systemName: "list.bullet.indent")) \(subNotes)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 6)
                Text((note.manifest.trashedAt ?? .now).compactRelative).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(days <= 1 ? "Deleted for good within a day" : "Deleted for good in \(days) days").font(.footnote).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func restore(_ note: StoredNote) {
        model.restore(note)
        Haptics.success()
    }
}

private struct DeletedNotePreview: View {
    @Environment(\.dismiss) private var dismiss
    let note: StoredNote
    let restore: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !note.fields.isEmpty { WrapFlowLayout { ForEach(note.fields) { FieldChip(value: $0) } } }
                    Text(note.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .navigationTitle("Deleted Note")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Restore") {
                        dismiss()
                        restore()
                    }
                }
            }
        }
        .noteSheetSize()
    }
}

extension View {
    @ViewBuilder
    func inlineNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// A sheet on the Mac is only as large as it is told to be.
    @ViewBuilder
    func noteSheetSize(width: CGFloat = 460, height: CGFloat = 480) -> some View {
        #if os(macOS)
        frame(width: width, height: height)
        #else
        self
        #endif
    }
}
#endif
