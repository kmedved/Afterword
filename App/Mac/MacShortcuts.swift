#if os(macOS)
import AfterwordCore
import AppIntents
import Foundation

// Afterword's actions in Shortcuts, Spotlight and Siri on the Mac. They run in the app without bringing it forward.

// MARK: - Recording

struct StartRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Recording"
    static let description = IntentDescription("Starts a voice recording on this Mac.", categoryName: "Recording")
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try await RecordingIntentRunner.run(.startRecording))
    }
}

struct StopRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Recording"
    static let description = IntentDescription(
        "Stops the active recording on this Mac, a call included, and saves it to your library.", categoryName: "Recording"
    )
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try await RecordingIntentRunner.run(.stopRecording))
    }
}

struct ToggleRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Recording"
    static let description = IntentDescription(
        "Starts a voice recording on this Mac, or stops and saves the one going on.", categoryName: "Recording"
    )
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try await RecordingIntentRunner.run(.toggleRecording))
    }
}

// MARK: - Reading the library

/// One recording, as Shortcuts passes it along.
struct RecordingEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Recording", numericFormat: "\(placeholder: .int) recordings")
    static let defaultQuery = RecordingEntityQuery()

    let id: UUID
    @Property(title: "Title") var title: String
    @Property(title: "Date") var date: Date
    @Property(title: "Duration") var duration: Measurement<UnitDuration>
    @Property(title: "Recorded On") var device: String
    /// Nil until the recording is transcribed.
    @Property(title: "Transcript") var transcript: String?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(date.formatted(date: .abbreviated, time: .shortened))")
    }

    @MainActor
    init(_ recording: StoredRecording, store: AfterwordStore) {
        id = recording.id
        title = AfterwordFormatters.displayTitle(for: recording.manifest)
        date = recording.manifest.createdAt
        duration = Measurement(value: recording.manifest.durationSeconds, unit: .seconds)
        device = recording.manifest.captureDevice.displayName
        transcript = recording.preferredTranscript(preferredEngineID: store.resolvedDefaultEngineID)?.plainText
    }
}

struct RecordingEntityQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [RecordingEntity] {
        let store = await Self.currentStore()
        return store.liveRecordings.filter { identifiers.contains($0.id) }.map { RecordingEntity($0, store: store) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [RecordingEntity] {
        await Self.search(string, limit: 50)
    }

    @MainActor
    func suggestedEntities() async throws -> [RecordingEntity] {
        await Self.search("", limit: 20)
    }

    /// Newest first, found the way the library's search field finds them.
    @MainActor
    static func search(_ query: String, limit: Int) async -> [RecordingEntity] {
        let store = await currentStore()
        return store.filter(store.liveRecordings, query: query).prefix(limit).map { RecordingEntity($0, store: store) }
    }

    /// A shortcut can be what launched the app, before it has read its library.
    @MainActor
    static func currentStore() async -> AfterwordStore {
        let store = AfterwordStore.shared
        store.startServices()
        await store.refreshLibrary()
        return store
    }
}

struct SearchRecordingsIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Recordings"
    static let description = IntentDescription(
        "Finds recordings by title, transcript, summary, speaker, source or tag, newest first. Takes the same searches as the library, such as “tag:meetings budget”.",
        categoryName: "Library"
    )
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Search") var query: String
    @Parameter(title: "Limit", default: 10, inclusiveRange: (1, 100)) var limit: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Search recordings for \(\.$query)") { \.$limit }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[RecordingEntity]> {
        .result(value: await RecordingEntityQuery.search(query, limit: limit))
    }
}

struct GetLatestTranscriptIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Latest Recording Transcript"
    static let description = IntentDescription(
        "Returns the transcript of your newest recording, from any of your devices.", categoryName: "Library"
    )
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let latest = await RecordingEntityQuery.search("", limit: 1).first else {
            throw AfterwordIntentError(message: "There are no recordings yet.")
        }
        // Never an older recording's words in its place.
        guard let transcript = latest.transcript else {
            throw AfterwordIntentError(message: "“\(latest.title)” isn’t transcribed yet.")
        }
        return .result(value: transcript)
    }
}

// MARK: - Offered without setting anything up

struct AfterwordMacShortcuts: AppShortcutsProvider {
    static let shortcutTileColor: ShortcutTileColor = .red

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartRecordingIntent(),
            phrases: ["Start recording in \(.applicationName)", "Record with \(.applicationName)"],
            shortTitle: "Start Recording",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: StopRecordingIntent(),
            phrases: ["Stop recording in \(.applicationName)"],
            shortTitle: "Stop Recording",
            systemImageName: "stop.fill"
        )
        AppShortcut(
            intent: ToggleRecordingIntent(),
            phrases: ["Toggle recording in \(.applicationName)"],
            shortTitle: "Toggle Recording",
            systemImageName: "record.circle"
        )
        AppShortcut(
            intent: SearchRecordingsIntent(),
            phrases: ["Search recordings in \(.applicationName)", "Search \(.applicationName)"],
            shortTitle: "Search Recordings",
            systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: GetLatestTranscriptIntent(),
            phrases: ["Get my latest transcript from \(.applicationName)", "Get the latest \(.applicationName) transcript"],
            shortTitle: "Latest Transcript",
            systemImageName: "text.quote"
        )
    }
}
#endif
