#if os(macOS) && AFTERWORD_OWNER_BUILD
import AfterwordCore
import AppKit
import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Network
import Security

/// The same local identity that the R1 pinned at USB pairing. Nothing is added to the
/// system trust store or Keychain. The private key never travels over the network.
private enum HandheldWiFi {
    static let port: NWEndpoint.Port = 47_613
    static let tailscalePort: NWEndpoint.Port = 47_614

    struct Tailscale: Decodable {
        let address: String
        // Other TLS clients can pair separately without sharing the R1 credential.
        let devices: [HandheldDevices.Device]?
    }

    static func options(in directory: URL) throws -> NWProtocolTLS.Options {
        let certPEM = try String(contentsOf: directory.appendingPathComponent("studio.pem"), encoding: .utf8)
        let keyPEM = try String(contentsOf: directory.appendingPathComponent("studio-key.pem"), encoding: .utf8)
        let key = try P256.Signing.PrivateKey(pemRepresentation: keyPEM)
        let attributes = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ] as CFDictionary
        let body = certPEM.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: body),
              let cert = SecCertificateCreateWithData(nil, der as CFData),
              let privateKey = SecKeyCreateWithData(key.x963Representation as CFData, attributes, nil),
              let identity = SecIdentityCreate(nil, cert, privateKey),
              let local = sec_identity_create(identity) else { throw CocoaError(.fileReadCorruptFile) }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
        return tls
    }
}

/// A dictation spoken into a handheld microphone: the audio comes from `sink`'s other end instead of this Mac's
/// microphone, and what became of it goes back to the device.
@MainActor
final class MacHandheldDictation {
    let deviceName: String
    /// Set as the controller starts it; takes the device's audio in order.
    var sink: DictationForwardingSink?
    /// The press got here as it happened, so what had the cursor then is where it was going.
    var isLive = true
    var sendToT3 = false
    /// A hold outside T3 types into this app only. Never fall back to it after a failed T3 reservation.
    var cursorHoldPID: pid_t?
    var sendDraft: (@MainActor () async -> HandheldOutcome?)?
    var copyOnly = false
    var reviewDelivery: String?
    var reviewPM: Bool { reviewDelivery != nil }
    var usesCursor: Bool { !copyOnly && !reviewPM }
    var keepPMTraining: (@MainActor () -> Void)?
    /// A reservation in the signed T3 client. This target is never used for system input.
    struct Chat {
        let target: MacDictationTarget
        let separateSpeech: Bool
        let insert: @MainActor (String) async -> String
        let submit: @MainActor () async -> HandheldOutcome?
    }
    var chat: Chat?
    /// Decided as it ends.
    var delivery = HandheldDelivery.insert
    var wasLocked = false
    private var outcome: HandheldOutcome?
    private var waiting: [CheckedContinuation<HandheldOutcome, Never>] = []
    /// Ended by this Mac, not by the device or by its own text: the device sends it again.
    private(set) var wasInterrupted = false

    init(deviceName: String) { self.deviceName = deviceName }

    /// The first outcome is the one that counts.
    func settle(_ outcome: HandheldOutcome) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        waiting.forEach { $0.resume(returning: outcome) }
        waiting = []
    }

    func interrupt() {
        guard outcome == nil else { return }
        wasInterrupted = true
        settle(.failed(why: "Interrupted on the Mac"))
    }

    func result() async -> HandheldOutcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { waiting.append($0) }
    }
}

/// Only a paired TLS microphone may review and confirm a live transcription.
/// Never accept message text from the handheld. Only the last receipt survives a restart.
@MainActor
private final class HandheldPMDesk {
    private struct Receipt: Codable {
        let id: UUID
        let device: String
        let key: String
        var state: String
    }

    private struct Draft {
        let receipt: Receipt
        let text: String
        let expires: ContinuousClock.Instant
        let keep: (@MainActor () -> Void)?
        let decision: Bool
    }

    /// The text stays on the paired Studio. A request can name a card and a
    /// zero-based option or speech part, never arbitrary words to send or speak.
    private struct Reading {
        let id: UUID
        let device: String
        let cards: [HandheldPMCard]
        let hub: Bool
        let expires: ContinuousClock.Instant
        var dotReplyID: UUID? = nil

        func card(_ key: String, for device: String) -> HandheldPMCard? {
            guard self.device == device, .now < expires else { return nil }
            return cards.first(where: { $0.key == key })
        }
    }

    private var reading: Reading?
    private let bridge = HandheldPMBridge()
    private let desktop: MacHandheldDesktop
    private let log: AppLog
    private let socketFolder: URL
    private let receiptURL: URL
    private let reportRoute: URL
    private let incidentFile: URL
    private struct Incident: Codable {
        let id: UUID
        let recording: UUID
        let action: String
        let code: String
        let at: Date
        let elapsedMs: Int
        let build: Int
        var delivered = false
        var notice: HandheldFailureNotice?
        var pending: Bool { notice == .alert && !delivered }

        var summary: String {
            "\(at.ISO8601Format()) · \(action) · \(code) · \(elapsedMs) ms · R1 build \(build) · \(recording.uuidString.prefix(8))"
        }
    }
    private var incidents: [Incident] = []
    private var reporting = false
    private var retryReportsAfter = ContinuousClock.now
    private var choices = Set<String>()
    private var draft: Draft?
    private var last: Receipt?
    private var keepIfAccepted: (@MainActor () -> Void)?
    private var expiry: Task<Void, Never>?

    init(dictationDirectory: URL, log: AppLog) {
        self.log = log
        desktop = MacHandheldDesktop(log: log)
        socketFolder = SharedSpeechExport.macEngineSocketURL(appSupportRoot: dictationDirectory.deletingLastPathComponent())
            .deletingLastPathComponent()
        receiptURL = HandheldDevices.fileURL(dictationDirectory: dictationDirectory)
            .deletingLastPathComponent().appendingPathComponent("last-pm.json")
        let folder = receiptURL.deletingLastPathComponent()
        reportRoute = folder.appendingPathComponent("report-to.json")
        incidentFile = folder.appendingPathComponent("r1-failures.json")
        if let data = try? Data(contentsOf: incidentFile) {
            incidents = (try? JSONDecoder().decode([Incident].self, from: data)) ?? []
        }
        if let data = try? Data(contentsOf: receiptURL) {
            last = try? JSONDecoder().decode(Receipt.self, from: data)
        }
    }

    func start() throws {
        try bridge.start(in: socketFolder)
        deliverReports()
    }

    /// Record failures on the paired Mac. Only an explicitly configured Studio
    /// routes these to T3. Never persist a network request or a reply as a report.
    func report(_ recording: HandheldRecording, code: String, elapsedMs: Int) -> Bool {
        let action = recording.kind == .dictation && recording.sendToT3 == true ? "hold" : recording.kind.rawValue
        // Retrying a transport or re-reading a receipt isn't another press.
        if incidents.contains(where: { $0.recording == recording.id && $0.action == action && $0.code == code }) {
            return true
        }
        let now = Date()
        let at = recording.kind == .incident
            ? min(now, Date(timeIntervalSince1970: recording.startedAt / 1_000)) : now
        var event = Incident(
            id: UUID(), recording: recording.id, action: action, code: code,
            at: at, elapsedMs: elapsedMs, build: recording.appBuild ?? 0
        )
        log.info("R1 failure: \(event.summary)")
        guard FileManager.default.fileExists(atPath: reportRoute.path) else { return false }
        switch recording.kind {
        case .checkT3, .pmList, .pmStatus, .pmBack, .pmTimeout, .pmHidden, .pmSpeak, .pmHub, .pmReply:
            break // Reading availability or closing a review isn't a failed recording.
        case .incident where recording.deviceFault == .editorCheck || recording.deviceFault == .pmConnection:
            break // The handheld also reports failed lookups this way, with no indication of a press.
        default:
            event.notice = HandheldFailureNotice.classify(
                recording: event.recording, at: at, now: now,
                previous: incidents.compactMap { item in
                    item.notice.map { (item.recording, item.at, $0) }
                }
            )
        }
        incidents.append(event)
        guard persistReports() else { incidents.removeLast(); return false }
        deliverReports()
        return true
    }

    private func persistReports() -> Bool {
        do {
            let retained = incidents.dropLast(128).filter(\.pending) + Array(incidents.suffix(128))
            try JSONEncoder().encode(retained).write(to: incidentFile, options: .atomic)
            incidents = retained
            return true
        } catch {
            log.warning("R1 failure: could not save local report")
            return false
        }
    }

    /// Use the receiver's existing connection refresh to resume after either
    /// app restarts. The same command ID survives a lost acknowledgement.
    private func deliverReports() {
        guard !reporting, let event = incidents.first(where: \.pending),
              ContinuousClock.now >= retryReportsAfter, bridge.isConnected, unlocked,
              FileManager.default.fileExists(atPath: reportRoute.path) else { return }
        reporting = true
        Task {
            defer { reporting = false }
            let message = "Three R1 attempts failed within five minutes ending at \(event.at.ISO8601Format()). "
                + "Investigate in the background. Only interrupt the owner if action is needed."
            guard await bridge.request("report", draftId: event.id, text: message)?.state == "accepted",
                  let index = incidents.firstIndex(where: { $0.id == event.id }) else {
                retryReportsAfter = .now + .seconds(15)
                log.info("R1 failure: report waiting for T3, \(event.recording.uuidString.prefix(8))")
                return
            }
            incidents[index].delivered = true
            _ = persistReports()
            log.info("R1 failure: queued in T3, \(event.recording.uuidString.prefix(8))")
        }
    }

    func stop() {
        bridge.stop()
        choices.removeAll()
        reading = nil
        draft = nil
        keepIfAccepted = nil
        expiry?.cancel()
    }

    var unlocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true &&
            session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    private var frontT3: NSRunningApplication? {
        guard unlocked, bridge.isConnected, let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "local.t3tabs.desktop" else { return nil }
        return app
    }

    /// Reserve before accepting any image bytes. Only the paired handheld can get here.
    /// The socket carries a Mac-generated ID, never a file path supplied by a client.
    func receivePhoto(over connection: HandheldConnection) async throws {
        let id = UUID()
        guard let pid = frontT3?.processIdentifier,
              await bridge.request("composer", key: "photo", draftId: id)?.state == "ready",
              frontT3?.processIdentifier == pid else {
            return await connection.send(.photo(.unavailable))
        }
        await connection.send(.ready(received: 0))
        var jpeg = Data()
        while let event = try await connection.next(within: .seconds(8)) {
            switch event {
            case .begin: throw HandheldStreamParser.Failure.invalidLine
            case .audio(let chunk):
                guard jpeg.count + chunk.count <= 4 * 1_024 * 1_024 else {
                    return await connection.send(.protocolError)
                }
                jpeg.append(chunk)
            case .end(let end):
                guard jpeg.count == end.bytes, jpeg.starts(with: [0xff, 0xd8, 0xff]),
                      SHA256.hash(data: jpeg).map({ String(format: "%02x", $0) }).joined() == end.sha256,
                      let image = CGImageSourceCreateWithData(jpeg as CFData, nil),
                      CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete else {
                    return await connection.send(.protocolError)
                }
                guard frontT3?.processIdentifier == pid else { return await connection.send(.photo(.changed)) }
                // Keep large payloads out of the small, latency-sensitive speech control socket.
                let url = socketFolder.appendingPathComponent("r1-\(id.uuidString).jpg")
                try jpeg.write(to: url, options: .withoutOverwriting)
                defer { try? FileManager.default.removeItem(at: url) }
                let reply = await bridge.request("composer", key: "attach", draftId: id)
                let result: HandheldReply.Photo = switch reply?.state {
                case "inserted": .attached
                case "refused", "changed": .changed
                default: .unconfirmed
                }
                log.info("R1 photo: \(result.rawValue), \(jpeg.count) bytes")
                return await connection.send(.photo(result))
            }
        }
    }

    func checkChat(_ id: UUID) async -> Bool {
        guard let app = frontT3 else { return false }
        let reply = await bridge.request("composer", key: "check", draftId: id)
        return reply?.state == "ready" && frontT3?.processIdentifier == app.processIdentifier
    }

    /// Strictly reserves a focused T3 Tabs thread composer for a Mac hotkey hold (`key: "dictate"`).
    /// Never redirects from search boxes, terminals, or embedded browsers (R1's `hold` stays unchanged).
    func reserveHotkeyChat(_ id: UUID) async -> MacHandheldReceiver.HotkeyChatReservation {
        guard let app = frontT3 else { return .targetLost }
        let pid = app.processIdentifier
        let response = await bridge.request("composer", key: "dictate", draftId: id)
        guard frontT3?.processIdentifier == pid else { return .targetLost }
        guard let reply = response, reply.state == "ready", let before = reply.before, let after = reply.after else {
            if let response {
                log.info("Hotkey send: native T3 dictate unavailable, \(response.reason ?? response.state)")
                if response.reason == "background" { return .targetLost }
            }
            return .refused
        }
        let target = MacDictationTarget(
            appBundleID: app.bundleIdentifier, appName: app.localizedName, processID: pid,
            windowTitle: nil, element: nil, isSecure: false, textBefore: before, textAfter: after, selectedText: nil
        )
        return .armed(.init(target: target, separateSpeech: reply.separateSpeech == true, insert: { [weak self] text in
            guard let self, self.frontT3?.processIdentifier == pid else { return "foreground" }
            let reply = await self.bridge.request("composer", key: "insert", draftId: id, text: text)
            if reply?.state == "inserted", reply?.reason == "recording" { return "recordingDraft" }
            if let reason = reply?.reason, reply?.state == "refused" || reply?.state == "changed" {
                self.log.info("Hotkey send: native T3 insert declined, \(reason)")
                return "declined-" + reason
            }
            return reply?.state ?? "unconfirmed"
        }, submit: { nil }))
    }

    func reserveChat(_ id: UUID, hold: Bool, connection: HandheldConnection) async -> MacHandheldDictation.Chat? {
        guard let app = frontT3 else {
            if hold { log.info("R1 send: no native T3 target, connected \(bridge.isConnected), unlocked \(unlocked)") }
            return nil
        }
        let pid = app.processIdentifier
        let response = await bridge.request("composer", key: hold ? "hold" : "draft", draftId: id)
        guard let reply = response, reply.state == "ready", let before = reply.before, let after = reply.after,
              frontT3?.processIdentifier == pid else {
            connection.declined("press", reason: response?.reason)
            log.info("R1 send: native T3 \(hold ? "hold" : "draft") unavailable, \(response?.reason ?? response?.state ?? "no reply")")
            return nil
        }
        let target = MacDictationTarget(
            appBundleID: app.bundleIdentifier, appName: app.localizedName, processID: pid,
            windowTitle: nil, element: nil, isSecure: false, textBefore: before, textAfter: after, selectedText: nil
        )
        return .init(target: target, separateSpeech: reply.separateSpeech == true, insert: { [weak self, weak connection] text in
            guard let self, self.frontT3?.processIdentifier == pid else { return "foreground" }
            let reply = await self.bridge.request("composer", key: "insert", draftId: id, text: text)
            if reply?.state == "inserted", reply?.reason == "recording" { return "recordingDraft" }
            if let reason = reply?.reason, reply?.state == "refused" || reply?.state == "changed" {
                connection?.declined("release", reason: reason)
                self.log.info("R1 send: native T3 insert declined, \(reason)")
                return "declined-" + reason
            }
            return reply?.state ?? "unconfirmed"
        }, submit: { [weak self] in
            guard let self, self.frontT3?.processIdentifier == pid else { return nil }
            let reply = await self.bridge.request("composer", key: "submit", draftId: id)
            if let reason = reply?.reason { self.log.info("R1 send: native T3 confirmation declined, \(reason)") }
            switch reply?.state {
            case "submitted": return .submitted(confirmed: true)
            case nil, "unconfirmed": return .submitted(confirmed: false)
            default: return nil
            }
        })
    }

    func prepare(_ recording: HandheldRecording, device: String, text: String, keep: (@MainActor () -> Void)?) -> Bool {
        guard unlocked, let key = recording.pmKey, last?.id != recording.id else { return false }
        let decision = reading?.hub == true && reading?.card(key, for: device) != nil
        if HandheldPanel.recognizes(key) {
            guard reading?.card(key, for: device)?.state == "ready" else { return false }
        } else {
            guard bridge.isConnected, decision || choices.contains(key) else { return false }
        }
        let receipt = Receipt(id: recording.id, device: device, key: key, state: "unconfirmed")
        draft = Draft(receipt: receipt, text: text, expires: .now + .seconds(120), keep: keep, decision: decision)
        expiry?.cancel()
        expiry = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(120))) != nil else { return }
            self?.draft = nil
            self?.keepIfAccepted = nil
        }
        return true
    }

    private func remember(_ receipt: Receipt) throws {
        try JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
        last = receipt
    }

    func speak(_ request: HandheldRecording, device: String, over connection: HandheldConnection) async {
        guard unlocked, let page = reading, page.id == request.id, let key = request.pmKey,
              let card = page.card(key, for: device), let part = request.part else {
            return await connection.send(.pm(state: "expired", targets: []))
        }
        let parts = card.spokenParts
        guard parts.indices.contains(part),
              let wave = try? await HandheldSpeech.wave(parts[part]), unlocked, reading?.id == page.id else {
            return await connection.send(.pm(state: "unavailable", targets: []))
        }
        await connection.send(.speech(bytes: wave.count, more: part + 1 < parts.count), body: wave)
        await connection.finishSpeech()
    }

    private func readPage(_ request: HandheldRecording, device: String) async -> HandheldReply {
        let hub = request.kind == .pmHub
        if !hub {
            guard let key = request.pmKey else { return .protocolError }
            if let id = request.replyTo,
               last?.id != id || last?.device != device || last?.key != key {
                return .pm(state: "expired", targets: [])
            }
        }
        guard let reply = await bridge.request(hub ? "hub" : "reply", key: request.pmKey,
                                               draftId: hub ? nil : request.replyTo) else {
            return .pm(state: "unavailable", targets: [])
        }
        guard unlocked else { return .pm(state: "locked", targets: []) }
        let cards = reply.cards ?? []
        if reply.state == "ready" {
            reading = Reading(id: request.id, device: device, cards: cards, hub: hub, expires: .now + .seconds(900))
            if !hub, let card = cards.first, card.key == request.pmKey {
                if card.state == "ready" || card.state == "working" { choices.insert(card.key) }
                else { choices.remove(card.key) }
            }
        }
        return .pocket(state: reply.state, cards: cards, next: reply.next, partial: reply.partial ?? false)
    }

    private func saveAnswer(key: String, id: UUID, words: String) async -> HandheldReply {
        guard bridge.isConnected else { return .pm(state: "unavailable", targets: []) }
        // Consume the display before yielding. T3 checks the board and the existing answer
        // again inside the same serialized write it uses for other devices.
        reading = nil
        let result = await bridge.request("answer", key: key, draftId: id, text: words)
        return .pm(state: result?.state ?? "unconfirmed", targets: [])
    }

    func respond(to request: HandheldRecording, device: String) async -> HandheldReply {
        func answer(_ state: String) -> HandheldReply { .pm(state: state, targets: []) }
        guard unlocked else { return answer("locked") }
        if request.kind == .pmReply, let key = request.pmKey, HandheldPanel.recognizes(key) {
            // Only the initial tab selection can reveal Skydive. Polls and
            // Refresh never open it. Other chats still require Last reply.
            let open: Bool
            if key == HandheldPanel.skydive.rawValue {
                open = request.requestsSkydiveOpen
            } else {
                open = request.pageID != nil && reading?.id == request.pageID &&
                    reading?.card(key, for: device)?.options == [HandheldGrok.hello]
            }
            // With Dot dismissed, Refresh should keep the completed answer
            // on this device without reopening the Mac panel.
            let dotID = key == HandheldPanel.dot.rawValue ? request.replyTo : nil
            let cards: [HandheldPMCard]
            if let dotID, reading?.dotReplyID == dotID, let card = reading?.card(key, for: device), card.state == "ready" {
                cards = [card]
            } else {
                cards = await desktop.read(key: key, replyTo: request.replyTo, open: open)
            }
            guard unlocked else { return answer("locked") }
            reading = Reading(id: request.id, device: device, cards: cards, hub: false,
                              expires: .now + .seconds(900), dotReplyID: dotID)
            let service = HandheldPanel(rawValue: key)?.title ?? "Grok"
            log.info("R1 \(service): \(cards.first?.state ?? "unavailable"), \(cards.count) cards")
            return .pocket(state: cards.isEmpty ? "unavailable" : "ready", cards: cards, next: nil, partial: false)
        }
        if request.kind == .pmHub || request.kind == .pmReply {
            return await readPage(request, device: device)
        }
        if request.kind == .pmList {
            guard let reply = await bridge.request("list") else { return answer("unavailable") }
            guard unlocked else { return answer("locked") }
            let targets = reply.targets ?? []
            choices = Set(targets.filter { $0.state == "ready" || $0.state == "working" }.map(\.key))
            return .pm(state: reply.state, targets: targets)
        }
        guard let key = request.pmKey else { return answer("refused") }
        if request.kind == .pmSend, let option = request.option {
            if HandheldPanel.recognizes(key) {
                guard let page = reading, page.id == request.pageID, option == 0,
                      let card = page.card(key, for: device) else { return answer("expired") }
                if key == HandheldPanel.skydive.rawValue {
                    guard card.state == "active", card.options == [HandheldPanel.stopSkydive] else { return answer("expired") }
                    reading = nil
                    return answer(await desktop.stopSkydive())
                }
                guard card.options == [HandheldGrok.hello] else { return answer("expired") }
                reading = nil
                return answer(await desktop.send(key: key, id: request.id, text: HandheldGrok.hello))
            }
            guard let page = reading, page.hub, page.id == request.pageID,
                  let options = page.card(key, for: device)?.options, options.indices.contains(option)
            else { return answer("expired") }
            return await saveAnswer(key: key, id: request.id, words: options[option])
        }
        // A duplicate confirmation can only read the original receipt.
        if var receipt = last, receipt.id == request.id, receipt.device == device, receipt.key == key {
            guard request.kind == .pmStatus,
                  ["accepted", "unconfirmed", "working", "queued", "waiting", "held", "stopped"].contains(receipt.state)
            else { return answer(receipt.state) }
            // A stopped turn can resume. Don't present a cached run state as a fresh observation.
            guard let reply = await bridge.request("status", key: key, draftId: receipt.id),
                  last?.id == receipt.id,
                  ["working", "queued", "needs", "paused", "finished", "joined", "stopped"].contains(reply.state)
            else {
                return answer(["accepted", "unconfirmed"].contains(receipt.state) ? receipt.state : "unavailable")
            }
            receipt.state = reply.state == "needs" ? "waiting" : reply.state == "paused" ? "held" : reply.state
            try? remember(receipt)
            keepIfAccepted?()
            keepIfAccepted = nil
            return answer(receipt.state)
        }
        guard let draft, draft.receipt.id == request.id, draft.receipt.device == device,
              draft.receipt.key == key, .now < draft.expires else { return answer("expired") }
        switch request.kind {
        case .pmBack, .pmHidden, .pmTimeout:
            self.draft = nil
            expiry?.cancel()
            return answer("closed")
        case .pmSend: break
        default: return answer("expired")
        }
        if HandheldPanel.recognizes(key) {
            self.draft = nil
            expiry?.cancel()
            reading = nil
            let state = await desktop.send(key: key, id: request.id, text: draft.text)
            if state == "checking" || state == "started" { draft.keep?() }
            return answer(state)
        }
        guard bridge.isConnected else { return answer("unavailable") }
        if draft.decision {
            self.draft = nil
            expiry?.cancel()
            guard reading?.hub == true, reading?.card(key, for: device) != nil else { return answer("expired") }
            let result = await saveAnswer(key: key, id: request.id, words: draft.text)
            if case .pm("saved", _) = result { draft.keep?() }
            return result
        }
        var receipt = draft.receipt
        // Consume before the first suspension. An interrupted send is never silently retried.
        do { try remember(receipt) } catch { return answer("refused") }
        self.draft = nil
        keepIfAccepted = draft.keep
        let reply = await bridge.request("send", key: key, draftId: receipt.id, text: draft.text)
        if let reply, last?.id == receipt.id, last?.state == "unconfirmed" {
            receipt.state = reply.state
            try? remember(receipt)
            if ["accepted", "working", "queued", "finished", "joined", "stopped"].contains(reply.state) {
                keepIfAccepted?()
                keepIfAccepted = nil
            }
        }
        if let last, last.id == receipt.id { return answer(last.state) }
        return answer(receipt.state)
    }
}

/// Listens for USB-paired Wi-Fi and tailnet microphones (docs/HANDHELD_MICROPHONE.md). A held button's audio becomes a dictation in
/// `MacDictationController`, as if the hotkey had been held; a clicked one a recording in the library.
///
/// Nothing listens until a device is paired, and only this Mac's hotkey owner does.
@MainActor
final class MacHandheldReceiver {
    /// Saves a finished note's audio under this ID, once however often it is asked. Returns when it is in the library.
    typealias SaveNote = @MainActor (_ audio: URL, _ id: UUID, _ recordedAt: Date) async throws -> Void

    private weak var controller: MacDictationController?
    private let pmDesk: HandheldPMDesk
    private struct TypedDraft {
        let id: UUID
        let device: String
        let expires: ContinuousClock.Instant
        let send: @MainActor () async -> HandheldOutcome?
    }
    private var typedDraft: TypedDraft?
    private let devicesURL: URL
    private let incomingURL: URL
    private let port: NWEndpoint.Port
    private let log: AppLog
    private let saveNote: SaveNote
    /// The legacy TCP pairing never authorizes a TLS command or vice versa.
    private enum Route: String, Sendable {
        case tailnet, wifi, tailscaleTLS
        var usesTLS: Bool { self != .tailnet }
        var logName: String { self == .tailscaleTLS ? "R1 Tailscale" : "R1 Wi-Fi" }
    }
    private var tailscaleAddress: IPv4Address?
    private var listeners: [Route: NWListener] = [:]
    private var paired: [Route: HandheldDevices] = [:]
    private var modified: [Route: Date] = [:]
    private var reportedFailure: Set<Route> = []
    private var wifiDirectory: URL { incomingURL.deletingLastPathComponent().appendingPathComponent("wifi", isDirectory: true) }
    /// The last results, by recording: a device that lost the answer asks again and must not be typed twice.
    private var results: [(id: UUID, outcome: HandheldOutcome)] = []
    /// Being received now; a device that reconnects takes over from its own dead connection.
    private var active: [UUID: HandheldConnection] = [:]

    init(controller: MacDictationController, dictationDirectory: URL, log: AppLog, saveNote: @escaping SaveNote) {
        self.controller = controller
        pmDesk = HandheldPMDesk(dictationDirectory: dictationDirectory, log: log)
        self.log = log
        self.saveNote = saveNote
        devicesURL = HandheldDevices.fileURL(dictationDirectory: dictationDirectory)
        incomingURL = devicesURL.deletingLastPathComponent().appendingPathComponent("incoming", isDirectory: true)
        var port = HandheldProtocol.port
        #if DEBUG
        // A test copy beside the owner's app can't have its port.
        port = ProcessInfo.processInfo.environment["AFTERWORD_HANDHELD_PORT"].flatMap(UInt16.init) ?? port
        #endif
        self.port = NWEndpoint.Port(rawValue: port)!
    }

    /// Called every couple of seconds. Pairing and removal need no app restart.
    /// `r1-pm.sock` stays listening in personal builds whenever Mac dictation is active so T3 Tabs
    /// desktop can connect for Mac hotkey release-to-send even on Macs without a paired R1.
    func refresh(mayListen: Bool) {
        guard mayListen else { stop(); return }
        refresh(.tailnet, marker: devicesURL)
        refresh(.wifi, marker: wifiDirectory.appendingPathComponent("r1.sha256"))
        refresh(.tailscaleTLS, marker: wifiDirectory.appendingPathComponent("tailscale.json"))
        try? pmDesk.start()
    }

    enum HotkeyChatReservation {
        case armed(MacHandheldDictation.Chat)
        case refused
        case targetLost
    }

    var isUnlocked: Bool { pmDesk.unlocked }

    func reserveHotkeyChat(_ id: UUID) async -> HotkeyChatReservation {
        await pmDesk.reserveHotkeyChat(id)
    }

    private func refresh(_ route: Route, marker: URL) {
        let date = (try? marker.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if modified[route] != date {
            modified[route] = date
            listeners.removeValue(forKey: route)?.cancel()
            switch route {
            case .tailnet: paired[route] = HandheldDevices.load(from: marker)
            case .tailscaleTLS:
                paired[route] = nil
                tailscaleAddress = nil
                if let data = try? Data(contentsOf: marker),
                   let config = try? JSONDecoder().decode(HandheldWiFi.Tailscale.self, from: data),
                   let address = IPv4Address(config.address),
                   HandheldPeer.isAllowed(ipv4: Array(address.rawValue), allowLoopback: false) {
                    tailscaleAddress = address
                    paired[route] = HandheldDevices(devices: config.devices ?? [])
                }
            case .wifi:
                paired[route] = nil
                if let digest = try? Data(contentsOf: marker), digest.count == 32 {
                    paired[route] = HandheldDevices(devices: [
                        .init(name: "Rabbit R1", tokenSHA256: digest.map { String(format: "%02x", $0) }.joined())
                    ])
                }
            }
            log.info("Handheld microphones on \(route.rawValue): \(paired[route]?.devices.count ?? 0)")
        }
        let sharesWiFiPairing = route == .tailscaleTLS && tailscaleAddress != nil && paired[.wifi]?.devices.isEmpty == false
        guard sharesWiFiPairing || paired[route]?.devices.isEmpty == false else {
            listeners.removeValue(forKey: route)?.cancel()
            return
        }
        if listeners[route] == nil { listen(route) }
    }

    func stop() {
        typedDraft = nil
        pmDesk.stop()
        listeners.values.forEach { $0.cancel() }
        listeners.removeAll()
        active.values.forEach { $0.drop() }
    }

    private func listen(_ route: Route) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3
        let listenPort = switch route {
        case .tailnet: port
        case .wifi: HandheldWiFi.port
        case .tailscaleTLS: HandheldWiFi.tailscalePort
        }
        do {
            let tls = route.usesTLS ? try HandheldWiFi.options(in: wifiDirectory) : nil
            let parameters = NWParameters(tls: tls, tcp: tcp)
            parameters.allowLocalEndpointReuse = true
            if route == .wifi {
                parameters.requiredInterfaceType = .wifi
                parameters.acceptLocalOnly = true
            } else if route == .tailscaleTLS {
                guard let tailscaleAddress else { return }
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(tailscaleAddress), port: listenPort)
            }
            let listener = try NWListener(using: parameters, on: route == .tailscaleTLS ? .any : listenPort)
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.listeners[route] === listener,
                          route == .wifi || Self.isAllowed(connection.endpoint, allowLoopback: route == .tailnet)
                    else { return connection.cancel() }
                    let handheld = HandheldConnection(connection)
                    Task { await self.serve(handheld, route: route) }
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.listeners[route] === listener else { return }
                    switch state {
                    case .ready:
                        self.reportedFailure.remove(route)
                        self.log.info("Handheld microphone receiver listening on port \(listenPort) (\(route.rawValue))")
                    case .failed(let error):
                        if self.reportedFailure.insert(route).inserted {
                            self.log.warning("Handheld microphone \(route.rawValue) stopped: \(error)")
                        }
                        listener.cancel()
                        self.listeners[route] = nil
                    default: break
                    }
                }
            }
            listeners[route] = listener
            listener.start(queue: .main)
        } catch {
            if reportedFailure.insert(route).inserted {
                log.warning("Handheld microphone \(route.rawValue) could not start: \(error.localizedDescription)")
            }
        }
    }

    private static func isAllowed(_ endpoint: NWEndpoint, allowLoopback: Bool) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        return switch host {
        case .ipv4(let address): HandheldPeer.isAllowed(ipv4: Array(address.rawValue), allowLoopback: allowLoopback)
        case .ipv6(let address): HandheldPeer.isAllowed(ipv6: Array(address.rawValue), allowLoopback: allowLoopback)
        default: false
        }
    }

    // MARK: - One connection

    private func serve(_ connection: HandheldConnection, route: Route) async {
        let opened = ProcessInfo.processInfo.systemUptime
        var pairedR1: HandheldRecording?
        defer {
            connection.close()
            if let recording = pairedR1 {
                let code = connection.lastReply.map {
                    $0.failureCode(hold: recording.sendToT3 == true, pmKey: recording.pmKey)
                } ?? "connectionLost"
                if let code {
                    _ = pmDesk.report(recording, code: connection.decline ?? code,
                                      elapsedMs: Int((ProcessInfo.processInfo.systemUptime - opened) * 1_000))
                }
            }
        }
        do {
            // The Mac's own opening line has a few seconds to arrive; after that the audio sets the pace.
            guard case .begin(let recording)? = try await connection.next(within: .seconds(20)) else { return }
            let shared = route == .tailscaleTLS ? paired[.wifi] : nil
            guard let device = shared?.device(token: recording.token) ?? paired[route]?.device(token: recording.token) else {
                log.warning("Handheld microphone refused: unknown token")
                return await connection.send(.unauthorized)
            }
            let event = "\(recording.kind.rawValue) \(recording.id.uuidString.prefix(8))"
            if recording.kind == .incident {
                guard route.usesTLS, device.name == "Rabbit R1", let fault = recording.deviceFault else {
                    return await connection.send(.protocolError)
                }
                let saved = pmDesk.report(recording, code: fault.rawValue, elapsedMs: 0)
                return await connection.send(.result(saved ? .saved : .failed(why: "Reporting unavailable")))
            }
            if route.usesTLS && device.name == "Rabbit R1" { pairedR1 = recording }
            if HandheldPanel.recognizes(recording.pmKey), pairedR1 == nil { return await connection.send(.unauthorized) }
            if route.usesTLS {
                log.info("\(route.logName): \(event), build \(recording.appBuild ?? 0)")
            }
            switch recording.kind {
            case .photo:
                guard pairedR1 != nil, recording.sendToT3 != true, recording.offerSend != true else {
                    return await connection.send(.unauthorized)
                }
                return try await pmDesk.receivePhoto(over: connection)
            case .sendDraft:
                guard route.usesTLS, let draft = typedDraft, draft.id == recording.id,
                      draft.device == device.tokenSHA256, .now < draft.expires else {
                    log.info("\(route.logName): \(event) expired")
                    return await connection.send(.result(.kept(why: "Draft only")))
                }
                typedDraft = nil // Consume before awaiting the editor. Never type again or retry a press.
                let outcome = await draft.send() ?? .kept(why: "Draft only")
                switch outcome {
                case .submitted(let confirmed): log.info("\(route.logName): \(event) \(confirmed ? "sent" : "unconfirmed")")
                default: log.info("\(route.logName): \(event) left in editor")
                }
                return await connection.send(.result(outcome))
            case .pmSpeak:
                guard route.usesTLS, device.name == "Rabbit R1" else { return await connection.send(.unauthorized) }
                return await pmDesk.speak(recording, device: device.tokenSHA256, over: connection)
            case .pmList, .pmSend, .pmStatus, .pmBack, .pmHidden, .pmTimeout, .pmReply, .pmHub:
                guard route.usesTLS else { return await connection.send(.unauthorized) }
                if recording.kind == .pmHub || recording.kind == .pmReply {
                    guard device.name == "Rabbit R1" else { return await connection.send(.unauthorized) }
                }
                let answer = await pmDesk.respond(to: recording, device: device.tokenSHA256)
                if case .pm(let state, _) = answer { log.info("\(route.logName): \(event) \(state)") }
                if case .pocket(let state, let cards, _, _) = answer {
                    log.info("\(route.logName): \(event) \(state), \(cards.count) cards")
                }
                return await connection.send(answer)
            case .pm:
                guard route.usesTLS, recording.pmKey != nil else { return await connection.send(.unauthorized) }
            default: break
            }
            typedDraft = nil
            // The same recording again means its earlier connection is dead. If it got as far as its text, that is
            // about to be the answer.
            while let stale = active[recording.id] {
                stale.drop()
                await stale.finished()
            }
            if let known = results.first(where: { $0.id == recording.id }) {
                return await connection.send(.result(known.outcome))
            }
            active[recording.id] = connection
            defer {
                if active[recording.id] === connection { active[recording.id] = nil }
                connection.markFinished()
            }
            switch recording.kind {
            case .checkT3:
                if route.usesTLS, controller?.handheldAvailable == true, await pmDesk.checkChat(recording.id) {
                    log.info("R1 send: T3 verified its own chat editor")
                    return await connection.send(.t3Ready(true))
                }
                if route.usesTLS, recording.earlyBlock == true, MacDictationPermissions.isSecureInputActive {
                    log.info("R1 send: Secure Input active at mode selection")
                    return await connection.send(.result(.blocked))
                }
                log.info("R1 send: no native T3 editor at mode selection")
                await connection.send(.t3Ready(false))
            case .incident, .photo, .sendDraft, .pmList, .pmSend, .pmStatus, .pmBack, .pmHidden, .pmTimeout,
                 .pmHub, .pmReply, .pmSpeak: return
            case .dictation, .copy, .pm: try await dictate(recording, from: device, over: connection, route: route)
            case .note: try await receiveNote(recording, from: device, over: connection)
            }
        } catch is HandheldStreamParser.Failure {
            log.warning("Handheld microphone sent something unreadable")
            await connection.send(.protocolError)
        } catch {
            // The device went away; it still has the recording and sends it again.
        }
    }

    private func finish(_ id: UUID, _ outcome: HandheldOutcome, over connection: HandheldConnection) async {
        if case .failed = outcome {} else { results = (results + [(id, outcome)]).suffix(100) }
        await connection.send(.result(outcome))
    }

    // MARK: - Dictation

    private func dictate(
        _ recording: HandheldRecording, from device: HandheldDevices.Device, over connection: HandheldConnection, route: Route
    ) async throws {
        let opened = ProcessInfo.processInfo.systemUptime
        let dictation = MacHandheldDictation(deviceName: device.name)
        dictation.isLive = recording.live != false && recording.ageMs <= 1_500
        dictation.copyOnly = recording.kind == .copy
        if recording.kind == .pm {
            dictation.reviewDelivery = HandheldPanel.delivery(recording.pmKey) ?? "t3-pm"
            dictation.isLive = dictation.isLive && recording.live == true
        }
        dictation.sendToT3 = recording.kind == .dictation && dictation.isLive && recording.live == true && recording.sendToT3 == true
        let offerSend = recording.kind == .dictation && dictation.isLive && recording.live == true
            && recording.offerSend == true && !dictation.sendToT3
        if route.usesTLS, dictation.sendToT3, pmDesk.unlocked,
           let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
           bundle != "local.t3tabs.desktop" {
            dictation.cursorHoldPID = app.processIdentifier
        } else if route.usesTLS, dictation.sendToT3 || offerSend {
            dictation.chat = await pmDesk.reserveChat(recording.id, hold: dictation.sendToT3, connection: connection)
        }
        // Secure Input is desktop-wide. Only an editor verified by the foreground T3
        // app has a separate delivery path. System input keeps its full protection.
        if dictation.chat != nil {
            log.info("R1 send: reserved native T3 editor, Secure Input \(MacDictationPermissions.isSecureInputActive)")
        } else if route.usesTLS, recording.canRefuseLiveInput, MacDictationPermissions.isSecureInputActive, pmDesk.unlocked {
            log.info("R1 send: Secure Input already on at press, stopped before audio")
            return await finish(recording.id, .blocked, over: connection)
        }
        let age = recording.ageMs / 1_000 + (ProcessInfo.processInfo.systemUptime - opened)
        guard let controller, controller.startHandheld(dictation, pressed: age), let sink = dictation.sink else {
            return await connection.send(.busy)
        }
        var hasEnded = false
        // Cut off before the end: nothing is typed, and the device sends the whole of it again.
        defer { if !hasEnded { controller.cancelHandheld(dictation) } }
        let ready = ContinuousClock.now
        await connection.send(.ready(received: 0))
        var received = 0
        var digest = SHA256()
        while let event = try await connection.next() {
            switch event {
            case .begin: throw HandheldStreamParser.Failure.invalidLine
            case .audio(let pcm):
                received += pcm.count
                digest.update(data: pcm)
                let samples = HandheldAudio.samples(pcm)
                sink.append(samples)
                controller.showHandheldLevel(HandheldAudio.level(samples), of: dictation)
                if dictation.wasInterrupted { return await connection.send(.busy) }
            case .end(let end):
                guard end.bytes == received, digest.finalize().map({ String(format: "%02x", $0) }).joined() == end.sha256
                else { throw HandheldStreamParser.Failure.invalidLine }
                let elapsed = Self.since(ready, end)
                dictation.isLive = dictation.isLive && end.acceptsRelease(of: recording, paired: route.usesTLS, elapsed: elapsed)
                hasEnded = true
                if let tail = end.releaseToEndMs, let readyWait = end.readyWaitMs {
                    log.info("R1 send: device release to final write \(tail) ms, initial ready wait \(readyWait) ms, release vs ready \(end.afterReadyMs) ms")
                }
                controller.finishHandheld(
                    dictation, released: elapsed, durationMs: received * 1_000 / HandheldProtocol.bytesPerSecond
                )
                let outcome = await dictation.result()
                if dictation.wasInterrupted { return await connection.send(.busy) }
                if case .pmDraft(let text) = outcome {
                    let review = pmDesk.prepare(recording, device: device.tokenSHA256, text: text, keep: dictation.keepPMTraining)
                    log.info("\(route.logName): pm \(recording.id.uuidString.prefix(8)) \(review ? "review ready" : "kept")")
                    let kept = HandheldOutcome.kept(why: HandheldPanel.recognizes(recording.pmKey) ? "Question in Afterword" : "PM draft in Afterword")
                    results = (results + [(recording.id, kept)]).suffix(100)
                    return await connection.send(.result(review ? outcome : kept))
                }
                if case .inserted(let app) = outcome, let send = dictation.sendDraft {
                    let id = recording.id
                    typedDraft = TypedDraft(id: id, device: device.tokenSHA256, expires: .now + .seconds(9), send: send)
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(9))
                        if self?.typedDraft?.id == id { self?.typedDraft = nil }
                    }
                    // A reconnect can recover the original receipt but cannot arm a second send.
                    results = (results + [(id, outcome)]).suffix(100)
                    log.info("\(route.logName): dictation \(id.uuidString.prefix(8)) typed, second click available")
                    return await connection.send(.typedDraft(app: app))
                }
                return await finish(recording.id, outcome, over: connection)
            }
        }
    }

    // MARK: - Notes

    /// The audio goes to a raw file as it arrives, so a dropped connection resumes where it stopped, and into the
    /// library once all of it is here and its SHA-256 matches. The device keeps its own copy until then.
    private func receiveNote(
        _ recording: HandheldRecording, from device: HandheldDevices.Device, over connection: HandheldConnection
    ) async throws {
        let partial = incomingURL.appendingPathComponent("\(recording.id.uuidString).pcm")
        let file: FileHandle
        var received: Int
        do {
            try FileManager.default.createDirectory(
                at: incomingURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            if !FileManager.default.fileExists(atPath: partial.path) {
                FileManager.default.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            file = try FileHandle(forUpdating: partial)
            received = Int(try file.seekToEnd()) & ~1
            try file.truncate(atOffset: UInt64(received))
        } catch {
            return await finish(recording.id, .failed(why: error.localizedDescription), over: connection)
        }
        defer { try? file.close() }
        let ready = ContinuousClock.now
        await connection.send(.ready(received: received))
        while let event = try await connection.next() {
            switch event {
            case .begin: throw HandheldStreamParser.Failure.invalidLine
            case .audio(let pcm):
                do {
                    try file.write(contentsOf: pcm)
                } catch {
                    return await finish(recording.id, .failed(why: error.localizedDescription), over: connection)
                }
                received += pcm.count
            case .end(let end):
                guard received > 0 else {
                    try? FileManager.default.removeItem(at: partial)
                    return await finish(recording.id, .empty, over: connection)
                }
                // Off the main thread, where the hotkey's event tap runs: an hour is over 100 MB.
                let digest = await Task.detached { try? AudioDigest.sha256Hex(fileURL: partial) }.value
                guard end.bytes == received, digest == end.sha256.lowercased() else {
                    // What is here isn't what was recorded: start this one again from nothing.
                    try? FileManager.default.removeItem(at: partial)
                    log.warning("Handheld note \(recording.id) didn't match its checksum; asking for it again")
                    return await connection.send(.busy)
                }
                let duration = Double(received) / Double(HandheldProtocol.bytesPerSecond)
                // By this Mac's clock, whatever the device's says.
                let recordedAt = Date(timeIntervalSinceNow: -(Self.since(ready, end) + duration))
                let outcome = await save(partial, id: recording.id, recordedAt: recordedAt)
                if outcome == .saved {
                    try? FileManager.default.removeItem(at: partial)
                    log.info("Handheld note from \(device.name) saved: \(received / HandheldProtocol.bytesPerSecond) s")
                }
                return await finish(recording.id, outcome, over: connection)
            }
        }
    }

    /// Seconds since the button was let go: at least as long as it really is.
    private static func since(_ ready: ContinuousClock.Instant, _ end: HandheldEnd) -> TimeInterval {
        max(0, (ContinuousClock.now - ready) / .seconds(1) - end.afterReadyMs / 1_000)
    }

    private func save(_ pcm: URL, id: UUID, recordedAt: Date) async -> HandheldOutcome {
        // Lossless: the device's own samples in a container the library keeps as it is.
        let audio = pcm.deletingPathExtension().appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: audio) }
        do {
            try await Task.detached(priority: .userInitiated) { try Self.writeCAF(from: pcm, to: audio) }.value
            try await saveNote(audio, id, recordedAt)
            return .saved
        } catch {
            log.error("Handheld note \(id) could not be saved: \(error)")
            return .failed(why: error.localizedDescription)
        }
    }

    nonisolated private static func writeCAF(from pcm: URL, to destination: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        let source = try FileHandle(forReadingFrom: pcm)
        defer { try? source.close() }
        let file = try AVAudioFile(
            forWriting: destination, settings: AudioCaptureConfiguration.voiceDefault.avAudioRecorderConstantBitrateCAFSettings(),
            commonFormat: .pcmFormatInt16, interleaved: true
        )
        while try autoreleasepool(invoking: {
            guard let data = try source.read(upToCount: 1 << 18), !data.isEmpty else { return false }
            let frames = AVAudioFrameCount(data.count / 2)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
                  let channel = buffer.int16ChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
            data.withUnsafeBytes { UnsafeMutableRawPointer(channel).copyMemory(from: $0.baseAddress!, byteCount: Int(frames) * 2) }
            buffer.frameLength = frames
            try file.write(from: buffer)
            return true
        }) {}
        file.close()
    }
}

/// One device's connection as a sequence of events, read only as fast as they are used.
@MainActor
private final class HandheldConnection {
    private(set) var lastReply: HandheldReply?
    private(set) var decline: String?

    func declined(_ stage: String, reason: String?) {
        guard let reason, ["background", "timeout", "overlay", "otherInput", "editor", "question",
                           "missing", "thread", "text", "caret", "attachments"].contains(reason) else { return }
        decline = stage + "-" + reason
    }

    private let connection: NWConnection
    private var parser = HandheldStreamParser()
    private var events: [HandheldStreamParser.Event] = []
    private var isFinished = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ connection: NWConnection) {
        self.connection = connection
        connection.start(queue: .main)
    }

    /// nil once the device has closed its side.
    func next(within limit: Duration? = nil) async throws -> HandheldStreamParser.Event? {
        let timeout = limit.map { limit in
            Task { [connection] in
                if (try? await Task.sleep(for: limit)) != nil { connection.cancel() }
            }
        }
        defer { timeout?.cancel() }
        while events.isEmpty {
            guard let data = try await receive() else { return nil }
            events = try parser.feed(data)
        }
        return events.removeFirst()
    }

    private func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 17) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: isComplete ? nil : Data())
                }
            }
        }
    }

    func send(_ reply: HandheldReply, body: Data? = nil) async {
        lastReply = reply
        var payload = reply.encodeLine()
        if let body { payload.append(body) }
        await withCheckedContinuation { continuation in
            connection.send(content: payload, completion: .contentProcessed { _ in continuation.resume() })
        }
    }

    /// A WAV can be larger than the TCP send buffer. The R1 closes its end after
    /// reading the advertised bytes. Cancelling as soon as the local write returns
    /// can cut off the last TLS records on a slower connection.
    func finishSpeech() async {
        let timeout = Task { [connection] in
            if (try? await Task.sleep(for: .seconds(8))) != nil { connection.cancel() }
        }
        defer { timeout.cancel() }
        _ = try? await receive()
    }

    /// What was sent still goes out first.
    func close() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in
            connection.cancel()
        })
    }

    /// The other end is gone; nothing left to say to it.
    func drop() { connection.cancel() }

    func markFinished() {
        isFinished = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func finished() async {
        if !isFinished { await withCheckedContinuation { waiting.append($0) } }
    }
}
#endif
