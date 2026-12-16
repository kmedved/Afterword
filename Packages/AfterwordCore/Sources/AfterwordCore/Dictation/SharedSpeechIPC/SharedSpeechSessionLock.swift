import Foundation
import Synchronization

/// Shared single-active-session lock coordinated between Afterword's Mac global hotkey and
/// external shared-speech IPC clients (e.g. T3 Tabs).
///
/// Guarantees:
/// - At most one dictation owner (`hotkey` or `ipc(sessionID:)`) is active at a time.
/// - Neither side preempts the other: if the hotkey is active, IPC `begin` returns `busy`;
///   if IPC is active, pressing the global hotkey refuses to interrupt IPC.
/// - Releasing requires the exact `Token` returned on acquisition, so a late cancel or EOF
///   from an earlier session can never release a newer session's lock.
public final class SharedSpeechSessionLock: Sendable {
    public enum Owner: Equatable, Hashable, Sendable {
        case hotkey
        case ipc(sessionID: String)
    }

    public struct Token: Equatable, Hashable, Sendable {
        public let id: UUID
        public let owner: Owner

        fileprivate init(id: UUID = UUID(), owner: Owner) {
            self.id = id
            self.owner = owner
        }
    }

    private let active = Mutex<Token?>(nil)

    public init() {}

    public var currentOwner: Owner? {
        active.withLock { $0?.owner }
    }

    /// Acquires the lock only when idle. Returns `nil` when any session is already active.
    public func tryAcquire(_ owner: Owner) -> Token? {
        active.withLock { current in
            guard current == nil else { return nil }
            let token = Token(owner: owner)
            current = token
            return token
        }
    }

    /// Acquires the lock for Afterword's global hotkey, allowing rapid hotkey-to-hotkey chaining
    /// when a previous hotkey dictation is already finishing, while **never** preempting an active
    /// IPC session.
    public func acquireOrReplaceHotkey() -> Token? {
        active.withLock { current in
            if let current, case .ipc = current.owner {
                return nil
            }
            let token = Token(owner: .hotkey)
            current = token
            return token
        }
    }

    /// Releases the lock only if `token` is still the current holder.
    @discardableResult
    public func release(_ token: Token) -> Bool {
        active.withLock { current in
            guard current == token else { return false }
            current = nil
            return true
        }
    }
}
