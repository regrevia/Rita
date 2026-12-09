import Foundation

/// Keyed FIFO async serializer with strict Swift concurrency cancellation awareness (P1-3):
/// - Guarantees concurrent operations on the SAME key execute strictly in order.
/// - Operations on DIFFERENT keys run 100% in parallel.
/// - Queued waiters cancelled before acquiring the lock are immediately evicted with `CancellationError`
///   and NEVER execute their closure (preventing double-interrupt stale turns).
public actor ParticipantTurnSerializer {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var queues: [String: [Waiter]] = [:]
    private var activeKeys: Set<String> = []

    public init() {}

    public func withLock<T: Sendable>(
        key: String,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire(key: key)
        defer { release(key: key) }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire(key: String) async throws {
        try Task.checkCancellation()
        if !activeKeys.contains(key) {
            activeKeys.insert(key)
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                queues[key, default: []].append(Waiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, waiterID: waiterID) }
        }
    }

    private func cancelWaiter(key: String, waiterID: UUID) {
        guard var waiters = queues[key],
              let idx = waiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = waiters.remove(at: idx)
        if waiters.isEmpty {
            queues.removeValue(forKey: key)
        } else {
            queues[key] = waiters
        }
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release(key: String) {
        if var waiters = queues[key], !waiters.isEmpty {
            let next = waiters.removeFirst()
            if waiters.isEmpty {
                queues.removeValue(forKey: key)
            } else {
                queues[key] = waiters
            }
            next.continuation.resume(returning: ())
        } else {
            activeKeys.remove(key)
        }
    }
}
