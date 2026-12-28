// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Turns decrypted items into plain Markdown files with YAML front matter.
///
/// A note goes in the folder of its first topic (nested topics become nested
/// folders); its other topics are listed in the front matter. Sub-notes go in
/// a folder named after their parent, next to the parent's file:
///
///     Investments/Merger Arb/Acme deal.md
///     Investments/Merger Arb/Acme deal/Q3 earnings.md
///
/// A note's attachments go in that same folder, next to its sub-notes, and
/// are listed in its front matter:
///
///     Investments/Merger Arb/Acme deal/term sheet.pdf
///
/// Used by `darko-recover export` and the app's Export Readable Copy.
public enum MarkdownExport {
    public struct File: Equatable, Sendable {
        /// Relative path using "/" separators.
        public let path: String
        public let contents: String
    }

    /// Where an attachment goes. The caller decrypts it there, in pieces.
    public struct AttachmentFile: Equatable, Sendable {
        /// Relative path using "/" separators.
        public let path: String
        public let noteID: UUID
        public let attachment: NoteAttachment
    }

    public struct Export: Equatable, Sendable {
        public let files: [File]
        public let attachments: [AttachmentFile]
    }

    public static func files(from items: [Item]) -> [File] {
        export(from: items).files
    }

    public static func export(from items: [Item]) -> Export {
        let topics = Dictionary(items.compactMap { item in item.topic.map { (item.id, $0) } }, uniquingKeysWith: { a, _ in a })
        let notes = Dictionary(items.compactMap { item in item.note.map { (item.id, $0) } }, uniquingKeysWith: { a, _ in a })
        let ordered = notes.sorted { ($0.value.createdMs, $0.key.uuidString) < ($1.value.createdMs, $1.key.uuidString) }

        // Every path used so far, case-insensitively: notes, sub-notes and
        // attachments share folders.
        var used = Set<String>()
        var files = [File]()
        var attachmentFiles = [AttachmentFile]()
        var noteFolder = [UUID: String]()

        func uniquePath(_ directory: String, _ base: String, extension ext: String = "md") -> String {
            let prefix = directory.isEmpty ? "" : directory + "/"
            let suffix = ext.isEmpty ? "" : "." + ext
            var candidate = prefix + base + suffix
            var counter = 2
            while used.contains(candidate.lowercased()) {
                candidate = prefix + "\(base) (\(counter))" + suffix
                counter += 1
            }
            used.insert(candidate.lowercased())
            return candidate
        }

        /// Places the note's attachments in its folder; returns their paths
        /// relative to the note's own file.
        func placeAttachments(_ id: UUID, _ note: NoteContent, folder: String) -> [String] {
            note.attachments.map { attachment in
                let (base, ext) = fileNameParts(attachment.name)
                let path = uniquePath(folder, base, extension: ext)
                attachmentFiles.append(AttachmentFile(path: path, noteID: id, attachment: attachment))
                let folderName = folder.split(separator: "/").last.map(String.init) ?? folder
                return folderName + "/" + String(path.dropFirst(folder.count + 1))
            }
        }

        func exportTopLevel(_ id: UUID, _ note: NoteContent) {
            let directory = note.topicIDs.first { topics[$0] != nil }.map { topicPath($0, topics: topics) } ?? ""
            let path = uniquePath(directory, sanitize(note.title.isEmpty ? "Untitled" : note.title))
            let folder = String(path.dropLast(3))
            noteFolder[id] = folder
            let attached = placeAttachments(id, note, folder: folder)
            files.append(File(path: path, contents: render(note, topics: topics, parentTitle: nil, attachments: attached)))
        }

        // Top-level notes first (including sub-notes whose parent is missing).
        var pending = [(UUID, NoteContent)]()
        for (id, note) in ordered {
            if let parent = note.parentID, notes[parent] != nil { pending.append((id, note)) } else { exportTopLevel(id, note) }
        }
        // Then sub-notes, level by level, each in a folder named after its
        // parent's file. Anything left (a parent loop) is exported at the
        // top level, so no note is ever left out.
        while !pending.isEmpty {
            var progressed = false
            var next = [(UUID, NoteContent)]()
            for (id, note) in pending {
                guard let parentID = note.parentID, let folder = noteFolder[parentID], let parent = notes[parentID] else {
                    next.append((id, note))
                    continue
                }
                let path = uniquePath(folder, sanitize(note.title.isEmpty ? "Untitled" : note.title))
                let ownFolder = String(path.dropLast(3))
                noteFolder[id] = ownFolder
                let attached = placeAttachments(id, note, folder: ownFolder)
                files.append(File(path: path, contents: render(note, topics: topics, parentTitle: parent.title, attachments: attached)))
                progressed = true
            }
            if !progressed {
                for (id, note) in next { exportTopLevel(id, note) }
                break
            }
            pending = next
        }
        return Export(files: files, attachments: attachmentFiles)
    }

    /// A safe file name ("photo.jpg"), for writing one attachment.
    public static func fileName(_ name: String) -> String {
        let (base, ext) = fileNameParts(name)
        return ext.isEmpty ? base : base + "." + ext
    }

    /// A safe file name split into base and extension ("photo", "jpg").
    /// Path separators, "..", leading dots and other characters some file
    /// systems refuse are replaced.
    static func fileNameParts(_ name: String) -> (base: String, extension: String) {
        var base = name
        var ext = ""
        if let dot = name.lastIndex(of: "."), dot > name.startIndex {
            let candidate = String(name[name.index(after: dot)...])
            if (1 ... 10).contains(candidate.count), candidate.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                ext = candidate.lowercased()
                base = String(name[..<dot])
            }
        }
        return (sanitize(base), ext)
    }

    static func render(_ note: NoteContent, topics: [UUID: TopicContent], parentTitle: String?, attachments: [String] = []) -> String {
        var lines = ["---"]
        lines.append("title: \(yamlString(note.title))")
        let topicNames = note.topicIDs.compactMap { topics[$0] != nil ? topicPath($0, topics: topics, separator: " › ") : nil }
        if !topicNames.isEmpty {
            lines.append("topics: [\(topicNames.map(yamlString).joined(separator: ", "))]")
        }
        if let parentTitle {
            lines.append("parent: \(yamlString(parentTitle))")
        }
        if !note.properties.isEmpty {
            lines.append("properties:")
            for property in note.properties {
                lines.append("  \(yamlString(property.name)): \(yamlValue(property.data))")
            }
        }
        if !attachments.isEmpty {
            lines.append("attachments: [\(attachments.map(yamlString).joined(separator: ", "))]")
        }
        if !note.tags.isEmpty {
            lines.append("tags: [\(note.tags.map(yamlString).joined(separator: ", "))]")
        }
        lines.append("pinned: \(note.pinned)")
        lines.append("created: \(isoDate(note.createdMs))")
        lines.append("modified: \(isoDate(note.modifiedMs))")
        lines.append("---")
        return lines.joined(separator: "\n") + "\n" + note.text + (note.text.hasSuffix("\n") ? "" : "\n")
    }

    private static func topicPath(_ id: UUID, topics: [UUID: TopicContent], separator: String = "/") -> String {
        var components = [String]()
        var current: UUID? = id
        var seen = Set<UUID>()
        while let topicID = current, let topic = topics[topicID], seen.insert(topicID).inserted {
            let name = topic.name.isEmpty ? "Untitled Topic" : topic.name
            components.insert(separator == "/" ? sanitize(name) : name, at: 0)
            current = topic.parentID
        }
        return components.joined(separator: separator)
    }

    /// Safe on macOS, Linux and Windows file systems.
    static func sanitize(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        var cleaned = String(name.unicodeScalars.map { forbidden.contains($0) ? "-" : Character($0) })
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
        if cleaned.isEmpty { cleaned = "Untitled" }
        if cleaned.count > 100 { cleaned = String(cleaned.prefix(100)).trimmingCharacters(in: .whitespaces) }
        return cleaned
    }

    private static func yamlValue(_ data: PropertyData) -> String {
        switch data {
        case .rating(let stars): "\(stars)"
        case .bool(let value): "\(value)"
        case .number(let value): value.range(of: "^-?[0-9]+(\\.[0-9]+)?$", options: .regularExpression) != nil ? value : yamlString(value)
        case .date(let value), .text(let value), .select(let value): yamlString(value)
        }
    }

    private static func yamlString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    private static func isoDate(_ ms: Int64) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
}
