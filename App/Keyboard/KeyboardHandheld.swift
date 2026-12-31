#if AFTERWORD_OWNER_BUILD
import AfterwordCore
import AfterwordKeyboardKit
import CryptoKit
import Foundation
import Network
import Security

/// The keyboard receives audio only while visible. A receiver needs a separate
/// pairing in this phone's App Group. The iPhone's microphone stays closed.
@MainActor
final class KeyboardHandheld {
    typealias Receipt = @MainActor (HandheldOutcome) -> Void
    typealias Accept = @MainActor (Data, Bool, @escaping Receipt) -> Bool
    struct Target {
        let hold: TabsReleaseOperation?
        let accept: Accept
    }
    typealias Prepare = @MainActor (_ sendToT3: Bool) -> Target?

    private struct Pair: Decodable {
        let address: String
        let handheld: String
        let tokenSHA256: String
        let certificate: String
        let key: String

        func parameters() throws -> NWParameters {
            let bytes = try P256.Signing.PrivateKey(pemRepresentation: key).x963Representation
            let attributes: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            ]
            let body = certificate.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
            guard let der = Data(base64Encoded: body), let cert = SecCertificateCreateWithData(nil, der as CFData),
                  let privateKey = SecKeyCreateWithData(bytes as CFData, attributes as CFDictionary, nil),
                  let identity = SecIdentityCreate(nil, cert, privateKey),
                  let local = sec_identity_create(identity),
                  let ip = IPv4Address(address), HandheldPeer.isAllowed(ipv4: Array(ip.rawValue), allowLoopback: false)
            else { throw CocoaError(.fileReadCorruptFile) }
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let parameters = NWParameters(tls: tls, tcp: tcp)
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: 47_614)
            return parameters
        }
    }

    private let listener: NWListener
    private var transfers: [ObjectIdentifier: Transfer] = [:]

    init?(prepare: @escaping Prepare) {
        guard let directory = KeyboardKitStorage.containerURL,
              let data = try? Data(contentsOf: directory.appendingPathComponent("Library/Application Support/R1Keyboard.json")),
              let pair = try? JSONDecoder().decode(Pair.self, from: data),
              let address = IPv4Address(pair.handheld),
              let listener = try? NWListener(using: pair.parameters()) else { return nil }
        self.listener = listener
        let devices = HandheldDevices(devices: [.init(name: "Rabbit R1", tokenSHA256: pair.tokenSHA256)])
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            MainActor.assumeIsolated {
                guard let self, self.listener === listener,
                      case .hostPort(.ipv4(let peer), _) = connection.endpoint, peer == address
                else { connection.cancel(); return }
                let id = ObjectIdentifier(connection)
                let transfer = Transfer(connection, devices: devices, prepare: prepare) { [weak self] in
                    self?.transfers[id] = nil
                }
                self.transfers[id] = transfer
                transfer.start()
            }
        }
        listener.start(queue: .main)
    }

    func stop() {
        listener.cancel()
        for transfer in Array(transfers.values) { transfer.stop() }
    }

    /// One stream per press. The marker carries only a recording ID, so a lost
    /// receipt cannot insert a second copy, even after an extension restart.
    @MainActor private final class Transfer {
        let connection: NWConnection
        let devices: HandheldDevices
        let prepare: Prepare
        let done: () -> Void
        var parser = HandheldStreamParser()
        var stream: HandheldRecording?
        var target: Target?
        var audio = Data()
        var readyAt = ContinuousClock.now
        var finishing = false
        var timeout: Task<Void, Never>?
        static let receivedKey = "afterword.keyboard.handheld.received"

        init(_ connection: NWConnection, devices: HandheldDevices, prepare: @escaping Prepare, done: @escaping () -> Void) {
            self.connection = connection
            self.devices = devices
            self.prepare = prepare
            self.done = done
        }

        func start() {
            connection.start(queue: .main)
            read()
        }

        func stop() {
            target?.hold?.cancelIfArmed()
            target = nil
            timeout?.cancel()
            connection.cancel()
            done()
        }

        private func send(_ reply: HandheldReply, final: Bool = true) {
            finishing = final
            connection.send(content: reply.encodeLine(), completion: .contentProcessed { [weak self] error in
                MainActor.assumeIsolated {
                    if final || error != nil { self?.stop() }
                }
            })
        }

        private func read() {
            timeout?.cancel()
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { self?.stop() }
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, ended, error in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard let data, !data.isEmpty, error == nil else { self.stop(); return }
                    do {
                        for event in try self.parser.feed(data) {
                            self.consume(event)
                            if self.finishing { return }
                        }
                        if ended { self.stop() } else { self.read() }
                    } catch { self.send(.protocolError) }
                }
            }
        }

        private func consume(_ event: HandheldStreamParser.Event) {
            switch event {
            case .begin(let recording):
                guard devices.device(token: recording.token) != nil else { send(.unauthorized); return }
                if recording.kind == .checkT3 { send(.t3Ready(prepare(false) != nil)); return }
                guard recording.kind == .dictation, recording.offerSend != true else { send(.protocolError); return }
                let seen = KeyboardKitStorage.defaults?.stringArray(forKey: Self.receivedKey) ?? []
                guard !seen.contains(recording.id.uuidString) else {
                    send(.result(.kept(why: "Already received on iPhone")))
                    return
                }
                // Capture the composer while the button is down. A probe, tap or retry never arms it.
                let hold = recording.sendToT3 == true && recording.live == true && recording.ageMs <= 1_500
                guard let destination = prepare(hold) else { send(.busy); return }
                target = destination
                stream = recording
                readyAt = .now
                send(.ready(received: 0), final: false)
            case .audio(let bytes):
                guard stream != nil, audio.count + bytes.count <= 300 * HandheldProtocol.bytesPerSecond
                else { send(.protocolError); return }
                audio.append(bytes)
            case .end(let end):
                guard let stream, let target, end.bytes == audio.count,
                      end.sha256 == SHA256.hash(data: audio).map({ String(format: "%02x", $0) }).joined()
                else { send(.protocolError); return }
                finishing = true
                timeout?.cancel()
                let elapsed = readyAt.duration(to: .now).seconds
                // A retry or a field that appeared only after release may offer Paste, never type.
                let live = stream.live == true && stream.ageMs <= 1_500 && end.releaseToEndMs != nil &&
                    end.afterReadyMs >= -250 && elapsed - end.afterReadyMs / 1_000 <= HandheldDelivery.onTime
                let id = stream.id.uuidString
                let defaults = KeyboardKitStorage.defaults
                var failed = false
                let accepted = target.accept(audio, live) { [weak self, hold = target.hold] result in
                    // If the keyboard couldn't retain the clip, leave the R1's
                    // original eligible for recovery on a future connection.
                    if case .failed = result {
                        failed = true
                        let seen = defaults?.stringArray(forKey: Self.receivedKey) ?? []
                        defaults?.set(seen.filter { $0 != id }, forKey: Self.receivedKey)
                    }
                    if let hold, hold.didSendRelease {
                        Task { [weak self] in
                            let outcome = await hold.handheldReceipt()
                            self?.send(.result(outcome))
                        }
                    } else {
                        hold?.cancelIfArmed()
                        self?.send(.result(result))
                    }
                }
                audio = Data()
                guard accepted else { send(.busy); return }
                self.target = nil
                if !failed {
                    let seen = defaults?.stringArray(forKey: Self.receivedKey) ?? []
                    defaults?.set(Array(seen.suffix(31)) + [id], forKey: Self.receivedKey)
                }
            }
        }
    }
}
#endif
