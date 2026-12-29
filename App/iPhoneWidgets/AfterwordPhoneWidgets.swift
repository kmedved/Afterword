import ActivityKit
import AfterwordCore
import AppIntents
import SwiftUI
import WidgetKit

// No App Group here: automatic signing can't add one to a new App ID. So nothing in this extension reads the app's
// state; the Live Activity gets the start time from the app, and the control and the widget only ask the app to record.

private let recordTint = Color(red: 1, green: 0.30, blue: 0.34)

@main
struct AfterwordPhoneWidgetBundle: WidgetBundle {
    var body: some Widget {
        RecordControl()
        RecordLockScreenWidget()
        RecordingLiveActivity()
    }
}

/// iOS runs the recording intents in the app, which has its own of these.
enum RecordingIntentRunner {
    static func run(_ action: QuickCaptureAction) async throws -> IntentDialog {
        "Open Afterword to record."
    }
}

// MARK: - Control Center, the Lock Screen's buttons, the Action Button

struct RecordControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.kmedved.afterword.phone.record-control") {
            ControlWidgetButton(action: ToggleRecordingIntent()) {
                Label("Record", systemImage: "mic.fill")
            }
            .tint(recordTint)
        }
        .displayName("Record")
        .description("Starts a voice recording, or stops and saves the one going on.")
    }
}

// MARK: - Lock Screen widget

private struct RecordEntry: TimelineEntry {
    let date: Date
}

private struct RecordProvider: TimelineProvider {
    func placeholder(in context: Context) -> RecordEntry { RecordEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (RecordEntry) -> Void) {
        completion(RecordEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RecordEntry>) -> Void) {
        completion(Timeline(entries: [RecordEntry(date: .now)], policy: .never))
    }
}

struct RecordLockScreenWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.kmedved.afterword.phone.record-widget", provider: RecordProvider()) { _ in
            RecordLockScreenView()
                .containerBackground(.clear, for: .widget)
                .widgetURL(PhoneQuickCaptureURL.recordURL)
                .accessibilityLabel("Start recording in Afterword")
        }
        .configurationDisplayName("Afterword Record")
        .description("Start recording a voice note with one tap.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

private struct RecordLockScreenView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryInline:
            Label("Record", systemImage: "mic.fill")
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Label("Afterword", systemImage: "mic.fill")
                    .font(.headline)
                    .widgetAccentable()
                Text("Tap to record")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        default:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "mic.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .widgetAccentable()
            }
        }
    }
}

// MARK: - Live Activity

struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            HStack(spacing: 12) {
                recordingLabel
                Spacer(minLength: 8)
                elapsed(since: context.attributes.startedAt)
                    .font(.title2.monospacedDigit().weight(.semibold))
                    .frame(maxWidth: 110)
                stopButton
            }
            .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    recordingLabel.padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    elapsed(since: context.attributes.startedAt)
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .frame(maxWidth: 80)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    stopButton
                }
            } compactLeading: {
                recordingSymbol
            } compactTrailing: {
                elapsed(since: context.attributes.startedAt)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .frame(maxWidth: 48)
            } minimal: {
                recordingSymbol
            }
            .keylineTint(recordTint)
        }
    }

    private var recordingSymbol: some View {
        Image(systemName: "record.circle.fill")
            .foregroundStyle(recordTint)
            .accessibilityLabel("Afterword is recording")
    }

    private var recordingLabel: some View {
        HStack(spacing: 7) {
            recordingSymbol
            Text("Recording").font(.headline).lineLimit(1).fixedSize()
        }
    }

    private var stopButton: some View {
        Button(intent: StopRecordingIntent()) {
            Label("Stop", systemImage: "stop.fill")
                .font(.headline)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .tint(recordTint)
    }

    /// A running timer takes all the width it is offered, so what uses it sets a limit. With the screen dimmed it reads
    /// “12 minutes”.
    private func elapsed(since start: Date) -> some View {
        Text(start, style: .timer)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .multilineTextAlignment(.trailing)
    }
}
