import Foundation

/// Coalesces transport deltas into bounded UI updates without delaying the first paint.
/// A new-generation run must use a new key so a cancelled run can never overwrite its replacement.
@MainActor
final class StreamingMessageBatcher {
    struct Key: Hashable {
        let threadID: String
        let messageID: String
    }

    private struct Entry {
        var text: String
        var publishedText: String?
        var scheduledPublish: ContinuousClock.Instant?
        var task: Task<Void, Never>?
    }

    private let interval: Duration
    private let maximumBufferedCharacters: Int
    private let render: @MainActor (Key, String) -> Void
    private var entries: [Key: Entry] = [:]
    private let clock = ContinuousClock()

    init(
        interval: Duration = .milliseconds(16),
        maximumBufferedCharacters: Int = 32_768,
        render: @escaping @MainActor (Key, String) -> Void
    ) {
        self.interval = interval
        self.maximumBufferedCharacters = maximumBufferedCharacters
        self.render = render
    }

    func submit(_ text: String, for key: Key) {
        if entries[key] == nil {
            var entry = Entry(text: text)
            entry.publishedText = text
            render(key, text)
            entry.scheduledPublish = clock.now.advanced(by: interval)
            schedule(&entry, for: key)
            entries[key] = entry
            return
        }

        entries[key]?.text = text
        guard var entry = entries[key] else { return }
        let shouldPublishNow = entry.scheduledPublish.map { clock.now >= $0 } ?? true
            || text.utf8.count - (entry.publishedText?.utf8.count ?? 0) >= maximumBufferedCharacters
        if shouldPublishNow {
            entry.publishedText = text
            entry.scheduledPublish = clock.now.advanced(by: interval)
            entry.task?.cancel()
            entry.task = nil
            render(key, text)
            schedule(&entry, for: key)
            entries[key] = entry
        } else if entry.task == nil {
            schedule(&entry, for: key)
            entries[key] = entry
        }
    }

    /// Must be called on success, failure, and cancellation so the last delta is never lost.
    func flush(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        entry.task?.cancel()
        if entry.publishedText != entry.text {
            render(key, entry.text)
        }
    }

    func flushAll() {
        for key in entries.keys { flush(key) }
    }

    private func schedule(_ entry: inout Entry, for key: Key) {
        guard entry.text != entry.publishedText, let deadline = entry.scheduledPublish else { return }
        entry.task = Task { [weak self] in
            do {
                try await self?.clock.sleep(until: deadline, tolerance: .milliseconds(2))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.publishDueText(for: key)
        }
    }

    private func publishDueText(for key: Key) {
        guard var entry = entries[key], entry.text != entry.publishedText else {
            entries.removeValue(forKey: key)?.task?.cancel()
            return
        }
        entry.publishedText = entry.text
        entry.scheduledPublish = clock.now.advanced(by: interval)
        entry.task = nil
        render(key, entry.text)
        schedule(&entry, for: key)
        entries[key] = entry
    }
}
