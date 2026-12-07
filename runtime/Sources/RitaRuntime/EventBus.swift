import Foundation
import RitaProtocol

/// Zero-Redis in-process EventBus backed by Swift Concurrency actors and AsyncStream.
/// Provides monotonic event IDs, topic/thread filtering, and bounded per-subscriber buffers
/// so slow consumers never block publishers.
public actor EventBus {
    private struct Subscriber {
        let topics: Set<EventTopic>?
        let threadID: String?
        let continuation: AsyncStream<RuntimeEvent>.Continuation
    }

    private var nextEventID: UInt64 = 0
    private var subscribers: [UUID: Subscriber] = [:]

    public init() {}

    @discardableResult
    public func publish(
        topic: EventTopic,
        threadID: String? = nil,
        payload: JSONValue = .object([:])
    ) -> RuntimeEvent {
        nextEventID += 1
        let event = RuntimeEvent(
            id: nextEventID,
            topic: topic,
            threadID: threadID,
            timestamp: Date(),
            payload: payload
        )

        for subscriber in subscribers.values {
            if let allowedTopics = subscriber.topics, !allowedTopics.contains(topic) {
                continue
            }
            if let filterThread = subscriber.threadID, filterThread != threadID {
                continue
            }
            subscriber.continuation.yield(event)
        }
        return event
    }

    public func subscribe(
        topics: Set<EventTopic>? = nil,
        threadID: String? = nil,
        bufferSize: Int = 128
    ) -> AsyncStream<RuntimeEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(bufferSize)) { continuation in
            self.subscribers[id] = Subscriber(
                topics: topics,
                threadID: threadID,
                continuation: continuation
            )
            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.removeSubscriber(id)
                }
            }
        }
    }

    public func subscriberCount() -> Int {
        subscribers.count
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }
}
