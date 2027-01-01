import Foundation

/// One FIFO per runner. Only live, read-only discussion attempts consume capacity.
/// Backoff sleeps outside the queue, so an unavailable provider cannot hold a slot.
actor DiscussionCapacity {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let ceiling: Int
    private(set) var limit: Int
    private var active = 0
    private var successes = 0
    private var queue: [Waiter] = []

    init(processors: Int = ProcessInfo.processInfo.activeProcessorCount) {
        ceiling = min(4, max(2, processors / 2))
        limit = ceiling
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if active < limit {
            active += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    enum Outcome { case success, transientFailure, other }

    func release(_ outcome: Outcome) {
        active -= 1
        switch outcome {
        case .transientFailure:
            limit = max(1, limit / 2)
            successes = 0
        case .success where limit < ceiling:
            successes += 1
            if successes >= limit {
                limit += 1
                successes = 0
            }
        default: break
        }
        while active < limit, !queue.isEmpty {
            active += 1
            queue.removeFirst().continuation.resume()
        }
    }
}
