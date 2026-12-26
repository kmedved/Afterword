#if os(watchOS)
import AfterwordCore
import SwiftUI

private let waitingTint = Color(red: 1, green: 0.74, blue: 0.28)

struct WatchRootView: View {
    let store: AfterwordStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title2) private var buttonDiameter = 70.0
    @State private var captureActionInProgress = false

    private let recordTint = Color(red: 1, green: 0.30, blue: 0.34)

    private var isRecording: Bool { store.capture.isRecording }
    private var waitingCount: Int { store.watchOutboxItems.count { !$0.isConfirmed } }

    var body: some View {
        let selectedPage = Binding<WatchQuickCapturePage>(
            get: { store.watchSelectedPage },
            set: { store.watchSelectedPage = $0 }
        )
        TabView(selection: selectedPage) {
            recordPage.tag(WatchQuickCapturePage.record)
            outboxPage.tag(WatchQuickCapturePage.outbox)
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
                HStack(spacing: 5) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 8))
                        .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
                        .accessibilityHidden(true)
                    Text("Recording")
                }
                .font(.headline)
                .foregroundStyle(recordTint)
            } else {
                Text("Afterword")
                    .font(.headline)
            }

            recordButton

            if isRecording {
                RecordingClock(capture: store.capture) { elapsed in
                    Text(elapsed)
                        .font(.title2.monospacedDigit().weight(.semibold))
                        .contentTransition(.numericText())
                        .accessibilityLabel("Recording elapsed")
                        .accessibilityValue(elapsed)
                }
            } else {
                if store.capture.lastInterruptedRecordingID != nil {
                    HStack(spacing: 4) {
                        Button {
                            performCaptureAction { await store.startFollowUpAfterInterruption() }
                        } label: {
                            Label("Follow-up", systemImage: "arrow.turn.down.right")
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .font(.footnote.weight(.medium))
                        .buttonStyle(.bordered)
                        .tint(waitingTint)
                        .disabled(captureActionInProgress || store.capture.isTransitioning)

                        Button {
                            store.capture.dismissInterruptionBanner()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.footnote.weight(.semibold))
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Dismiss interrupted recording notice")
                    }
                }
                // Always reachable, even while the follow-up offer is showing.
                outboxShortcut
            }

            if let error = store.capture.lastError {
                Button {
                    store.capture.clearLastError()
                } label: {
                    HStack(alignment: .top, spacing: 4) {
                        Text(error)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                        Image(systemName: "xmark.circle.fill")
                            .accessibilityHidden(true)
                    }
                    .font(.caption2)
                    .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Dismisses the error")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
    }

    private var recordButton: some View {
        // Conservative ceiling so the button, timer, and outbox capsule fit on the smallest (42 mm) screens.
        let diameter = min(buttonDiameter, 76)
        return Button {
            if isRecording {
                // Pressed to record, but the Action Button or complication got there first.
                guard !store.watchRecordingJustStarted else { return }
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
                    RecordingLevel(capture: store.capture) { level in
                        let level = CGFloat(level)
                        Circle()
                            .strokeBorder(recordTint.opacity(0.34 + level * 0.56), lineWidth: 1 + level * 3)
                            .padding(3 - level * 3)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: level)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(WatchCaptureButtonStyle())
        .accessibilityLabel(isRecording ? "Stop recording" : "Record")
        .disabled(captureActionInProgress || store.capture.isTransitioning)
    }

    private var outboxShortcut: some View {
        let hasItems = !store.watchOutboxItems.isEmpty
        let allSent = hasItems && waitingCount == 0
        let symbol = waitingCount > 0 ? "arrow.up.circle" : (allSent ? "checkmark.circle.fill" : "tray")
        let tint: Color = waitingCount > 0 ? waitingTint : (allSent ? .green : .secondary)
        let label = waitingCount > 0 ? "\(waitingCount) waiting" : (allSent ? "All sent" : "Outbox")
        return Button {
            store.watchSelectedPage = .outbox
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                Text(label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .background(.white.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the Watch outbox")
    }

    private var outboxPage: some View {
        VStack(alignment: .leading, spacing: 4) {
            if isRecording {
                // An accidental swipe must never hide that a recording is running.
                Button {
                    store.watchSelectedPage = .record
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "circle.fill")
                            .font(.caption2)
                        RecordingClock(capture: store.capture) { elapsed in
                            Text("Recording · \(elapsed)")
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .background(recordTint, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
                .accessibilityHint("Returns to the recording screen")
            }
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
                Text(deliveryLabel).fixedSize(horizontal: false, vertical: true)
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
