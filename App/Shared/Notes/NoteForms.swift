#if os(iOS) || os(macOS)
import AfterwordCore
import SwiftUI

// The sheets that edit topics, fields and sub-notes, on iPhone and Mac.

/// A form in a sheet, with Cancel and a button that finishes it.
private struct NoteFormSheet<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    var cancel = "Cancel"
    let confirm: String
    var canConfirm = true
    var isShort = false
    let action: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            Form { content }
                .formStyle(.grouped)
                #if os(iOS)
                .listSectionSpacing(.compact)
                #endif
                .navigationTitle(title)
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(cancel) { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button(confirm, action: action).disabled(!canConfirm) }
                }
        }
        .noteSheetSize(height: isShort ? 320 : 560)
        .presentationDetents(isShort ? [.medium, .large] : [.large])
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

// MARK: - Topics

/// Creates or edits a topic: its name, icon, color, where it nests, and the fields it suggests.
struct TopicEditorView: View {
    enum Target: Identifiable, Hashable {
        case new(parent: UUID?)
        case edit(UUID)

        var id: Self { self }
    }

    private struct FieldTarget: Identifiable {
        let id = UUID()
        let field: NoteFieldDefinition
        let isEntryField: Bool
        let isNew: Bool
    }

    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: Target

    @State private var topic = NoteTopic(name: "", icon: "number", color: "blue")
    /// The topic as it was opened.
    @State private var original: NoteTopic?
    @State private var template = NoteTopicTemplate()
    @State private var editingField: FieldTarget?
    @State private var isLoaded = false

    private var isNew: Bool {
        if case .new = target { true } else { false }
    }

    var body: some View {
        NoteFormSheet(title: isNew ? "New Topic" : "Edit Topic", confirm: "Save", canConfirm: !topic.name.trimmed.isEmpty, action: save) {
            Section { TextField("Name", text: $topic.name) }
            Section("Icon") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 8) {
                    ForEach(TopicStyle.icons, id: \.self) { icon in
                        let isChosen = topic.icon == icon, color = TopicStyle.color(topic.color)
                        Button { topic.icon = icon } label: {
                            Image(systemName: icon)
                                .frame(width: 32, height: 32)
                                .foregroundStyle(isChosen ? Color.white : color)
                                .background(isChosen ? color : .clear, in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(icon)
                        .accessibilityAddTraits(isChosen ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)
            }
            Section("Color") {
                HStack {
                    ForEach(TopicStyle.colors, id: \.token) { entry in
                        Button { topic.color = entry.token } label: {
                            Circle().fill(entry.color).frame(width: 26, height: 26).overlay {
                                if topic.color == entry.token {
                                    Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(entry.token)
                        .accessibilityAddTraits(topic.color == entry.token ? .isSelected : [])
                    }
                }
            }
            Section {
                Picker("Inside", selection: $topic.parentID) {
                    Text("Nothing (top level)").tag(UUID?.none)
                    ForEach(parentChoices, id: \.id) { Text($0.path).tag(UUID?.some($0.id)) }
                }
            }
            Section {
                fieldRows($template.noteFields, areEntryFields: false)
            } header: {
                Text("Fields for Notes")
            } footer: {
                Text("Optional. A rating, date or price that shows on every note in this topic, and that you can sort and filter by.")
            }
            Section {
                TextField(
                    "What they’re called (e.g. Dishes, Quotes, Logs)",
                    text: Binding(get: { template.entryLabel ?? "" }, set: { template.entryLabel = $0 })
                )
                fieldRows($template.entryFields, areEntryFields: true)
            } header: {
                Text("Sub-notes")
            } footer: {
                Text("Optional. Any note can hold sub-notes. Name them and give them fields here, and the topic gets a view of all of them.")
            }
        }
        .sheet(item: $editingField) { target in
            FieldDefinitionEditor(field: target.field, isNew: target.isNew) { field in
                if target.isEntryField { Self.put(field, in: &template.entryFields) } else { Self.put(field, in: &template.noteFields) }
            }
        }
        .onAppear(perform: load)
    }

    @ViewBuilder
    private func fieldRows(_ fields: Binding<[NoteFieldDefinition]>, areEntryFields: Bool) -> some View {
        ForEach(fields.wrappedValue) { field in
            Button { editingField = FieldTarget(field: field, isEntryField: areEntryFields, isNew: false) } label: {
                HStack {
                    Text(field.name).foregroundStyle(.primary)
                    Spacer()
                    Text(field.type.label).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Remove", systemImage: "trash", role: .destructive) { fields.wrappedValue.removeAll { $0.id == field.id } }
            }
        }
        .onDelete { fields.wrappedValue.remove(atOffsets: $0) }
        .onMove { fields.wrappedValue.move(fromOffsets: $0, toOffset: $1) }
        Button("Add Field", systemImage: "plus") {
            editingField = FieldTarget(field: NoteFieldDefinition(name: "", type: .rating), isEntryField: areEntryFields, isNew: true)
        }
    }

    private static func put(_ field: NoteFieldDefinition, in fields: inout [NoteFieldDefinition]) {
        if let index = fields.firstIndex(where: { $0.id == field.id }) { fields[index] = field } else { fields.append(field) }
    }

    private var parentChoices: [(id: UUID, path: String)] {
        let excluded = isNew ? [] : model.binder.topicAndDescendants(topic.id)
        return model.binder.topics.keys.filter { !excluded.contains($0) }
            .map { (id: $0, path: model.binder.topicPath($0)) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private func load() {
        guard !isLoaded else { return }
        isLoaded = true
        switch target {
        case .new(let parent):
            topic.parentID = parent
            topic.color = model.topic(parent)?.color ?? topic.color
        case .edit(let id):
            guard let existing = model.topic(id) else { return }
            (topic, original) = (existing, existing)
            template = existing.template ?? NoteTopicTemplate()
        }
    }

    private func save() {
        template.entryLabel = template.entryLabel.map(\.trimmed).flatMap { $0.isEmpty ? nil : $0 }
        topic.template = template.isEmpty ? nil : template
        if let original { model.updateTopic(topic, basedOn: original) } else { model.createTopic(topic) }
        dismiss()
    }
}

/// A field's name, type and, for a choice, what can be chosen.
private struct FieldDefinitionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var field: NoteFieldDefinition
    let isNew: Bool
    let onSave: (NoteFieldDefinition) -> Void

    @State private var newOption = ""

    var body: some View {
        NoteFormSheet(
            title: isNew ? "New Field" : "Edit Field", confirm: "Done", canConfirm: !field.name.trimmed.isEmpty, isShort: true, action: save
        ) {
            Section {
                TextField("Name (e.g. Rating, Price, Status)", text: $field.name)
                Picker("Type", selection: $field.type) {
                    ForEach(NoteFieldType.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
            if field.type == .select {
                Section("Choices") {
                    ForEach(field.options, id: \.self) { option in
                        Text(option).contextMenu {
                            Button("Remove", systemImage: "trash", role: .destructive) { field.options.removeAll { $0 == option } }
                        }
                    }
                    .onDelete { field.options.remove(atOffsets: $0) }
                    .onMove { field.options.move(fromOffsets: $0, toOffset: $1) }
                    HStack {
                        TextField("Add a choice", text: $newOption).onSubmit(addOption)
                        Button("Add", action: addOption).disabled(newOption.trimmed.isEmpty)
                    }
                }
            }
        }
    }

    private func addOption() {
        let option = newOption.trimmed
        guard !option.isEmpty, !field.options.contains(option) else { return }
        field.options.append(option)
        newOption = ""
    }

    private func save() {
        addOption()
        field.name = field.name.trimmed
        onSave(field)
        dismiss()
    }
}

/// Chooses which topics a note is in.
struct TopicPickerSheet: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let noteID: UUID
    @State private var original: [UUID] = []
    @State private var selected: [UUID] = []
    @State private var isAddingTopic = false
    @State private var newTopicName = ""

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.flatTopics()) { node in
                    let isSelected = selected.contains(node.id)
                    Button {
                        if isSelected { selected.removeAll { $0 == node.id } } else { selected.append(node.id) }
                    } label: {
                        HStack(spacing: 12) {
                            SectionTabGlyph(color: node.color, isNested: true).scaleEffect(y: 0.72).padding(.leading, CGFloat(node.depth) * 18)
                            Text(node.topic.name).foregroundStyle(.primary)
                            Spacer()
                            if isSelected { Image(systemName: "checkmark").foregroundStyle(BinderPalette.tint) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
                Button("New Topic…", systemImage: "plus") {
                    newTopicName = ""
                    isAddingTopic = true
                }
            }
            .navigationTitle("Topics")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        model.changeTopics(of: noteID, from: original, to: selected)
                        dismiss()
                    }
                }
            }
            .alert("New Topic", isPresented: $isAddingTopic) {
                TextField("Name", text: $newTopicName)
                Button("Create") {
                    if let id = model.createTopic(NoteTopic(name: newTopicName, icon: "number", color: "blue")) { selected.append(id) }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .noteSheetSize(width: 380)
        .onAppear {
            original = model.note(noteID)?.topicIDs ?? []
            selected = original
        }
    }
}

// MARK: - Fields on a note

/// A field being set on one note.
struct FieldEditTarget: Identifiable {
    let definition: NoteFieldDefinition
    let current: NoteFieldData?

    var id: UUID { definition.id }

    /// A field the note doesn't have yet.
    init(_ definition: NoteFieldDefinition) {
        self.definition = definition
        current = nil
    }

    /// One it has. `definition` is nil when no topic of the note's defines it.
    init(_ value: NoteFieldValue, definition: NoteFieldDefinition?) {
        var options = definition?.options ?? []
        if case .select(let chosen) = value.data, !options.contains(chosen) { options.append(chosen) }
        self.definition = NoteFieldDefinition(id: value.id, name: value.name, type: value.type, options: options)
        current = value.data
    }
}

struct FieldEditorSheet: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: FieldEditTarget
    let noteID: UUID
    @State private var value: NoteFieldData?
    @State private var options: [String] = []

    var body: some View {
        NoteFormSheet(
            title: target.definition.name, confirm: "Save", canConfirm: !isMistyped(value), isShort: true,
            action: { save(NoteFieldFormat.normalized(value)) }
        ) {
            Section {
                FieldInput(type: target.definition.type, options: $options, value: $value) { model.addOption($0, toField: target.id) }
            }
            if target.current != nil {
                Section { Button("Remove \(target.definition.name)", role: .destructive) { save(nil) } }
            }
        }
        .onAppear {
            value = target.current
            options = target.definition.options
        }
    }

    private func save(_ data: NoteFieldData?) {
        model.setField(target.id, of: noteID, name: target.definition.name, data: data)
        dismiss()
    }
}

/// Adds a field to one note only.
struct NewFieldSheet: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let noteID: UUID
    @State private var name = ""
    @State private var type = NoteFieldType.rating
    @State private var value: NoteFieldData?

    var body: some View {
        let data = NoteFieldFormat.normalized(value)
        NoteFormSheet(title: "Add Field", confirm: "Add", canConfirm: !name.trimmed.isEmpty && data != nil, isShort: true) {
            model.setField(UUID(), of: noteID, name: name.trimmed, data: data)
            dismiss()
        } content: {
            Section {
                TextField("Name (e.g. Rating, Price, Status)", text: $name)
                Picker("Type", selection: $type) {
                    ForEach(NoteFieldType.allCases.filter { $0 != .select }, id: \.self) { Text($0.label).tag($0) }
                }
            } footer: {
                Text("This adds a field to this note only. To give every note in a topic the same fields, edit the topic.")
            }
            Section("Value") { FieldInput(type: type, options: .constant([]), value: $value).id(type) }
        }
        .onChange(of: type) { value = nil }
    }
}

/// A number that can't be read as one. Saving it would save nothing in its place.
private func isMistyped(_ value: NoteFieldData?) -> Bool {
    if case .number = value { NoteFieldFormat.normalized(value) == nil } else { false }
}

/// The control for one type of field.
private struct FieldInput: View {
    let type: NoteFieldType
    @Binding var options: [String]
    @Binding var value: NoteFieldData?
    var onAddOption: ((String) -> Void)?
    @State private var newOption = ""

    var body: some View {
        switch type {
        case .rating:
            HStack(spacing: 10) {
                ForEach(1...5, id: \.self) { index in
                    Button { value = stars == index ? nil : .rating(index) } label: {
                        Image(systemName: index <= stars ? "star.fill" : "star")
                            .font(.title2)
                            .foregroundStyle(index <= stars ? Color.yellow : .secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(index) star\(index == 1 ? "" : "s")")
                }
            }
            .padding(.vertical, 4)
        case .number:
            TextField("Number", text: Binding(
                get: { if case .number(let text) = value { text } else { "" } },
                set: { value = $0.isEmpty ? nil : .number($0) }
            ))
            #if os(iOS)
            .keyboardType(.decimalPad)
            #endif
        case .text:
            TextField("Text", text: Binding(
                get: { if case .text(let text) = value { text } else { "" } },
                set: { value = $0.isEmpty ? nil : .text($0) }
            ), axis: .vertical)
        case .bool:
            Toggle("Yes", isOn: Binding(
                get: { value == .bool(true) },
                set: { value = .bool($0) }
            ))
        case .date:
            if case .date(let text) = value, let date = NoteFieldFormat.date(from: text) {
                DatePicker("Date", selection: Binding(
                    get: { date },
                    set: { value = .date(NoteFieldFormat.dateString($0)) }
                ), displayedComponents: .date)
                Button("Clear Date", role: .destructive) { value = nil }
            } else {
                Button("Set Date (Today)") { value = .date(NoteFieldFormat.dateString(.now)) }
            }
        case .select:
            Picker("Choice", selection: Binding(
                get: { if case .select(let chosen) = value { chosen } else { "" } },
                set: { value = $0.isEmpty ? nil : .select($0) }
            )) {
                Text("None").tag("")
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if let onAddOption {
                HStack {
                    TextField("New choice", text: $newOption)
                    Button("Add") {
                        let option = newOption.trimmed
                        if !options.contains(option) {
                            options.append(option)
                            onAddOption(option)
                        }
                        value = .select(option)
                        newOption = ""
                    }
                    .disabled(newOption.trimmed.isEmpty)
                }
            }
        }
    }

    private var stars: Int {
        if case .rating(let stars) = value { stars } else { 0 }
    }
}

/// Adds a sub-note quickly: a title, its fields, a few lines. "Save & Add Another" keeps going.
struct QuickEntrySheet: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let parent: StoredNote

    @State private var title = ""
    @State private var details = ""
    @State private var values: [UUID: NoteFieldData] = [:]
    @State private var savedCount = 0
    @FocusState private var isTitleFocused: Bool

    var body: some View {
        let template = model.binder.entryTemplate(forParent: parent)
        let canSave = !title.trimmed.isEmpty && !template.fields.contains { isMistyped(values[$0.id]) }
        NoteFormSheet(
            title: "Add to \(template.label)", cancel: savedCount > 0 ? "Done" : "Cancel", confirm: "Save", canConfirm: canSave,
            action: { if save(template.fields) { dismiss() } }
        ) {
            Section {
                TextField("Title", text: $title).focused($isTitleFocused).submitLabel(.next)
                TextField("Notes (optional)", text: $details, axis: .vertical).lineLimit(2...6)
            }
            ForEach(template.fields) { field in
                Section(field.name) {
                    FieldInput(type: field.type, options: .constant(field.options), value: $values[field.id]) { model.addOption($0, toField: field.id) }
                }
            }
            Section {
                Button("Save & Add Another") {
                    guard save(template.fields) else { return }
                    (title, details, values) = ("", "", [:])
                    isTitleFocused = true
                }
                .disabled(!canSave)
            } footer: {
                if savedCount > 0 { Text("Saved \(savedCount).") }
            }
        }
        .onAppear { isTitleFocused = true }
    }

    private func save(_ fields: [NoteFieldDefinition]) -> Bool {
        let set = fields.compactMap { field in
            NoteFieldFormat.normalized(values[field.id]).map { NoteFieldValue(id: field.id, name: field.name, data: $0) }
        }
        guard model.createSubNote(of: parent.id, text: NoteText.join(title: title.trimmed, body: details.trimmed), fields: set) != nil else { return false }
        savedCount += 1
        return true
    }
}
#endif
