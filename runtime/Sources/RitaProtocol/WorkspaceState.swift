import Foundation

// MARK: - Authoritative Workspace State Contracts (State over Action v3 + N1–N12)

public enum WorkspaceStateConstants {
    public static let currentSchemaVersion: Int = 1
    public static let writableFields: [String] = [
        "add_projects",
        "update_threads",
        "collapsed_project_ids",
        "project_models",
        "bot_aliases",
        "agent_avatars",
        "disable_plugins",
        "extra"
    ]
}

/// Read-only sanitized projection of a custom API Bot (never contains API keys or writable base_url).
public struct WorkspaceAPIBotSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let baseURL: String
    public let apiProtocol: APIBotProtocol
    public let defaultModel: String?
    public let hasSecret: Bool

    public init(
        id: String,
        name: String,
        baseURL: String,
        apiProtocol: APIBotProtocol,
        defaultModel: String?,
        hasSecret: Bool
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.apiProtocol = apiProtocol
        self.defaultModel = defaultModel
        self.hasSecret = hasSecret
    }

    enum CodingKeys: String, CodingKey {
        case id, name
        case baseURL = "base_url"
        case apiProtocol = "protocol"
        case defaultModel = "default_model"
        case hasSecret = "has_secret"
    }
}

public struct WorkspaceThreadSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let projectID: String
    public let title: String
    public let engineID: EngineID?
    public let apiBotID: String?
    public let pinned: Bool
    public let direct: Bool?

    public init(
        id: String,
        projectID: String,
        title: String,
        engineID: EngineID?,
        apiBotID: String?,
        pinned: Bool,
        direct: Bool? = nil
    ) {
        self.id = id
        self.projectID = projectID
        self.title = title
        self.engineID = engineID
        self.apiBotID = apiBotID
        self.pinned = pinned
        self.direct = direct
    }

    enum CodingKeys: String, CodingKey {
        case id, title, pinned, direct
        case projectID = "project_id"
        case engineID = "engine_id"
        case apiBotID = "api_bot_id"
    }
}

/// Authoritative JSON payload persisted atomically in the single-row `workspace_state(id=1)` table
/// alongside `revision`. Undo snapshots ONLY cover this declared document (N10: never touches plugin_state).
public struct WorkspaceStatePayload: Codable, Sendable, Equatable {
    public var pinnedThreadIDs: [String]
    public var collapsedProjectIDs: [String]
    public var projectModels: [String: String]
    public var botAliases: [String: String]
    public var agentAvatars: [String: String]
    public var threadParticipants: [String: [String]]
    public var extra: [String: JSONValue]

    public init(
        pinnedThreadIDs: [String] = [],
        collapsedProjectIDs: [String] = [],
        projectModels: [String: String] = [:],
        botAliases: [String: String] = [:],
        agentAvatars: [String: String] = [:],
        threadParticipants: [String: [String]] = [:],
        extra: [String: JSONValue] = [:]
    ) {
        self.pinnedThreadIDs = pinnedThreadIDs
        self.collapsedProjectIDs = collapsedProjectIDs
        self.projectModels = projectModels
        self.botAliases = botAliases
        self.agentAvatars = agentAvatars
        self.threadParticipants = threadParticipants
        self.extra = extra
    }

    enum CodingKeys: String, CodingKey {
        case extra
        case pinnedThreadIDs = "pinned_thread_ids"
        case collapsedProjectIDs = "collapsed_project_ids"
        case projectModels = "project_models"
        case botAliases = "bot_aliases"
        case agentAvatars = "agent_avatars"
        case threadParticipants = "thread_participants"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pinnedThreadIDs = try c.decodeIfPresent([String].self, forKey: .pinnedThreadIDs) ?? []
        self.collapsedProjectIDs = try c.decodeIfPresent([String].self, forKey: .collapsedProjectIDs) ?? []
        self.projectModels = try c.decodeIfPresent([String: String].self, forKey: .projectModels) ?? [:]
        self.botAliases = try c.decodeIfPresent([String: String].self, forKey: .botAliases) ?? [:]
        self.agentAvatars = try c.decodeIfPresent([String: String].self, forKey: .agentAvatars) ?? [:]
        self.threadParticipants = try c.decodeIfPresent([String: [String]].self, forKey: .threadParticipants) ?? [:]
        self.extra = try c.decodeIfPresent([String: JSONValue].self, forKey: .extra) ?? [:]
    }
}

/// Active short lease for Human-in-the-Loop coordination (N3).
public struct WorkspaceStateLease: Codable, Sendable, Equatable {
    public let holder: String
    public let expiresAt: Date

    public init(holder: String, expiresAt: Date) {
        self.holder = holder
        self.expiresAt = expiresAt
    }

    public var isActive: Bool {
        expiresAt > Date()
    }

    enum CodingKeys: String, CodingKey {
        case holder
        case expiresAt = "expires_at"
    }
}

/// Append-only audit log entry (N11).
public struct StateAuditEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: Int64
    public let revision: Int64
    public let actor: String
    public let action: String
    public let changedFields: [String]
    public let patchJSON: String
    public let createdAt: Date

    public init(
        id: Int64,
        revision: Int64,
        actor: String,
        action: String,
        changedFields: [String],
        patchJSON: String,
        createdAt: Date
    ) {
        self.id = id
        self.revision = revision
        self.actor = actor
        self.action = action
        self.changedFields = changedFields
        self.patchJSON = patchJSON
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, revision, actor, action
        case changedFields = "changed_fields"
        case patchJSON = "patch_json"
        case createdAt = "created_at"
    }
}

/// Full authoritative snapshot returned by `rita state dump` and `GET /v1/state`.
/// Note (N2): `threads[].pinned` is the single writable truth; `pinned_thread_ids` is read-only derived.
public struct RitaWorkspaceState: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let revision: Int64
    public let projects: [ProjectRecord]
    public let threads: [WorkspaceThreadSummary]
    public let pinnedThreadIDs: [String]
    public let collapsedProjectIDs: [String]
    public let projectModels: [String: String]
    public let botAliases: [String: String]
    public let agentAvatars: [String: String]
    public let threadParticipants: [String: [String]]
    public let apiBots: [WorkspaceAPIBotSummary]
    public let plugins: [String: Bool]
    public let extra: [String: JSONValue]
    public let activeLease: WorkspaceStateLease?

    public init(
        schemaVersion: Int = WorkspaceStateConstants.currentSchemaVersion,
        revision: Int64,
        projects: [ProjectRecord],
        threads: [WorkspaceThreadSummary],
        pinnedThreadIDs: [String],
        collapsedProjectIDs: [String],
        projectModels: [String: String],
        botAliases: [String: String],
        agentAvatars: [String: String],
        threadParticipants: [String: [String]] = [:],
        apiBots: [WorkspaceAPIBotSummary],
        plugins: [String: Bool],
        extra: [String: JSONValue],
        activeLease: WorkspaceStateLease? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.projects = projects
        self.threads = threads
        self.pinnedThreadIDs = pinnedThreadIDs
        self.collapsedProjectIDs = collapsedProjectIDs
        self.projectModels = projectModels
        self.botAliases = botAliases
        self.agentAvatars = agentAvatars
        self.threadParticipants = threadParticipants
        self.apiBots = apiBots
        self.plugins = plugins
        self.extra = extra
        self.activeLease = activeLease
    }

    enum CodingKeys: String, CodingKey {
        case revision, projects, threads, plugins, extra
        case schemaVersion = "schema_version"
        case pinnedThreadIDs = "pinned_thread_ids"
        case collapsedProjectIDs = "collapsed_project_ids"
        case projectModels = "project_models"
        case botAliases = "bot_aliases"
        case agentAvatars = "agent_avatars"
        case threadParticipants = "thread_participants"
        case apiBots = "api_bots"
        case activeLease = "active_lease"
    }
}

public struct WorkspaceStateApplyResult: Codable, Sendable, Equatable {
    public let revision: Int64
    public let previousRevision: Int64
    public let changedFields: [String]
    public let changes: [String]
    public let dryRun: Bool

    public init(
        revision: Int64,
        previousRevision: Int64,
        changedFields: [String] = [],
        changes: [String],
        dryRun: Bool
    ) {
        self.revision = revision
        self.previousRevision = previousRevision
        self.changedFields = changedFields
        self.changes = changes
        self.dryRun = dryRun
    }

    enum CodingKeys: String, CodingKey {
        case revision, changes
        case previousRevision = "previous_revision"
        case changedFields = "changed_fields"
        case dryRun = "dry_run"
    }
}

public struct WorkspaceDeleteRequest: Codable, Sendable {
    public let kind: String // "project" | "thread"
    public let id: String
    public let confirmed: Bool
    public let actor: String?

    public init(kind: String, id: String, confirmed: Bool, actor: String? = nil) {
        self.kind = kind
        self.id = id
        self.confirmed = confirmed
        self.actor = actor
    }
}

public struct WorkspaceLeaseRequest: Codable, Sendable {
    public let holder: String
    public let ttlSeconds: Int?

    public init(holder: String, ttlSeconds: Int? = 60) {
        self.holder = holder
        self.ttlSeconds = ttlSeconds
    }

    enum CodingKeys: String, CodingKey {
        case holder
        case ttlSeconds = "ttl_seconds"
    }
}

public enum WorkspaceStateError: Error, LocalizedError, Sendable, Equatable {
    case revisionConflict(expected: Int64, got: Int64, changedFields: [String], changedBy: String)
    case upgradeRequired(expected: Int, got: Int?)
    case leaseHeld(holder: String, expiresAt: Date)
    case readOnlyField(String, hint: String? = nil)
    case invalidPatch(String)
    case confirmationRequired(String)
    case notFound(kind: String, id: String)
    case nothingToUndo
    case undoConflict(expected: Int64, current: Int64, changedBy: String)

    public var httpStatusCode: Int {
        switch self {
        case .revisionConflict, .upgradeRequired, .leaseHeld, .undoConflict:
            return 409
        case .notFound:
            return 404
        case .readOnlyField, .invalidPatch, .confirmationRequired, .nothingToUndo:
            return 422
        }
    }

    public var errorCode: String {
        switch self {
        case .revisionConflict: return "revision_conflict"
        case .upgradeRequired: return "upgrade_required"
        case .leaseHeld: return "lease_held"
        case .readOnlyField: return "read_only_field"
        case .invalidPatch: return "invalid_patch"
        case .confirmationRequired: return "confirmation_required"
        case .notFound: return "not_found"
        case .nothingToUndo: return "nothing_to_undo"
        case .undoConflict: return "undo_conflict"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .revisionConflict(let expected, let got, let fields, let by):
            let f = fields.isEmpty ? "" : "（变更字段：\(fields.joined(separator: ", "))，操作者：\(by)）"
            return "状态版本冲突（当前 revision=\(expected)，收到 base_revision=\(got)）\(f)"
        case .upgradeRequired(let expected, let got):
            let gotStr = got.map(String.init) ?? "缺失"
            return "schema_version 不匹配（期望 \(expected)，收到 \(gotStr)），请先执行 rita state schema 获取最新字段契约。"
        case .leaseHeld(let holder, _):
            return "当前工作台正由 `\(holder)` 持有短租约，写入已被拦截；请稍后重试或等待租约释放。"
        case .readOnlyField(let field, let hint):
            if let hint, !hint.isEmpty {
                return "字段 `\(field)` 为只读：\(hint)"
            }
            return "字段 `\(field)` 为只读或受安全策略保护，禁止通过状态补丁修改。"
        case .invalidPatch(let reason):
            return "状态补丁校验失败：\(reason)"
        case .confirmationRequired(let reason):
            return "高风险删除操作不可撤回，需要显式确认（confirmed: true）：\(reason)"
        case .notFound(let kind, let id):
            return "未找到目标 \(kind)：\(id)"
        case .nothingToUndo:
            return "当前没有可撤回的状态快照。"
        case .undoConflict(let expected, let current, let by):
            return "无法撤回：当前版本（\(current)）已被 \(by) 修改（上次补丁版本为 \(expected)）。"
        }
    }

    /// Structured JSON payload for HTTP 404 / 409 / 422 responses (N5, N7, D2).
    public func structuredPayload() -> JSONValue {
        switch self {
        case .revisionConflict(let expected, let got, let fields, let by):
            return .object([
                "code": .string(errorCode),
                "error": .string(localizedDescription),
                "current_revision": .int(expected),
                "got_revision": .int(got),
                "changed_fields": .array(fields.map(JSONValue.string)),
                "changed_by": .string(by)
            ])
        case .upgradeRequired(let expected, let got):
            return .object([
                "code": .string(errorCode),
                "error": .string(localizedDescription),
                "expected_schema_version": .int(Int64(expected)),
                "got_schema_version": got.map { .int(Int64($0)) } ?? .null,
                "writable_fields": .array(WorkspaceStateConstants.writableFields.map(JSONValue.string))
            ])
        case .leaseHeld(let holder, let expiresAt):
            return .object([
                "code": .string(errorCode),
                "error": .string(localizedDescription),
                "lease_holder": .string(holder),
                "expires_at": .string(expiresAt.formatted(.iso8601))
            ])
        case .undoConflict(let expected, let current, let by):
            return .object([
                "code": .string(errorCode),
                "error": .string(localizedDescription),
                "current_revision": .int(current),
                "expected_revision": .int(expected),
                "changed_by": .string(by)
            ])
        default:
            return .object([
                "code": .string(errorCode),
                "error": .string(localizedDescription)
            ])
        }
    }
}
