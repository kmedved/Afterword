import AVFAudio
import SwiftUI
import UIKit

// Built only by duo-dictation-bench.py under a separate application identifier: a text field for the keyboard and
// buttons that play the spoken fixtures through the phone's speaker.
@main
struct DuoFixtureApp: App {
    var body: some Scene {
        WindowGroup { KeyboardFixtureView() }
    }
}

private struct KeyboardFixtureView: View {
    @State private var input = ""
    @State private var playback = "Ready"
    @State private var player: AVAudioPlayer?
    @State private var playbackCount = 0
    @State private var backgrounds = 0

    var body: some View {
        VStack(spacing: 16) {
            // Keep fixture controls clear of transient iOS notification banners at the top edge.
            Spacer().frame(height: 84)
            TextField("Fixture input", text: $input)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("fixture-input")
            HStack {
                Button("Play short") { Task { await playFixture("quick-message") } }
                    .accessibilityIdentifier("play-quick-message")
                Button("Play long") { Task { await playFixture("keyboard-long") } }
                    .accessibilityIdentifier("play-keyboard-long")
                if Bundle.main.url(forResource: "silence", withExtension: "wav", subdirectory: "Fixtures") != nil {
                    Button("Play silence") { Task { await playFixture("silence") } }
                        .accessibilityIdentifier("play-silence")
                }
                if Bundle.main.url(forResource: "fast-local-correction", withExtension: "wav", subdirectory: "Fixtures") != nil {
                    Button("Play fast local") { Task { await playFixture("fast-local-correction") } }
                        .accessibilityIdentifier("play-fast-local-correction")
                }
            }
            .disabled(player != nil)
            Button("Clear fixture field") { input = "" }
                .accessibilityIdentifier("fixture-clear")
            Text(playback).accessibilityIdentifier("fixture-playback")
            Text("Background transitions \(backgrounds)").accessibilityIdentifier("fixture-backgrounds")
            Spacer()
        }
        .padding()
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            backgrounds += 1
        }
        .task {
            UIApplication.shared.isIdleTimerDisabled = true
            defer { UIApplication.shared.isIdleTimerDisabled = false }
            let parked = ProcessInfo.processInfo.environment["AFTERWORD_FIXTURE_KEEP_AWAKE"] == "1"
            try? await Task.sleep(for: .seconds(parked ? 900 : 205))
        }
    }

    @MainActor
    private func playFixture(_ id: String) async {
        playbackCount += 1
        let play = "\(id) #\(playbackCount)"
        let session = AVAudioSession.sharedInstance()
        defer {
            player = nil
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        do {
            try session.setCategory(.playback, options: .mixWithOthers)
            try session.setActive(true)
            let audio = Bundle.main.bundleURL.appendingPathComponent("Fixtures/\(id).wav")
            let clip = try AVAudioPlayer(contentsOf: audio)
            guard clip.play() else {
                playback = "Playback failed to start"
                return
            }
            player = clip
            let route = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ", ")
            playback = "Playing \(play) via \(route)"
            try await Task.sleep(for: .seconds(clip.duration + 0.25))
            playback = "Finished \(play) via \(route), volume \(session.outputVolume)"
        } catch {
            playback = "Playback failed: \(error.localizedDescription)"
        }
    }
}
