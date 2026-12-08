#!/usr/bin/env swift
// Disposable focused Cocoa NSTextView sink for automated G1 cross-app / remote-viewer insertion tests.
// Writes its exact string contents to <output-path> on every edit (and starts empty).
// Usage: swift scripts/remote-text-sink.swift <output-path> [seconds=30]
import AppKit
import Foundation

let args = Array(CommandLine.arguments.dropFirst())
guard let outPath = args.first else {
    fputs("usage: swift scripts/remote-text-sink.swift <output-path> [seconds=30]\n", stderr)
    exit(2)
}
let seconds = args.dropFirst().first.flatMap(Double.init) ?? 30.0
let outURL = URL(fileURLWithPath: outPath)
try? Data().write(to: outURL, options: .atomic)

final class SinkDelegate: NSObject, NSApplicationDelegate, NSTextViewDelegate {
    let outURL: URL
    let seconds: Double
    var window: NSWindow!
    var textView: NSTextView!

    init(outURL: URL, seconds: Double) {
        self.outURL = outURL
        self.seconds = seconds
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // AppKit routes ⌘V to NSTextView.paste(_:) only when an Edit → Paste menu item exists.
        let mainMenu = NSMenu()
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        NSApp.mainMenu = mainMenu

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let w: CGFloat = 760
        let h: CGFloat = 320
        let rect = NSRect(
            x: screenFrame.midX - w / 2,
            y: screenFrame.midY - h / 2,
            width: w,
            height: h
        )
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Afterword G1 Matrix Sink"
        window.level = .floating

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]

        textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        textView.delegate = self
        scroll.documentView = textView

        window.contentView = scroll
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(textView)

        print("READY \(Int(rect.midX)) \(Int(rect.midY))")
        fflush(stdout)

        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            self.flush()
            NSApp.terminate(nil)
        }
    }

    func textDidChange(_ notification: Notification) {
        flush()
    }

    private func flush() {
        let text = textView.string
        try? Data(text.utf8).write(to: outURL, options: .atomic)
    }
}

let app = NSApplication.shared
let delegate = SinkDelegate(outURL: outURL, seconds: seconds)
app.delegate = delegate
app.run()
