#if !AFTERWORD_DISTRIBUTION
@testable import AfterwordCore
import Foundation
import Synchronization
import Testing

@Suite("T3 Tabs iOS release-to-send v2 contract")
struct TabsReleaseTests {
    private final class Slot: Sendable {
        let request = Mutex<Data?>(nil)
        let response = Mutex<Data?>(nil)
        let notifications = Mutex<[String]>([])
        let writeSucceeds = Mutex<Bool>(true)

        func makeTransport(nowMs: Int64 = 1_767_100_000_000) -> TabsReleaseTransport {
            TabsReleaseTransport(
                writeRequestData: { data in
                    guard self.writeSucceeds.withLock({ $0 }) else { return false }
                    self.request.withLock { $0 = data }
                    return true
                },
                readResponseData: { self.response.withLock { $0 } },
                postNotification: { name in self.notifications.withLock { $0.append(name) } },
                nowMs: { nowMs }
            )
        }

        func setResponse(_ value: TabsReleaseResponse) throws {
            let data = try JSONEncoder().encode(value)
            response.withLock { $0 = data }
        }
    }

    @Test("Armed hold sends v2 release once with UTF-16 length and SHA-256 digest (no raw text); second release ignored")
    @MainActor func armedHoldReleasesOnceWithDigest() async throws {
        let slot = Slot()
        let transport = slot.makeTransport()
        let op = TabsReleaseOperation(id: "op-1", startedDocument: UUID(), transport: transport)
        #expect(op.beginHold())

        let holdData = try #require(slot.request.withLock { $0 })
        let holdReq = try JSONDecoder().decode(TabsReleaseRequest.self, from: holdData)
        #expect(holdReq == TabsReleaseRequest(id: "op-1", phase: .hold, at: 1_767_100_000_000))
        #expect(holdReq.v == 2)
        #expect(slot.notifications.withLock { $0 } == [TabsReleaseContract.requestNotification])

        try slot.setResponse(TabsReleaseResponse(id: "op-1", phase: .hold, at: 1_767_100_000_010, state: .armed))
        #expect(op.pollResponse()?.state == .armed)
        #expect(op.isArmed)

        // Include a non-BMP emoji so UTF-16 code-unit length (JS .length) differs from scalar/UTF-8 count.
        let inserted = " hi 👋"
        #expect(inserted.utf16.count == 6)
        op.markReleasedByFinger()
        #expect(op.readyToReleaseAfterInsert)
        #expect(op.sendRelease(insertedText: inserted))

        let relData = try #require(slot.request.withLock { $0 })
        let rawJSON = String(decoding: relData, as: UTF8.self)
        #expect(!rawJSON.contains("hi"))
        #expect(!rawJSON.contains("👋"))
        #expect(!rawJSON.contains("\"text\""))

        let relReq = try JSONDecoder().decode(TabsReleaseRequest.self, from: relData)
        #expect(relReq == TabsReleaseRequest(
            id: "op-1",
            phase: .release,
            at: 1_767_100_000_000,
            length: 6,
            digest: TabsReleaseContract.sha256Hex(inserted)
        ))
        #expect(TabsReleaseContract.isValidDigest(try #require(relReq.digest)))
        #expect(slot.notifications.withLock { $0 }.count == 2)

        // A different composer cannot confirm this R1 hold. A changed draft stays unsent.
        try slot.setResponse(.init(id: "other", phase: .release, at: 1_767_100_000_020, state: .submitted))
        #expect(op.pollResponse() == nil)
        try slot.setResponse(.init(id: op.id, phase: .release, at: 1_767_100_000_030, state: .changed))
        #expect(await op.handheldReceipt() == .cursorInserted(app: "iPhone"))
        try slot.setResponse(.init(id: op.id, phase: .release, at: 1_767_100_000_040, state: .unconfirmed))
        #expect(await op.handheldReceipt() == .submitted(confirmed: false))
        try slot.setResponse(.init(id: op.id, phase: .release, at: 1_767_100_000_050, state: .submitted))
        #expect(await op.handheldReceipt() == .submitted(confirmed: true))

        // Never sends a second release or cancel for the same operation ID.
        #expect(!op.sendRelease(insertedText: inserted))
        #expect(!op.cancelIfArmed())
        #expect(slot.notifications.withLock { $0 }.count == 2)
    }

    @Test("Unarmed hold never sends release or cancel")
    @MainActor func unarmedHoldNeverSendsTerminal() async throws {
        let slot = Slot()
        let op = TabsReleaseOperation(id: "op-unarmed", startedDocument: UUID(), transport: slot.makeTransport())
        #expect(op.beginHold())
        try slot.setResponse(TabsReleaseResponse(id: "op-unarmed", phase: .hold, at: 1_767_100_000_010, state: .refused, reason: "background"))
        op.pollResponse()
        #expect(!op.isArmed)
        #expect(!op.didSendRelease)
        #expect(await op.handheldReceipt() == .cursorInserted(app: "iPhone"))
        op.markReleasedByFinger()
        #expect(!op.readyToReleaseAfterInsert)
        #expect(!op.sendRelease(insertedText: "hello"))
        #expect(slot.notifications.withLock { $0 }.count == 1)
    }

    @Test("Armed hold cancelled on empty/failed or target change sends v2 cancel once; late armed also cancels")
    @MainActor func armedHoldCancelsCleanly() throws {
        let slot = Slot()
        let op = TabsReleaseOperation(id: "op-cancel", startedDocument: UUID(), transport: slot.makeTransport())
        #expect(op.beginHold())
        op.invalidateTarget()
        #expect(slot.notifications.withLock { $0 }.count == 1)

        try slot.setResponse(TabsReleaseResponse(id: "op-cancel", phase: .hold, at: 1_767_100_000_020, state: .armed))
        op.pollResponse()
        #expect(op.wasEverArmed)
        #expect(op.hasSentTerminal)
        let cancelData = try #require(slot.request.withLock { $0 })
        let cancelReq = try JSONDecoder().decode(TabsReleaseRequest.self, from: cancelData)
        #expect(cancelReq == TabsReleaseRequest(id: "op-cancel", phase: .cancel, at: 1_767_100_000_000))
        #expect(slot.notifications.withLock { $0 }.count == 2)
    }

    @Test("Enforces v2 limits: SHA-256 vector, no newlines, <=16 KiB text, rejects v1/v3 and oversized payloads, no notify on write failure")
    @MainActor func enforcesContractLimits() throws {
        let slot = Slot()
        let transport = slot.makeTransport()

        // Known SHA-256 test vector ("hello").
        #expect(TabsReleaseContract.sha256Hex("hello")
            == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")

        // Newline, empty, or >16 KiB release text is refused.
        #expect(TabsReleaseRequest.release(id: "x", at: 1, insertedText: "") == nil)
        #expect(TabsReleaseRequest.release(id: "x", at: 1, insertedText: "line1\nline2") == nil)
        #expect(TabsReleaseRequest.release(id: "x", at: 1, insertedText: String(repeating: "a", count: 16_385)) == nil)
        #expect(TabsReleaseRequest.release(id: "x", at: 1, insertedText: String(repeating: "a", count: 16_384)) != nil)

        // Malformed digest or non-positive length is refused by transport.
        #expect(!transport.send(TabsReleaseRequest(id: "x", phase: .release, at: 1, length: 0, digest: TabsReleaseContract.sha256Hex("a"))))
        #expect(!transport.send(TabsReleaseRequest(id: "x", phase: .release, at: 1, length: 1, digest: "ABC")))
        #expect(!transport.send(TabsReleaseRequest(id: "x", phase: .hold, at: 1, length: 1, digest: nil)))

        // Failed Keychain write never posts Darwin notification.
        slot.writeSucceeds.withLock { $0 = false }
        #expect(!transport.send(TabsReleaseRequest(id: "x", phase: .hold, at: 1)))
        #expect(slot.notifications.withLock { $0 }.isEmpty)
        slot.writeSucceeds.withLock { $0 = true }

        // v1 and v3 responses are ignored.
        try slot.setResponse(TabsReleaseResponse(v: 1, id: "x", phase: .hold, at: 1, state: .armed))
        #expect(transport.readResponse() == nil)
        try slot.setResponse(TabsReleaseResponse(v: 3, id: "x", phase: .hold, at: 1, state: .armed))
        #expect(transport.readResponse() == nil)

        // Oversized (>32 KiB) response payload is ignored.
        slot.response.withLock { $0 = Data(repeating: 0x20, count: TabsReleaseContract.maxPayloadBytes + 1) }
        #expect(transport.readResponse() == nil)
    }
}
#endif
