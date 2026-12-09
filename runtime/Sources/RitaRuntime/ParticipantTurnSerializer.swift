import Foundation

/// Keyed FIFO async serializer: guarantees concurrent operations on the SAME `(thread_id, participant_key)`
/// execute strictly in order (preventing `--resume` and `thread_sessions` races), while operations on
/// DIFFERENT participants (`@Claude @DSH`) run 100% in parallel.
public actor ParticipantTurnSerializer {
    private var queues: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var activeKeys: Set<String> = []

    public init() {}

    public func withLock<T: Sendable>(
        key: String,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        await acquire(key: key)
        defer { release(key: key) }
        return try await operation()
    }

    private func acquire(key: String) async {
        if !activeKeys.contains(key) {
            activeKeys.insert(key)
            return
        }
        await withCheckedContinuation { continuation in
            queues[key, default: []].append(continuation)
        }
    }

    private func release(key: String) {
        if var waiters = queues[key], !waiters.isEmpty {
            let next = waiters.removeFirst()
            if waiters.isEmpty {
                queues.removeValue(forKey: key)
            } else {
                queues[key] = waiters
            }
            next.resume()
        } else {
            activeKeys.remove(key)
        }
    }
}
