import Foundation
import os

/// One-shot deadline race gate with an active registry so an iOS keyboard extension hiding mid-cleanup
/// (`keyboardWillHide()`) can immediately wake every in-flight cloud or on-device cleanup wait with
/// `.hidden` and persist already-transcribed text before iOS suspends the extension.
public final class DictationCleanupDeadlineGate: Sendable {
    public enum RaceResult: Sendable {
        case value(Result<String, any Error>)
        case deadline
        case hidden
    }

    public final class Registry: Sendable {
        public static let shared = Registry()

        private let active = OSAllocatedUnfairLock(initialState: [UUID: DictationCleanupDeadlineGate]())

        public init() {}

        public func register(_ gate: DictationCleanupDeadlineGate) -> UUID {
            let id = UUID()
            active.withLock { $0[id] = gate }
            return id
        }

        public func unregister(_ id: UUID) {
            active.withLock { _ = $0.removeValue(forKey: id) }
        }

        /// Immediately aborts every in-flight cleanup deadline so `keyboardWillHide()` can settle
        /// transcribed text into `KeyboardHeldDictation` without waiting for network or XPC timeout.
        public func abortActiveForHide() {
            let gates = active.withLock { Array($0.values) }
            for gate in gates {
                gate.deliver(.hidden)
            }
        }
    }

    private struct State: Sendable {
        var continuation: CheckedContinuation<RaceResult, Never>?
        var decided = false
        var value: RaceResult = .deadline
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public static func registerActive(_ gate: DictationCleanupDeadlineGate) -> UUID {
        Registry.shared.register(gate)
    }

    public static func unregisterActive(_ id: UUID) {
        Registry.shared.unregister(id)
    }

    public static func abortActiveForHide() {
        Registry.shared.abortActiveForHide()
    }

    public func deliver(_ value: RaceResult) {
        let continuation: CheckedContinuation<RaceResult, Never>? = state.withLock { state in
            guard !state.decided else { return nil }
            state.decided = true
            state.value = value
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(returning: value)
    }

    public func value() async -> RaceResult {
        await withCheckedContinuation { continuation in
            let decided: (Bool, RaceResult) = state.withLock { state in
                if state.decided { return (true, state.value) }
                state.continuation = continuation
                return (false, .deadline)
            }
            if decided.0 { continuation.resume(returning: decided.1) }
        }
    }

    /// Races `operation` against `deadline` and `registry.abortActiveForHide()`.
    /// Whichever settles first wins; the losing task(s) are cancelled immediately.
    public static func race(
        deadline: Duration,
        registry: Registry = .shared,
        operation: @escaping @Sendable () async throws -> String
    ) async -> RaceResult {
        let gate = DictationCleanupDeadlineGate()
        let token = registry.register(gate)
        defer { registry.unregister(token) }

        let work = Task {
            do {
                let text = try await operation()
                gate.deliver(.value(.success(text)))
            } catch {
                gate.deliver(.value(.failure(error)))
            }
        }
        let timer = Task {
            try? await Task.sleep(for: deadline)
            gate.deliver(.deadline)
        }
        let result = await withTaskCancellationHandler {
            await gate.value()
        } onCancel: {
            gate.deliver(.deadline)
        }
        work.cancel()
        timer.cancel()
        return result
    }
}
