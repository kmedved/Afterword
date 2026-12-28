// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import SwiftUI
import VaultCore

/// A topic and its subtopics, for the binder outline.
struct TopicNode: Identifiable, Hashable {
    let id: UUID
    let name: String
    let icon: String?
    let color: String?
    let count: Int
    var children: [TopicNode]?
}

extension NotesStore {
    func topicTree(under parent: UUID? = nil, seen: Set<UUID> = []) -> [TopicNode] {
        childTopics(of: parent).compactMap { item in
            guard let topic = item.topic, !seen.contains(item.id) else { return nil }
            let children = topicTree(under: item.id, seen: seen.union([item.id]))
            return TopicNode(id: item.id, name: topic.name, icon: topic.icon, color: topic.color,
                             count: noteCount(.topic(item.id)), children: children.isEmpty ? nil : children)
        }
    }

    /// Every topic in outline order, with its nesting depth.
    func flatTopics() -> [(node: TopicNode, depth: Int)] {
        var result = [(node: TopicNode, depth: Int)]()
        func walk(_ nodes: [TopicNode], depth: Int) {
            for node in nodes {
                result.append((node, depth))
                walk(node.children ?? [], depth: depth + 1)
            }
        }
        walk(topicTree(), depth: 0)
        return result
    }

    /// The most recently edited notes and sub-notes, newest first.
    func recentNotes(limit: Int, excludingPinned: Bool = false) -> [Item] {
        Array(items.values.filter { $0.note != nil && !(excludingPinned && $0.note!.pinned) }
            .sorted { ($0.note!.modifiedMs, $0.id.uuidString) > ($1.note!.modifiedMs, $1.id.uuidString) }
            .prefix(limit))
    }

    var pinnedNotes: [Item] {
        items.values.filter { $0.note?.pinned == true }
            .sorted { ($0.note!.modifiedMs, $0.id.uuidString) > ($1.note!.modifiedMs, $1.id.uuidString) }
    }

    /// The primary section color for a note (or nil if unfiled).
    func primaryTopicColor(for item: Item) -> Color? {
        guard let firstID = effectiveTopicIDs(item).first,
              let topic = items[firstID]?.topic else { return nil }
        return TopicStyle.color(topic.color)
    }
}

/// Examples of the search syntax, built from this vault's own fields and
/// topics. Tapping one puts it in the search field.
struct SearchTips: View {
    @Environment(NotesStore.self) private var model
    @Binding var query: String

    var body: some View {
        Text("Search Tips")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 4, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(BinderPalette.listCanvas)
        ForEach(tips, id: \.example) { tip in
            Button {
                query = tip.example + " "
            } label: {
                HStack(spacing: 8) {
                    Text(tip.example)
                        .font(.callout.monospaced())
                        .foregroundStyle(libraryTint)
                    Spacer(minLength: 6)
                    Text(tip.meaning)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.vertical, 4)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(BinderPalette.listCanvas)
        }
        Text("Plain words search note text and field values. Combine anything: all of it must match.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(BinderPalette.listCanvas)
    }

    private var tips: [(example: String, meaning: String)] {
        var fields = [PropertyDefinition]()
        for item in model.topics {
            guard let template = item.topic?.template else { continue }
            for field in template.noteFields + template.entryFields where !fields.contains(where: { $0.name == field.name }) {
                fields.append(field)
            }
        }
        func token(_ name: String) -> String { SearchQuery.normalize(name) }
        var result = [(example: String, meaning: String)]()
        if let rating = fields.first(where: { $0.type == .rating }) {
            result.append(("\(token(rating.name))>=4", "\(rating.name) 4 stars or more"))
        }
        if let number = fields.first(where: { $0.type == .number }) {
            result.append(("\(token(number.name))<20", "\(number.name) under 20"))
        }
        if let date = fields.first(where: { $0.type == .date }) {
            let month = PropertyFormat.dateString(.now).prefix(7)
            result.append(("\(token(date.name))>=\(month)", "\(date.name) this month or later"))
        }
        if let choice = fields.first(where: { $0.type == .select && !$0.options.isEmpty }) {
            result.append(("\(token(choice.name)):\(choice.options[0].lowercased().filter { !$0.isWhitespace })", "\(choice.name) is \(choice.options[0])"))
        }
        if let topic = model.topics.first?.topic {
            result.append(("#\(token(topic.name))", "In \(topic.name) or its subtopics"))
        }
        result.append(("is:pinned", "Pinned notes"))
        return result
    }
}

/// All Notes or Unfiled — a plain page list with the New Note button.
struct NoteListView: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.openPage) private var openPage
    let filter: NoteFilter
    @Binding var path: [Route]
    @State private var query = ""
    @State private var sort = NoteSort.modified
    @State private var ascending = false
    @State private var deleting: UUID?

    private var title: String {
        switch filter {
        case .all: "All Notes"
        case .unfiled: "Unfiled"
        case .topic(let id): model.items[id]?.topic?.name ?? "Topic"
        }
    }

    var body: some View {
        let notes = model.notes(filter, matching: query, sort: sort, ascending: ascending)
        let words = query.isEmpty ? [] : model.parseSearch(query).words
        List {
            if !notes.isEmpty {
                HStack {
                    Text("Pages")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    SortMenu(sort: $sort, ascending: $ascending, fields: [], filters: .constant([]))
                        .foregroundStyle(.secondary)
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 4, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(BinderPalette.listCanvas)
            }

            ForEach(notes) { item in
                NoteLink(item: item, showContext: filter == .all, highlight: words, deleting: $deleting)
            }

            Color.clear
                .frame(height: 88)
                .listRowSeparator(.hidden)
                .listRowBackground(BinderPalette.listCanvas)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(BinderPalette.listCanvas)
        .overlay {
            if notes.isEmpty {
                if query.isEmpty {
                    ContentUnavailableView("No Notes", systemImage: "note.text", description: Text("Tap + to write a page."))
                } else {
                    ContentUnavailableView.search(text: query)
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            FloatingCreateStack(onNewNote: { quickCreate() })
        }
        .searchable(text: $query, prompt: "Search \(title)")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle(title)
        .notesSubtitle(query.isEmpty ? Self.count(notes.count) : "\(notes.count) found")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
        }
        .modifier(DeleteNoteDialog(deleting: $deleting))
    }

    private func quickCreate() {
        guard let id = model.createNote(inTopic: nil) else { return }
        Haptics.tap()
        openPage(id)
    }

    static func count(_ count: Int, _ noun: String = "note") -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }
}

/// A note row that opens the note, with Delete and Pin on swipe.
struct NoteLink: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.openPageID) private var openPageID
    let item: Item
    var showContext = false
    /// Search words to mark in the title and text.
    var highlight: [String] = []
    @Binding var deleting: UUID?

    var body: some View {
        PageLink(id: item.id) {
            NoteRow(item: item, showContext: showContext, highlight: highlight)
        }
        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(BinderPalette.pageRow(selected: openPageID == item.id))
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) { deleting = item.id }
            Button(item.note?.pinned == true ? "Unpin" : "Pin", systemImage: "pin") {
                model.togglePinned(item.id)
                Haptics.tap()
            }
            .tint(.orange)
        }
    }
}

/// Confirms deleting a note (and says how many sub-notes go with it).
struct DeleteNoteDialog: ViewModifier {
    @Environment(NotesStore.self) private var model
    @Binding var deleting: UUID?
    /// Called with the ID that was deleted (the binding may already be cleared).
    var onDeleted: (UUID) -> Void = { _ in }

    func body(content: Content) -> some View {
        let count = deleting.map { model.subNoteCount($0) } ?? 0
        content.confirmationDialog(
            count > 0 ? "Delete this note and its \(count) sub-note\(count == 1 ? "" : "s")?" : "Delete this note?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let deleted = deleting {
                    model.deleteNote(deleted)
                    onDeleted(deleted)
                }
            }
        } message: {
            Text(count > 0 ? "They stay in Recently Deleted for \(NotesStore.recentlyDeletedDays) days, then they're erased."
                           : "It stays in Recently Deleted for \(NotesStore.recentlyDeletedDays) days, then it's erased.")
        }
    }
}

/// Sort and filter choices for a list. Field-based options appear only when
/// the list's topic defines fields.
struct SortMenu: View {
    @Binding var sort: NoteSort
    @Binding var ascending: Bool
    let fields: [PropertyDefinition]
    @Binding var filters: [NoteFieldFilter]

    /// A number filter waiting for its value.
    @State private var numberPrompt: (field: PropertyDefinition, atLeast: Bool)?
    @State private var numberText = ""

    var body: some View {
        Menu {
            Picker("Sort By", selection: $sort) {
                Text("Last Edited").tag(NoteSort.modified)
                Text("Created").tag(NoteSort.created)
                Text("Title").tag(NoteSort.title)
                ForEach(fields.filter { $0.type != .text }) { field in
                    Text(field.name).tag(NoteSort.field(field.id))
                }
            }
            Picker("Order", selection: $ascending) {
                Text(sort == .title ? "A to Z" : "Highest or Newest First").tag(false)
                Text(sort == .title ? "Z to A" : "Lowest or Oldest First").tag(true)
            }
            if !fields.isEmpty {
                Section("Show Only") {
                    ForEach(fields) { field in
                        filterMenu(field)
                    }
                    if !filters.isEmpty {
                        Button("Clear Filters", systemImage: "xmark.circle", role: .destructive) { filters = [] }
                    }
                }
            }
        } label: {
            Image(systemName: filters.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .font(.system(size: 16))
        }
        .accessibilityLabel("Sort and Filter")
        .alert(numberPrompt.map { "\($0.field.name) \($0.atLeast ? "at least" : "at most")" } ?? "",
               isPresented: Binding(get: { numberPrompt != nil }, set: { if !$0 { numberPrompt = nil } })) {
            TextField("Number", text: $numberText)
                .keyboardType(.decimalPad)
            Button("Filter") {
                if let prompt = numberPrompt, case .number(let text)? = PropertyFormat.normalized(.number(numberText)),
                   let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) {
                    set(prompt.atLeast ? .numberAtLeast(prompt.field.id, value) : .numberAtMost(prompt.field.id, value))
                }
                numberText = ""
            }
            Button("Cancel", role: .cancel) { numberText = "" }
        }
    }

    @ViewBuilder
    private func filterMenu(_ field: PropertyDefinition) -> some View {
        Menu(field.name) {
            switch field.type {
            case .rating:
                ForEach((1 ... 5).reversed(), id: \.self) { stars in
                    Button(stars == 5 ? "5 stars" : "\(stars)+ stars") { set(.ratingAtLeast(field.id, stars)) }
                }
            case .bool:
                Button("Yes") { set(.isYes(field.id)) }
                Button("No") { set(.isNo(field.id)) }
            case .select:
                ForEach(field.options, id: \.self) { option in
                    Button(option) { set(.equals(field.id, option)) }
                }
            case .number:
                Button("At Least…") { numberPrompt = (field, true) }
                Button("At Most…") { numberPrompt = (field, false) }
            case .date:
                Button("Last 7 Days") { set(.dateOnOrAfter(field.id, Self.day(daysAgo: 7))) }
                Button("Last 30 Days") { set(.dateOnOrAfter(field.id, Self.day(daysAgo: 30))) }
                Button("This Year") { set(.dateOnOrAfter(field.id, "\(Calendar.current.component(.year, from: .now))-01-01")) }
            case .text:
                EmptyView()
            }
            Divider()
            Button("Has a Value") { set(.hasValue(field.id)) }
            Button("Missing") { set(.noValue(field.id)) }
        }
    }

    private static func day(daysAgo: Int) -> String {
        PropertyFormat.dateString(Calendar.current.date(byAdding: .day, value: -daysAgo, to: .now) ?? .now)
    }

    private func set(_ filter: NoteFieldFilter) {
        filters.removeAll { $0.fieldID == filter.fieldID }
        filters.append(filter)
    }

    /// "Rating 4+★", "Price ≤ 20", "Visited since Nov 7".
    static func describe(_ filter: NoteFieldFilter, fields: [PropertyDefinition]) -> String {
        let name = fields.first { $0.id == filter.fieldID }?.name ?? "Field"
        switch filter {
        case .ratingAtLeast(_, let stars): return "\(name) \(stars)+★"
        case .isYes: return "\(name): Yes"
        case .isNo: return "\(name): No"
        case .equals(_, let option): return "\(name): \(option)"
        case .numberAtLeast(_, let value): return "\(name) ≥ \(value.formatted())"
        case .numberAtMost(_, let value): return "\(name) ≤ \(value.formatted())"
        case .dateOnOrAfter(_, let day): return "\(name) since \(PropertyFormat.date(from: day)?.shortDay ?? day)"
        case .hasValue: return "Has \(name)"
        case .noValue: return "No \(name)"
        }
    }
}

/// A clean OneNote-style page row: crisp 17pt title, optional section color bar
/// when mixing sections, optional quiet secondary metadata/fields line, and
/// optional trailing thumbnail when an image is attached.
struct NoteRow: View {
    @Environment(NotesStore.self) private var model
    let item: Item
    /// Show the section (or parent page) it belongs to.
    var showContext = false
    var highlight: [String] = []
    /// Hide the quiet body snippet when inside a clean OneNote section list.
    var minimalPlainText = false
    var showSubPageCount = true

    @State private var thumb: UIImage?

    var body: some View {
        let note = item.note!
        let children = showSubPageCount ? model.subNoteCount(item.id) : 0
        let firstThumbAttachment = note.attachments.first { $0.thumbnail != nil }

        HStack(alignment: .center, spacing: 10) {
            if showContext, let barColor = model.primaryTopicColor(for: item) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(barColor)
                    .frame(width: 3, height: 24)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if note.pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityLabel("Pinned")
                    }
                    Text(SearchHighlight.attributed(note.title.isEmpty ? "New Note" : note.title, words: highlight))
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !note.attachments.isEmpty {
                        Text("\(Image(systemName: "paperclip")) \(note.attachments.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("\(note.attachments.count) attachment\(note.attachments.count == 1 ? "" : "s")")
                    }
                    if children > 0 {
                        Text("\(Image(systemName: "list.bullet.indent")) \(children)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("\(children) \(model.entryTemplate(forParent: item).label.lowercased())")
                    }
                    Spacer(minLength: 6)
                    if showContext || !highlight.isEmpty {
                        Text(Date(timeIntervalSince1970: Double(note.modifiedMs) / 1000).compactRelative)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                if let detail = detail(note) {
                    detail
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if let thumb {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .task(id: firstThumbAttachment?.thumbnail?.id) {
            if let firstThumbAttachment {
                thumb = await model.thumbnail(for: firstThumbAttachment)
            } else {
                thumb = nil
            }
        }
    }

    private func detail(_ note: NoteContent) -> Text? {
        var parts = [Text]()
        if showContext {
            if let parent = note.parentID, let parentNote = model.items[parent]?.note {
                parts.append(Text("\(Image(systemName: "arrow.turn.down.right")) \(parentNote.title.isEmpty ? "New Note" : parentNote.title)"))
            } else {
                let topicIDs = model.effectiveTopicIDs(item)
                if let first = topicIDs.first, let topic = model.items[first]?.topic {
                    let more = topicIDs.count > 1 ? " +\(topicIDs.count - 1)" : ""
                    parts.append(Text("\(topic.name)\(more)").foregroundStyle(TopicStyle.color(topic.color)))
                }
            }
        }
        for value in note.properties.prefix(3) {
            parts.append(PropertyFormat.inline(value))
        }
        if !highlight.isEmpty, let snippet = SearchHighlight.snippet(note, words: highlight) {
            parts.append(Text(SearchHighlight.attributed(NotePreview.cleanInline(snippet), words: highlight)))
        } else if !minimalPlainText {
            let preview = NotePreview.text(note)
            if !preview.isEmpty { parts.append(Text(preview)) }
        }
        guard var line = parts.first else { return nil }
        for part in parts.dropFirst() {
            line = Text("\(line) · \(part)")
        }
        return line
    }
}

/// A note's text after its title, as one line for a row, with Markdown
/// markers turned into what they mean: "☐ eggs", "☑ milk", link titles
/// without brackets, headings and bullets without their marks.
enum NotePreview {
    private static let checked = try! NSRegularExpression(pattern: "[-*+] \\[[xX]\\] ")
    private static let unchecked = try! NSRegularExpression(pattern: "[-*+] \\[ \\] ")
    private static let link = try! NSRegularExpression(pattern: "\\[\\[([^\\[\\]\\n]+)\\]\\]")
    private static let emphasis = try! NSRegularExpression(pattern: "\\*\\*|__|`")
    private static let lineMarker = try! NSRegularExpression(pattern: "^(#{1,6}|[-*+]|>)[ \\t]+")

    static func text(_ note: NoteContent, limit: Int = 240) -> String {
        var lines = [String]()
        var length = 0
        for line in note.text.split(separator: "\n", omittingEmptySubsequences: true).dropFirst() {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            trimmed = cleanInline(trimmed)
            let ns = trimmed as NSString
            trimmed = lineMarker.stringByReplacingMatches(in: trimmed, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            lines.append(trimmed)
            length += trimmed.count + 1
            if length >= limit { break }
        }
        return lines.joined(separator: " ")
    }

    /// Replaces inline Markdown markers in a single line (for previews and search snippets).
    static func cleanInline(_ line: String) -> String {
        var text = line
        func replace(_ regex: NSRegularExpression, with template: String) {
            let ns = text as NSString
            text = regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: template)
        }
        replace(checked, with: "☑ ")
        replace(unchecked, with: "☐ ")
        replace(link, with: "$1")
        replace(emphasis, with: "")
        return text
    }
}
