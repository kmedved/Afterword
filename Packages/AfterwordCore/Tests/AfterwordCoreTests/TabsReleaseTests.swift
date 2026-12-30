#if !AFTERWORD_DISTRIBUTION
@testable import AfterwordCore
import Foundation
import Synchronization
import Testing

@Suite("T3 Tabs iOS release-to-send contract")
struct TabsReleaseTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tabs-release-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeResponse(_ response: TabsReleaseResponse, to dir: URL) throws {
        let data = try JSONEncoder().encode(response)
        try data.write(to: dir.appendingPathComponent(TabsReleaseContract.responseFilename), options: .atomic)
    }

    @Test("Armed hold sends release once with exact inserted text; second release is ignored")
    @MainActor func armedHoldReleasesOnce() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let notifications = Mutex<[String]>([])
        let transport = TabsReleaseTransport(
            directoryURL: dir,
            postNotification: { name in notifications.withLock { $0.append(name) } },
            nowMs: { 1_767_100_000_000 }
        )
        let doc = UUID()
        let op = TabsReleaseOperation(id: "op-1", startedDocument: doc, transport: transport)
        #expect(op.beginHold())

        let holdReq = try JSONDecoder().decode(TabsReleaseRequest.self, from: Data(contentsOf: transport.requestURL))
        #expect(holdReq == TabsReleaseRequest(id: "op-1", phase: .hold, at: 1_767_100_000_000, text: nil))
        #expect(notifications.withLock { $0 } == [TabsReleaseContract.requestNotification])

        try writeResponse(TabsReleaseResponse(id: "op-1", phase: .hold, at: 1_767_100_000_010, state: .armed), to: dir)
        #expect(op.pollResponse()?.state == .armed)
        #expect(op.isArmed)

        op.markReleasedByFinger()
        #expect(op.readyToReleaseAfterInsert)
        #expect(op.sendRelease(insertedText: " check the draft"))

        let relReq = try JSONDecoder().decode(TabsReleaseRequest.self, from: Data(contentsOf: transport.requestURL))
        #expect(relReq == TabsReleaseRequest(id: "op-1", phase: .release, at: 1_767_100_000_000, text: " check the draft"))
        #expect(notifications.withLock { $0 }.count == 2)

        // Never sends a second release or cancel for the same operation ID.
        #expect(!op.sendRelease(insertedText: " check the draft"))
        #expect(!op.cancelIfArmed())
        #expect(notifications.withLock { $0 }.count == 2)
    }

    @Test("Unarmed hold never sends release or cancel")
    @MainActor func unarmedHoldNeverSendsTerminal() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let notifications = Mutex<[String]>([])
        let transport = TabsReleaseTransport(
            directoryURL: dir,
            postNotification: { name in notifications.withLock { $0.append(name) } },
            nowMs: { 1_767_100_000_000 }
        )
        let op = TabsReleaseOperation(id: "op-unarmed", startedDocument: UUID(), transport: transport)
        #expect(op.beginHold())
        try writeResponse(TabsReleaseResponse(id: "op-unarmed", phase: .hold, at: 1_767_100_000_010, state: .refused, reason: "background"), to: dir)
        op.pollResponse()
        #expect(!op.isArmed)
        op.markReleasedByFinger()
        #expect(!op.readyToReleaseAfterInsert)
        #expect(!op.sendRelease(insertedText: "hello"))
        #expect(notifications.withLock { $0 }.count == 1)
    }

    @Test("Armed hold cancelled on empty/failed or target change sends cancel once; late armed also cancels")
    @MainActor func armedHoldCancelsCleanly() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let notifications = Mutex<[String]>([])
        let transport = TabsReleaseTransport(
            directoryURL: dir,
            postNotification: { name in notifications.withLock { $0.append(name) } },
            nowMs: { 1_767_100_000_000 }
        )
        let op = TabsReleaseOperation(id: "op-cancel", startedDocument: UUID(), transport: transport)
        #expect(op.beginHold())
        // Invalidate BEFORE T3 writes armed; when late armed arrives, keyboard cancels once so T3 drops snapshot.
        op.invalidateTarget()
        #expect(notifications.withLock { $0 }.count == 1)
        try writeResponse(TabsReleaseResponse(id: "op-cancel", phase: .hold, at: 1_767_100_000_020, state: .armed), to: dir)
        op.pollResponse()
        let cancelReq = try JSONDecoder().decode(TabsReleaseRequest.self, from: Data(contentsOf: transport.requestURL))
        #expect(cancelReq.phase == .cancel && cancelReq.text == nil)
        #expect(notifications.withLock { $0 }.count == 2)
    }

    @Test("Rejects newlines, >16 KiB release text, unknown versions, and oversized responses")
    @MainActor func enforcesContractLimits() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let transport = TabsReleaseTransport(directoryURL: dir, postNotification: { _ in }, nowMs: { 1_767_100_000_000 })

        // Newline or >16 KiB release text is refused by transport.
        #expect(!transport.send(TabsReleaseRequest(id: "x", phase: .release, at: 1, text: "line1\nline2")))
        #expect(!transport.send(TabsReleaseRequest(id: "x", phase: .release, at: 1, text: String(repeating: "a", count: 16_385))))

        // Unknown version response is ignored.
        try writeResponse(TabsReleaseResponse(v: 2, id: "x", phase: .hold, at: 1, state: .armed), to: dir)
        #expect(transport.readResponse() == nil)

        // Oversized (>32 KiB) response file is ignored.
        try Data(repeating: 0x20, count: TabsReleaseContract.maxFileBytes + 1)
            .write(to: transport.responseURL, options: .atomic)
        #expect(transport.readResponse() == nil)
    }
}
#endif
