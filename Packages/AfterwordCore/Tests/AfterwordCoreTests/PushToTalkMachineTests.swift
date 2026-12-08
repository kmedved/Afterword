import Foundation
import Testing
@testable import AfterwordCore

private typealias Machine = PushToTalkMachine
private typealias Effect = PushToTalkMachine.Effect
private typealias Phase = PushToTalkMachine.Phase

/// One input and the effects it must emit.
private struct Step: Sendable {
    var input: PushToTalkMachine.Input
    var effects: [Effect]

    static func down(_ t: TimeInterval, _ effects: Effect...) -> Step { Step(input: .hotkeyDown(at: t), effects: effects) }
    static func up(_ t: TimeInterval, _ effects: Effect...) -> Step { Step(input: .hotkeyUp(at: t), effects: effects) }
    static func key(_ t: TimeInterval, _ effects: Effect...) -> Step { Step(input: .otherKeyDown(at: t), effects: effects) }
    static func spaceDown(_ t: TimeInterval, _ effects: Effect..., isRepeat: Bool = false) -> Step {
        Step(input: .spaceDown(at: t, isRepeat: isRepeat), effects: effects)
    }
    static func spaceUp(_ t: TimeInterval, _ effects: Effect...) -> Step { Step(input: .spaceUp(at: t), effects: effects) }
    static func escape(_ t: TimeInterval, _ effects: Effect...) -> Step { Step(input: .escapeDown(at: t), effects: effects) }
    static func tick(_ t: TimeInterval, _ effects: Effect...) -> Step { Step(input: .tick(at: t), effects: effects) }
    static func reset(_ effects: Effect...) -> Step { Step(input: .reset, effects: effects) }
}

/// A scripted run: every step's effects, then the final phase, mute, and Space consumption.
private struct Scenario: Sendable, CustomTestStringConvertible {
    var name: String
    var configuration: PushToTalkMachine.Configuration = .init()
    var steps: [Step]
    var phase: Phase
    var isMuted = false
    var consumesSpace = false

    var testDescription: String { name }
}

private let holdOnly = PushToTalkMachine.Configuration(activation: .holdOnly)
private let toggleOnly = PushToTalkMachine.Configuration(activation: .toggleOnly)
private let noSpaceMute = PushToTalkMachine.Configuration(holdSpaceToMute: false)

private let scenarios: [Scenario] = [
    // MARK: Hold or Tap
    Scenario(name: "hold past the tap threshold finishes on release",
             steps: [.down(0, .startCapture), .up(1.0, .finishCapture)], phase: .idle),
    Scenario(name: "release exactly at the tap threshold finishes (not a tap)",
             steps: [.down(0, .startCapture), .up(0.30, .finishCapture)], phase: .idle),
    Scenario(name: "quick tap latches and keeps capturing",
             steps: [.down(0, .startCapture), .up(0.10)], phase: .latched, consumesSpace: true),
    Scenario(name: "latched dictation stops on the next press; its release does nothing",
             steps: [.down(0, .startCapture), .up(0.10), .down(2.0, .finishCapture), .up(2.1)], phase: .idle),
    Scenario(name: "latched stop leaves the machine waiting for that press's release",
             steps: [.down(0, .startCapture), .up(0.10), .down(2.0, .finishCapture)], phase: .awaitingRelease),
    Scenario(name: "a held release shorter than the minimum utterance cancels",
             configuration: .init(tapThreshold: 0.10, minimumUtterance: 0.50),
             steps: [.down(0, .startCapture), .up(0.30, .cancelCapture)], phase: .idle),
    Scenario(name: "a fresh dictation can start after one finishes",
             steps: [.down(0, .startCapture), .up(1, .finishCapture), .down(3, .startCapture), .up(4, .finishCapture)],
             phase: .idle),

    // MARK: Hold Only
    Scenario(name: "holdOnly: release finishes",
             configuration: holdOnly, steps: [.down(0, .startCapture), .up(1.0, .finishCapture)], phase: .idle),
    Scenario(name: "holdOnly: a capture under the minimum utterance is cancelled, never latched",
             configuration: holdOnly, steps: [.down(0, .startCapture), .up(0.10, .cancelCapture)], phase: .idle),
    Scenario(name: "holdOnly: release exactly at the minimum utterance finishes",
             configuration: holdOnly, steps: [.down(0, .startCapture), .up(0.20, .finishCapture)], phase: .idle),

    // MARK: Toggle Only
    Scenario(name: "toggleOnly: press starts latched; its release does nothing",
             configuration: toggleOnly, steps: [.down(0, .startCapture), .up(0.05)], phase: .latched, consumesSpace: true),
    Scenario(name: "toggleOnly: a long first press still latches",
             configuration: toggleOnly, steps: [.down(0, .startCapture), .up(2.0)], phase: .latched, consumesSpace: true),
    Scenario(name: "toggleOnly: the next press finishes on the press",
             configuration: toggleOnly,
             steps: [.down(0, .startCapture), .up(0.05), .down(1.0, .finishCapture), .up(1.1)], phase: .idle),
    Scenario(name: "toggleOnly: a quick double tap stops without a minimum length",
             configuration: toggleOnly,
             steps: [.down(0, .startCapture), .up(0.02), .down(0.05, .finishCapture)], phase: .awaitingRelease),
    Scenario(name: "toggleOnly: a key during the starting press is a chord",
             configuration: toggleOnly,
             steps: [.down(0, .startCapture), .key(0.10, .cancelCapture), .up(0.2)], phase: .idle),
    Scenario(name: "toggleOnly: keys after the starting press's release are ignored",
             configuration: toggleOnly,
             steps: [.down(0, .startCapture), .up(0.05), .key(0.10), .key(0.30)], phase: .latched, consumesSpace: true),

    // MARK: Chords
    Scenario(name: "another key within the chord window cancels and waits for release",
             steps: [.down(0, .startCapture), .key(0.20, .cancelCapture)], phase: .awaitingRelease),
    Scenario(name: "chord release returns to idle without effects",
             steps: [.down(0, .startCapture), .key(0.20, .cancelCapture), .up(0.40)], phase: .idle),
    Scenario(name: "a key exactly at the chord window is still a chord",
             steps: [.down(0, .startCapture), .key(0.60, .cancelCapture)], phase: .awaitingRelease),
    Scenario(name: "a key after the chord window is ignored",
             steps: [.down(0, .startCapture), .key(0.70), .up(1.5, .finishCapture)], phase: .idle),
    Scenario(name: "keys after a chord are ignored",
             steps: [.down(0, .startCapture), .key(0.10, .cancelCapture), .key(0.20), .key(0.30), .up(0.40)],
             phase: .idle),
    Scenario(name: "keys while latched are ignored",
             steps: [.down(0, .startCapture), .up(0.10), .key(0.20), .key(0.30)], phase: .latched, consumesSpace: true),
    Scenario(name: "keys while idle are ignored",
             steps: [.key(0.10), .key(0.20)], phase: .idle),
    Scenario(name: "keys during awaitingRelease are ignored",
             steps: [.down(0, .startCapture), .escape(0.1, .cancelCapture), .key(0.2)], phase: .awaitingRelease),

    // MARK: Escape
    Scenario(name: "Escape while holding cancels and waits for release",
             steps: [.down(0, .startCapture), .escape(0.5, .cancelCapture)], phase: .awaitingRelease),
    Scenario(name: "Escape while holding, then release: no finish",
             steps: [.down(0, .startCapture), .escape(0.5, .cancelCapture), .up(1.0)], phase: .idle),
    Scenario(name: "Escape while latched cancels to idle",
             steps: [.down(0, .startCapture), .up(0.1), .escape(1.0, .cancelCapture)], phase: .idle),
    Scenario(name: "Escape while idle does nothing",
             steps: [.escape(0.1)], phase: .idle),
    Scenario(name: "Escape during awaitingRelease does nothing",
             steps: [.down(0, .startCapture), .up(0.1), .down(1, .finishCapture), .escape(1.1)],
             phase: .awaitingRelease),

    // MARK: Physical hotkey tracking
    Scenario(name: "a second hotkeyDown without a release is ignored",
             steps: [.down(0, .startCapture), .down(0.1), .up(1.0, .finishCapture)], phase: .idle),
    Scenario(name: "a duplicate hotkeyDown while latched-by-toggle press is ignored",
             configuration: toggleOnly,
             steps: [.down(0, .startCapture), .down(0.5), .up(1.0)], phase: .latched, consumesSpace: true),
    Scenario(name: "hotkeyUp while idle does nothing",
             steps: [.up(0.5)], phase: .idle),
    Scenario(name: "a stray hotkeyUp while latched does nothing",
             steps: [.down(0, .startCapture), .up(0.1), .up(0.2)], phase: .latched, consumesSpace: true),

    // MARK: Reset
    Scenario(name: "reset while holding waits for the release, silently",
             steps: [.down(0, .startCapture), .reset(), .up(2.0)], phase: .idle),
    Scenario(name: "reset while holding leaves awaitingRelease",
             steps: [.down(0, .startCapture), .reset()], phase: .awaitingRelease),
    Scenario(name: "reset while latched goes idle",
             steps: [.down(0, .startCapture), .up(0.1), .reset()], phase: .idle),
    Scenario(name: "reset while toggle's starting press is down waits for its release",
             configuration: toggleOnly, steps: [.down(0, .startCapture), .reset()], phase: .awaitingRelease),
    Scenario(name: "reset while idle stays idle",
             steps: [.reset()], phase: .idle),
    Scenario(name: "reset while muted unmutes silently and keeps Space swallowed",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .tick(0.8, .mute), .reset()],
             phase: .awaitingRelease, consumesSpace: true),

    // MARK: Hold Space to Mute
    Scenario(name: "a quick Space tap while holding types a space",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .spaceUp(0.55, .typeSpace)],
             phase: .holding(since: 0), consumesSpace: true),
    Scenario(name: "Space is never a chord when Hold Space to Mute is on",
             steps: [.down(0, .startCapture), .spaceDown(0.1), .spaceUp(0.15, .typeSpace), .up(1.0, .finishCapture)],
             phase: .idle),
    Scenario(name: "holding Space mutes at the threshold tick and its release unmutes",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .tick(0.6), .tick(0.71, .mute), .spaceUp(1.5, .unmute),
                     .up(2.0, .finishCapture)],
             phase: .idle),
    Scenario(name: "a tick exactly at the threshold mutes",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .tick(0.7, .mute)],
             phase: .holding(since: 0), isMuted: true, consumesSpace: true),
    Scenario(name: "a hold first seen on release mutes and unmutes, never types",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .spaceUp(0.9, .mute, .unmute)],
             phase: .holding(since: 0), consumesSpace: true),
    Scenario(name: "Space key repeats are ignored",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .spaceDown(0.55, isRepeat: true),
                     .spaceDown(0.6, isRepeat: true), .tick(0.8, .mute), .spaceDown(0.85, isRepeat: true),
                     .spaceUp(1.0, .unmute)],
             phase: .holding(since: 0), consumesSpace: true),
    Scenario(name: "a duplicate Space press while pending keeps the first press time",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .spaceDown(0.6), .tick(0.71, .mute)],
             phase: .holding(since: 0), isMuted: true, consumesSpace: true),
    Scenario(name: "extra ticks after muting do nothing",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .tick(0.8, .mute), .tick(0.9), .tick(1.0)],
             phase: .holding(since: 0), isMuted: true, consumesSpace: true),
    Scenario(name: "mute then release the hotkey: finish without unmute, Space swallowed until its release",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .tick(0.8, .mute), .up(1.0, .finishCapture)],
             phase: .idle, consumesSpace: true),
    Scenario(name: "Space released after the capture ended does nothing",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .tick(0.8, .mute), .up(1.0, .finishCapture),
                     .spaceUp(1.2)],
             phase: .idle),
    Scenario(name: "a pending Space when the capture ends never types a space",
             steps: [.down(0, .startCapture), .spaceDown(0.9), .up(1.0, .finishCapture), .spaceUp(1.05)],
             phase: .idle),
    Scenario(name: "a pending Space when the capture ends stays swallowed",
             steps: [.down(0, .startCapture), .spaceDown(0.9), .up(1.0, .finishCapture)],
             phase: .idle, consumesSpace: true),
    Scenario(name: "no tick deadline once the capture ended with Space down",
             steps: [.down(0, .startCapture), .spaceDown(0.9), .up(1.0, .finishCapture), .tick(2.0)],
             phase: .idle, consumesSpace: true),
    Scenario(name: "Escape while muted cancels, unmutes silently, keeps Space swallowed",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .tick(0.8, .mute), .escape(0.9, .cancelCapture)],
             phase: .awaitingRelease, consumesSpace: true),
    Scenario(name: "a chord while Space is pending keeps Space swallowed",
             steps: [.down(0, .startCapture), .spaceDown(0.1), .key(0.2, .cancelCapture), .spaceUp(0.25)],
             phase: .awaitingRelease),
    Scenario(name: "a quick Space tap while latched types a space",
             steps: [.down(0, .startCapture), .up(0.1), .spaceDown(1.0), .spaceUp(1.05, .typeSpace)],
             phase: .latched, consumesSpace: true),
    Scenario(name: "a pending Space carries across the tap latch",
             steps: [.down(0, .startCapture), .spaceDown(0.05), .up(0.1), .tick(0.3, .mute), .spaceUp(0.5, .unmute)],
             phase: .latched, consumesSpace: true),
    Scenario(name: "toggle with Space mute: mute, unmute, then the next press finishes",
             configuration: toggleOnly,
             steps: [.down(0, .startCapture), .up(0.1), .spaceDown(1.0), .tick(1.3, .mute), .spaceUp(2.0, .unmute),
                     .down(3.0, .finishCapture), .up(3.1)],
             phase: .idle),
    Scenario(name: "toggle stop while muted resets the mute without an unmute",
             configuration: toggleOnly,
             steps: [.down(0, .startCapture), .up(0.1), .spaceDown(1.0), .tick(1.3, .mute), .down(2.0, .finishCapture)],
             phase: .awaitingRelease, consumesSpace: true),
    Scenario(name: "Space while idle does nothing and isn't swallowed",
             steps: [.spaceDown(0.1), .tick(0.5), .spaceUp(0.6)], phase: .idle),
    Scenario(name: "Space held from before the capture: repeats and release are swallowed, never typed",
             steps: [.spaceDown(-1.0), .down(0, .startCapture), .spaceDown(0.5, isRepeat: true), .spaceUp(1.0)],
             phase: .holding(since: 0), consumesSpace: true),
    Scenario(name: "a new capture while an old Space is still swallowed ignores its release",
             steps: [.down(0, .startCapture), .spaceDown(0.5), .up(1.0, .finishCapture), .down(2.0, .startCapture),
                     .spaceUp(2.1)],
             phase: .holding(since: 2.0), consumesSpace: true),

    // MARK: Hold Space to Mute off
    Scenario(name: "mute off: Space while holding is a chord",
             configuration: noSpaceMute,
             steps: [.down(0, .startCapture), .spaceDown(0.1, .cancelCapture), .spaceUp(0.2), .up(0.3)], phase: .idle),
    Scenario(name: "mute off: Space after the chord window is ignored and typed normally",
             configuration: noSpaceMute,
             steps: [.down(0, .startCapture), .spaceDown(0.8), .spaceUp(0.9), .tick(1.5)],
             phase: .holding(since: 0)),
    Scenario(name: "mute off: Space while latched is ignored",
             configuration: noSpaceMute,
             steps: [.down(0, .startCapture), .up(0.1), .spaceDown(0.2), .spaceUp(0.3)], phase: .latched),
    Scenario(name: "mute off: a Space repeat within the chord window is ignored",
             configuration: noSpaceMute,
             steps: [.down(0, .startCapture), .spaceDown(0.1, isRepeat: true)], phase: .holding(since: 0)),
]

@Suite("Push-to-Talk State Machine")
struct PushToTalkMachineTests {
    @Test("Scripted scenarios emit exactly the expected effects", arguments: scenarios)
    fileprivate func scenario(_ scenario: Scenario) {
        var machine = Machine(configuration: scenario.configuration)
        for (index, step) in scenario.steps.enumerated() {
            let effects = machine.handle(step.input)
            #expect(effects == step.effects, "step \(index): \(step.input)")
        }
        #expect(machine.phase == scenario.phase)
        #expect(machine.isMuted == scenario.isMuted)
        #expect(machine.consumesSpace == scenario.consumesSpace)
        #expect(machine.consumesEscape == machine.isCapturing)
    }

    @Test("isCapturing and consumesEscape follow the phase")
    func capturingFlags() {
        var machine = Machine()
        #expect(!machine.isCapturing && !machine.consumesEscape && !machine.isHotkeyDown)
        _ = machine.handle(.hotkeyDown(at: 0))
        #expect(machine.isCapturing && machine.consumesEscape && machine.isHotkeyDown)
        _ = machine.handle(.hotkeyUp(at: 0.1))
        #expect(machine.phase == .latched && machine.isCapturing && machine.consumesEscape && !machine.isHotkeyDown)
        _ = machine.handle(.hotkeyDown(at: 1))
        #expect(machine.phase == .awaitingRelease && !machine.isCapturing && !machine.consumesEscape)
        _ = machine.handle(.hotkeyUp(at: 1.1))
        #expect(machine.phase == .idle && !machine.isHotkeyDown)
    }

    @Test("nextTickDeadline is set only while a Space press is pending its mute threshold")
    func tickDeadline() throws {
        var machine = Machine()
        let threshold = machine.configuration.muteHoldThreshold
        #expect(machine.nextTickDeadline == nil)
        _ = machine.handle(.hotkeyDown(at: 10))
        #expect(machine.nextTickDeadline == nil)
        _ = machine.handle(.spaceDown(at: 10.5, isRepeat: false))
        #expect(machine.nextTickDeadline == 10.5 + threshold)
        _ = machine.handle(.spaceDown(at: 10.6, isRepeat: true))
        #expect(machine.nextTickDeadline == 10.5 + threshold)
        _ = machine.handle(.tick(at: 10.65))
        let deadline = try #require(machine.nextTickDeadline)
        // A tick at exactly the deadline mutes (no re-arm loop).
        #expect(machine.handle(.tick(at: deadline)) == [.mute])
        #expect(machine.nextTickDeadline == nil)
        #expect(machine.handle(.spaceUp(at: 11)) == [.unmute])
        #expect(machine.nextTickDeadline == nil)

        // A quick tap clears it too.
        _ = machine.handle(.spaceDown(at: 12, isRepeat: false))
        #expect(machine.nextTickDeadline == 12 + threshold)
        #expect(machine.handle(.spaceUp(at: 12.05)) == [.typeSpace])
        #expect(machine.nextTickDeadline == nil)

        // And the capture ending.
        _ = machine.handle(.spaceDown(at: 13, isRepeat: false))
        #expect(machine.handle(.hotkeyUp(at: 13.1)) == [.finishCapture])
        #expect(machine.nextTickDeadline == nil)
    }

    @Test("nextTickDeadline uses the configured mute threshold and stays nil with mute off")
    func tickDeadlineConfiguration() {
        var machine = Machine(configuration: .init(muteHoldThreshold: 0.5))
        _ = machine.handle(.hotkeyDown(at: 0))
        _ = machine.handle(.spaceDown(at: 1, isRepeat: false))
        #expect(machine.nextTickDeadline == 1.5)
        #expect(machine.handle(.tick(at: 1.4)).isEmpty)
        #expect(machine.handle(.tick(at: 1.5)) == [.mute])

        // Awkward float sums still mute at the reported deadline.
        for start in [0.1, 0.3, 0.7, 10.1, 12_345.67] {
            var awkward = Machine(configuration: .init(muteHoldThreshold: 0.2))
            _ = awkward.handle(.hotkeyDown(at: start - 1))
            _ = awkward.handle(.spaceDown(at: start, isRepeat: false))
            let deadline = awkward.nextTickDeadline ?? .nan
            #expect(awkward.handle(.tick(at: deadline)) == [.mute], "start \(start)")
        }

        var off = Machine(configuration: .init(holdSpaceToMute: false))
        _ = off.handle(.hotkeyDown(at: 0))
        _ = off.handle(.spaceDown(at: 1, isRepeat: false))
        #expect(off.nextTickDeadline == nil)
        #expect(!off.consumesSpace)
    }

    @Test("consumesSpace is asked before handling each Space event")
    func spaceConsumptionTimeline() {
        var machine = Machine()
        #expect(!machine.consumesSpace)  // idle press: typed normally
        _ = machine.handle(.hotkeyDown(at: 0))
        #expect(machine.consumesSpace)   // press while capturing: swallowed
        _ = machine.handle(.spaceDown(at: 0.5, isRepeat: false))
        #expect(machine.consumesSpace)   // its repeats: swallowed
        _ = machine.handle(.hotkeyUp(at: 1.0))
        #expect(machine.phase == .idle)
        #expect(machine.consumesSpace)   // its release after the capture ended: swallowed
        _ = machine.handle(.spaceUp(at: 1.2))
        #expect(!machine.consumesSpace)  // the next idle press: typed normally
    }

    @Test("Hold vs. tap follows a custom tap threshold")
    func customTapThreshold() {
        var machine = Machine(configuration: .init(tapThreshold: 0.5, minimumUtterance: 0.1))
        #expect(machine.handle(.hotkeyDown(at: 0)) == [.startCapture])
        #expect(machine.handle(.hotkeyUp(at: 0.45)).isEmpty)
        #expect(machine.phase == .latched)
        #expect(machine.handle(.hotkeyDown(at: 1)) == [.finishCapture])
        #expect(machine.handle(.hotkeyUp(at: 1.6)).isEmpty)
        #expect(machine.handle(.hotkeyDown(at: 2)) == [.startCapture])
        #expect(machine.handle(.hotkeyUp(at: 2.5)) == [.finishCapture])
    }

    @Test("Changing activation mid-hold applies to the release")
    func activationChangedMidHold() {
        var machine = Machine()
        _ = machine.handle(.hotkeyDown(at: 0))
        machine.configuration.activation = .toggleOnly
        #expect(machine.handle(.hotkeyUp(at: 2)).isEmpty)
        #expect(machine.phase == .latched)
        #expect(machine.handle(.hotkeyDown(at: 3)) == [.finishCapture])
    }

    @Test("Machine configuration comes from the preferences")
    func configurationFromPreferences() {
        var preferences = MacDictationPreferences()
        preferences.activation = .holdOnly
        preferences.holdSpaceToMute = false
        let configuration = preferences.machineConfiguration
        #expect(configuration.activation == .holdOnly)
        #expect(!configuration.holdSpaceToMute)
        #expect(configuration.tapThreshold == Machine.Configuration().tapThreshold)
    }
}
