// SPDX-License-Identifier: GPL-3.0-or-later
//
// darko-recover: open a Darko Notes backup on a Mac with the 24-word Recovery
// Key, without the app. Makes no network requests.

import Foundation
import VaultCore

let usage = """
    darko-recover — open a Darko Notes backup with your 24-word Recovery Key.

    Usage:
      darko-recover verify <backup>                          Check that every file is intact and decrypts.
      darko-recover list <backup>                            Show the backup's generations.
      darko-recover export <backup> <new-folder> [--generation N]
                                                             Write the notes as plain Markdown files.

    <backup> is a backup folder (it contains darko-backup.json) or a .darkoarchive file.
    The Recovery Key is read from the terminal without echo, or from standard input
    when it isn't a terminal.

    Exported files are NOT encrypted. Keep them somewhere safe and delete them when done.
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("error: " + message + "\n").utf8))
    exit(1)
}

/// Terminal settings saved while echo is off, restored on exit or Ctrl-C.
nonisolated(unsafe) var savedTerminal = termios()
nonisolated(unsafe) var terminalModified = false

func restoreTerminal() {
    if terminalModified {
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &savedTerminal)
        terminalModified = false
    }
}

/// Counts words the same way the parser does: numbering like "1." and
/// punctuation don't count.
func wordCount(_ text: String) -> Int {
    text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" })
        .map { $0.trimmingCharacters(in: CharacterSet.letters.inverted) }
        .filter { !$0.isEmpty }
        .count
}

func readRecoveryPhrase() -> RecoveryPhrase {
    let interactive = isatty(STDIN_FILENO) == 1
    if interactive {
        FileHandle.standardError.write(Data("Recovery Key (24 words, input hidden): ".utf8))
        tcgetattr(STDIN_FILENO, &savedTerminal)
        var silent = savedTerminal
        silent.c_lflag &= ~tcflag_t(ECHO)
        terminalModified = true
        signal(SIGINT) { _ in
            restoreTerminal()
            _exit(130)
        }
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &silent)
    }
    var lines = [String]()
    while let line = readLine(strippingNewline: true) {
        lines.append(line)
        if interactive && wordCount(lines.joined(separator: " ")) >= RecoveryPhrase.wordCount { break }
    }
    if interactive {
        restoreTerminal()
        signal(SIGINT, SIG_DFL)
        FileHandle.standardError.write(Data("\n".utf8))
    }
    do {
        return try RecoveryPhrase(parsing: lines.joined(separator: " "))
    } catch {
        fail(error.description)
    }
}

func dateString(_ ms: UInt64?) -> String {
    guard let ms else { return "unknown date" }
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
}

func openBackup(_ path: String) -> (BackupReader, UnlockedBackup) {
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    let reader: BackupReader
    do { reader = try BackupReader(url: url) } catch { fail(error.description) }
    FileHandle.standardError.write(Data("Backup for vault \(reader.header.vaultID), Recovery Key ID \(reader.header.formattedRecoveryKeyID)\n".utf8))
    let phrase = readRecoveryPhrase()
    do { return (reader, try reader.unlock(phrase)) } catch { fail(error.description) }
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    print(usage)
    exit(2)
}
arguments.removeFirst()

switch command {
case "verify":
    guard arguments.count == 1 else { fail("usage: darko-recover verify <backup>") }
    let (_, backup) = openBackup(arguments[0])
    let report = backup.verify()
    guard !report.generations.isEmpty else { fail("the backup has no generations") }
    for generation in report.generations {
        let status = generation.isHealthy ? "OK" : "PROBLEMS"
        print("Generation \(generation.generation) (\(dateString(generation.createdMs))): \(status), \(generation.itemCount) items, \(generation.revisionCount) revisions")
        for problem in generation.problems { print("  - \(problem)") }
    }
    if report.allHealthy {
        print("Every generation is intact.")
    } else if report.latestIsHealthy {
        print("The newest generation is intact; older generations have problems.")
    } else {
        print("The newest generation has problems. Older generations may still be usable with --generation.")
        exit(1)
    }

case "list":
    guard arguments.count == 1 else { fail("usage: darko-recover list <backup>") }
    let (_, backup) = openBackup(arguments[0])
    for generation in backup.verify().generations {
        print("\(generation.generation)\t\(dateString(generation.createdMs))\t\(generation.itemCount) items")
    }

case "export":
    var generation: UInt64?
    if let flag = arguments.firstIndex(of: "--generation") {
        guard flag + 1 < arguments.count, let value = UInt64(arguments[flag + 1]) else { fail("--generation needs a number") }
        generation = value
        arguments.removeSubrange(flag ... flag + 1)
    }
    guard arguments.count == 2 else { fail("usage: darko-recover export <backup> <new-folder> [--generation N]") }
    let output = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath)
    if FileManager.default.fileExists(atPath: output.path) {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? ["?"]
        guard contents.isEmpty else { fail("\(output.path) already exists and isn't empty; choose a new folder") }
    }
    let (_, backup) = openBackup(arguments[0])
    let items: [Item]
    let contents: BackupContents
    do {
        contents = try backup.contents(generation: generation)
        items = try contents.currentItems()
    } catch {
        fail(error.description)
    }
    let export = MarkdownExport.export(from: items)
    let files = export.files
    umask(0o077)
    do {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        for file in files {
            let url = output.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data(file.contents.utf8).write(to: url, options: [.withoutOverwriting])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        // Attachments, decrypted in pieces straight into their files.
        for file in export.attachments {
            let url = output.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let handle = try BlobFiles.createExclusively(at: url, permissions: 0o600)
            do {
                defer { try? handle.close() }
                try contents.decryptAttachment(id: file.attachment.id, key: file.attachment.key) { try handle.write(contentsOf: $0) }
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
    } catch {
        fail("could not write files: \(error.localizedDescription)")
    }
    let attached = export.attachments.isEmpty ? "" : " and \(export.attachments.count) attachments"
    print("Exported \(files.count) notes\(attached) from generation \(contents.generation) (\(dateString(contents.createdMs))) to \(output.path)")
    print("These files are not encrypted.")

case "-h", "--help", "help":
    print(usage)

default:
    print(usage)
    exit(2)
}
