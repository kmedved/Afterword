import AfterwordCore
import SwiftUI
import WidgetKit

private let watchRecordTint = Color(red: 1, green: 0.30, blue: 0.34)
private let watchWaitingTint = Color(red: 1, green: 0.74, blue: 0.28)

@main
struct AfterwordWatchWidgetBundle: WidgetBundle {
    var body: some Widget {
        AfterwordQuickCaptureComplication()
    }
}

struct WatchQuickCaptureEntry: TimelineEntry {
    let date: Date
    let snapshot: WatchComplicationSnapshot
}

/// Push-only timeline provider: the Watch app explicitly reloads timelines on recording start/stop
/// and outbox count changes, so this widget never polls in the background.
struct WatchQuickCaptureProvider: TimelineProvider {
    private let store = WatchComplicationSnapshotStore.mainBundleAppGroup()

    func placeholder(in context: Context) -> WatchQuickCaptureEntry {
        WatchQuickCaptureEntry(date: .now, snapshot: .idle)
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchQuickCaptureEntry) -> Void) {
        let snapshot: WatchComplicationSnapshot = context.isPreview ? .idle : store.load()
        completion(WatchQuickCaptureEntry(date: .now, snapshot: snapshot))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchQuickCaptureEntry>) -> Void) {
        let entry = WatchQuickCaptureEntry(date: .now, snapshot: store.load())
        completion(Timeline(entries: [entry], policy: .never))
    }
}

struct AfterwordQuickCaptureComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(
            kind: WatchComplicationConstants.kind,
            provider: WatchQuickCaptureProvider()
        ) { entry in
            WatchQuickCaptureComplicationView(entry: entry)
                .containerBackground(.clear, for: .widget)
                .widgetURL(WatchQuickCaptureURL.recordURL)
        }
        .configurationDisplayName("Afterword Record")
        .description("Start recording a voice note with one tap, or see active recording status.")
        .supportedFamilies([
            .accessoryCircular,
            .accessoryCorner,
            .accessoryRectangular,
            .accessoryInline
        ])
    }
}

private struct WatchQuickCaptureComplicationView: View {
    @Environment(\.widgetFamily) private var family
    let entry: WatchQuickCaptureEntry

    private var snapshot: WatchComplicationSnapshot { entry.snapshot }

    var body: some View {
        switch family {
        case .accessoryCircular:
            circularView
        case .accessoryCorner:
            cornerView
        case .accessoryRectangular:
            rectangularView
        case .accessoryInline:
            inlineView
        @unknown default:
            circularView
        }
    }

    private var circularView: some View {
        ZStack {
            AccessoryWidgetBackground()
            if snapshot.isRecording {
                VStack(spacing: 1) {
                    Image(systemName: "record.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(watchRecordTint)
                        .widgetAccentable()
                    if let startedAt = snapshot.recordingStartedAt {
                        Text(startedAt, style: .timer)
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    } else {
                        Text("REC")
                            .font(.system(size: 10, weight: .bold))
                    }
                }
                .padding(3)
            } else {
                VStack(spacing: 1) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: snapshot.waitingOutboxCount > 0 ? 17 : 21, weight: .semibold))
                        .foregroundStyle(watchRecordTint)
                        .widgetAccentable()
                    if snapshot.waitingOutboxCount > 0 {
                        Text("\(snapshot.waitingOutboxCount)")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(watchWaitingTint)
                    }
                }
            }
        }
        .accessibilityLabel(accessibilitySummary)
    }

    private var cornerView: some View {
        Image(systemName: snapshot.isRecording ? "record.circle.fill" : "mic.fill")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(watchRecordTint)
            .widgetAccentable()
            .widgetLabel {
                if snapshot.isRecording {
                    if let startedAt = snapshot.recordingStartedAt {
                        Text(startedAt, style: .timer)
                            .monospacedDigit()
                    } else {
                        Text("Recording")
                    }
                } else if snapshot.waitingOutboxCount > 0 {
                    Text("\(snapshot.waitingOutboxCount) waiting")
                } else {
                    Text("Record")
                }
            }
            .accessibilityLabel(accessibilitySummary)
    }

    private var rectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            if snapshot.isRecording {
                HStack(spacing: 5) {
                    Image(systemName: "record.circle.fill")
                        .foregroundStyle(watchRecordTint)
                        .widgetAccentable()
                    Text("Recording")
                        .font(.headline)
                        .foregroundStyle(watchRecordTint)
                }
                if let startedAt = snapshot.recordingStartedAt {
                    Text(startedAt, style: .timer)
                        .font(.title3.monospacedDigit().weight(.semibold))
                }
                Text("Tap to open Afterword")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "mic.fill")
                        .foregroundStyle(watchRecordTint)
                        .widgetAccentable()
                    Text("Afterword")
                        .font(.headline)
                }
                if snapshot.waitingOutboxCount > 0 {
                    let count = snapshot.waitingOutboxCount
                    Text("\(count) waiting for iPhone")
                        .font(.caption)
                        .foregroundStyle(watchWaitingTint)
                        .lineLimit(1)
                } else {
                    Text("Tap to record")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel(accessibilitySummary)
    }

    private var inlineView: some View {
        Group {
            if snapshot.isRecording {
                if let startedAt = snapshot.recordingStartedAt {
                    Label {
                        Text("Rec \(startedAt, style: .timer)")
                            .monospacedDigit()
                    } icon: {
                        Image(systemName: "record.circle.fill")
                    }
                } else {
                    Label("Recording", systemImage: "record.circle.fill")
                }
            } else if snapshot.waitingOutboxCount > 0 {
                Label("Record · \(snapshot.waitingOutboxCount)", systemImage: "mic.fill")
            } else {
                Label("Afterword", systemImage: "mic.fill")
            }
        }
        .accessibilityLabel(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        if snapshot.isRecording {
            return "Afterword is recording. Tap to open."
        }
        if snapshot.waitingOutboxCount > 0 {
            return "Start recording in Afterword. \(snapshot.waitingOutboxCount) waiting for iPhone."
        }
        return "Start recording in Afterword."
    }
}
