#if os(iOS)
import ActivityKit
import AppIntents
import Foundation

/// What Siri, Shortcuts, Spotlight and the Action Button offer.
struct AfterwordPhoneShortcuts: AppShortcutsProvider {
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
            phrases: ["Toggle recording in \(.applicationName)"],
            shortTitle: "Toggle Recording",
            systemImageName: "record.circle"
        )
        AppShortcut(
            intent: StopRecordingIntent(),
            phrases: ["Stop recording in \(.applicationName)"],
            shortTitle: "Stop Recording",
            systemImageName: "stop.fill"
        )
    }
}

/// Shows every recording as a Live Activity, with its Stop button, for as long as it goes on.
@MainActor
final class PhoneRecordingActivity {
    private let log: AppLog
    private var activity: Activity<RecordingActivityAttributes>?

    init(log: AppLog) {
        self.log = log
    }

    func start(at date: Date) {
        end()
        do {
            activity = try Activity.request(
                attributes: RecordingActivityAttributes(startedAt: date),
                content: ActivityContent(state: .init(), staleDate: nil)
            )
        } catch {
            log.warning("No Live Activity for this recording: \(error.localizedDescription)")
        }
    }

    /// Whether the recording that began at `date` has its Live Activity, asking for it again if it was swiped away.
    func isShown(since date: Date) -> Bool {
        if activity?.activityState != .active { start(at: date) }
        return activity != nil
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        Task { await Self.end([activity.id]) }
    }

    /// The ones a crash or a kill left on the Lock Screen, still counting.
    func endLeftovers() {
        let ids = Activity<RecordingActivityAttributes>.activities.map(\.id)
        if !ids.isEmpty { Task { await Self.end(ids) } }
    }

    /// By ID, because an `Activity` isn't `Sendable`.
    private nonisolated static func end(_ ids: [String]) async {
        for activity in Activity<RecordingActivityAttributes>.activities where ids.contains(activity.id) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
#endif
