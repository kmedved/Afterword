import AfterwordCore
import SwiftUI

// What a library search shows inside the recordings it finds, on the Mac and the iPhone.

extension Text {
    /// `line` with the words searched for marked.
    init(_ line: String, marking search: TranscriptSearch?) {
        guard let search else {
            self.init(line)
            return
        }
        var marked = AttributedString(line)
        for range in search.ranges(in: line).compactMap({ Range($0, in: marked) }) {
            marked[range].backgroundColor = .yellow.opacity(0.4)
        }
        self.init(marked)
    }
}

/// In a list row: the line of the transcript a search found, and when it is said.
struct SearchMatchText: View {
    let search: TranscriptSearch
    let match: TranscriptSearchMatch

    var body: some View {
        let time = Text(match.segment.formattedStartTimestamp).monospacedDigit().foregroundStyle(.tint)
        Text("\(time)  \(Text(search.excerpt(of: match.segment), marking: search))")
            .accessibilityLabel("At \(match.segment.formattedStartTimestamp): \(search.excerpt(of: match.segment))")
    }
}

/// Above or below a transcript: how many of its lines have the words searched for, going from one to the next, and playing
/// the one shown.
struct TranscriptMatchBar: View {
    let store: AfterwordStore
    let recording: StoredRecording
    @Binding var matches: TranscriptMatches?

    var body: some View {
        if let matches {
            let start = matches.current.formattedStartTimestamp
            HStack(spacing: 10) {
                Image(systemName: "text.magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("“\(matches.search.text)”")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(matches.position + 1) of \(matches.segments.count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .accessibilityLabel("Match \(matches.position + 1) of \(matches.segments.count)")
                Spacer(minLength: 4)
                stepButton("Previous Match", symbol: "chevron.up", by: -1)
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                stepButton("Next Match", symbol: "chevron.down", by: 1)
                    .keyboardShortcut("g", modifiers: .command)
                Button {
                    Task { await store.playOrToggle(recording: recording, seekToMilliseconds: matches.current.startMs) }
                } label: {
                    Label(start, systemImage: "play.fill").monospacedDigit()
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .fixedSize()
                .disabled(store.capture.isRecording)
                .accessibilityLabel("Play from \(start)")
                .help("Play from \(start)")
            }
            .font(.callout)
        }
    }

    private func stepButton(_ title: String, symbol: String, by step: Int) -> some View {
        Button {
            matches?.move(by: step)
            // Playback already under way goes along.
            if let matches, store.playback.isPlaying, store.playback.loadedRecordingID == recording.id {
                store.playback.seek(toSeconds: TimeInterval(matches.current.startMs) / 1_000)
            }
        } label: {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title)
    }
}

extension View {
    /// Keeps `matches` on what the library's search field finds in the transcript on screen, with Play cued to the match shown.
    /// When only another engine's transcript has the words, selects that one.
    func findsLibrarySearch(
        store: AfterwordStore, recording: StoredRecording, transcript: Transcript?,
        selectedEngineID: Binding<String?>, matches: Binding<TranscriptMatches?>
    ) -> some View {
        modifier(LibrarySearchFinder(
            store: store, recording: recording, transcript: transcript, selectedEngineID: selectedEngineID, matches: matches
        ))
    }
}

extension View {
    /// Brings the match a search is on to the middle of the screen, also when the transcript has only just appeared.
    func scrollsToMatch(_ matches: TranscriptMatches?, _ proxy: ScrollViewProxy) -> some View {
        task(id: matches) {
            guard let matches else { return }
            withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(matches.current.index, anchor: .center) }
        }
    }
}

private struct LibrarySearchFinder: ViewModifier {
    let store: AfterwordStore
    let recording: StoredRecording
    let transcript: Transcript?
    @Binding var selectedEngineID: String?
    @Binding var matches: TranscriptMatches?

    func body(content: Content) -> some View {
        content
            .onChange(of: store.searchQuery, initial: true) {
                guard let search = TranscriptSearch(query: store.searchQuery) else {
                    matches = nil
                    return
                }
                let engine = search.firstMatch(in: recording, preferredEngineID: transcript?.engine)?.engine
                if let engine, engine != transcript?.engine { selectedEngineID = engine }
                find(search, in: engine.flatMap { recording.transcriptsByEngine[$0] } ?? transcript)
            }
            // Another engine picked by hand, or a transcript that just arrived.
            .onChange(of: transcript?.segments) {
                if let search = TranscriptSearch(query: store.searchQuery) { find(search, in: transcript) }
            }
            .onChange(of: matches, initial: true) { _, matches in
                // Typing in the search field never moves audio that is playing.
                if store.playback.isPlaying, store.playback.loadedRecordingID == recording.id { return }
                store.cuePlayback(of: recording.id, atMilliseconds: matches?.current.startMs)
            }
    }

    private func find(_ search: TranscriptSearch, in transcript: Transcript?) {
        matches = transcript.flatMap { TranscriptMatches(search, in: $0) }?.keepingPlace(of: matches)
    }
}
