// Helpers for the G1 cross-app insertion matrix. Needs no permissions itself.
//
//   swift scripts/dictation-matrix.swift trigger [hold-ms]   Ask a DEBUG Afterword running with
//                                                           AFTERWORD_DICTATION_FIXTURE=<wav> to press
//                                                           and hold its hotkey (real HID events).
//   swift scripts/dictation-matrix.swift clipboard-save <path>
//                                                           Save the user's full multi-type clipboard
//                                                           to a binary plist without altering it.
//   swift scripts/dictation-matrix.swift clipboard-restore <path>
//                                                           Restore a previously saved clipboard plist.
//   swift scripts/dictation-matrix.swift clipboard-set      Put a known clipboard with several types
//                                                           (plain text, RTF, a custom type) in place
//                                                           and print its changeCount.
//   swift scripts/dictation-matrix.swift clipboard-check [min-change-count]
//                                                           Verify every type and byte came back
//                                                           (and optionally that changeCount advanced).
//   swift scripts/dictation-matrix.swift idle-seconds       Print seconds since last HID input event.
//   swift scripts/dictation-matrix.swift command <name> [key=value …]
//                                                           Drive a DEBUG Afterword launched with
//                                                           AFTERWORD_DICTATION_DEBUG_HOOKS=1 (or a
//                                                           fixture): start, stop, cancel, status,
//                                                           cycle count=100 holdMs=40,
//                                                           set parakeetVariant=… engine=….
//   swift scripts/dictation-matrix.swift secure-input <seconds>
//                                                           Turn Secure Event Input on (like a password
//                                                           field) for a while, then off.
//   swift scripts/dictation-matrix.swift lock-hold <seconds> [lock path]
//                                                           Try to take the hotkey lock (fails while an
//                                                           Afterword owns it); if taken, hold it.
//
// Typical row: focus the target field, clipboard-set, trigger <fixture ms + 400>, wait ~2 s,
// read the field back (it must contain the fixture's text exactly once), clipboard-check.
import AppKit
import Carbon
import CoreGraphics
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

case "clipboard-save":
    guard let path = arguments.dropFirst().first else {
        print("FAIL: missing snapshot path")
        exit(2)
    }
    let pasteboard = NSPasteboard.general
    var savedItems: [[[String: Any]]] = []
    for item in pasteboard.pasteboardItems ?? [] {
        var entries: [[String: Any]] = []
        for type in item.types {
            if let data = item.data(forType: type) {
                entries.append(["type": type.rawValue, "data": data])
            }
        }
        if !entries.isEmpty { savedItems.append(entries) }
    }
    do {
        let data = try PropertyListSerialization.data(fromPropertyList: savedItems, format: .binary, options: 0)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        print("Saved \(savedItems.count) clipboard item(s) to \(path)")
    } catch {
        print("FAIL: \(error)")
        exit(1)
    }

case "clipboard-restore":
    guard let path = arguments.dropFirst().first else {
        print("FAIL: missing snapshot path")
        exit(2)
    }
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let savedItems = plist as? [[[String: Any]]] else {
            print("FAIL: malformed clipboard snapshot")
            exit(1)
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        var objects: [NSPasteboardItem] = []
        for entries in savedItems {
            let item = NSPasteboardItem()
            for entry in entries {
                if let rawType = entry["type"] as? String, let payload = entry["data"] as? Data {
                    item.setData(payload, forType: NSPasteboard.PasteboardType(rawType))
                }
            }
            objects.append(item)
        }
        if !objects.isEmpty {
            _ = pasteboard.writeObjects(objects)
        }
        print("Restored \(objects.count) clipboard item(s) from \(path)")
    } catch {
        print("FAIL: \(error)")
        exit(1)
    }

case "idle-seconds":
    let anyEvent = CGEventType(rawValue: ~0)!
    let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
    print(String(format: "%.2f", idle))

case "clipboard-set":
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    let item = NSPasteboardItem()
    item.setString(probeText, forType: .string)
    item.setData(probeRTF, forType: .rtf)
    item.setData(probeCustom, forType: customType)
    pasteboard.writeObjects([item])
    print("Clipboard set: changeCount=\(pasteboard.changeCount) types=\(item.types.map(\.rawValue).joined(separator: ", "))")

case "clipboard-check":
    let minChangeCount = arguments.dropFirst().first.flatMap(Int.init)
    let pasteboard = NSPasteboard.general
    guard let items = pasteboard.pasteboardItems, items.count == 1, let item = items.first else {
        print("FAIL: expected exactly one item, found \(pasteboard.pasteboardItems?.count ?? 0)")
        exit(1)
    }
    var failures: [String] = []
    if let minChangeCount, pasteboard.changeCount < minChangeCount {
        failures.append("changeCount \(pasteboard.changeCount) < expected \(minChangeCount)")
    }
    if item.string(forType: .string) != probeText { failures.append("plain text") }
    if item.data(forType: .rtf) != probeRTF { failures.append("RTF") }
    if item.data(forType: customType) != probeCustom { failures.append("custom type") }
    let leftovers = item.types.filter { $0.rawValue.hasPrefix("org.nspasteboard.") }
    if !leftovers.isEmpty { failures.append("marker types left behind: \(leftovers.map(\.rawValue))") }
    if failures.isEmpty {
        print("PASS: clipboard restored (changeCount=\(pasteboard.changeCount), types=\(item.types.map(\.rawValue).joined(separator: ", ")))")
    } else {
        print("FAIL: \(failures.joined(separator: "; ")) (changeCount=\(pasteboard.changeCount), types now: \(item.types.map(\.rawValue)))")
        exit(1)
    }

case "command":
    var info: [String: String] = ["command": arguments.dropFirst().first ?? "status"]
    for pair in arguments.dropFirst(2) {
        let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
        if parts.count == 2 { info[parts[0]] = parts[1] }
    }
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name("com.kmedved.afterword.debug.command"),
        object: nil,
        userInfo: info,
        deliverImmediately: true
    )
    print("Sent \(info)")

case "secure-input":
    let seconds = arguments.dropFirst().first.flatMap(Double.init) ?? 6
    _ = NSApplication.shared
    let on = EnableSecureEventInput()
    print("EnableSecureEventInput → \(on), system-wide now \(IsSecureEventInputEnabled())")
    Thread.sleep(forTimeInterval: seconds)
    let off = DisableSecureEventInput()
    print("DisableSecureEventInput → \(off), system-wide now \(IsSecureEventInputEnabled())")

case "lock-hold":
    let seconds = arguments.dropFirst().first.flatMap(Double.init) ?? 10
    let path = arguments.dropFirst(2).first
        ?? (NSHomeDirectory() + "/Library/Application Support/Afterword/Dictation/hotkey.lock")
    let descriptor = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
        print("open failed: \(String(cString: strerror(errno)))")
        exit(1)
    }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
        print("LOCKED BY ANOTHER PROCESS (\(String(cString: strerror(errno))))")
        exit(3)
    }
    print("Lock taken; holding \(seconds) s")
    Thread.sleep(forTimeInterval: seconds)
    print("Lock released")

default:
    print("usage: swift scripts/dictation-matrix.swift trigger [hold-ms] | clipboard-save <path> | clipboard-restore <path> | clipboard-set | clipboard-check [min-change-count] | idle-seconds | command <name> [k=v…] | secure-input <s> | lock-hold <s> [path]")
    exit(2)
}
