// Posts a synthetic push-to-talk press for automated cross-app checks (G1 insertion matrix):
// Right Option down, hold, Right Option up — the same flagsChanged events the keyboard sends.
// Pair it with a signed Debug Afterword launched with AFTERWORD_DICTATION_FIXTURE=<wav> so the
// "microphone" plays a fixture. The process running this needs Accessibility to post events.
//
//   swift scripts/dictation-hotkey.swift [hold-seconds] [rightOption|rightCommand|rightControl]
import CoreGraphics
import Foundation

let arguments = CommandLine.arguments.dropFirst()
let holdSeconds = arguments.first.flatMap(Double.init) ?? 3
let key = arguments.dropFirst().first ?? "rightOption"

let (keyCode, deviceFlag, flag): (CGKeyCode, UInt64, CGEventFlags) = switch key {
case "rightCommand": (54, 0x10, .maskCommand)
case "rightControl": (62, 0x2000, .maskControl)
default: (61, 0x40, .maskAlternate)
}

guard let source = CGEventSource(stateID: .hidSystemState) else {
    FileHandle.standardError.write(Data("Could not create an event source\n".utf8))
    exit(1)
}

func post(down: Bool) {
    guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { return }
    event.type = .flagsChanged
    event.flags = down ? CGEventFlags(rawValue: flag.rawValue | deviceFlag) : []
    event.post(tap: .cghidEventTap)
}

post(down: true)
Thread.sleep(forTimeInterval: holdSeconds)
post(down: false)
print("Posted \(key) hold for \(holdSeconds) s")
