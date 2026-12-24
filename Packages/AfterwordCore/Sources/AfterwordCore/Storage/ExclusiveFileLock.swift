import Darwin
import Foundation

/// An exclusive `flock`, held until this object goes away. It keeps two processes from changing the same files at once,
/// and tells copies of the Mac app apart: one owns the library folder, and each recording in progress belongs to the
/// copy writing it. The kernel drops it when the process exits, however it exits, so a crash never leaves one behind.
public final class ExclusiveFileLock: Sendable {
    public enum Claim: Sendable {
        case held(ExclusiveFileLock)
        /// Another process holds it, or this one does already.
        case inUse
        /// The lock file couldn't be opened or locked at all, for the reason given.
        case unavailable(String)
    }

    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        close(descriptor)
    }

    /// Never waits, unless told to: a lock someone else holds is reported as `.inUse`.
    public static func claim(_ url: URL, waiting: Bool = false) -> Claim {
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return .unavailable(String(cString: strerror(errno))) }
        while flock(descriptor, waiting ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            let problem = errno
            if problem == EINTR { continue }
            close(descriptor)
            return problem == EWOULDBLOCK ? .inUse : .unavailable(String(cString: strerror(problem)))
        }
        return .held(ExclusiveFileLock(descriptor: descriptor))
    }

    /// The lock held by the one copy that runs recovery, transcription and iCloud sync for this library.
    public static func libraryLockURL(libraryRoot: URL) -> URL {
        libraryRoot.appendingPathComponent("library.lock")
    }

    /// The lock held on a recording in progress for as long as it is being written.
    public static func draftLockURL(draftDirectory: URL) -> URL {
        draftDirectory.appendingPathComponent("recording.lock")
    }
}
