#if !AFTERWORD_DISTRIBUTION
import CoreFoundation
import CryptoKit
import Foundation
import Security

/// One-shot release-to-send exchange (v2) between the Afterword iOS keyboard and the owner's
/// T3 Tabs app over a dedicated shared Keychain access group
/// (`$(AppIdentifierPrefix)com.kmedved.afterword.tabs-release`).
///
/// Personal builds only (`AFTERWORD_OWNER_BUILD`). Never shares raw dictation text, drafts,
/// audio, credentials, or either app's private Keychain / App Group.
public enum TabsReleaseContract {
    public static let version = 2
    public static let service = "com.kmedved.afterword.tabs-release"
    public static let requestAccount = "request"
    public static let responseAccount = "response"
    public static let maxPayloadBytes = 32 * 1024
    public static let maxTextBytes = 16 * 1024
    public static let requestNotification = "com.kmedved.afterword.shared-speech.tabs-release.request"
    public static let responseNotification = "com.kmedved.afterword.shared-speech.tabs-release.response"

    /// Resolves `<TeamPrefix>.com.kmedved.afterword.tabs-release` from the bundle's expanded
    /// `$(AppIdentifierPrefix)` Info.plist entry.
    public static func accessGroup(bundle: Bundle = .main) -> String? {
        guard let prefix = bundle.object(forInfoDictionaryKey: "AfterwordAppIdentifierPrefix") as? String,
              !prefix.isEmpty, !prefix.contains("$(") else { return nil }
        return prefix.hasSuffix(".") ? prefix + service : "\(prefix).\(service)"
    }

    /// Lowercase 64-character hex SHA-256 of the exact UTF-8 bytes of `text` (no normalization).
    public static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { byte in
            let hi = Self.hexChars[Int(byte >> 4)]
            let lo = Self.hexChars[Int(byte & 0x0f)]
            return String([hi, lo])
        }.joined()
    }

    private static let hexChars: [Character] = Array("0123456789abcdef")

    public static func isValidDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
        }
    }
}

public enum TabsReleasePhase: String, Codable, Equatable, Sendable {
    case hold
    case release
    case cancel
}

public enum TabsReleaseState: String, Codable, Equatable, Sendable {
    case armed
    case refused
    case submitted
    case changed
    case unconfirmed
    case cancelled
}

/// Wire v2 request (`request` account). Never carries raw dictated text; `release` carries only
/// the exact inserted string's UTF-16 code-unit length and SHA-256 hex digest of its UTF-8 bytes.
public struct TabsReleaseRequest: Codable, Equatable, Sendable {
    public let v: Int
    public let id: String
    public let phase: TabsReleasePhase
    public let at: Int64
    public let length: Int?
    public let digest: String?

    public init(id: String, phase: TabsReleasePhase, at: Int64, length: Int? = nil, digest: String? = nil) {
        self.v = TabsReleaseContract.version
        self.id = id
        self.phase = phase
        self.at = at
        self.length = length
        self.digest = digest
    }

    /// Builds a validated `release` request from the exact string inserted via `insertText(_:)`.
    public static func release(id: String, at: Int64, insertedText: String) -> TabsReleaseRequest? {
        guard !id.isEmpty, !insertedText.isEmpty,
              !insertedText.contains(where: \.isNewline),
              insertedText.utf8.count <= TabsReleaseContract.maxTextBytes else { return nil }
        let utf16Length = insertedText.utf16.count
        guard utf16Length > 0 else { return nil }
        return TabsReleaseRequest(
            id: id,
            phase: .release,
            at: at,
            length: utf16Length,
            digest: TabsReleaseContract.sha256Hex(insertedText)
        )
    }
}

public struct TabsReleaseResponse: Codable, Equatable, Sendable {
    public let v: Int
    public let id: String
    public let phase: TabsReleasePhase
    public let at: Int64
    public let state: TabsReleaseState
    public let reason: String?

    public init(v: Int = TabsReleaseContract.version, id: String, phase: TabsReleasePhase, at: Int64,
                state: TabsReleaseState, reason: String? = nil) {
        self.v = v
        self.id = id
        self.phase = phase
        self.at = at
        self.state = state
        self.reason = reason
    }
}

/// Scoped Keychain item read/write in the dedicated `com.kmedved.afterword.tabs-release` access
/// group: local, non-synchronizing, `WhenUnlockedThisDeviceOnly`, update-or-add only (no global
/// searches or deletions).
public enum TabsReleaseKeychain {
    public static func write(_ data: Data, accessGroup: String, account: String) -> Bool {
        guard !accessGroup.isEmpty, !account.isEmpty,
              !data.isEmpty, data.count <= TabsReleaseContract.maxPayloadBytes else { return false }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccessGroup: accessGroup,
            kSecAttrService: TabsReleaseContract.service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: kCFBooleanFalse as Any,
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }

        var addItem = query
        addItem[kSecValueData] = data
        addItem[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(addItem as CFDictionary, nil)
        if addStatus == errSecSuccess { return true }
        if addStatus == errSecDuplicateItem {
            return SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecSuccess
        }
        return false
    }

    public static func read(accessGroup: String, account: String) -> Data? {
        guard !accessGroup.isEmpty, !account.isEmpty else { return nil }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccessGroup: accessGroup,
            kSecAttrService: TabsReleaseContract.service,
            kSecAttrAccount: account,
            kSecAttrSynchronizable: kCFBooleanFalse as Any,
            kSecReturnData: kCFBooleanTrue as Any,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              !data.isEmpty, data.count <= TabsReleaseContract.maxPayloadBytes else {
            return nil
        }
        return data
    }
}

/// Keychain item transport + Darwin notifier for the v2 `tabs-release` exchange.
public struct TabsReleaseTransport: Sendable {
    private let writeRequestData: @Sendable (Data) -> Bool
    private let readResponseData: @Sendable () -> Data?
    private let postNotification: @Sendable (String) -> Void
    private let nowMs: @Sendable () -> Int64

    public init(
        accessGroup: String,
        postNotification: @escaping @Sendable (String) -> Void = Self.postDarwinNotification,
        nowMs: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) }
    ) {
        self.writeRequestData = { data in
            TabsReleaseKeychain.write(data, accessGroup: accessGroup, account: TabsReleaseContract.requestAccount)
        }
        self.readResponseData = {
            TabsReleaseKeychain.read(accessGroup: accessGroup, account: TabsReleaseContract.responseAccount)
        }
        self.postNotification = postNotification
        self.nowMs = nowMs
    }

    public init(
        writeRequestData: @escaping @Sendable (Data) -> Bool,
        readResponseData: @escaping @Sendable () -> Data?,
        postNotification: @escaping @Sendable (String) -> Void = Self.postDarwinNotification,
        nowMs: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) }
    ) {
        self.writeRequestData = writeRequestData
        self.readResponseData = readResponseData
        self.postNotification = postNotification
        self.nowMs = nowMs
    }

    /// Validates, writes the `request` Keychain item, and posts the Darwin notification only after
    /// the write succeeds.
    @discardableResult
    public func send(_ request: TabsReleaseRequest) -> Bool {
        guard request.v == TabsReleaseContract.version, !request.id.isEmpty else { return false }
        if request.phase == .release {
            guard let length = request.length, length > 0,
                  let digest = request.digest, TabsReleaseContract.isValidDigest(digest) else { return false }
        } else if request.length != nil || request.digest != nil {
            return false
        }
        guard let data = try? JSONEncoder().encode(request),
              !data.isEmpty, data.count <= TabsReleaseContract.maxPayloadBytes else { return false }
        guard writeRequestData(data) else { return false }
        postNotification(TabsReleaseContract.requestNotification)
        return true
    }

    /// Reads and validates the `response` Keychain item, ignoring unknown versions, missing fields,
    /// or oversized payloads.
    public func readResponse() -> TabsReleaseResponse? {
        guard let data = readResponseData(),
              !data.isEmpty, data.count <= TabsReleaseContract.maxPayloadBytes,
              let response = try? JSONDecoder().decode(TabsReleaseResponse.self, from: data),
              response.v == TabsReleaseContract.version, !response.id.isEmpty else {
            return nil
        }
        return response
    }

    public func currentTimestampMs() -> Int64 { nowMs() }

    public static func postDarwinNotification(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString),
            nil, nil, true
        )
    }
}

/// Observes the Darwin notification posted by T3 Tabs after updating the `response` Keychain item.
public final class TabsReleaseResponseObserver: @unchecked Sendable {
    private let name: String
    private let onNotify: @Sendable () -> Void

    public init(name: String = TabsReleaseContract.responseNotification, onNotify: @escaping @Sendable () -> Void) {
        self.name = name
        self.onNotify = onNotify
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                Unmanaged<TabsReleaseResponseObserver>.fromOpaque(observer).takeUnretainedValue().onNotify()
            },
            name as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            CFNotificationName(name as CFString),
            nil
        )
    }
}

/// Tracks one Dictate-key hold's release-to-send lifecycle in the iOS keyboard.
///
/// Guarantees:
/// - At most one terminal message (`release` or `cancel`) per operation ID.
/// - `release` is sent ONLY after `armed` was received for this exact `id` and finger-release occurred.
/// - `release` carries only UTF-16 length + UTF-8 SHA-256 hex digest (never raw dictated text).
/// - Unarmed holds never send `release` or `cancel` and leave dictation untouched.
/// - Empty, failed, cancelled, interrupted, or target-changed armed holds send `cancel` and never redirect.
@MainActor
public final class TabsReleaseOperation {
    public let id: String
    public let startedDocument: UUID?
    public var warmJobID: String?
    public private(set) var isArmed = false
    public private(set) var wasEverArmed = false
    public private(set) var isRefused = false
    public private(set) var isReleasedByFinger = false
    public private(set) var isTargetInvalidated = false
    public private(set) var isSettled = false
    private var sentTerminal = false
    public var hasSentTerminal: Bool { sentTerminal }
    public private(set) var didSendRelease = false
    public private(set) var lastState: TabsReleaseState?
    public private(set) var lastReason: String?

    private let transport: TabsReleaseTransport

    public init(id: String = UUID().uuidString, startedDocument: UUID?, transport: TabsReleaseTransport) {
        self.id = id
        self.startedDocument = startedDocument
        self.transport = transport
    }

    /// Writes `{v:2, phase:"hold"}` and posts the Darwin notification.
    @discardableResult
    public func beginHold() -> Bool {
        guard !isSettled else { return false }
        return transport.send(TabsReleaseRequest(id: id, phase: .hold, at: transport.currentTimestampMs()))
    }

    /// Reads the `response` item and updates armed/refused/terminal state when matching this `id`.
    @discardableResult
    public func pollResponse() -> TabsReleaseResponse? {
        guard let response = transport.readResponse(), response.id == id else { return nil }
        lastState = response.state
        lastReason = response.reason
        if response.phase == .hold {
            switch response.state {
            case .armed:
                wasEverArmed = true
                if isSettled || isTargetInvalidated {
                    // Late `armed` arrived after we already cancelled/invalidated: tell T3 once to drop it.
                    if !sentTerminal {
                        sentTerminal = true
                        _ = transport.send(TabsReleaseRequest(id: id, phase: .cancel, at: transport.currentTimestampMs()))
                    }
                } else if !isRefused {
                    isArmed = true
                }
            case .refused, .changed, .cancelled:
                isArmed = false
                isRefused = true
            default:
                break
            }
        }
        return response
    }

    /// T3 may wait up to 1 s for the inserted text and 1.5 s for Send to clear the draft.
    /// Only its matching release receipt confirms a send. Never replay a release.
    public func handheldReceipt() async -> HandheldOutcome {
        guard didSendRelease else { return .cursorInserted(app: "iPhone") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if let reply = pollResponse(), reply.phase == .release {
                switch reply.state {
                case .submitted: return .submitted(confirmed: true)
                case .refused, .changed, .cancelled: return .cursorInserted(app: "iPhone")
                case .unconfirmed: return .submitted(confirmed: false)
                case .armed: break
                }
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
        }
        return .submitted(confirmed: false)
    }

    public func markReleasedByFinger() {
        guard !isSettled else { return }
        isReleasedByFinger = true
    }

    public func invalidateTarget() {
        isTargetInvalidated = true
        cancelIfArmed()
    }

    /// Whether a final non-empty transcript may insert into the same field and emit `release`.
    /// Call `pollResponse()` first so any racing `armed` reply is observed.
    public var readyToReleaseAfterInsert: Bool {
        !isSettled && !sentTerminal && isArmed && isReleasedByFinger && !isTargetInvalidated
    }

    /// Sends `{v:2, phase:"release", length, digest}` once after `insertText(_:)` succeeded in the
    /// armed field. Returns true if sent; if validation or write fails, cancels instead.
    @discardableResult
    public func sendRelease(insertedText: String) -> Bool {
        pollResponse()
        guard readyToReleaseAfterInsert else {
            cancelIfArmed()
            return false
        }
        guard let request = TabsReleaseRequest.release(
            id: id, at: transport.currentTimestampMs(), insertedText: insertedText
        ) else {
            cancelIfArmed()
            return false
        }
        if transport.send(request) {
            didSendRelease = true
            isSettled = true
            sentTerminal = true
            return true
        }
        cancelIfArmed()
        return false
    }

    /// Sends `{v:2, phase:"cancel"}` once if this operation was armed; marks settled regardless.
    @discardableResult
    public func cancelIfArmed() -> Bool {
        guard !isSettled else { return false }
        pollResponse()
        let wasArmed = isArmed
        isArmed = false
        isSettled = true
        guard wasArmed, !sentTerminal else { return false }
        sentTerminal = true
        return transport.send(TabsReleaseRequest(id: id, phase: .cancel, at: transport.currentTimestampMs()))
    }
}
#endif
