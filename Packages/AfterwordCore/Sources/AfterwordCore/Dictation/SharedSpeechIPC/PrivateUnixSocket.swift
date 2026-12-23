#if os(macOS)
import Darwin
import Dispatch
import Foundation

/// A listening Unix socket only this user can reach: an owner-only (0700) folder, one owner at a time
/// (`flock` on `lockURL`), and a 0600 socket. The folder keeps every other user out, and holding the lock
/// means a socket file already there is a dead owner's.
final class PrivateUnixSocket: Sendable {
    enum Failure: Error, Equatable {
        case alreadyOwned
        case unsafeDirectory(String)
        case unsafePath(String)
        case pathTooLong(Int)
        case posix(String, Int32)
    }

    private let path: String
    private let lockFD: Int32
    private let source: any DispatchSourceRead

    init(socketURL: URL, lockURL: URL, onAccept: @escaping @Sendable (Int32) -> Void) throws {
        let folder = socketURL.deletingLastPathComponent().path
        let path = socketURL.path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        var info = stat()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              chmod(folder, 0o700) == 0 else { throw Failure.unsafeDirectory(folder) }

        let lockFD = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw Failure.posix("open(lock)", errno) }
        var opened: Int32 = -1
        var ready = false
        defer {
            if !ready {
                if opened >= 0 { close(opened) }
                close(lockFD)
            }
        }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? Failure.alreadyOwned : Failure.posix("flock", errno)
        }
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK else { throw Failure.unsafePath(path) }
            unlink(path)
        }

        var address = sockaddr_un()
        let limit = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < limit else { throw Failure.pathTooLong(path.utf8.count) }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        opened = socket(AF_UNIX, SOCK_STREAM, 0)
        guard opened >= 0 else { throw Failure.posix("socket", errno) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(opened, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { throw Failure.posix("bind", errno) }
        guard chmod(path, 0o600) == 0, listen(opened, 16) == 0 else { throw Failure.posix("listen", errno) }
        Self.configure(opened)

        let listener = opened
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: DispatchQueue(label: "\(socketURL.lastPathComponent).accept", qos: .userInitiated))
        source.setEventHandler {
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { if errno == EINTR { continue } else { return } }
                Self.configure(client)
                onAccept(client)
            }
        }
        source.setCancelHandler { close(listener) }
        ready = true
        source.resume()
        (self.path, self.lockFD, self.source) = (path, lockFD, source)
    }

    deinit { stop() }

    func stop() {
        guard !source.isCancelled else { return }
        source.cancel()
        unlink(path)
        close(lockFD)
    }

    /// Non-blocking, closed on exec, no SIGPIPE, and room for a long final while the client is busy.
    private static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1, buffer: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buffer, 4)
    }

    /// Writes all of `data`, waiting up to `timeoutMs` at a time for a client that isn't reading.
    static func write(_ data: Data, to fd: Int32, timeoutMs: Int32 = 1_000) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n > 0 { offset += n; continue }
                if n < 0, errno == EINTR { continue }
                var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                guard n < 0, errno == EAGAIN, poll(&poller, 1, timeoutMs) > 0, poller.revents & Int16(POLLOUT) != 0 else { return false }
            }
            return true
        }
    }
}
#endif
