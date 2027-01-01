import Foundation

/// First delta immediately, then one growing snapshot per frame and a final flush.
@MainActor
final class StreamingMessageBatcher {
    struct Key: Hashable {
        let threadID: String
        let messageID: String
    }

    private final class Entry {
        var text = ""
        var publishedBytes = 0
        var deadline: ContinuousClock.Instant?
        var task: Task<Void, Never>?
    }

    private let interval: Duration
    private let maximumBufferedBytes: Int
    private let render: @MainActor (Key, String) -> Void
    private var entries: [Key: Entry] = [:]
    private let clock = ContinuousClock()

    init(
        interval: Duration = .milliseconds(16),
        maximumBufferedBytes: Int = 32_768,
        render: @escaping @MainActor (Key, String) -> Void
    ) {
        self.interval = interval
        self.maximumBufferedBytes = maximumBufferedBytes
        self.render = render
    }

    func append(_ delta: String, for key: Key) {
        guard !delta.isEmpty else { return }
        let entry: Entry
        if let existing = entries[key] {
            entry = existing
        } else {
            entry = Entry()
            entries[key] = entry
        }
        entry.text.append(delta)
        guard let deadline = entry.deadline, clock.now < deadline,
              entry.text.utf8.count - entry.publishedBytes < maximumBufferedBytes else {
            entry.task?.cancel()
            publish(entry, for: key)
            return
        }
        guard entry.task == nil else { return }
        entry.task = Task { [weak self, weak entry] in
            do {
                try await ContinuousClock().sleep(until: deadline, tolerance: .milliseconds(2))
            } catch { return }
            guard !Task.isCancelled, let self, let entry, entries[key] === entry else { return }
            publish(entry, for: key)
        }
    }

    private func publish(_ entry: Entry, for key: Key) {
        entry.task = nil
        entry.publishedBytes = entry.text.utf8.count
        // Leave room for input events when layout work grows or several agents reply.
        let cadence = entry.publishedBytes >= 24_000 ? max(interval, .milliseconds(80))
            : entries.count > 1 ? max(interval, .milliseconds(33)) : interval
        entry.deadline = clock.now.advanced(by: cadence)
        render(key, entry.text)
    }

    func flush(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        entry.task?.cancel()
        if entry.text.utf8.count != entry.publishedBytes {
            render(key, entry.text)
        }
    }
}
