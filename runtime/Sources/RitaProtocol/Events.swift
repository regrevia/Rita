import Foundation

public enum EventTopic: String, Codable, Sendable, CaseIterable {
    case runtimeHealth = "runtime.health"
    case engineStatus = "engine.status"
    case runDelta = "run.delta"
    case runCompleted = "run.completed"
    case quotaUpdated = "quota.updated"
    case worktreeChanged = "worktree.changed"
    case pluginSlotUpdated = "plugin.slot_updated"
    case stateUpdated = "state.updated"
    case relayUpdated = "relay.updated"
    case pipelineUpdated = "pipeline.updated"
}

public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([JSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: JSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

public struct RuntimeEvent: Codable, Sendable, Equatable, Identifiable {
    public let id: UInt64
    public let topic: EventTopic
    public let threadID: String?
    public let timestamp: Date
    public let payload: JSONValue

    public init(
        id: UInt64,
        topic: EventTopic,
        threadID: String? = nil,
        timestamp: Date = Date(),
        payload: JSONValue = .object([:])
    ) {
        self.id = id
        self.topic = topic
        self.threadID = threadID
        self.timestamp = timestamp
        self.payload = payload
    }

    enum CodingKeys: String, CodingKey {
        case id, topic, timestamp, payload
        case threadID = "thread_id"
    }
}
