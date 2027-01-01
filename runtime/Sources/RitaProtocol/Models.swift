import Foundation

// MARK: - Engines

public enum EngineID: String, Codable, Sendable, CaseIterable, Identifiable {
    case codex
    case claude
    case antigravity
    case dsh
    case workbuddy

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .antigravity: return "Antigravity"
        case .dsh: return "DeepSeek Harness"
        case .workbuddy: return "WorkBuddy"
        }
    }

    public var defaultExecutableName: String {
        switch self {
        case .codex: return "codex"
        case .claude: return "claude"
        case .antigravity: return "agy"
        case .dsh: return "dsh"
        case .workbuddy: return "workbuddy"
        }
    }

    public var envOverrideKey: String {
        "RITA_CLI_\(rawValue.uppercased())_PATH"
    }
}

public enum EngineHealthStatus: String, Codable, Sendable {
    case ready
    case degraded
    case notInstalled = "not_installed"
    case error
}

/// Identifies how Codex authenticates/routes requests, including `ccswitch` custom provider
/// configurations that still point to official `chatgpt.com` endpoints.
public enum CodexChannelMode: String, Codable, Sendable {
    case officialDefault = "official_default"
    case officialChatGPTViaCustom = "official_chatgpt_via_custom"
    case customRelay = "custom_relay"
    case unknown
}

public struct EngineRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: EngineID
    public let displayName: String
    public let status: EngineHealthStatus
    public let executablePath: String?
    public let version: String?
    public let codexChannelMode: CodexChannelMode?
    public let quotaMetadataJSON: String?
    public let lastError: String?
    public let probedAt: Date

    public init(
        id: EngineID,
        displayName: String,
        status: EngineHealthStatus,
        executablePath: String? = nil,
        version: String? = nil,
        codexChannelMode: CodexChannelMode? = nil,
        quotaMetadataJSON: String? = nil,
        lastError: String? = nil,
        probedAt: Date = Date()
    ) {
        self.id = id
        self.displayName = displayName
        self.status = status
        self.executablePath = executablePath
        self.version = version
        self.codexChannelMode = codexChannelMode
        self.quotaMetadataJSON = quotaMetadataJSON
        self.lastError = lastError
        self.probedAt = probedAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case status
        case executablePath = "executable_path"
        case version
        case codexChannelMode = "codex_channel_mode"
        case quotaMetadataJSON = "quota_metadata_json"
        case lastError = "last_error"
        case probedAt = "probed_at"
    }

    public var discoveredDefaultModel: String? {
        guard let raw = quotaMetadataJSON,
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = obj["default_model"] as? String,
              !model.isEmpty else {
            return nil
        }
        return model
    }

    public var discoveredModels: [DiscoveredEngineModel] {
        guard let raw = quotaMetadataJSON,
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["configured_models"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty else { return nil }
            let name = item["name"] as? String
            let efforts = item["reasoning_efforts"] as? [String] ?? []
            return DiscoveredEngineModel(id: id, displayName: name, reasoningEfforts: efforts)
        }
    }
}

public struct DiscoveredEngineModel: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let displayName: String?
    public let reasoningEfforts: [String]

    public init(id: String, displayName: String? = nil, reasoningEfforts: [String] = []) {
        self.id = id
        self.displayName = displayName
        self.reasoningEfforts = reasoningEfforts
    }
}

public struct QuotaWindow: Codable, Sendable, Equatable {
    public let usedPercent: Double
    public let limitWindowSeconds: Int
    public let resetAfterSeconds: Int
    public let resetAt: Date?

    public var remainingRatio: Double {
        max(0, min(1, (100.0 - usedPercent) / 100.0))
    }

    public init(
        usedPercent: Double,
        limitWindowSeconds: Int,
        resetAfterSeconds: Int,
        resetAt: Date? = nil
    ) {
        self.usedPercent = usedPercent
        self.limitWindowSeconds = limitWindowSeconds
        self.resetAfterSeconds = resetAfterSeconds
        self.resetAt = resetAt
    }
}

public struct QuotaBucketDetail: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let remainingRatio: Double
    public let resetAfterSeconds: Int?

    public init(id: String, label: String, remainingRatio: Double, resetAfterSeconds: Int? = nil) {
        self.id = id
        self.label = label
        self.remainingRatio = max(0, min(1, remainingRatio))
        self.resetAfterSeconds = resetAfterSeconds
    }

    public var formattedResetCountdown: String? {
        guard let seconds = resetAfterSeconds, seconds > 0 else { return nil }
        let days = seconds / 86400
        let hours = (seconds % 86400) / 3600
        let minutes = (seconds % 3600) / 60
        if days > 0 {
            return "\(days) 天 \(hours) 小时后重置"
        } else if hours > 0 {
            return "\(hours) 小时 \(minutes) 分钟后重置"
        } else {
            return "\(max(1, minutes)) 分钟后重置"
        }
    }
}

public struct QuotaGroupDetail: Codable, Sendable, Equatable, Identifiable {
    public let name: String
    public let buckets: [QuotaBucketDetail]

    public var id: String { name }

    public init(name: String, buckets: [QuotaBucketDetail]) {
        self.name = name
        self.buckets = buckets
    }
}

public struct EngineQuotaInfo: Codable, Sendable, Equatable, Identifiable {
    public let engineID: EngineID
    public let accountLabel: String?
    public let planType: String?
    public let remainingRatio: Double
    public let isExhausted: Bool
    public let resetAfterSeconds: Int?
    public let resetAt: Date?
    public let primaryWindow: QuotaWindow?
    public let secondaryWindow: QuotaWindow?
    public let groups: [QuotaGroupDetail]
    public let channelNote: String?
    public let fetchedAt: Date

    public var id: EngineID { engineID }

    public init(
        engineID: EngineID,
        accountLabel: String? = nil,
        planType: String? = nil,
        remainingRatio: Double,
        isExhausted: Bool,
        resetAfterSeconds: Int? = nil,
        resetAt: Date? = nil,
        primaryWindow: QuotaWindow? = nil,
        secondaryWindow: QuotaWindow? = nil,
        groups: [QuotaGroupDetail] = [],
        channelNote: String? = nil,
        fetchedAt: Date = Date()
    ) {
        self.engineID = engineID
        self.accountLabel = accountLabel
        self.planType = planType
        self.remainingRatio = max(0, min(1, remainingRatio))
        self.isExhausted = isExhausted
        self.resetAfterSeconds = resetAfterSeconds
        self.resetAt = resetAt
        self.primaryWindow = primaryWindow
        self.secondaryWindow = secondaryWindow
        self.groups = groups
        self.channelNote = channelNote
        self.fetchedAt = fetchedAt
    }

    public var formattedResetCountdown: String? {
        guard let seconds = resetAfterSeconds, seconds > 0 else { return nil }
        let days = seconds / 86400
        let hours = (seconds % 86400) / 3600
        let minutes = (seconds % 3600) / 60
        if days > 0 {
            return "\(days)天\(hours)小时后重置"
        } else if hours > 0 {
            return "\(hours)小时\(minutes)分后重置"
        } else {
            return "\(max(1, minutes))分钟后重置"
        }
    }
}

// MARK: - Core 8-Table Domain Models

public struct ProjectRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let rootPath: String
    public let defaultBranch: String?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        rootPath: String,
        defaultBranch: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.defaultBranch = defaultBranch
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name
        case rootPath = "root_path"
        case defaultBranch = "default_branch"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

/// A stable, append-only cursor into a thread's persisted message history.
/// `created_at` alone is not unique, so the message ID is the deterministic tiebreaker.
public struct MessageHistoryCursor: Codable, Sendable, Equatable {
    public let createdAt: Date
    public let id: String

    public init(createdAt: Date, id: String) {
        self.createdAt = createdAt
        self.id = id
    }

    enum CodingKeys: String, CodingKey {
        case createdAt = "created_at"
        case id
    }
}

public struct MessageHistoryPage: Codable, Sendable, Equatable {
    /// Chronological order, ready to render.
    public let messages: [MessageRecord]
    /// Pass this to the next query for older messages. Nil means there is no older page.
    public let olderCursor: MessageHistoryCursor?

    public init(messages: [MessageRecord], olderCursor: MessageHistoryCursor?) {
        self.messages = messages
        self.olderCursor = olderCursor
    }

    enum CodingKeys: String, CodingKey {
        case messages
        case olderCursor = "older_cursor"
    }
}

public struct ThreadRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let projectID: String
    public let title: String
    public let engineID: EngineID?
    public let apiBotID: String?
    public let botID: String?
    public var worktreePath: String?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        projectID: String,
        title: String,
        engineID: EngineID? = nil,
        apiBotID: String? = nil,
        botID: String? = nil,
        worktreePath: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.projectID = projectID
        self.title = title
        self.engineID = engineID
        self.apiBotID = apiBotID
        self.botID = botID
        self.worktreePath = worktreePath
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, title
        case projectID = "project_id"
        case engineID = "engine_id"
        case apiBotID = "api_bot_id"
        case botID = "bot_id"
        case worktreePath = "worktree_path"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

/// Per-participant native upstream session binding scoped to a single Rita thread.
/// Enables native `codex exec resume` / `claude --resume` / `agy --resume` with watermark delta sync.
public struct ThreadSessionBinding: Codable, Sendable, Equatable {
    public let participantKey: String
    public let model: String?
    // Bindings created before recipient-scoped history may already contain other agents' turns.
    private let scopedHistory: Bool?
    public func matching(model: String?, directory: String?) -> Self? {
        guard scopedHistory == true, self.model == model, !externalSessionID.isEmpty, worktreePath == directory else { return nil }
        return self
    }
    public let externalSessionID: String
    public let lastSyncedMessageID: String?
    public let worktreePath: String?
    public let updatedAt: Date

    public init(
        participantKey: String,
        externalSessionID: String,
        model: String? = nil,
        lastSyncedMessageID: String? = nil,
        worktreePath: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.participantKey = participantKey
        self.model = model
        self.scopedHistory = true
        self.externalSessionID = externalSessionID
        self.lastSyncedMessageID = lastSyncedMessageID
        self.worktreePath = worktreePath
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case participantKey = "participant_key"
        case model
        case scopedHistory = "scoped_history"
        case externalSessionID = "external_session_id"
        case lastSyncedMessageID = "last_synced_message_id"
        case worktreePath = "worktree_path"
        case updatedAt = "updated_at"
    }
}

public enum MessageRole: String, Codable, Sendable {
    case user
    case assistant
    case system
    case tool
}

public struct MessageRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let threadID: String
    public let role: MessageRole
    public let content: String
    public let replyToID: String?
    public let authorKey: String?
    // Local diagnostics and file references stay out of the wire format.
    public private(set) var workBuddyCredits: Double? = nil
    public private(set) var runError: String? = nil
    public private(set) var attachmentPaths: [String] = []
    public let runID: String?
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        threadID: String,
        role: MessageRole,
        content: String,
        replyToID: String? = nil,
        runID: String? = nil,
        authorKey: String? = nil,
        attachmentPaths: [String] = [],
        runError: String? = nil,
        workBuddyCredits: Double? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.threadID = threadID
        self.role = role
        self.content = content
        self.replyToID = replyToID
        self.authorKey = authorKey
        self.attachmentPaths = attachmentPaths
        self.runError = runError
        self.workBuddyCredits = workBuddyCredits
        self.runID = runID
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, role, content
        case threadID = "thread_id"
        case replyToID = "reply_to_id"
        case authorKey = "author_key"
        case runID = "run_id"
        case createdAt = "created_at"
    }
}

public enum APIBotProtocol: String, Codable, Sendable {
    case chatCompletions = "chat_completions"
    case responses
}

/// Custom OpenAI-compatible API Bot. Secrets are never persisted here; only `keychainAccount` reference is stored.
public struct APIBotRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let baseURL: String
    public let apiProtocol: APIBotProtocol
    public let defaultModel: String?
    public let keychainAccount: String
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        baseURL: String,
        apiProtocol: APIBotProtocol = .chatCompletions,
        defaultModel: String? = nil,
        keychainAccount: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.apiProtocol = apiProtocol
        self.defaultModel = defaultModel
        self.keychainAccount = keychainAccount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name
        case baseURL = "base_url"
        case apiProtocol = "api_protocol"
        case defaultModel = "default_model"
        case keychainAccount = "keychain_account"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public enum RunStatus: String, Codable, Sendable {
    case queued
    case running
    case completed
    case failed
    case cancelled
}

public struct RunRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let threadID: String
    public let targetKind: String // "engine" or "api_bot"
    public let targetID: String
    public let status: RunStatus
    public let exitCode: Int?
    public let errorMessage: String?
    public let startedAt: Date
    public let finishedAt: Date?

    public init(
        id: String = UUID().uuidString,
        threadID: String,
        targetKind: String,
        targetID: String,
        status: RunStatus,
        exitCode: Int? = nil,
        errorMessage: String? = nil,
        startedAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.id = id
        self.threadID = threadID
        self.targetKind = targetKind
        self.targetID = targetID
        self.status = status
        self.exitCode = exitCode
        self.errorMessage = errorMessage
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, status
        case threadID = "thread_id"
        case targetKind = "target_kind"
        case targetID = "target_id"
        case exitCode = "exit_code"
        case errorMessage = "error_message"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
    }
}

public struct AttachmentRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let messageID: String
    public let fileName: String
    public let filePath: String
    public let mimeType: String
    public let byteSize: Int64
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        messageID: String,
        fileName: String,
        filePath: String,
        mimeType: String,
        byteSize: Int64,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.messageID = messageID
        self.fileName = fileName
        self.filePath = filePath
        self.mimeType = mimeType
        self.byteSize = byteSize
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case messageID = "message_id"
        case fileName = "file_name"
        case filePath = "file_path"
        case mimeType = "mime_type"
        case byteSize = "byte_size"
        case createdAt = "created_at"
    }
}

public struct PluginStateRecord: Codable, Sendable, Identifiable, Equatable {
    public let pluginID: String
    public let enabled: Bool
    public let stateJSON: String
    public let updatedAt: Date

    public var id: String { pluginID }

    public init(
        pluginID: String,
        enabled: Bool = true,
        stateJSON: String = "{}",
        updatedAt: Date = Date()
    ) {
        self.pluginID = pluginID
        self.enabled = enabled
        self.stateJSON = stateJSON
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case pluginID = "plugin_id"
        case enabled
        case stateJSON = "state_json"
        case updatedAt = "updated_at"
    }
}

// MARK: - Runtime Control Plane DTOs

public struct HealthResponse: Codable, Sendable, Equatable {
    public let status: String
    public let protocolVersion: String
    public let pid: Int32
    public let uptimeSeconds: Double
    public let dbJournalMode: String
    public let dbTableCount: Int
    public let readyEngines: Int
    public let totalEngines: Int
    public let timestamp: Date

    public init(
        status: String,
        protocolVersion: String = "1",
        pid: Int32,
        uptimeSeconds: Double,
        dbJournalMode: String,
        dbTableCount: Int,
        readyEngines: Int,
        totalEngines: Int,
        timestamp: Date = Date()
    ) {
        self.status = status
        self.protocolVersion = protocolVersion
        self.pid = pid
        self.uptimeSeconds = uptimeSeconds
        self.dbJournalMode = dbJournalMode
        self.dbTableCount = dbTableCount
        self.readyEngines = readyEngines
        self.totalEngines = totalEngines
        self.timestamp = timestamp
    }

    enum CodingKeys: String, CodingKey {
        case status, pid, timestamp
        case protocolVersion = "protocol_version"
        case uptimeSeconds = "uptime_seconds"
        case dbJournalMode = "db_journal_mode"
        case dbTableCount = "db_table_count"
        case readyEngines = "ready_engines"
        case totalEngines = "total_engines"
    }
}

public struct RuntimeHandshake: Codable, Sendable, Equatable {
    public let protocolVersion: String
    public let pid: Int32
    public let socket: String?
    public let addr: String?
    public let token: String
    public let dbPath: String

    public init(
        protocolVersion: String = "1",
        pid: Int32,
        socket: String?,
        addr: String?,
        token: String,
        dbPath: String
    ) {
        self.protocolVersion = protocolVersion
        self.pid = pid
        self.socket = socket
        self.addr = addr
        self.token = token
        self.dbPath = dbPath
    }

    enum CodingKeys: String, CodingKey {
        case pid, socket, addr, token
        case protocolVersion = "protocol_version"
        case dbPath = "db_path"
    }
}

public struct CreateProjectRequest: Codable, Sendable {
    public let name: String
    public let rootPath: String
    public let defaultBranch: String?

    public init(name: String, rootPath: String, defaultBranch: String? = nil) {
        self.name = name
        self.rootPath = rootPath
        self.defaultBranch = defaultBranch
    }

    enum CodingKeys: String, CodingKey {
        case name
        case rootPath = "root_path"
        case defaultBranch = "default_branch"
    }
}

public struct CreateThreadRequest: Codable, Sendable {
    public let projectID: String
    public let title: String
    public let engineID: EngineID?
    public let apiBotID: String?

    public init(projectID: String, title: String, engineID: EngineID? = nil, apiBotID: String? = nil) {
        self.projectID = projectID
        self.title = title
        self.engineID = engineID
        self.apiBotID = apiBotID
    }

    enum CodingKeys: String, CodingKey {
        case title
        case projectID = "project_id"
        case engineID = "engine_id"
        case apiBotID = "api_bot_id"
    }
}

public struct CreateAPIBotRequest: Codable, Sendable {
    public let name: String
    public let baseURL: String
    public let apiProtocol: APIBotProtocol
    public let defaultModel: String?
    public let apiKey: String?

    public init(
        name: String,
        baseURL: String,
        apiProtocol: APIBotProtocol = .chatCompletions,
        defaultModel: String? = nil,
        apiKey: String? = nil
    ) {
        self.name = name
        self.baseURL = baseURL
        self.apiProtocol = apiProtocol
        self.defaultModel = defaultModel
        self.apiKey = apiKey
    }

    enum CodingKeys: String, CodingKey {
        case name
        case baseURL = "base_url"
        case apiProtocol = "api_protocol"
        case defaultModel = "default_model"
        case apiKey = "api_key"
    }
}

// MARK: - Shared JSON Coding Helpers

public enum RitaJSON {
    public static func makeEncoder(prettyPrinted: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            encoder.outputFormatting = [.sortedKeys]
        }
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
