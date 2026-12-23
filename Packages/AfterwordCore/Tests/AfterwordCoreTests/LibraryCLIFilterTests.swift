import Foundation
import Testing
@testable import AfterwordCore

@Suite("CLI: --source, --tag, --testing filters and origin/tags/testing in JSON")
struct LibraryCLIFilterTests {
    struct Item: Decodable {
        let id: UUID
        let origin: RecordingOrigin?
        let tags: [String]
        let testing: Bool
    }

    static func writeLibrary() throws -> (URL, [String: UUID]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-filters-\(UUID().uuidString)")
        let layout = RecordingStoreLayout(rootURL: root)
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        var ids: [String: UUID] = [:]
        func add(_ name: String, origin: RecordingOrigin?, tags: [String]? = nil, testing: Bool? = nil, transcript: String? = nil) throws {
            let id = UUID()
            ids[name] = id
            let manifest = RecordingManifest(
                id: id, createdAt: now.addingTimeInterval(Double(ids.count) * 60), sourceDevice: .appleWatch,
                audioFilename: "audio.m4a", durationMs: 1_000, audioByteCount: 1, audioSHA256: String(repeating: "c", count: 64),
                title: name, origin: origin, tags: tags, tagsModifiedAt: tags == nil ? nil : now, testing: testing
            )
            try FileManager.default.createDirectory(at: layout.recordingDirectoryURL(for: id), withIntermediateDirectories: true)
            try AfterwordJSONCoding.makeEncoder().encode(manifest).write(to: layout.manifestURL(for: id))
            if let transcript {
                try FileManager.default.createDirectory(at: layout.transcriptsDirectoryURL(for: id), withIntermediateDirectories: true)
                let tx = Transcript(recordingId: id, engine: "parakeet", localeIdentifier: "en", completedAt: now,
                                    segments: [TranscriptSegment(startMs: 0, endMs: 500, text: transcript)])
                try AfterwordJSONCoding.makeEncoder().encode(tx).write(to: layout.transcriptURL(for: id, engineKey: "parakeet"))
            }
        }
        try add("native", origin: nil, tags: ["ideas"], transcript: "budget numbers")
        try add("jpr", origin: RecordingOrigin(app: .justPressRecord, importBatchID: "b", captureDevice: .appleWatch, alsoIn: [.macWhisper]),
                tags: ["meetings", "work"], testing: true, transcript: "budget review")
        try add("memo", origin: RecordingOrigin(app: .voiceMemos, via: .macWhisper, importBatchID: "b"), tags: ["meetings"])
        return (root, ids)
    }

    static func ids(_ output: AfterwordCLI.Output) throws -> Set<UUID> {
        Set(try AfterwordJSONCoding.makeDecoder().decode([Item].self, from: Data(output.stdout.utf8)).map(\.id))
    }

    @Test("list filters by source, tag and testing; JSON carries origin, tags and testing")
    func listFilters() async throws {
        let (root, ids) = try Self.writeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        func run(_ extra: [String]) async throws -> Set<UUID> {
            let output = await AfterwordCLI.run(arguments: ["list", "--root", root.path, "--json"] + extra)
            #expect(output.exitCode == 0)
            return try Self.ids(output)
        }
        #expect(try await run(["--source", "jpr"]) == [ids["jpr"]!])
        #expect(try await run(["--source", "macwhisper"]) == [ids["jpr"]!, ids["memo"]!])
        #expect(try await run(["--source", "afterword"]) == [ids["native"]!])
        #expect(try await run(["--source", "voicememos", "--source", "jpr"]) == [ids["jpr"]!, ids["memo"]!])
        #expect(try await run(["--tag", "#Meetings"]) == [ids["jpr"]!, ids["memo"]!])
        #expect(try await run(["--tag", "meetings", "--tag", "work"]) == [ids["jpr"]!])
        #expect(try await run(["--testing"]) == [ids["jpr"]!])
        // The memo's device isn't known, whatever its `sourceDevice` says for older builds.
        #expect(try await run(["--device", "watch"]) == [ids["native"]!, ids["jpr"]!])
        let memo = await AfterwordCLI.run(arguments: ["list", "--root", root.path, "--source", "voicememos"])
        #expect(memo.stdout.contains("  Unknown  "))

        let output = await AfterwordCLI.run(arguments: ["list", "--root", root.path, "--json", "--source", "jpr"])
        let item = try #require(try AfterwordJSONCoding.makeDecoder().decode([Item].self, from: Data(output.stdout.utf8)).first)
        #expect(item.origin?.app == .justPressRecord && item.tags == ["meetings", "work"] && item.testing)

        let bad = await AfterwordCLI.run(arguments: ["list", "--root", root.path, "--source", "nope"])
        #expect(bad.exitCode != 0)
    }

    @Test("search combines free text with --source/--tag filters")
    func searchFilters() async throws {
        let (root, ids) = try Self.writeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let all = await AfterwordCLI.run(arguments: ["search", "budget", "--root", root.path, "--json"])
        #expect(try Self.ids(all) == [ids["native"]!, ids["jpr"]!])
        let jprOnly = await AfterwordCLI.run(arguments: ["search", "budget", "--source", "jpr", "--root", root.path, "--json"])
        #expect(try Self.ids(jprOnly) == [ids["jpr"]!])
        let marked = await AfterwordCLI.run(arguments: ["search", "budget", "--testing", "--root", root.path, "--json"])
        let match = try #require(try AfterwordJSONCoding.makeDecoder().decode([Item].self, from: Data(marked.stdout.utf8)).first)
        #expect(match.id == ids["jpr"] && match.origin?.app == .justPressRecord && match.tags == ["meetings", "work"] && match.testing)
        let tagged = await AfterwordCLI.run(arguments: ["search", "budget", "--tag", "ideas", "--root", root.path, "--json"])
        #expect(try Self.ids(tagged) == [ids["native"]!])
    }
}
