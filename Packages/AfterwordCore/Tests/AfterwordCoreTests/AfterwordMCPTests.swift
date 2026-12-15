@testable import AfterwordCore
import Foundation
import Testing

/// `afterword mcp`: protocol framing, the three read-only tools, and the hard exclusions (Trash, tombstones,
/// dictation history, Training Capture files, audio, paths) against a synthetic library.
@Suite("Afterword MCP server")
struct AfterwordMCPTests {
    static let now = Date(timeIntervalSince1970: 1_796_220_000)
    static let utc = TimeZone(identifier: "UTC")!

    static let walkID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    static let syncID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    static let trashedID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    static let tombstoneID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
    static let pendingID = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
    static let dictationEntryID = UUID(uuidString: "66666666-6666-6666-6666-666666666666")!

    struct Library {
        let root: URL
        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Fixture

    /// Two live transcribed recordings, one live without a transcript, one in Trash, one tombstone whose transcript
    /// file was left behind, plus dictation history and Training Capture files carrying marker words.
    static func makeLibrary() async throws -> Library {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AfterwordMCPTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = FileRecordingRepository(rootURL: root)
        let audio = root.appendingPathComponent("fixture.aac")
        let bytes = Data(repeating: 0xAB, count: 64)
        try bytes.write(to: audio)
        let sha = AudioDigest.sha256Hex(data: bytes)

        func manifest(_ id: UUID, ageSeconds: TimeInterval, device: SourceDevice, title: String?, trashed: Bool = false) -> RecordingManifest {
            RecordingManifest(
                id: id,
                createdAt: now.addingTimeInterval(-ageSeconds),
                sourceDevice: device,
                audioFilename: "audio.aac",
                durationMs: 45_000,
                audioByteCount: 64,
                audioSHA256: sha,
                localeIdentifier: "en_US",
                title: title,
                trashedAt: trashed ? now.addingTimeInterval(-60) : nil
            )
        }

        _ = try await repo.saveRecording(manifest: manifest(walkID, ageSeconds: 10 * 86_400, device: .appleWatch, title: "Morning Walk"), audioSourceURL: audio)
        try await repo.saveTranscript(Transcript(
            recordingId: walkID,
            engine: ParakeetModelCatalog.engineID,
            model: ParakeetModelCatalog.fluidSpeechProID,
            localeIdentifier: "en_US",
            completedAt: now.addingTimeInterval(-9 * 86_400),
            segments: [
                TranscriptSegment(startMs: 1_000, endMs: 4_500, text: "Remember to buy coffee beans.", speaker: "Speaker 1"),
                TranscriptSegment(startMs: 5_000, endMs: 9_000, text: "And call the plumber about the sink.", speaker: "Speaker 2")
            ],
            speakerNames: ["Speaker 1": "Alex"]
        ))
        try await repo.saveTranscript(Transcript(
            recordingId: walkID,
            engine: "apple-speech",
            localeIdentifier: "en_US",
            completedAt: now.addingTimeInterval(-9.5 * 86_400),
            segments: [TranscriptSegment(startMs: 1_000, endMs: 4_500, text: "Remember to by coffee beans.")]
        ))

        _ = try await repo.saveRecording(manifest: manifest(syncID, ageSeconds: 3_600, device: .iPhone, title: "Architecture Sync"), audioSourceURL: audio)
        try await repo.saveTranscript(Transcript(
            recordingId: syncID,
            engine: "apple-speech",
            localeIdentifier: "en_US",
            completedAt: now.addingTimeInterval(-1_800),
            segments: [TranscriptSegment(startMs: 0, endMs: 3_000, text: "Ship Fluid Speech Pro next.")]
        ))

        _ = try await repo.saveRecording(manifest: manifest(pendingID, ageSeconds: 7_200, device: .mac, title: nil), audioSourceURL: audio)

        // In Trash, with a transcript.
        _ = try await repo.saveRecording(manifest: manifest(trashedID, ageSeconds: 600, device: .mac, title: "Secret Trash Plan"), audioSourceURL: audio)
        try await repo.saveTranscript(Transcript(
            recordingId: trashedID,
            engine: "apple-speech",
            localeIdentifier: "en_US",
            completedAt: now.addingTimeInterval(-500),
            segments: [TranscriptSegment(startMs: 0, endMs: 2_000, text: "TRASHMARKER the launch codes")]
        ))
        try await repo.trashRecording(id: trashedID, at: now.addingTimeInterval(-60))

        // Tombstoned by a synced manifest, with its transcript file still on disk.
        _ = try await repo.saveRecording(manifest: manifest(tombstoneID, ageSeconds: 300, device: .iPhone, title: "Deleted Diary"), audioSourceURL: audio)
        try await repo.saveTranscript(Transcript(
            recordingId: tombstoneID,
            engine: "apple-speech",
            localeIdentifier: "en_US",
            completedAt: now.addingTimeInterval(-200),
            segments: [TranscriptSegment(startMs: 0, endMs: 2_000, text: "TOMBMARKER private words")]
        ))
        let live = manifest(tombstoneID, ageSeconds: 300, device: .iPhone, title: "Deleted Diary")
        let tombstone = RecordingManifest(
            id: live.id, createdAt: live.createdAt, sourceDevice: live.sourceDevice, audioFilename: live.audioFilename,
            durationMs: live.durationMs, audioByteCount: live.audioByteCount, audioSHA256: live.audioSHA256,
            localeIdentifier: live.localeIdentifier, title: live.title, trashedAt: now.addingTimeInterval(-100),
            deletedAt: now.addingTimeInterval(-100)
        )
        try await repo.saveManifestOnly(tombstone)
        try FileManager.default.removeItem(at: audio)

        // Dictation history and Training Capture files sit beside the library and must never be reachable.
        var history = DictationHistory()
        history.add(
            DictationHistoryEntry(
                id: dictationEntryID, createdAt: now, text: "DICTATIONMARKER my bank password", rawText: "DICTATIONMARKER",
                engineID: ParakeetModelCatalog.engineID, model: nil, style: .clean, appBundleID: "com.apple.TextEdit",
                appName: "TextEdit", audioDurationMs: 1_000, insertion: .paste, timings: DictationStageTimings()
            ),
            now: now,
            retention: 86_400 * 30
        )
        try history.save(to: root.appendingPathComponent("Dictation/History.json"))
        let training = root.appendingPathComponent("Training", isDirectory: true)
        try FileManager.default.createDirectory(at: training, withIntermediateDirectories: true)
        try Data("{\"text\":\"TRAININGMARKER typed secret\"}\n".utf8).write(to: training.appendingPathComponent("typing.jsonl"))
        try Data("{\"text\":\"TRAININGMARKER keystrokes\"}\n".utf8).write(to: training.appendingPathComponent("keystrokes.jsonl"))
        try Data("{\"text\":\"TRAININGMARKER spoken\"}\n".utf8).write(to: training.appendingPathComponent("dictations.jsonl"))
        return Library(root: root)
    }

    static func makeServer(_ library: Library) -> AfterwordMCPServer {
        AfterwordMCPServer(rootURL: library.root, now: { now }, timeZone: utc)
    }

    // MARK: - Helpers

    /// Sends one line and parses the one-line reply.
    static func send(_ server: AfterwordMCPServer, _ line: String) async throws -> MCPJSONValue {
        let reply = try #require(await server.handle(line: line))
        #expect(!reply.contains("\n"), "replies must be a single line for stdio framing")
        return try MCPJSONValue.parse(reply)
    }

    static func request(id: MCPJSONValue = 1, method: String, params: MCPJSONValue? = nil) throws -> String {
        var fields: [String: MCPJSONValue] = ["jsonrpc": "2.0", "id": id, "method": .string(method)]
        if let params { fields["params"] = params }
        return try MCPJSONValue.object(fields).compactJSONString()
    }

    struct ToolReply {
        let texts: [String]
        let isError: Bool
        var text: String { texts.first ?? "" }
        var all: String { texts.joined(separator: "\n") }
        func json() throws -> MCPJSONValue { try MCPJSONValue.parse(text) }
    }

    static func call(_ server: AfterwordMCPServer, _ name: String, _ arguments: [String: MCPJSONValue] = [:]) async throws -> ToolReply {
        let reply = try await send(server, request(method: "tools/call", params: ["name": .string(name), "arguments": .object(arguments)]))
        #expect(reply["error"] == nil, "tool problems are isError results, not JSON-RPC errors: \(reply)")
        let result = try #require(reply["result"])
        let content = try #require(result["content"]?.arrayValue)
        let texts = content.compactMap { block -> String? in
            #expect(block["type"]?.stringValue == "text")
            return block["text"]?.stringValue
        }
        return ToolReply(texts: texts, isError: result["isError"]?.boolValue == true)
    }

    static func errorCode(_ reply: MCPJSONValue) -> Int64? {
        reply["error"]?["code"]?.integerValue
    }

    static func recordingIDs(_ reply: ToolReply, key: String) throws -> [String] {
        try #require(reply.json()[key]?.arrayValue).compactMap { $0["id"]?.stringValue }
    }

    // MARK: - Protocol

    @Test("initialize echoes 2024-11-05, 2025-03-26, 2025-06-18 and 2025-11-25, and offers the newest otherwise")
    func initializeNegotiatesVersions() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }
        for version in ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25", "2099-01-01", ""] {
            let server = Self.makeServer(library)
            let reply = try await Self.send(server, Self.request(method: "initialize", params: [
                "protocolVersion": .string(version),
                "capabilities": [:],
                "clientInfo": ["name": "claude-code", "version": "2.0.0"]
            ]))
            let result = try #require(reply["result"])
            let expected = AfterwordMCPServer.supportedProtocolVersions.contains(version) ? version : "2025-11-25"
            #expect(result["protocolVersion"]?.stringValue == expected)
            #expect(result["serverInfo"]?["name"]?.stringValue == "afterword")
            #expect(result["capabilities"]?["tools"] != nil)
            #expect(result["capabilities"]?["resources"] == nil)
            #expect(result["instructions"]?.stringValue?.contains("Read-only") == true)
            #expect(await server.negotiatedProtocolVersion == expected)
            #expect(await server.clientName == "claude-code")
        }

        let server = Self.makeServer(library)
        #expect(await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        #expect(await server.clientInitialized)
        let ping = try await Self.send(server, #"{"jsonrpc":"2.0","id":"p-1","method":"ping"}"#)
        #expect(ping["id"] == "p-1")
        #expect(ping["result"] == .object([:]))
    }

    @Test("JSON-RPC errors: parse, invalid request, unknown method and tool, bad params; notifications get no reply")
    func protocolErrors() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }
        let server = Self.makeServer(library)

        let parse = try await Self.send(server, "{not json")
        #expect(Self.errorCode(parse) == -32_700)
        #expect(parse["id"] == .null)

        let truncated = try await Self.send(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/li"#)
        #expect(Self.errorCode(truncated) == -32_700)

        let unknownMethod = try await Self.send(server, Self.request(id: 9, method: "resources/list"))
        #expect(Self.errorCode(unknownMethod) == -32_601)
        #expect(unknownMethod["id"] == 9)

        let noVersion = try await Self.send(server, #"{"id":2,"method":"ping"}"#)
        #expect(Self.errorCode(noVersion) == -32_600)
        #expect(noVersion["id"] == 2)

        let nullID = try await Self.send(server, #"{"jsonrpc":"2.0","id":null,"method":"ping"}"#)
        #expect(Self.errorCode(nullID) == -32_600)
        #expect(nullID["id"] == .null)

        let notObject = try await Self.send(server, "42")
        #expect(Self.errorCode(notObject) == -32_600)

        let arrayParams = try await Self.send(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/list","params":[1]}"#)
        #expect(Self.errorCode(arrayParams) == -32_602)

        let unknownTool = try await Self.send(server, Self.request(method: "tools/call", params: ["name": "delete_recording", "arguments": [:]]))
        #expect(Self.errorCode(unknownTool) == -32_602)
        #expect(unknownTool["error"]?["message"]?.stringValue?.contains("Unknown tool") == true)

        let noName = try await Self.send(server, Self.request(method: "tools/call", params: ["arguments": [:]]))
        #expect(Self.errorCode(noName) == -32_602)

        let badArguments = try await Self.send(server, Self.request(method: "tools/call", params: ["name": "search", "arguments": "query=x"]))
        #expect(Self.errorCode(badArguments) == -32_602)

        // Notifications (no id), even unknown ones, and a client's own replies get nothing back.
        #expect(await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#) == nil)
        #expect(await server.handle(line: #"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"search"}}"#) == nil)
        #expect(await server.handle(line: #"{"jsonrpc":"2.0","id":5,"result":{}}"#) == nil)
        #expect(await server.handle(line: "   ") == nil)

        // IDs echo back exactly, strings and integers alike.
        let stringID = try await Self.send(server, #"{"jsonrpc":"2.0","id":"abc-123","method":"ping"}"#)
        #expect(stringID["id"] == "abc-123")
        let bigID = try await Self.send(server, #"{"jsonrpc":"2.0","id":9007199254740993,"method":"ping"}"#)
        #expect(bigID["id"] == .integer(9_007_199_254_740_993))
    }

    @Test("Batches answer every request in one array; an empty batch is invalid")
    func batches() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }
        let server = Self.makeServer(library)
        let reply = try await Self.send(server, #"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/initialized"},{"jsonrpc":"2.0","id":2,"method":"nope"}]"#)
        let items = try #require(reply.arrayValue)
        #expect(items.count == 2)
        #expect(items[0]["result"] == .object([:]))
        #expect(Self.errorCode(items[1]) == -32_601)
        #expect(await server.handle(line: #"[{"jsonrpc":"2.0","method":"notifications/initialized"}]"#) == nil)

        let empty = try await Self.send(server, "[]")
        #expect(Self.errorCode(empty) == -32_600)
    }

    @Test("tools/list: three read-only tools with strict schemas and no hidden switches")
    func toolsList() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }
        let server = Self.makeServer(library)
        let reply = try await Self.send(server, Self.request(method: "tools/list"))
        let tools = try #require(reply["result"]?["tools"]?.arrayValue)
        #expect(tools.compactMap { $0["name"]?.stringValue } == ["list_recordings", "search", "get_transcript"])
        #expect(server.toolNames == ["list_recordings", "search", "get_transcript"])

        for tool in tools {
            let schema = try #require(tool["inputSchema"])
            #expect(schema["type"] == "object")
            #expect(schema["additionalProperties"] == false)
            #expect(tool["description"]?.stringValue?.isEmpty == false)
            #expect(tool["annotations"]?["readOnlyHint"] == true)
            #expect(tool["annotations"]?["destructiveHint"] == false)
            #expect(tool["annotations"]?["openWorldHint"] == false)
            let properties = try #require(schema["properties"]?.objectValue)
            for name in properties.keys {
                for forbidden in ["trash", "deleted", "path", "root", "file", "audio", "dictation", "training"] {
                    #expect(!name.lowercased().contains(forbidden), "\(tool["name"]!) exposes '\(name)'")
                }
            }
        }
        let getTranscript = try #require(tools.first { $0["name"] == "get_transcript" })
        #expect(getTranscript["inputSchema"]?["required"] == ["id"])
        #expect(getTranscript["inputSchema"]?["properties"]?["format"]?["enum"] == ["markdown", "plain", "timestamped", "srt", "vtt", "json"])
        let search = try #require(tools.first { $0["name"] == "search" })
        #expect(search["inputSchema"]?["required"] == ["query"])
    }

    // MARK: - list_recordings

    @Test("list_recordings: live recordings newest first, with metadata and no paths")
    func listRecordings() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }
        let server = Self.makeServer(library)

        let all = try await Self.call(server, "list_recordings")
        #expect(!all.isError)
        let json = try all.json()
        #expect(json["total"] == 3)
        #expect(json["timeZone"] == .string(Self.utc.identifier))
        #expect(try Self.recordingIDs(all, key: "recordings") == [Self.syncID, Self.pendingID, Self.walkID].map(\.uuidString))
        let walk = try #require(json["recordings"]?.arrayValue?.last)
        #expect(walk["title"] == "Morning Walk")
        #expect(walk["device"] == "Apple Watch")
        #expect(walk["shortId"] == "11111111")
        #expect(walk["engines"] == ["apple-speech", "parakeet"])
        #expect(walk["preferredEngine"] == "parakeet")
        #expect(walk["speakers"] == ["Alex", "Speaker 2"])
        #expect(walk["preview"]?.stringValue?.hasPrefix("Remember to buy coffee beans.") == true)
        #expect(walk["duration"] == "00:45")
        #expect(walk["createdAt"] == "2026-11-22T14:00:00.000Z")
        #expect(walk["createdAtLocal"] == "2026-11-22 14:00")
        let pending = try #require(json["recordings"]?.arrayValue?[1])
        #expect(pending["title"] == "Mac Recording")
        #expect(pending["engines"] == [])

        for marker in ["Secret Trash Plan", "Deleted Diary", Self.trashedID.uuidString, Self.tombstoneID.uuidString,
                       library.root.path, "audio.aac", "file://", "/Users/", "/private/"] {
            #expect(!all.all.contains(marker), "list_recordings leaked \(marker)")
        }

        let watch = try await Self.call(server, "list_recordings", ["device": "watch"])
        #expect(try Self.recordingIDs(watch, key: "recordings") == [Self.walkID.uuidString])
        let recent = try await Self.call(server, "list_recordings", ["since": "2d"])
        #expect(try Self.recordingIDs(recent, key: "recordings") == [Self.syncID, Self.pendingID].map(\.uuidString))
        // The tools' own `createdAt` timestamps (with milliseconds) work as filters: since is inclusive, before exclusive.
        let sinceWalk = try await Self.call(server, "list_recordings", ["since": "2026-11-22T14:00:00.000Z"])
        #expect(try sinceWalk.json()["total"] == 3)
        let beforeWalk = try await Self.call(server, "list_recordings", ["before": "2026-11-22T14:00:00.000Z"])
        #expect(!beforeWalk.isError)
        #expect(try beforeWalk.json()["total"] == 0)
        let afterWalk = try await Self.call(server, "list_recordings", ["since": "2026-11-22T14:00:00.001Z"])
        #expect(try Self.recordingIDs(afterWalk, key: "recordings") == [Self.syncID, Self.pendingID].map(\.uuidString))
        let older = try await Self.call(server, "list_recordings", ["before": "2d"])
        #expect(try Self.recordingIDs(older, key: "recordings") == [Self.walkID.uuidString])
        let untranscribed = try await Self.call(server, "list_recordings", ["transcribed": false])
        #expect(try Self.recordingIDs(untranscribed, key: "recordings") == [Self.pendingID.uuidString])
        let oldest = try await Self.call(server, "list_recordings", ["sort": "oldest", "transcribed": true])
        #expect(try Self.recordingIDs(oldest, key: "recordings") == [Self.walkID, Self.syncID].map(\.uuidString))

        let firstPage = try await Self.call(server, "list_recordings", ["limit": 2])
        #expect(try firstPage.json()["nextOffset"] == 2)
        let secondPage = try await Self.call(server, "list_recordings", ["limit": "2", "offset": 2.0])
        #expect(try Self.recordingIDs(secondPage, key: "recordings") == [Self.walkID.uuidString])
        #expect(try secondPage.json()["nextOffset"] == nil)

        for (arguments, message) in [
            (["limit": 0], "'limit'"),
            (["offset": -1], "'offset'"),
            (["since": "last tuesday"], "'since'"),
            (["device": "ipad"], "'device'"),
            (["sort": "random"], "'sort'"),
            (["include_trash": true], "Unknown argument 'include_trash'"),
            (["root": "/"], "Unknown argument 'root'"),
            (["limit": "twenty"], "'limit'")
        ] as [([String: MCPJSONValue], String)] {
            let reply = try await Self.call(server, "list_recordings", arguments)
            #expect(reply.isError, "\(arguments) should be refused")
            #expect(reply.text.contains(message), "\(reply.text)")
        }
    }

    @Test("list_recordings caps its page at 100 and pages the rest")
    func listRecordingsCap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordMCPCap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root)
        for index in 0..<130 {
            try await repo.saveManifestOnly(RecordingManifest(
                id: UUID(),
                createdAt: Self.now.addingTimeInterval(TimeInterval(-index * 60)),
                sourceDevice: .iPhone,
                audioFilename: "audio.aac",
                durationMs: 1_000,
                audioByteCount: 10,
                audioSHA256: String(repeating: "a", count: 64),
                title: "Clip \(index)"
            ))
        }
        let server = AfterwordMCPServer(rootURL: root, now: { Self.now }, timeZone: Self.utc)
        let defaultPage = try await Self.call(server, "list_recordings")
        #expect(try defaultPage.json()["returned"] == 20)
        let capped = try await Self.call(server, "list_recordings", ["limit": 5_000])
        let json = try capped.json()
        #expect(json["total"] == 130)
        #expect(json["returned"] == 100)
        #expect(json["nextOffset"] == 100)
        #expect(capped.text.count < 60_000)
        let rest = try await Self.call(server, "list_recordings", ["limit": 100, "offset": 100])
        #expect(try rest.json()["returned"] == 30)
        #expect(try rest.json()["nextOffset"] == nil)
    }

    // MARK: - search

    @Test("search: titles, speakers and transcript text with timestamped snippets; never Trash, tombstones, dictation or training")
    func search() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }
        let server = Self.makeServer(library)

        let bySpeaker = try await Self.call(server, "search", ["query": "alex"])
        #expect(!bySpeaker.isError)
        let speakerJSON = try bySpeaker.json()
        #expect(speakerJSON["total"] == 1)
        let hit = try #require(speakerJSON["results"]?.arrayValue?.first)
        #expect(hit["id"]?.stringValue == Self.walkID.uuidString)
        let snippet = try #require(hit["snippets"]?.arrayValue?.first)
        #expect(snippet["speaker"] == "Alex")
        #expect(snippet["timestamp"] == "00:01")
        #expect(snippet["startMs"] == 1_000)
        #expect(snippet["engine"] == "parakeet")
        #expect(snippet["text"] == "Remember to buy coffee beans.")

        let byText = try await Self.call(server, "search", ["query": "FLUID SPEECH"])
        #expect(try Self.recordingIDs(byText, key: "results") == [Self.syncID.uuidString])
        let byTitle = try await Self.call(server, "search", ["query": "architecture"])
        #expect(try byTitle.json()["results"]?.arrayValue?.first?["matchedTitle"] == true)
        let byDevice = try await Self.call(server, "search", ["query": "apple watch"])
        #expect(try Self.recordingIDs(byDevice, key: "results") == [Self.walkID.uuidString])
        let filtered = try await Self.call(server, "search", ["query": "coffee", "device": "iphone"])
        #expect(try filtered.json()["total"] == 0)

        for marker in ["TRASHMARKER", "Secret Trash", "TOMBMARKER", "Deleted Diary", "DICTATIONMARKER", "bank password",
                       "TRAININGMARKER", "keystrokes"] {
            let reply = try await Self.call(server, "search", ["query": .string(marker)])
            #expect(!reply.isError)
            #expect(try reply.json()["total"] == 0, "search found \(marker)")
        }

        let missing = try await Self.call(server, "search", [:])
        #expect(missing.isError && missing.text.contains("'query' is required"))
        let blank = try await Self.call(server, "search", ["query": "   "])
        #expect(blank.isError)
        let tooLong = try await Self.call(server, "search", ["query": .string(String(repeating: "a", count: 201))])
        #expect(tooLong.isError && tooLong.text.contains("too long"))
        let wrongType = try await Self.call(server, "search", ["query": 42])
        #expect(wrongType.isError && wrongType.text.contains("must be a string"))
        let unknown = try await Self.call(server, "search", ["query": "coffee", "engine": "parakeet"])
        #expect(unknown.isError && unknown.text.contains("Unknown argument 'engine'"))
    }

    @Test("search bounds: at most 3 snippets of 280 characters per recording, centered on the match, and 50 recordings")
    func searchBounds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordMCPSearch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root)
        let filler = String(repeating: "lorem ipsum dolor sit amet ", count: 40)
        for index in 0..<60 {
            let id = UUID()
            try await repo.saveManifestOnly(RecordingManifest(
                id: id, createdAt: Self.now.addingTimeInterval(TimeInterval(-index * 60)), sourceDevice: .mac,
                audioFilename: "audio.aac", durationMs: 1_000, audioByteCount: 10, audioSHA256: String(repeating: "b", count: 64)
            ))
            try await repo.saveTranscript(Transcript(
                recordingId: id, engine: "apple-speech", localeIdentifier: "en_US", completedAt: Self.now,
                segments: (0..<6).map { TranscriptSegment(startMs: $0 * 1_000, endMs: $0 * 1_000 + 900, text: filler + "NEEDLE here " + filler) }
            ))
        }
        let server = AfterwordMCPServer(rootURL: root, now: { Self.now }, timeZone: Self.utc)
        let reply = try await Self.call(server, "search", ["query": "needle", "limit": 500])
        let json = try reply.json()
        #expect(json["total"] == 60)
        #expect(json["returned"] == 50)
        let results = try #require(json["results"]?.arrayValue)
        #expect(results.count == 50)
        for result in results {
            let snippets = try #require(result["snippets"]?.arrayValue)
            #expect(snippets.count == 3)
            for snippet in snippets {
                let text = try #require(snippet["text"]?.stringValue)
                #expect(text.count <= AfterwordMCPTools.snippetMaxCharacters)
                #expect(text.contains("NEEDLE"))
                #expect(text.hasPrefix("…") && text.hasSuffix("…"))
            }
        }
        #expect(reply.text.count < 100_000)
        let defaultLimit = try await Self.call(server, "search", ["query": "needle"])
        #expect(try defaultLimit.json()["returned"] == 10)
    }

    // MARK: - get_transcript

    @Test("get_transcript renders every format exactly like `afterword show`, by ID, prefix, or latest")
    func getTranscriptFormats() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }
        let server = Self.makeServer(library)

        for (mcpFormat, cliFormat) in [("markdown", "markdown"), ("plain", "text"), ("text", "text"), ("timestamped", "timestamped"),
                                       ("srt", "srt"), ("vtt", "vtt"), ("json", "json")] {
            let reply = try await Self.call(server, "get_transcript", ["id": .string(Self.walkID.uuidString), "format": .string(mcpFormat)])
            #expect(!reply.isError, "\(mcpFormat): \(reply.text)")
            let cli = await AfterwordCLI.run(
                arguments: ["show", Self.walkID.uuidString, "--format", cliFormat, "--root", library.root.path],
                now: Self.now
            )
            #expect(cli.exitCode == 0)
            #expect(reply.text == cli.stdout, "\(mcpFormat) differs from `afterword show --format \(cliFormat)`")
            #expect(reply.texts.count == 2)
            #expect(reply.texts[1].contains("engine parakeet"))
            #expect(reply.texts[1].contains("Other engines on this recording: apple-speech."))
            #expect(!reply.texts[1].contains("More remains"))
        }

        let markdown = try await Self.call(server, "get_transcript", ["id": "11111111"])
        #expect(markdown.text.contains("# Morning Walk"))
        #expect(markdown.text.contains("**Alex:** Remember to buy coffee beans."))
        #expect(markdown.text.contains("Parakeet (Fluid Pro)"))

        let lowercased = try await Self.call(server, "get_transcript", ["id": .string(Self.walkID.uuidString.lowercased())])
        #expect(lowercased.text == markdown.text)

        let latest = try await Self.call(server, "get_transcript", ["id": "latest", "format": "plain"])
        #expect(latest.text == "Ship Fluid Speech Pro next.\n")

        let alias = try await Self.call(server, "get_transcript", ["id": "111111", "engine": "Apple", "format": "plain"])
        #expect(alias.text == "Remember to by coffee beans.\n")
        #expect(alias.texts[1].contains("engine apple-speech"))

        let badFormat = try await Self.call(server, "get_transcript", ["id": "latest", "format": "docx"])
        #expect(badFormat.isError && badFormat.text.contains("Unknown format"))
        let noID = try await Self.call(server, "get_transcript", [:])
        #expect(noID.isError && noID.text.contains("'id' is required"))
        let pending = try await Self.call(server, "get_transcript", ["id": .string(Self.pendingID.uuidString)])
        #expect(pending.isError && pending.text.contains("has no transcript yet"))
    }

    @Test("get_transcript never swaps engines: an explicit engine missing on the recording is an error (Invariant 5)")
    func explicitEngineNoFallback() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }
        let server = Self.makeServer(library)

        for engine in ["parakeet", "cohere", "whisperkit", "made-up-engine"] {
            let reply = try await Self.call(server, "get_transcript", ["id": .string(Self.syncID.uuidString), "engine": .string(engine)])
            #expect(reply.isError, "\(engine) should not be served from apple-speech")
            #expect(reply.text.contains("has no '\(AfterwordCLI.engineID(forAlias: engine))' transcript (available: apple-speech)"))
            #expect(!reply.all.contains("Ship Fluid Speech Pro"))
        }
        let none = try await Self.call(server, "get_transcript", ["id": .string(Self.pendingID.uuidString), "engine": "parakeet"])
        #expect(none.isError && none.text.contains("available: none yet"))

        let exact = try await Self.call(server, "get_transcript", ["id": .string(Self.syncID.uuidString), "engine": "apple-speech"])
        #expect(!exact.isError && exact.text.contains("Ship Fluid Speech Pro next."))
    }

    @Test("get_transcript treats Trash, tombstones, dictation IDs, and path-like IDs as not found")
    func hardExclusionsByID() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }
        let server = Self.makeServer(library)

        // Excluded IDs read exactly like an ID that never existed.
        for id in [Self.trashedID, Self.tombstoneID, Self.dictationEntryID, UUID()] {
            for engine: MCPJSONValue in [.null, "apple-speech"] {
                let reply = try await Self.call(server, "get_transcript", ["id": .string(id.uuidString), "engine": engine])
                #expect(reply.isError)
                #expect(reply.all == "No recording with ID \(id.uuidString).")
            }
        }
        for prefix in ["333333", "44444444-4444", "666666"] {
            let reply = try await Self.call(server, "get_transcript", ["id": .string(prefix)])
            #expect(reply.isError)
            #expect(reply.all == "No recording with ID \(prefix).")
        }
        for unsafe in ["../../etc/passwd", "../Dictation/History.json", "/etc/passwd", "11111111/../../x",
                       "Training/typing.jsonl", "~", "%2e%2e%2f", "11111", "1111111z", "11111111-1111-1111-1111-111111111111/audio.aac"] {
            let reply = try await Self.call(server, "get_transcript", ["id": .string(unsafe)])
            #expect(reply.isError, "\(unsafe) should be refused")
            #expect(reply.text.hasPrefix("Invalid recording ID"), "\(unsafe): \(reply.text)")
        }
        let huge = try await Self.call(server, "get_transcript", ["id": .string(String(repeating: "1", count: 10_000))])
        #expect(huge.isError && huge.text.contains("too long"))
        #expect(huge.text.count < 200)

        let ambiguousRoot = try await Self.call(server, "get_transcript", ["id": "------"])
        #expect(ambiguousRoot.isError)
    }

    @Test("get_transcript pages long transcripts at line breaks; the parts rebuild the whole export")
    func transcriptPaging() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordMCPPaging-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root)
        let id = UUID()
        try await repo.saveManifestOnly(RecordingManifest(
            id: id, createdAt: Self.now, sourceDevice: .mac, audioFilename: "audio.aac", durationMs: 7_200_000,
            audioByteCount: 10, audioSHA256: String(repeating: "c", count: 64), title: "Two Hour Meeting"
        ))
        let segments = (0..<2_500).map { index in
            TranscriptSegment(
                startMs: index * 2_800, endMs: index * 2_800 + 2_500,
                text: "Segment \(index) says something about the quarterly roadmap and its follow-ups, café ☕️ 👩🏽‍💻.",
                speaker: "Speaker \(index % 3 + 1)"
            )
        }
        try await repo.saveTranscript(Transcript(
            recordingId: id, engine: ParakeetModelCatalog.engineID, localeIdentifier: "en_US", completedAt: Self.now, segments: segments
        ))
        let server = AfterwordMCPServer(rootURL: root, now: { Self.now }, timeZone: Self.utc)

        for (format, cliFormat, maxCharacters) in [("markdown", "markdown", nil), ("srt", "srt", 25_000), ("json", "json", 100_000),
                                                   ("plain", "text", 30_000)] as [(String, String, Int?)] {
            let full = await AfterwordCLI.run(arguments: ["show", id.uuidString, "--format", cliFormat, "--root", root.path], now: Self.now)
            let limit = min(max(maxCharacters ?? AfterwordMCPTools.transcriptDefaultCharacters, 1_000), 100_000)
            #expect(full.stdout.count > limit, "fixture should need paging for \(format)")

            var rebuilt = ""
            var offset = 0
            var revision: String?
            var parts = 0
            while true {
                var arguments: [String: MCPJSONValue] = ["id": .string(id.uuidString), "format": .string(format), "offset": .integer(Int64(offset))]
                if let maxCharacters { arguments["max_characters"] = .integer(Int64(maxCharacters)) }
                if let revision { arguments["revision"] = .string(revision) }
                let reply = try await Self.call(server, "get_transcript", arguments)
                #expect(!reply.isError, "\(format) part \(parts): \(reply.text)")
                #expect(reply.text.count <= limit)
                #expect(reply.text.count > 0)
                rebuilt += reply.text
                parts += 1
                guard let range = reply.texts[1].range(of: "\"offset\": ") else {
                    #expect(!reply.texts[1].contains("More remains"))
                    break
                }
                // JSON's `plainText` field is one line longer than the window, so that part is cut mid-line.
                if format != "json" {
                    #expect(reply.text.hasSuffix(format == "srt" ? "\n\n" : "\n"), "\(format) part should end at a break")
                }
                #expect(reply.texts[1].contains("\"engine\": \"parakeet\""))
                let digits = reply.texts[1][range.upperBound...].prefix { $0.isNumber }
                offset = try #require(Int(digits))
                #expect(offset == rebuilt.count)
                let revisionRange = try #require(reply.texts[1].range(of: "\"revision\": \""))
                let token = String(reply.texts[1][revisionRange.upperBound...].prefix { $0 != "\"" })
                #expect(token.count == 12)
                #expect(revision == nil || revision == token, "the revision is stable while nothing changes")
                revision = token
                if parts > 500 { Issue.record("paging did not finish"); break }
            }
            #expect(parts > 1)
            #expect(rebuilt == full.stdout, "\(format) parts must concatenate to the full export")
        }

        // A rename synced between parts changes the Markdown header, so the old offset no longer fits: the
        // continuation is refused instead of returning text that starts mid-line or repeats.
        let first = try await Self.call(server, "get_transcript", ["id": .string(id.uuidString)])
        let hint = first.texts[1]
        let offsetRange = try #require(hint.range(of: "\"offset\": "))
        let nextOffset = try #require(Int(hint[offsetRange.upperBound...].prefix { $0.isNumber }))
        let revisionRange = try #require(hint.range(of: "\"revision\": \""))
        let staleRevision = String(hint[revisionRange.upperBound...].prefix { $0 != "\"" })
        try await repo.updateTitle(id: id, title: "Two Hour Meeting With A Much Longer Synced Title", modifiedAt: Self.now)
        let stale = try await Self.call(server, "get_transcript", [
            "id": .string(id.uuidString), "engine": "parakeet", "format": "markdown",
            "offset": .integer(Int64(nextOffset)), "revision": .string(staleRevision)
        ])
        #expect(stale.isError)
        #expect(stale.text.contains("changed since the earlier part") && stale.text.contains("offset 0"))
        let restart = try await Self.call(server, "get_transcript", ["id": .string(id.uuidString)])
        #expect(restart.text.hasPrefix("# Two Hour Meeting With A Much Longer Synced Title"))
        #expect(!restart.texts[1].contains(staleRevision))

        let clamped = try await Self.call(server, "get_transcript", ["id": .string(id.uuidString), "format": "plain", "max_characters": 1])
        #expect(!clamped.isError)
        #expect(clamped.text.count <= AfterwordMCPTools.transcriptMinCharacters && clamped.text.count > 900)
        let ceiling = try await Self.call(server, "get_transcript", ["id": .string(id.uuidString), "max_characters": 5_000_000])
        #expect(ceiling.text.count <= AfterwordMCPTools.transcriptMaxCharacters && ceiling.text.count > 99_000)

        let past = try await Self.call(server, "get_transcript", ["id": .string(id.uuidString), "offset": 10_000_000])
        #expect(past.isError && past.text.contains("past the end"))
    }

    // MARK: - Read-only, isolation, transport

    @Test("Every tool is read-only: the library tree is byte-for-byte unchanged and a missing library is never created")
    func readOnly() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }

        func snapshot() throws -> [String: String] {
            var result: [String: String] = [:]
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
            let enumerator = try #require(FileManager.default.enumerator(at: library.root, includingPropertiesForKeys: keys))
            for case let url as URL in enumerator {
                let values = try url.resourceValues(forKeys: Set(keys))
                let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
                let digest = values.isDirectory == true ? "dir" : AudioDigest.sha256Hex(data: try Data(contentsOf: url))
                result[url.path] = "\(values.fileSize ?? -1) \(modified) \(digest)"
            }
            return result
        }

        let before = try snapshot()
        let server = Self.makeServer(library)
        _ = try await Self.send(server, Self.request(method: "initialize", params: ["protocolVersion": "2025-06-18"]))
        _ = try await Self.send(server, Self.request(method: "tools/list"))
        _ = try await Self.call(server, "list_recordings", ["limit": 100])
        _ = try await Self.call(server, "search", ["query": "coffee"])
        for id in [Self.walkID, Self.syncID, Self.pendingID, Self.trashedID, Self.tombstoneID] {
            for format in ["markdown", "json", "srt"] {
                _ = try await Self.call(server, "get_transcript", ["id": .string(id.uuidString), "format": .string(format)])
            }
        }
        #expect(try snapshot() == before)

        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordMCPMissing-\(UUID().uuidString)", isDirectory: true)
        let empty = AfterwordMCPServer(rootURL: missing, now: { Self.now }, timeZone: Self.utc)
        let list = try await Self.call(empty, "list_recordings")
        #expect(!list.isError)
        #expect(try list.json()["total"] == 0)
        let search = try await Self.call(empty, "search", ["query": "x"])
        #expect(!search.isError)
        #expect(try search.json()["total"] == 0)
        let latest = try await Self.call(empty, "get_transcript", ["id": "latest"])
        #expect(latest.isError && latest.text == "There are no recordings yet.")
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test("The stdio loop answers each line in order, skips notifications, and stops at EOF or a failed write")
    func stdioLoop() async throws {
        let library = try await Self.makeLibrary()
        defer { library.cleanUp() }
        let lines = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"codex","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            "",
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_transcript","arguments":{"id":"latest","format":"plain"}}}"#,
            "garbage",
            #"{"jsonrpc":"2.0","id":3,"method":"ping"}"#
        ]

        final class Box: @unchecked Sendable {
            var remaining: [String]
            var written: [String] = []
            init(_ lines: [String]) { remaining = lines }
        }
        let box = Box(lines)
        await AfterwordMCPCommand.serve(
            server: Self.makeServer(library),
            readLine: { box.remaining.isEmpty ? nil : box.remaining.removeFirst() },
            writeLine: { box.written.append($0); return true }
        )
        #expect(box.remaining.isEmpty)
        #expect(box.written.count == 4)
        let replies = try box.written.map { line -> MCPJSONValue in
            #expect(!line.contains("\n"))
            return try MCPJSONValue.parse(line)
        }
        #expect(replies[0]["result"]?["protocolVersion"] == "2024-11-05")
        #expect(replies[1]["result"]?["content"]?.arrayValue?.first?["text"] == "Ship Fluid Speech Pro next.\n")
        #expect(Self.errorCode(replies[2]) == -32_700)
        #expect(replies[3]["id"] == 3)

        // A client that hangs up: the loop stops after the first failed write instead of reading on.
        let hungUp = Box([#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#])
        var attempts = 0
        await AfterwordMCPCommand.serve(
            server: Self.makeServer(library),
            readLine: { hungUp.remaining.isEmpty ? nil : hungUp.remaining.removeFirst() },
            writeLine: { _ in attempts += 1; return false }
        )
        #expect(attempts == 1)
        #expect(hungUp.remaining.count == 1)
    }

    @Test("JSON values round-trip: integers stay integers, whole floats read as integers, strings escape newlines")
    func jsonValues() throws {
        let value = try MCPJSONValue.parse(#"{"a":1,"b":2.5,"c":"x\ny","d":[true,null]}"#)
        #expect(value["a"] == .integer(1))
        #expect(value["b"] == .number(2.5))
        #expect(try MCPJSONValue.parse("3.0").integerValue == 3)
        #expect(value["b"]?.integerValue == nil)
        #expect(value["c"] == "x\ny")
        let line = try value.compactJSONString()
        #expect(!line.contains("\n"))
        #expect(try MCPJSONValue.parse(line) == value)
        #expect(AfterwordMCPTools.excerpt("short", around: "x", maxCharacters: 10) == "short")
        let long = String(repeating: "a", count: 500) + "MATCH" + String(repeating: "b", count: 500)
        let cut = AfterwordMCPTools.excerpt(long, around: "match", maxCharacters: 50)
        #expect(cut.count == 50 && cut.contains("MATCH"))
    }
}
