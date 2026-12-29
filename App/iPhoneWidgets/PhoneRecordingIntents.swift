import ActivityKit
import AfterwordCore
import AppIntents

// In both the iPhone app and its widget extension: the extension names these for its control and its Stop button, and iOS
// runs them in the app (`RecordingIntentRunner`).
//
// An `AudioRecordingIntent` that returns while it records without a Live Activity crashes the app (an assertion in
// AppIntents). Being a `LiveActivityIntent` too lets it start one before iOS has brought the app to the front.

/// Starts a recording at once. For the Action Button, Siri and Shortcuts.
struct StartRecordingIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Start Recording"
    static let description = IntentDescription("Opens Afterword and starts a voice recording immediately.")

    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .foreground(.immediate)

    static let openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try await RecordingIntentRunner.run(.startRecording))
    }
}

/// Starts a recording, or stops and saves the one going on. Also what the control in Control Center does.
struct ToggleRecordingIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Toggle Recording"
    static let description = IntentDescription("Starts recording in Afterword, or stops and saves if already recording.")

    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .foreground(.immediate)

    static let openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try await RecordingIntentRunner.run(.toggleRecording))
    }
}

/// Stops and saves without opening the app. A `LiveActivityIntent`, so the Live Activity's Stop button runs it in the app.
struct StopRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Recording"
    static let description = IntentDescription("Stops the active Afterword recording and saves it to your library.")

    @available(iOS 26.0, *)
    static let supportedModes: IntentModes = .background

    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: try await RecordingIntentRunner.run(.stopRecording))
    }
}

/// The Live Activity shown while the iPhone records.
struct RecordingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {}

    let startedAt: Date
}
