import Darwin
import Foundation
import RitaProtocol

/// Hardware inputs that bound how many agent processes can safely share the CPU.
/// Logical cores count SMT threads, so they cannot be used as a proxy for physical work capacity.
struct DiscussionHardwareProfile: Sendable, Equatable {
    let physicalCores: Int
    let logicalCores: Int
    let isLowPowerMode: Bool

    static func current() -> Self {
        let logical = max(1, ProcessInfo.processInfo.activeProcessorCount)
        return Self(
            physicalCores: physicalCoreCount(fallback: logical),
            logicalCores: logical,
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    /// Leaves at least one physical core for the UI and CLI child processes, and never exceeds
    /// half the logical threads. Low Power Mode keeps at most two discussions in flight.
    var initialCeiling: Int {
        let physical = max(1, physicalCores)
        let logical = logicalCores > 0 ? logicalCores : physical
        let base = min(4, max(1, min(physical - 1, logical / 2)))
        return isLowPowerMode ? min(base, 2) : base
    }

    private static func physicalCoreCount(fallback logical: Int) -> Int {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.physicalcpu", &count, &size, nil, 0) == 0, count > 0 else {
            return max(1, logical / 2)
        }
        return Int(count)
    }
}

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

    init(profile: DiscussionHardwareProfile = .current()) {
        ceiling = profile.initialCeiling
    }

    /// Explicit core count for callers that do not inspect the host hardware (treated as physical cores).
    init(processors: Int) {
        let cores = max(1, processors)
        ceiling = DiscussionHardwareProfile(physicalCores: cores, logicalCores: cores, isLowPowerMode: false).initialCeiling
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
