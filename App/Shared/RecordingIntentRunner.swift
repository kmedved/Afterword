#if !os(watchOS)
import AfterwordCore
import AppIntents

/// Does what a recording intent asks, in the app.
enum RecordingIntentRunner {
    /// Returns what to say. Throws when nothing was recorded or saved, so a shortcut stops there instead of going on.
    @MainActor
    static func run(_ action: QuickCaptureAction) async throws -> IntentDialog {
        let store = AfterwordStore.shared
        let outcome = await store.handleQuickCapture(action)
        #if os(iOS)
        // Returning would crash the app (see `PhoneRecordingIntents.swift`). The recording goes on.
        if outcome == .started || outcome == .alreadyRecording, !store.showRecordingActivity() {
            throw AfterwordIntentError(
                message: "Afterword is recording. Turn on Live Activities for it in Settings to see and stop recordings from the Lock Screen."
            )
        }
        #endif
        switch outcome {
        case .started: return "Recording started."
        case .alreadyRecording: return "Already recording."
        // What is there is saved, and what went wrong with it, if anything did, is said.
        case .stopped: return store.capture.lastError.map { "\($0)" } ?? "Recording saved."
        case .alreadyStopped: return "Not recording."
        case .busy: throw AfterwordIntentError(message: "Afterword is busy. Try again in a moment.")
        case .failed, .openedOutbox:
            throw AfterwordIntentError(message: store.capture.lastError ?? "Afterword couldn’t do that.")
        }
    }
}

struct AfterwordIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String

    var localizedStringResource: LocalizedStringResource { "\(message)" }
}
#endif
