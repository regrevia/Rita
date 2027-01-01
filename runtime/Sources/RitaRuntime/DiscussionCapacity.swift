import Foundation
import RitaProtocol

/// One global ceiling per runner. Admit the oldest eligible request across engines.
/// Backoff sleeps outside the queue, so an unavailable provider cannot hold a slot.
actor DiscussionCapacity {
    private struct Waiter {
        let id: UUID
        let engine: EngineID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let ceiling: Int
    private struct Window {
        var limit: Int
        var active = 0
        var successes = 0
    }
    private var windows: [EngineID: Window] = [:]
    private var active = 0
    private var queue: [Waiter] = []

    init(processors: Int = ProcessInfo.processInfo.activeProcessorCount) {
        ceiling = min(4, max(2, processors / 2))
    }

    func limit(for engine: EngineID) -> Int { windows[engine]?.limit ?? ceiling }

    private func available(_ engine: EngineID) -> Bool {
        active < ceiling && (windows[engine]?.active ?? 0) < limit(for: engine)
    }

    private func admit(_ engine: EngineID) {
        windows[engine, default: Window(limit: ceiling)].active += 1
        active += 1
    }

    func acquire(_ engine: EngineID) async throws {
        try Task.checkCancellation()
        if available(engine) {
            admit(engine)
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.append(Waiter(id: id, engine: engine, continuation: continuation))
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

    func release(_ engine: EngineID, _ outcome: Outcome) {
        guard var window = windows[engine], window.active > 0 else {
            preconditionFailure("Unbalanced discussion capacity release")
        }
        active -= 1
        window.active -= 1
        switch outcome {
        case .transientFailure:
            window.limit = max(1, window.limit / 2)
            window.successes = 0
        case .success where window.limit < ceiling:
            window.successes += 1
            if window.successes >= window.limit {
                window.limit += 1
                window.successes = 0
            }
        default: break
        }
        windows[engine] = window
        while active < ceiling, let index = queue.firstIndex(where: { available($0.engine) }) {
            let waiter = queue.remove(at: index)
            admit(waiter.engine)
            waiter.continuation.resume()
        }
    }
}
