@testable import AfterwordCore
import Foundation
import Testing

/// `afterword mcp` parity with the CLI's `--source` / `--tag` / `--testing` (shared `LibrarySearch`), and the
/// `origin` / `tags` / `testing` fields in list_recordings and search results.
@Suite("MCP: source, tag, and testing filters")
struct LibraryMCPFilterTests {
    static func server(_ root: URL) -> AfterwordMCPServer {
        AfterwordMCPServer(rootURL: root, now: { Date(timeIntervalSince1970: 1_800_000_000) }, timeZone: TimeZone(identifier: "UTC")!)
    }

    static func ids(_ reply: AfterwordMCPTests.ToolReply, key: String) throws -> Set<UUID> {
        Set(try AfterwordMCPTests.recordingIDs(reply, key: key).compactMap(UUID.init(uuidString:)))
    }

    @Test("list_recordings filters by source, tag and testing and reports origin, tags and testing")
    func listRecordings() async throws {
        let (root, ids) = try LibraryCLIFilterTests.writeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Self.server(root)
        func list(_ arguments: [String: JSONValue]) async throws -> Set<UUID> {
            let reply = try await AfterwordMCPTests.call(server, "list_recordings", arguments)
            #expect(!reply.isError, "\(reply.text)")
            return try Self.ids(reply, key: "recordings")
        }
        #expect(try await list(["source": "jpr"]) == [ids["jpr"]!])
        #expect(try await list(["source": "macwhisper"]) == [ids["jpr"]!, ids["memo"]!])
        #expect(try await list(["source": ["voicememos", "afterword"]]) == [ids["memo"]!, ids["native"]!])
        #expect(try await list(["tag": "#Meetings"]) == [ids["jpr"]!, ids["memo"]!])
        #expect(try await list(["tag": ["meetings", "work"]]) == [ids["jpr"]!])
        #expect(try await list(["device": "watch"]) == [ids["native"]!, ids["jpr"]!])
        #expect(try await list(["testing": true]) == [ids["jpr"]!])
        #expect(try await list(["testing": false]) == [ids["native"]!, ids["memo"]!])

        let reply = try await AfterwordMCPTests.call(server, "list_recordings", ["source": "jpr"])
        let item = try #require(reply.json()["recordings"]?.arrayValue?.first)
        #expect(item["tags"] == ["meetings", "work"])
        #expect(item["testing"] == true)
        #expect(item["origin"]?["source"] == "Just Press Record")
        #expect(item["origin"]?["alsoIn"] == ["MacWhisper"])
        #expect(item["origin"]?["captureDevice"] == "appleWatch")
        // Compact for agents: Afterword's own captures carry no origin, and testing appears only when marked.
        let native = try await AfterwordMCPTests.call(server, "list_recordings", ["source": "afterword"])
        let nativeItem = try #require(native.json()["recordings"]?.arrayValue?.first)
        #expect(nativeItem["origin"] == nil && nativeItem["testing"] == nil)
        #expect(nativeItem["tags"] == ["ideas"])

        let invalid: [([String: JSONValue], String)] = [
            (["source": "podcasts"], "'source'"),
            (["tag": [1]], "'tag'"),
            (["testing": "yes"], "'testing'")
        ]
        for (arguments, needle) in invalid {
            let bad = try await AfterwordMCPTests.call(server, "list_recordings", arguments)
            #expect(bad.isError && bad.text.contains(needle), "\(bad.text)")
        }
    }

    @Test("search applies the same filters and reports origin, tags and testing")
    func search() async throws {
        let (root, ids) = try LibraryCLIFilterTests.writeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Self.server(root)
        let all = try await AfterwordMCPTests.call(server, "search", ["query": "budget"])
        #expect(try Self.ids(all, key: "results") == [ids["native"]!, ids["jpr"]!])
        let jpr = try await AfterwordMCPTests.call(server, "search", ["query": "budget", "source": "jpr", "testing": true])
        #expect(try Self.ids(jpr, key: "results") == [ids["jpr"]!])
        let match = try #require(jpr.json()["results"]?.arrayValue?.first)
        #expect(match["origin"]?["source"] == "Just Press Record" && match["testing"] == true && match["tags"] == ["meetings", "work"])
        let tagged = try await AfterwordMCPTests.call(server, "search", ["query": "budget", "tag": "ideas"])
        #expect(try Self.ids(tagged, key: "results") == [ids["native"]!])
    }
}
