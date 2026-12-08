// Helpers for the G1 cross-app insertion matrix. Needs no permissions itself.
//
//   swift scripts/dictation-matrix.swift trigger [hold-ms]   Ask a DEBUG Afterword running with
//                                                           AFTERWORD_DICTATION_FIXTURE=<wav> to press
//                                                           and hold its hotkey (real HID events).
//   swift scripts/dictation-matrix.swift clipboard-set      Put a known clipboard with several types
//                                                           (plain text, RTF, a custom type) in place.
//   swift scripts/dictation-matrix.swift clipboard-check    Verify every type and byte came back.
//
// Typical row: focus the target field, clipboard-set, trigger <fixture ms + 400>, wait ~2 s,
// read the field back (it must contain the fixture's text exactly once), clipboard-check.
import AppKit
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? ""

let customType = NSPasteboard.PasteboardType("com.kmedved.afterword.matrix-probe")
let probeText = "Afterword clipboard probe \u{2014} keep me"
let probeRTF = Data(#"{\rtf1\ansi\deff0 {\fonttbl {\f0 Helvetica;}} \f0\b Afterword \b0 clipboard probe}"#.utf8)
let probeCustom = Data([0x41, 0x66, 0x74, 0x00, 0xFF, 0x10])

switch command {
case "trigger":
    let holdMs = arguments.dropFirst().first.flatMap(Int.init) ?? 3_000
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name("com.kmedved.afterword.debug.dictate"),
        object: nil,
        userInfo: ["holdMs": String(holdMs)],
        deliverImmediately: true
    )
    print("Triggered a \(holdMs) ms hotkey hold")

case "clipboard-set":
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    let item = NSPasteboardItem()
    item.setString(probeText, forType: .string)
    item.setData(probeRTF, forType: .rtf)
    item.setData(probeCustom, forType: customType)
    pasteboard.writeObjects([item])
    print("Clipboard set: \(item.types.map(\.rawValue).joined(separator: ", "))")

case "clipboard-check":
    let pasteboard = NSPasteboard.general
    guard let items = pasteboard.pasteboardItems, items.count == 1, let item = items.first else {
        print("FAIL: expected exactly one item, found \(pasteboard.pasteboardItems?.count ?? 0)")
        exit(1)
    }
    var failures: [String] = []
    if item.string(forType: .string) != probeText { failures.append("plain text") }
    if item.data(forType: .rtf) != probeRTF { failures.append("RTF") }
    if item.data(forType: customType) != probeCustom { failures.append("custom type") }
    let leftovers = item.types.filter { $0.rawValue.hasPrefix("org.nspasteboard.") }
    if !leftovers.isEmpty { failures.append("marker types left behind: \(leftovers.map(\.rawValue))") }
    if failures.isEmpty {
        print("PASS: clipboard restored (\(item.types.map(\.rawValue).joined(separator: ", ")))")
    } else {
        print("FAIL: \(failures.joined(separator: "; ")) (types now: \(item.types.map(\.rawValue)))")
        exit(1)
    }

default:
    print("usage: swift scripts/dictation-matrix.swift trigger [hold-ms] | clipboard-set | clipboard-check")
    exit(2)
}
