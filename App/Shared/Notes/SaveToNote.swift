#if os(iOS) || os(macOS)
import AfterwordCore
import SwiftUI

/// What of a recording is saved to a note: its transcript with the audio, or a summary.
struct RecordingExcerpt: Identifiable {
    let id = UUID()
    let recordingID: UUID
    /// The new note's title, or the heading over the text in a note already there.
    let title: String
    let text: String
    let includesAudio: Bool

    /// The transcript on screen, its speakers named, and the audio.
    init(_ recording: StoredRecording, transcript: Transcript?) {
        let words = transcript.map(Self.text) ?? ""
        recordingID = recording.id
        title = AfterwordFormatters.displayTitle(for: recording.manifest)
        text = Self.source(of: recording) + (words.isEmpty ? "" : "\n\n" + words)
        includesAudio = true
    }

    init(_ recording: StoredRecording, summary: String, named name: String) {
        recordingID = recording.id
        title = "\(AfterwordFormatters.displayTitle(for: recording.manifest)): \(name)"
        text = Self.source(of: recording) + "\n\n" + summary.trimmingCharacters(in: .whitespacesAndNewlines)
        includesAudio = false
    }

    private static func source(of recording: StoredRecording) -> String {
        let manifest = recording.manifest
        let facts = [
            "Recorded \(manifest.createdAt.formatted(date: .abbreviated, time: .shortened))", AfterwordFormatters.deviceLabel(for: manifest),
            AfterwordFormatters.duration(milliseconds: manifest.durationMs),
        ]
        return "*" + facts.compactMap(\.self).joined(separator: " · ") + "*"
    }

    /// A paragraph for each turn of a conversation, or the plain text of one speaker.
    private static func text(of transcript: Transcript) -> String {
        var turns: [(speaker: String?, words: [String])] = []
        for segment in transcript.segments {
            let words = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let speaker = transcript.speaker(of: segment).map { transcript.displaySpeakerName(for: $0) }
            guard !words.isEmpty else { continue }
            if let last = turns.last, last.speaker == speaker, speaker != nil {
                turns[turns.count - 1].words.append(words)
            } else {
                turns.append((speaker, [words]))
            }
        }
        return turns.map { turn in
            (turn.speaker.map { "**\($0):** " } ?? "") + turn.words.joined(separator: " ")
        }.joined(separator: transcript.orderedSpeakers.isEmpty ? "\n" : "\n\n")
    }
}

extension AfterwordStore {
    /// Saves to a new note, or at the end of `noteID`, and shows it. The audio follows once it is on this device.
    func save(_ excerpt: RecordingExcerpt, toNote noteID: UUID? = nil) {
        let saved: UUID?
        if let noteID {
            saved = notes.append("\n## \(excerpt.title)\n\(excerpt.text)", to: noteID) ? noteID : nil
        } else {
            saved = notes.createNote(text: NoteText.join(title: excerpt.title, body: excerpt.text), recordingID: excerpt.recordingID)
        }
        guard let saved else { return }
        notes.noteToShow = saved
        guard excerpt.includesAudio else { return }
        Task {
            guard let recording = await ensureLocalAudioDownloaded(for: excerpt.recordingID),
                  let audio = try? await readableAudio(of: recording) else {
                notes.alert = AlertMessage(title: "The Audio Isn’t on the Note", message: "It couldn’t be downloaded from iCloud. The recording still has it.")
                return
            }
            let name = AfterwordFormatters.sanitizedExportFilename(
                from: AfterwordFormatters.displayTitle(for: recording.manifest), ext: audio.pathExtension
            )
            await notes.addAttachments([.file(audio, name: name)], to: saved)
        }
    }
}

/// The two ways to save an excerpt. `choosing` is what waits for a note to be picked (`notePicker`).
struct SaveToNoteButtons: View {
    let store: AfterwordStore
    let excerpt: () -> RecordingExcerpt
    @Binding var choosing: RecordingExcerpt?

    var body: some View {
        Button("New Note", systemImage: "square.and.pencil") { store.save(excerpt()) }
        Button("Add to Note…", systemImage: "text.append") { choosing = excerpt() }
    }
}

extension View {
    func notePicker(_ excerpt: Binding<RecordingExcerpt?>, store: AfterwordStore) -> some View {
        sheet(item: excerpt) { excerpt in
            NotePickerSheet(title: "Add to Note") { store.save(excerpt, toNote: $0) }.environment(store.notes)
        }
    }
}

/// Picks one note, the ones changed last on top.
private struct NotePickerSheet: View {
    @Environment(NotesStore.self) private var notes
    @Environment(\.dismiss) private var dismiss
    let title: String
    let choose: (UUID) -> Void
    @State private var query = ""

    var body: some View {
        let found = query.trimmingCharacters(in: .whitespaces).isEmpty
            ? notes.binder.notes(.all, sort: .modified, ascending: false) : notes.binder.search(query)
        NavigationStack {
            List(found) { note in
                Button {
                    dismiss()
                    choose(note.id)
                } label: {
                    NoteRow(note: note, showsContext: true).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .overlay {
                if found.isEmpty {
                    if query.isEmpty {
                        ContentUnavailableView("No Notes", systemImage: "note.text")
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .searchable(text: $query, prompt: "Search notes")
            .navigationTitle(title)
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .noteSheetSize(height: 480)
    }
}

/// A recording a search among the notes found.
struct RecordingResultRow: View {
    let recording: StoredRecording

    var body: some View {
        let manifest = recording.manifest
        HStack(spacing: 10) {
            Image(systemName: AfterwordFormatters.sfSymbol(for: manifest))
                .foregroundStyle(BinderPalette.tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(AfterwordFormatters.displayTitle(for: manifest)).lineLimit(1)
                Text("\(manifest.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(AfterwordFormatters.duration(milliseconds: manifest.durationMs))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
#endif
