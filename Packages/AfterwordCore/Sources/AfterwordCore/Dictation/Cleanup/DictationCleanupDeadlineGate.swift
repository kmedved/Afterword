import Foundation
import Synchronization

/// Races a model's reply against a deadline without ever waiting on work that overruns it. A keyboard hiding
/// mid-cleanup (`keyboardWillHide()`) ends every race still running at once, so the text already transcribed is
/// saved before iOS suspends the extension.
public enum DictationCleanupDeadlineGate {
    public enum RaceResult: Sendable {
        case value(Result<String, any Error>)
        /// The deadline passed, or the caller was cancelled.
        case deadline
        /// `abortActiveForHide()`.
        case hidden
    }

    /// The races one `abortActiveForHide()` ends.
    public final class Registry: Sendable {
        public static let shared = Registry()

        private let active = Mutex<[UUID: @Sendable () -> Void]>([:])

        public init() {}

        public func abortActiveForHide() {
            for hide in active.withLock({ Array($0.values) }) { hide() }
        }

        fileprivate func register(_ hide: @escaping @Sendable () -> Void) -> UUID {
            let id = UUID()
            active.withLock { $0[id] = hide }
            return id
        }

        fileprivate func unregister(_ id: UUID) {
            active.withLock { _ = $0.removeValue(forKey: id) }
        }
    }

    public static func abortActiveForHide() {
        Registry.shared.abortActiveForHide()
    }

    /// Whichever comes first: `operation`'s reply, the deadline, or `registry.abortActiveForHide()`. The rest are
    /// cancelled and never awaited.
    public static func race(
        deadline: Duration,
        registry: Registry = .shared,
        operation: @escaping @Sendable () async throws -> String
    ) async -> RaceResult {
        guard !Task.isCancelled else { return .deadline }
        // Holds the first result; later ones are dropped.
        let (results, first) = AsyncStream.makeStream(of: RaceResult.self, bufferingPolicy: .bufferingOldest(1))
        let id = registry.register { first.yield(.hidden) }
        let work = Task {
            do {
                first.yield(.value(.success(try await operation())))
            } catch {
                first.yield(.value(.failure(error)))
            }
        }
        let timer = Task {
            try? await Task.sleep(for: deadline)
            first.yield(.deadline)
        }
        defer {
            registry.unregister(id)
            work.cancel()
            timer.cancel()
        }
        for await result in results { return result }
        return .deadline // Cancelled: the stream ended without a result.
    }
}
