// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import SwiftUI
import VaultCore

/// Icons and color tokens for topics. Colors are stored as semantic tokens so
/// they adapt to light and dark mode, tuned to OneNote's physical binder tab palette.
enum TopicStyle {
    static let colors: [(token: String, color: Color)] = [
        ("blue", BinderPalette.dynamicHex(light: 0x1F78D1, dark: 0x2890EA)),
        ("indigo", BinderPalette.dynamicHex(light: 0x5B52D6, dark: 0x7A70F5)),
        ("purple", BinderPalette.dynamicHex(light: 0x8F4EC6, dark: 0xB77CE8)),
        ("pink", BinderPalette.dynamicHex(light: 0xD62480, dark: 0xEC3295)),
        ("red", BinderPalette.dynamicHex(light: 0xD94552, dark: 0xE55D67)),
        ("orange", BinderPalette.dynamicHex(light: 0xDC6214, dark: 0xEC741E)),
        ("amber", BinderPalette.dynamicHex(light: 0xB89162, dark: 0xCFA87A)),
        ("green", BinderPalette.dynamicHex(light: 0x1F9E4A, dark: 0x26C15B)),
        ("teal", BinderPalette.dynamicHex(light: 0x247A7B, dark: 0x358C8E)),
        ("gray", BinderPalette.dynamicHex(light: 0x787D86, dark: 0x8B919A)),
    ]

    static let icons = [
        "number", "folder", "lightbulb", "star", "heart", "book", "briefcase", "chart.line.uptrend.xyaxis",
        "dollarsign.circle", "fork.knife", "cup.and.saucer", "sportscourt", "figure.run", "airplane", "car",
        "house", "cart", "gift", "person.2", "film", "music.note", "gamecontroller", "leaf", "pawprint",
        "graduationcap", "wrench.and.screwdriver", "stethoscope", "flag",
    ]

    static func color(_ token: String?) -> Color {
        colors.first { $0.token == token }?.color ?? libraryTint
    }

    static func icon(_ name: String?) -> String {
        name ?? "number"
    }
}

/// One section (or section group): optional horizontal sibling section tab
/// switcher, child sections, clean divider-free OneNote page list with inline
/// expandable indented sub-pages, table mode, sort/filter, and floating FAB stack.
struct TopicView: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.openPage) private var openPage
    @Environment(\.openPageID) private var openPageID
    @Environment(\.dismiss) private var dismiss
    let topicID: UUID
    @Binding var path: [Route]

    enum Mode: Hashable { case notes, entries }

    @State private var activeTopicID: UUID
    @State private var mode = Mode.notes
    @State private var query = ""
    @State private var sort = NoteSort.modified
    @State private var ascending = false
    @State private var filters: [NoteFieldFilter] = []
    @State private var editing: TopicEditorView.Target?
    @State private var addingSubPageParent: UUID?
    @State private var confirmingDelete = false
    @State private var deletingNote: UUID?
    @State private var listWidth: CGFloat = 390

    init(topicID: UUID, path: Binding<[Route]>) {
        self.topicID = topicID
        self._path = path
        self._activeTopicID = State(initialValue: topicID)
    }

    private var tableMode: Bool { model.tableTopics.contains(activeTopicID) }

    private var topic: TopicContent? { model.items[activeTopicID]?.topic }

    private var sectionColor: Color { TopicStyle.color(topic?.color) }

    private var entryLabel: String {
        let label = topic?.template?.entryLabel?.trimmingCharacters(in: .whitespaces) ?? ""
        return label.isEmpty ? "Sub-notes" : label
    }

    /// Sibling sections in the same parent group, for 1-tap switching at the top.
    private var siblingTabs: [SectionTabStrip.TabItem] {
        guard let parentID = topic?.parentID, model.items[parentID]?.topic != nil else { return [] }
        let siblings = model.childTopics(of: parentID)
        guard siblings.count >= 2 else { return [] }
        return siblings.compactMap { item in
            guard let t = item.topic else { return nil }
            return SectionTabStrip.TabItem(id: item.id, name: t.name, color: t.color)
        }
    }

    /// Child sections are listed in the plain Pages view.
    private var showsSubtopics: Bool {
        !model.childTopics(of: activeTopicID).isEmpty && query.isEmpty && mode == .notes
    }

    private var showsEntries: Bool {
        guard let template = topic?.template else { return !model.entries(inTopic: activeTopicID).isEmpty }
        return !(template.entryLabel ?? "").isEmpty || !template.entryFields.isEmpty || !model.entries(inTopic: activeTopicID).isEmpty
    }

    /// Parent group name when nested (e.g. "Deals" under "AMED"), or page count at top level.
    private var subtitle: String {
        if let parent = topic?.parentID, model.items[parent]?.topic != nil {
            return model.topicPath(parent)
        }
        return NoteListView.count(model.noteCount(.topic(activeTopicID)))
    }

    var body: some View {
        let fields = model.listFields(forTopic: activeTopicID, entries: mode == .entries)
        let list = mode == .notes
            ? model.notes(.topic(activeTopicID), matching: query, sort: sort, ascending: ascending, fieldFilters: filters)
            : model.entries(inTopic: activeTopicID, matching: query, sort: sort, ascending: ascending, fieldFilters: filters)
        let siblings = siblingTabs

        VStack(spacing: 0) {
            if !siblings.isEmpty {
                SectionTabStrip(tabs: siblings, activeID: activeTopicID) { selected in
                    activeTopicID = selected
                }
            }

            List {
                if showsSubtopics {
                    let subtopics = model.childTopics(of: activeTopicID)
                    BinderSubheaderBar(title: "Sections") {
                        Button {
                            Haptics.tap()
                            editing = .new(parent: activeTopicID)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 18, weight: .regular))
                                .foregroundStyle(libraryTint)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("New Subtopic")
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(BinderPalette.listCanvas)

                    ForEach(subtopics) { item in
                        NavigationLink(value: Route.notes(.topic(item.id))) {
                            HStack(spacing: 16) {
                                SectionTabGlyph(color: TopicStyle.color(item.topic?.color), style: .nested)
                                Text(item.topic?.name ?? "")
                                    .font(.system(size: 17, weight: .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                let count = model.noteCount(.topic(item.id))
                                if count > 0 {
                                    Text("\(count)")
                                        .font(.footnote.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .frame(minHeight: 40)
                        }
                        .navigationLinkIndicatorVisibility(.hidden)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(BinderPalette.listCanvas)
                    }
                }

                // Clean OneNote "Pages" header row + quiet Sort/Filter trigger.
                if !list.isEmpty || showsEntries || !filters.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(mode == .notes ? "Pages" : "All \(entryLabel)")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            SortMenu(sort: $sort, ascending: $ascending, fields: fields, filters: $filters)
                                .foregroundStyle(filters.isEmpty ? Color.secondary : libraryTint)
                        }
                        if showsEntries {
                            Picker("Show", selection: $mode) {
                                Text("Notes").tag(Mode.notes)
                                Text("All \(entryLabel)").tag(Mode.entries)
                            }
                            .pickerStyle(.segmented)
                            .controlSize(.small)
                        }
                        if !filters.isEmpty {
                            FlowLayout {
                                ForEach(filters, id: \.self) { filter in
                                    Button {
                                        filters.removeAll { $0 == filter }
                                    } label: {
                                        Chip(text: SortMenu.describe(filter, fields: fields), systemImage: "xmark.circle.fill", tint: libraryTint)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: showsSubtopics ? 14 : 10, leading: 16, bottom: 6, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(BinderPalette.listCanvas)
                }

                if tableMode && !list.isEmpty {
                    let layout = NoteTable.columns(fields, width: listWidth)
                    Section {
                        ForEach(list) { item in
                            NoteTableRow(item: item, columns: layout.columns, showParent: mode == .entries, deleting: $deletingNote)
                                .listRowBackground(BinderPalette.pageRow(selected: openPageID == item.id))
                        }
                    } header: {
                        NoteTableHeader(columns: layout.columns, hidden: layout.hidden, sort: $sort, ascending: $ascending)
                            .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
                            .background(BinderPalette.listCanvas)
                    }
                } else {
                    let words = query.isEmpty ? [] : model.parseSearch(query).words
                    ForEach(list) { item in
                        if mode == .notes {
                            pageRowWithSubPages(item: item, highlight: words)
                        } else {
                            NoteLink(item: item, showContext: true, highlight: words, deleting: $deletingNote)
                        }
                    }
                }

                Color.clear
                    .frame(height: 180)
                    .listRowSeparator(.hidden)
                    .listRowBackground(BinderPalette.listCanvas)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(BinderPalette.listCanvas)
            .environment(\.defaultMinListHeaderHeight, 0)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        }
        .background(BinderPalette.listCanvas.ignoresSafeArea())
        .overlay {
            if list.isEmpty && !showsSubtopics {
                if !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else if !filters.isEmpty {
                    ContentUnavailableView("Nothing Matches", systemImage: "line.3.horizontal.decrease.circle",
                                           description: Text("Remove a filter to see more."))
                } else if mode == .entries {
                    ContentUnavailableView("No \(entryLabel) Yet", systemImage: "list.bullet.indent",
                                           description: Text("Open a page in this section and add \(entryLabel.lowercased()) to it."))
                } else {
                    ContentUnavailableView("No Pages", systemImage: "note.text",
                                           description: Text("Tap + to start a page in \(topic?.name ?? "this section")."))
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            FloatingCreateStack(
                onCamera: AttachmentPicker.cameraAvailable ? { quickCreate(picker: .camera) } : nil,
                onPhotoLibrary: { quickCreate(picker: .photos) },
                onChecklist: { quickCreate(initialText: "\n- [ ] ") },
                onFile: { quickCreate(picker: .files) },
                onNewNote: { quickCreate() }
            )
        }
        .searchable(text: $query, prompt: "Search \(topic?.name ?? "")")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle(topic?.name ?? "Section")
        .notesSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: topicID) { _, newID in
            activeTopicID = newID
        }
        .onChange(of: activeTopicID) {
            mode = .notes
            filters = []
            if case .field = sort { sort = .modified }
        }
        .onChange(of: mode) {
            filters = []
            if case .field = sort { sort = .modified }
        }
        .toolbar {
            if !fields.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if tableMode { model.tableTopics.remove(activeTopicID) } else { model.tableTopics.insert(activeTopicID) }
                        Haptics.selection()
                    } label: {
                        Image(systemName: tableMode ? "list.bullet" : "tablecells")
                    }
                    .accessibilityLabel(tableMode ? "Show as List" : "Show as Table")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Edit Topic…", systemImage: "pencil") { editing = .edit(activeTopicID) }
                    Button("New Subtopic…", systemImage: "plus") { editing = .new(parent: activeTopicID) }
                    Button("Delete Topic…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Topic Options")
            }
        }
        .sheet(item: $editing) { target in
            TopicEditorView(target: target)
        }
        .sheet(item: Binding(
            get: { addingSubPageParent.flatMap { model.items[$0] } },
            set: { if $0 == nil { addingSubPageParent = nil } }
        )) { parentItem in
            let entries = model.entryTemplate(forParent: parentItem)
            QuickEntrySheet(parentID: parentItem.id, label: entries.label, fields: entries.fields)
        }
        .confirmationDialog("Delete \(topic?.name ?? "this topic")?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Topic", role: .destructive) {
                model.deleteTopic(activeTopicID)
                dismiss()
            }
        } message: {
            Text("Its notes aren't deleted; they just leave this topic. Subtopics move up a level.")
        }
        .modifier(DeleteNoteDialog(deleting: $deletingNote))
    }

    @ViewBuilder
    private func pageRowWithSubPages(item: Item, highlight: [String]) -> some View {
        let children = query.isEmpty ? model.subNotes(of: item.id) : []
        let expanded = model.expandedParentPages.contains(item.id)

        HStack(spacing: 8) {
            PageLink(id: item.id) {
                NoteRow(item: item, showContext: false, highlight: highlight, minimalPlainText: true, showSubPageCount: false)
            }

            if !children.isEmpty {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        if model.expandedParentPages.contains(item.id) {
                            model.expandedParentPages.remove(item.id)
                        } else {
                            model.expandedParentPages.insert(item.id)
                        }
                    }
                    Haptics.selection()
                } label: {
                    HStack(spacing: 3) {
                        Text("\(children.count)")
                            .font(.caption.monospacedDigit())
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(BinderPalette.cardFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Collapse \(children.count) sub-pages" : "Expand \(children.count) sub-pages")
            }
        }
        .listRowInsets(EdgeInsets(top: 11, leading: 16, bottom: 11, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(BinderPalette.pageRow(selected: openPageID == item.id))
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) { deletingNote = item.id }
            Button(item.note?.pinned == true ? "Unpin" : "Pin", systemImage: "pin") {
                model.togglePinned(item.id)
                Haptics.tap()
            }
            .tint(.orange)
        }
        .contextMenu {
            Button("Add Sub-page…", systemImage: "plus.square.on.square") { addingSubPageParent = item.id }
            Button(item.note?.pinned == true ? "Unpin" : "Pin", systemImage: item.note?.pinned == true ? "pin.slash" : "pin") {
                model.togglePinned(item.id)
                Haptics.tap()
            }
            Button("Delete", systemImage: "trash", role: .destructive) { deletingNote = item.id }
        }

        if expanded && !children.isEmpty {
            ForEach(children) { child in
                PageLink(id: child.id) {
                    SubPageRow(item: child, accentColor: sectionColor)
                }
                .listRowInsets(EdgeInsets(top: 7, leading: 32, bottom: 7, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(BinderPalette.pageRow(selected: openPageID == child.id))
                .swipeActions {
                    Button("Delete", systemImage: "trash", role: .destructive) { deletingNote = child.id }
                    Button(child.note?.pinned == true ? "Unpin" : "Pin", systemImage: "pin") {
                        model.togglePinned(child.id)
                        Haptics.tap()
                    }
                    .tint(.orange)
                }
            }
        }
    }

    private func quickCreate(initialText: String = "", picker: AttachmentPicker? = nil) {
        guard let id = model.createNote(inTopic: activeTopicID, initialText: initialText) else { return }
        Haptics.tap()
        if let picker { model.pendingAttachmentPicker = (id, picker) }
        openPage(id)
    }
}

/// An indented OneNote sub-page row nested directly beneath its parent page.
private struct SubPageRow: View {
    let item: Item
    let accentColor: Color

    var body: some View {
        let note = item.note!
        HStack(alignment: .center, spacing: 10) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(accentColor.opacity(0.7))
                .frame(width: 2, height: 22)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if note.pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Text(note.title.isEmpty ? "Untitled Sub-page" : note.title)
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(.primary.opacity(0.92))
                        .lineLimit(1)
                }
                if !note.properties.isEmpty {
                    propertiesLine(note.properties)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
        }
    }

    private func propertiesLine(_ properties: [PropertyValue]) -> Text {
        let parts = properties.prefix(3).map { PropertyFormat.inline($0) }
        guard var line = parts.first else { return Text("") }
        for part in parts.dropFirst() {
            line = Text("\(line) · \(part)")
        }
        return line
    }
}

/// Create or edit a topic: name, icon, color, where it nests, and its
/// optional template (fields for notes, a name and fields for sub-notes).
struct TopicEditorView: View {
    enum Target: Identifiable, Hashable {
        case new(parent: UUID?)
        case edit(UUID)

        var id: String {
            switch self {
            case .new(let parent): "new-\(parent?.uuidString ?? "root")"
            case .edit(let id): "edit-\(id.uuidString)"
            }
        }
    }

    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: Target

    @State private var content = TopicContent(name: "", icon: "number", color: "blue", createdMs: 0, modifiedMs: 0)
    @State private var noteFields: [PropertyDefinition] = []
    @State private var entryLabel = ""
    @State private var entryFields: [PropertyDefinition] = []
    @State private var editingField: FieldEditTarget?
    @State private var loaded = false

    struct FieldEditTarget: Identifiable {
        let id = UUID()
        var field: PropertyDefinition
        let forEntries: Bool
        let isNew: Bool
    }

    private var editingID: UUID? {
        if case .edit(let id) = target { return id }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $content.name)
                        .font(.title3)
                }
                Section("Icon") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 8) {
                        ForEach(TopicStyle.icons, id: \.self) { icon in
                            Button {
                                content.icon = icon
                            } label: {
                                Image(systemName: icon)
                                    .font(.body)
                                    .frame(width: 32, height: 32)
                                    .foregroundStyle(content.icon == icon ? Color.white : TopicStyle.color(content.color))
                                    .background(content.icon == icon ? TopicStyle.color(content.color) : Color.clear, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(icon)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section("Color") {
                    HStack {
                        ForEach(TopicStyle.colors, id: \.token) { entry in
                            Button {
                                content.color = entry.token
                            } label: {
                                Circle()
                                    .fill(entry.color)
                                    .frame(width: 26, height: 26)
                                    .overlay {
                                        if content.color == entry.token {
                                            Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(entry.token)
                        }
                    }
                }
                Section {
                    Picker("Inside", selection: $content.parentID) {
                        Text("Nothing (top level)").tag(UUID?.none)
                        ForEach(parentChoices) { item in
                            Text(model.topicPath(item.id)).tag(UUID?.some(item.id))
                        }
                    }
                }
                Section {
                    fieldRows($noteFields, forEntries: false)
                } header: {
                    Text("Fields for Notes")
                } footer: {
                    Text("Optional. Fields like a rating, date or price show on every note in this topic, and you can sort and filter by them. Leave empty for plain notes.")
                }
                Section {
                    TextField("What they're called (e.g. Dishes, Quotes, Logs)", text: $entryLabel)
                    fieldRows($entryFields, forEntries: true)
                } header: {
                    Text("Sub-notes")
                } footer: {
                    Text("Optional. Any note can hold sub-notes. Name them and give them fields here, and the topic gets a view of all of them.")
                }
            }
            .listSectionSpacing(.compact)
            .navigationTitle(editingID == nil ? "New Topic" : "Edit Topic")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(content.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .sheet(item: $editingField) { target in
                FieldDefinitionEditor(field: target.field, isNew: target.isNew) { field in
                    if target.forEntries {
                        upsert(field, into: &entryFields)
                    } else {
                        upsert(field, into: &noteFields)
                    }
                }
            }
        }
        .onAppear(perform: load)
    }

    @ViewBuilder
    private func fieldRows(_ fields: Binding<[PropertyDefinition]>, forEntries: Bool) -> some View {
        ForEach(fields.wrappedValue) { field in
            Button {
                editingField = FieldEditTarget(field: field, forEntries: forEntries, isNew: false)
            } label: {
                HStack {
                    Text(field.name).foregroundStyle(.primary)
                    Spacer()
                    Text(field.type.label).foregroundStyle(.secondary)
                }
            }
        }
        .onDelete { fields.wrappedValue.remove(atOffsets: $0) }
        .onMove { fields.wrappedValue.move(fromOffsets: $0, toOffset: $1) }
        Button {
            editingField = FieldEditTarget(field: PropertyDefinition(name: "", type: .rating), forEntries: forEntries, isNew: true)
        } label: {
            Label("Add Field", systemImage: "plus")
        }
    }

    private var parentChoices: [Item] {
        let excluded = editingID.map { model.topicAndDescendants($0) } ?? []
        return model.topics.filter { !excluded.contains($0.id) }
            .sorted { model.topicPath($0.id).localizedStandardCompare(model.topicPath($1.id)) == .orderedAscending }
    }

    private func upsert(_ field: PropertyDefinition, into list: inout [PropertyDefinition]) {
        if let index = list.firstIndex(where: { $0.id == field.id }) { list[index] = field } else { list.append(field) }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        switch target {
        case .new(let parent):
            content.parentID = parent
            if let parent, let parentTopic = model.items[parent]?.topic {
                content.color = parentTopic.color
            }
        case .edit(let id):
            guard let existing = model.items[id]?.topic else { return }
            content = existing
            noteFields = existing.template?.noteFields ?? []
            entryLabel = existing.template?.entryLabel ?? ""
            entryFields = existing.template?.entryFields ?? []
        }
    }

    private func save() {
        let template = TopicTemplate(noteFields: noteFields,
                                     entryLabel: entryLabel.trimmingCharacters(in: .whitespaces).isEmpty ? nil : entryLabel.trimmingCharacters(in: .whitespaces),
                                     entryFields: entryFields)
        content.template = template.isEmpty ? nil : template
        if let editingID {
            model.updateTopic(editingID, content)
        } else {
            model.createTopic(content)
        }
        dismiss()
    }
}

/// Name, type and (for choices) options of one field.
struct FieldDefinitionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var field: PropertyDefinition
    let isNew: Bool
    var allowedTypes: [PropertyType] = PropertyType.allCases
    let onSave: (PropertyDefinition) -> Void

    @State private var newOption = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. Rating, Price, Status)", text: $field.name)
                    Picker("Type", selection: $field.type) {
                        ForEach(allowedTypes, id: \.self) { type in
                            Text(type.label).tag(type)
                        }
                    }
                }
                if field.type == .select {
                    Section("Choices") {
                        ForEach(field.options, id: \.self) { option in
                            Text(option)
                        }
                        .onDelete { field.options.remove(atOffsets: $0) }
                        .onMove { field.options.move(fromOffsets: $0, toOffset: $1) }
                        HStack {
                            TextField("Add a choice", text: $newOption)
                                .onSubmit(addOption)
                            Button("Add", action: addOption)
                                .disabled(newOption.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "New Field" : "Edit Field")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        addOption()
                        field.name = field.name.trimmingCharacters(in: .whitespaces)
                        onSave(field)
                        dismiss()
                    }
                    .disabled(field.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func addOption() {
        let option = newOption.trimmingCharacters(in: .whitespaces)
        guard !option.isEmpty, !field.options.contains(option) else { return }
        field.options.append(option)
        newOption = ""
    }
}

// MARK: - Table

/// Laying out a topic's fields as table columns.
enum NoteTable {
    static let spacing: CGFloat = 10
    static let minTitleWidth: CGFloat = 112

    static func width(_ type: PropertyType) -> CGFloat {
        switch type {
        case .rating: 64
        case .number: 54
        case .date: 56
        case .bool: 30
        case .select: 82
        case .text: 92
        }
    }

    /// The fields that fit beside the title, in template order, and how many don't.
    static func columns(_ fields: [PropertyDefinition], width: CGFloat) -> (columns: [PropertyDefinition], hidden: Int) {
        var remaining = width - 32 - minTitleWidth
        var columns = [PropertyDefinition]()
        for field in fields {
            let needed = self.width(field.type) + spacing
            guard remaining >= needed else { break }
            remaining -= needed
            columns.append(field)
        }
        return (columns, fields.count - columns.count)
    }

    static func alignment(_ type: PropertyType) -> Alignment {
        switch type {
        case .number: .trailing
        case .bool: .center
        default: .leading
        }
    }
}

/// Column titles; tapping one sorts by it, tapping again reverses the order.
struct NoteTableHeader: View {
    let columns: [PropertyDefinition]
    let hidden: Int
    @Binding var sort: NoteSort
    @Binding var ascending: Bool

    var body: some View {
        HStack(spacing: NoteTable.spacing) {
            header("Title", key: .title)
                .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(columns) { field in
                header(field.type == .bool ? String(field.name.prefix(3)) : field.name, key: .field(field.id))
                    .frame(width: NoteTable.width(field.type), alignment: NoteTable.alignment(field.type))
            }
        }
        .overlay(alignment: .trailing) {
            if hidden > 0 {
                Text("+\(hidden)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .offset(x: 12)
                    .accessibilityLabel("\(hidden) more field\(hidden == 1 ? "" : "s") don't fit")
            }
        }
        .font(.caption.weight(.semibold))
        .textCase(nil)
        .padding(.vertical, 2)
    }

    private func header(_ title: String, key: NoteSort) -> some View {
        Button {
            if sort == key {
                ascending.toggle()
            } else {
                sort = key
                ascending = false
            }
            Haptics.selection()
        } label: {
            HStack(spacing: 2) {
                Text(title).lineLimit(1)
                if sort == key {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.bold))
                }
            }
            .foregroundStyle(sort == key ? libraryTint : Color(uiColor: .secondaryLabel))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Sort by \(title)")
    }
}

/// One note as a table row: its title, then a cell per column.
struct NoteTableRow: View {
    @Environment(NotesStore.self) private var model
    let item: Item
    let columns: [PropertyDefinition]
    var showParent = false
    @Binding var deleting: UUID?

    var body: some View {
        let note = item.note!
        PageLink(id: item.id) {
            HStack(spacing: NoteTable.spacing) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 4) {
                        if note.pinned {
                            Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.orange)
                        }
                        Text(note.title.isEmpty ? "New Note" : note.title)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                    }
                    if showParent, let parent = note.parentID, let parentNote = model.items[parent]?.note {
                        Text(parentNote.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ForEach(columns) { field in
                    cell(note.property(field.id)?.data)
                        .frame(width: NoteTable.width(field.type), alignment: NoteTable.alignment(field.type))
                }
            }
        }
        .denseRow(compact: true)
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) { deleting = item.id }
            Button(note.pinned ? "Unpin" : "Pin", systemImage: "pin") {
                model.togglePinned(item.id)
                Haptics.tap()
            }
            .tint(.orange)
        }
    }

    @ViewBuilder
    private func cell(_ data: PropertyData?) -> some View {
        switch data {
        case nil:
            Text("–").font(.footnote).foregroundStyle(.quaternary)
        case .rating(let stars)?:
            Text(String(repeating: "★", count: stars) + String(repeating: "☆", count: max(0, 5 - stars)))
                .font(.caption2)
                .foregroundStyle(.yellow)
                .accessibilityLabel("\(stars) stars")
        case .bool(let yes)?:
            Image(systemName: yes ? "checkmark" : "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(yes ? Color.green : Color.secondary)
        case let data?:
            Text(PropertyFormat.display(data))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}
