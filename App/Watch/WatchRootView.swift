#if os(watchOS)
import AfterwordCore
import SwiftUI

private let waitingTint = Color(red: 1, green: 0.74, blue: 0.28)

struct WatchRootView: View {
    @ObservedObject var store: AfterwordStore

    private enum Page { case record, outbox }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title2) private var buttonDiameter = 70.0
    @State private var page = Page.record
    @State private var captureActionInProgress = false

    private let recordTint = Color(red: 1, green: 0.30, blue: 0.34)

    private var isRecording: Bool { store.capture.isRecording }
    private var waitingCount: Int { store.watchOutboxItems.count { !$0.isConfirmed } }

    var body: some View {
        TabView(selection: $page) {
            recordPage.tag(Page.record)
            outboxPage.tag(Page.outbox)
        }
        .tabViewStyle(.verticalPage)
        .sensoryFeedback(trigger: isRecording) { _, recording in
            recording ? .start : .stop
        }
    }

    private var recordPage: some View {
        ViewThatFits(in: .vertical) {
            recordContent
            ScrollView { recordContent }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .containerBackground(.black, for: .tabView)
    }

    private var recordContent: some View {
        VStack(spacing: 7) {
            if isRecording {
                Label("Recording", systemImage: "circle.fill")
                    .font(.headline)
                    .foregroundStyle(recordTint)
            } else {
                Text("Afterword")
                    .font(.headline)
            }

            recordButton

            if isRecording {
                Text(AfterwordFormatters.duration(seconds: store.capture.elapsedSeconds))
                    .font(.title2.monospacedDigit().weight(.semibold))
                    .accessibilityLabel("Recording elapsed")
                    .accessibilityValue(AfterwordFormatters.duration(seconds: store.capture.elapsedSeconds))
            } else {
                if store.capture.lastInterruptedRecordingID != nil {
                    Button {
                        performCaptureAction { await store.startFollowUpAfterInterruption() }
                    } label: {
                        Label("Interrupted · Follow-up", systemImage: "arrow.turn.down.right")
                            .multilineTextAlignment(.center)
                    }
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.bordered)
                    .tint(waitingTint)
                    .disabled(captureActionInProgress)
                } else {
                    outboxShortcut
                }
            }

            if let error = store.capture.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
    }

    private var recordButton: some View {
        let level = isRecording ? CGFloat(store.capture.normalizedLevel) : 0
        let diameter = min(buttonDiameter, 88)
        return Button {
            if isRecording {
                performCaptureAction { await store.stopRecording() }
            } else {
                performCaptureAction { await store.startRecording() }
            }
        } label: {
            Image(systemName: isRecording ? "stop.fill" : "mic.fill")
                .font(.system(size: diameter * 0.39, weight: .semibold))
                .foregroundStyle(isRecording ? recordTint : .black)
                .frame(width: diameter, height: diameter)
                .background(isRecording ? recordTint.opacity(0.18) : recordTint, in: Circle())
                .overlay {
                    Circle().strokeBorder(recordTint.opacity(isRecording ? 0.65 : 0.9), lineWidth: 1)
                }
                .padding(7)
                .background {
                    Circle()
                        .strokeBorder(recordTint.opacity(0.34 + level * 0.56), lineWidth: 1 + level * 3)
                        .padding(3 - level * 3)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: level)
                }
                .contentShape(Circle())
        }
        .buttonStyle(WatchCaptureButtonStyle())
        .accessibilityLabel(isRecording ? "Stop recording" : "Record")
        .disabled(captureActionInProgress)
    }

    private var outboxShortcut: some View {
        Button {
            page = .outbox
        } label: {
            HStack(spacing: 5) {
                Image(systemName: waitingCount == 0 ? "checkmark.circle.fill" : "arrow.up.circle")
                    .foregroundStyle(waitingCount == 0 ? .green : waitingTint)
                Text(waitingCount == 0 ? "Outbox · All sent" : "Outbox · \(waitingCount) waiting")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .background(.white.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the Watch outbox")
    }

    private var outboxPage: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Outbox")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 12)

            if store.watchOutboxItems.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.title2)
                    Text("No Watch clips yet")
                        .font(.footnote)
                }
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(store.watchOutboxItems) { item in
                    WatchOutboxRow(item: item)
                }
                .listStyle(.plain)
            }
        }
        .padding(.top, 4)
        .containerBackground(.black, for: .tabView)
    }

    private func performCaptureAction(_ action: @escaping @MainActor () async -> Void) {
        guard !captureActionInProgress else { return }
        captureActionInProgress = true
        Task {
            await action()
            captureActionInProgress = false
        }
    }
}

private struct WatchCaptureButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(!isEnabled || configuration.isPressed ? 0.65 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

private struct WatchOutboxRow: View {
    let item: WatchOutboxItem

    private var deliveryLabel: String { AfterwordFormatters.deliveryLabel(for: item.deliveryState) }

    private var deliveryTint: Color {
        switch item.deliveryState {
        case .savedOnWatch, .transferQueued: waitingTint
        case .delivered: .cyan
        case .confirmedByPhone, .reclaimed: .green
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(AfterwordFormatters.displayTitle(for: item.manifest))
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    time.fixedSize()
                    Spacer(minLength: 0)
                    duration.fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    time
                    duration
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)

            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: AfterwordFormatters.deliverySymbol(for: item.deliveryState))
                    .accessibilityHidden(true)
                if item.deliveryState == .delivered {
                    ViewThatFits(in: .horizontal) {
                        Text(deliveryLabel).fixedSize()
                        Text("Awaiting receipt").fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(deliveryLabel).fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(deliveryTint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(deliveryLabel)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var time: some View {
        Text(item.manifest.createdAt, format: .relative(presentation: .named, unitsStyle: .abbreviated))
    }

    private var duration: some View {
        Text(AfterwordFormatters.duration(milliseconds: item.manifest.durationMs))
            .monospacedDigit()
    }
}
#endif
