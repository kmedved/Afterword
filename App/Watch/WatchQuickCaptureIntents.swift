#if os(watchOS)
import AfterwordCore
import AppIntents

/// Starts an Afterword voice recording immediately on Apple Watch.
/// Assignable to the Apple Watch Ultra Action Button, Siri, and Shortcuts.
struct StartRecordingIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Start Recording"
    static let description = IntentDescription(
        "Opens Afterword on Apple Watch and starts a voice recording immediately."
    )

    @available(watchOS 26.0, *)
    static let supportedModes: IntentModes = .foreground(.immediate)

    static let openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await AfterwordStore.shared.handleWatchQuickCapture(.startRecording)
        switch outcome {
        case .started:
            return .result(dialog: "Recording started.")
        case .alreadyRecording:
            return .result(dialog: "Already recording.")
        case .busy:
            return .result(dialog: "Afterword is busy.")
        case .failed, .stopped, .alreadyStopped, .openedOutbox:
            return .result(dialog: "Could not start recording.")
        }
    }
}

/// Toggles Afterword recording on Apple Watch: starts if idle, stops and saves if recording.
struct ToggleRecordingIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Toggle Recording"
    static let description = IntentDescription(
        "Starts recording in Afterword, or stops and saves if already recording."
    )

    @available(watchOS 26.0, *)
    static let supportedModes: IntentModes = .foreground(.immediate)

    static let openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await AfterwordStore.shared.handleWatchQuickCapture(.toggleRecording)
        switch outcome {
        case .started:
            return .result(dialog: "Recording started.")
        case .stopped:
            return .result(dialog: "Recording saved.")
        case .alreadyRecording:
            return .result(dialog: "Already recording.")
        case .alreadyStopped:
            return .result(dialog: "Not recording.")
        case .busy:
            return .result(dialog: "Afterword is busy.")
        case .failed, .openedOutbox:
            return .result(dialog: "Could not update recording.")
        }
    }
}

/// Stops an active Afterword recording on Apple Watch and saves it to the outbox.
struct StopRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Recording"
    static let description = IntentDescription(
        "Stops the active Afterword recording on Apple Watch and saves it to the outbox."
    )

    @available(watchOS 26.0, *)
    static let supportedModes: IntentModes = .background

    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await AfterwordStore.shared.handleWatchQuickCapture(.stopRecording)
        switch outcome {
        case .stopped:
            return .result(dialog: "Recording saved.")
        case .alreadyStopped:
            return .result(dialog: "Not recording.")
        case .busy:
            return .result(dialog: "Afterword is busy.")
        case .failed, .started, .alreadyRecording, .openedOutbox:
            return .result(dialog: "Could not stop recording.")
        }
    }
}

struct AfterwordWatchShortcuts: AppShortcutsProvider {
    static let shortcutTileColor: ShortcutTileColor = .red

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartRecordingIntent(),
            phrases: [
                "Start recording in \(.applicationName)",
                "Record a voice note in \(.applicationName)",
                "Record with \(.applicationName)"
            ],
            shortTitle: "Start Recording",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: ToggleRecordingIntent(),
            phrases: [
                "Toggle recording in \(.applicationName)"
            ],
            shortTitle: "Toggle Recording",
            systemImageName: "record.circle"
        )
        AppShortcut(
            intent: StopRecordingIntent(),
            phrases: [
                "Stop recording in \(.applicationName)"
            ],
            shortTitle: "Stop Recording",
            systemImageName: "stop.fill"
        )
    }
}
#endif
