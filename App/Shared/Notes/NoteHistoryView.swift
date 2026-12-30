#if os(iOS) || os(macOS)
import AfterwordCore
import SwiftUI

/// The earlier texts of a note: when each was, what it said, and a way back to it.
struct NoteHistorySheet: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let noteID: UUID

    @State private var versions: [NoteVersion]?
    @State private var shown: [NoteVersion] = []

    var body: some View {
        NavigationStack(path: $shown) {
            List(versions ?? []) { version in
                NavigationLink(value: version) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(version.date.formatted(date: .abbreviated, time: .shortened))
                        Text(Self.summary(of: version)).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .padding(.vertical, 2)
                }
            }
            .overlay {
                if versions?.isEmpty == true {
                    ContentUnavailableView(
                        "No Earlier Versions", systemImage: "clock.arrow.circlepath",
                        description: Text("Afterword keeps what a note said before you change it.")
                    )
                }
            }
            .navigationTitle("Versions")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .navigationDestination(for: NoteVersion.self) { version in
                ScrollView {
                    Text(version.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                }
                .navigationTitle(version.date.formatted(date: .abbreviated, time: .shortened))
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Restore") {
                            model.restore(version, of: noteID)
                            dismiss()
                        }
                        .help("Puts this text back. What the note says now is kept as a version.")
                    }
                }
            }
        }
        .noteSheetSize(width: 520, height: 560)
        .onAppear { if versions == nil { versions = model.versions(of: noteID) } }
    }

    private static func summary(of version: NoteVersion) -> String {
        let title = NoteText.title(of: version.text)
        let words = NotesStore.counted(version.text.split(whereSeparator: \.isWhitespace).count, "word")
        return [title, NoteHighlight.plain(NoteText.preview(of: version.text)), words].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
#endif
