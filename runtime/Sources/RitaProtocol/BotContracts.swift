import Foundation

/// Controls how Rita assembles cross-session memory context in the prompt layer
/// (orthogonal to CLI-specific flags; `onDemand` is the default to match Simpler-by-Default & zero-bloat).
public enum ContextPolicy: String, Codable, Sendable, CaseIterable {
    /// Inject zero Rita-side context and zero handoff (clean bug repro / strict code review).
    case off
    /// Default: zero pre-injection; appends a single line telling the agent to call `memory_context` when needed.
    case onDemand = "on_demand"
    /// Pre-recall 1–3 relevant memory cards into the prompt (useful for engines without MCP).
    case auto

    public var displayName: String {
        switch self {
        case .off: return "关闭"
        case .onDemand: return "按需"
        case .auto: return "自动"
        }
    }
}

/// Execution permission boundary for a first-class Rita Bot.
public enum BotPermissionMode: String, Codable, Sendable, CaseIterable {
    public static func requiresReadOnly(_ text: String) -> Bool {
        text.range(of: "只读|仅读|仅分析|仅查看|只看不改|不改文件|禁止修改|不能修改|不得修改|不要写入|禁止写入|不要调用工具|不使用工具|不修改|不要改|不写入|不调用工具|禁用工具|read[ -]?only|no tools|do not (edit|modify|write)", options: [.regularExpression, .caseInsensitive]) != nil
    }

    case ask
    case acceptEdits = "accept_edits"
    case full
}

/// First-class Bot entity that owns a Bot Home directory (`SOUL.md`, `RULES.md`, `MEMORY.md`, `memory/`)
/// and can participate across multiple project threads (project-first advantage over Orca).
public struct BotRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let avatarKey: String?
    public let purpose: String
    public let engineID: EngineID?
    public let apiBotID: String?
    public let homePath: String
    public let permissionMode: BotPermissionMode
    public let enabled: Bool
    public let rulesChecksum: String?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        avatarKey: String? = nil,
        purpose: String,
        engineID: EngineID? = nil,
        apiBotID: String? = nil,
        homePath: String,
        permissionMode: BotPermissionMode = .ask,
        enabled: Bool = true,
        rulesChecksum: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.avatarKey = avatarKey
        self.purpose = purpose
        self.engineID = engineID
        self.apiBotID = apiBotID
        self.homePath = homePath
        self.permissionMode = permissionMode
        self.enabled = enabled
        self.rulesChecksum = rulesChecksum
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, purpose, enabled
        case avatarKey = "avatar_key"
        case engineID = "engine_id"
        case apiBotID = "api_bot_id"
        case homePath = "home_path"
        case permissionMode = "permission_mode"
        case rulesChecksum = "rules_checksum"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public struct CreateBotRequest: Codable, Sendable {
    public let name: String
    public let avatarKey: String?
    public let purpose: String
    public let engineID: EngineID?
    public let apiBotID: String?
    public let permissionMode: BotPermissionMode?
    public let soulMarkdown: String?

    public init(
        name: String,
        avatarKey: String? = nil,
        purpose: String,
        engineID: EngineID? = .claude,
        apiBotID: String? = nil,
        permissionMode: BotPermissionMode? = .ask,
        soulMarkdown: String? = nil
    ) {
        self.name = name
        self.avatarKey = avatarKey
        self.purpose = purpose
        self.engineID = engineID
        self.apiBotID = apiBotID
        self.permissionMode = permissionMode
        self.soulMarkdown = soulMarkdown
    }

    enum CodingKeys: String, CodingKey {
        case name, purpose
        case avatarKey = "avatar_key"
        case engineID = "engine_id"
        case apiBotID = "api_bot_id"
        case permissionMode = "permission_mode"
        case soulMarkdown = "soul_markdown"
    }
}

/// Line-level diff change against a Bot's `MEMORY.md` (inspired by Orca's `applyBotMemoryChange`).
public struct BotMemoryChange: Codable, Sendable, Equatable {
    public let addLines: [String]
    public let removeLines: [String]
    public let writer: String

    public init(addLines: [String] = [], removeLines: [String] = [], writer: String = "human") {
        self.addLines = addLines
        self.removeLines = removeLines
        self.writer = writer
    }

    enum CodingKeys: String, CodingKey {
        case writer
        case addLines = "add_lines"
        case removeLines = "remove_lines"
    }
}

/// Transparent per-turn memory injection receipt (Layer 4: hover-disclosed in UI so users see exact injected facts).
public struct BotTurnReceipt: Codable, Sendable, Equatable {
    public let botID: String
    public let contextPolicy: ContextPolicy
    public let rulesVerified: Bool
    public let injectedMemoryLineCount: Int
    public let injectedMemoryPreview: [String]
    public let promptPreamble: String

    public init(
        botID: String,
        contextPolicy: ContextPolicy,
        rulesVerified: Bool,
        injectedMemoryLineCount: Int,
        injectedMemoryPreview: [String],
        promptPreamble: String
    ) {
        self.botID = botID
        self.contextPolicy = contextPolicy
        self.rulesVerified = rulesVerified
        self.injectedMemoryLineCount = injectedMemoryLineCount
        self.injectedMemoryPreview = injectedMemoryPreview
        self.promptPreamble = promptPreamble
    }

    enum CodingKeys: String, CodingKey {
        case botID = "bot_id"
        case contextPolicy = "context_policy"
        case rulesVerified = "rules_verified"
        case injectedMemoryLineCount = "injected_memory_line_count"
        case injectedMemoryPreview = "injected_memory_preview"
        case promptPreamble = "prompt_preamble"
    }
}

/// Snapshot of a Bot Home's editable & read-only files (`SOUL.md`, `RULES.md`, `MEMORY.md`).
public struct BotHomeFiles: Codable, Sendable, Equatable {
    public let botID: String
    public let soulMarkdown: String
    public let rulesMarkdown: String
    public let memoryMarkdown: String
    public let rulesVerified: Bool

    public init(
        botID: String,
        soulMarkdown: String,
        rulesMarkdown: String,
        memoryMarkdown: String,
        rulesVerified: Bool
    ) {
        self.botID = botID
        self.soulMarkdown = soulMarkdown
        self.rulesMarkdown = rulesMarkdown
        self.memoryMarkdown = memoryMarkdown
        self.rulesVerified = rulesVerified
    }

    enum CodingKeys: String, CodingKey {
        case botID = "bot_id"
        case soulMarkdown = "soul_markdown"
        case rulesMarkdown = "rules_markdown"
        case memoryMarkdown = "memory_markdown"
        case rulesVerified = "rules_verified"
    }
}

/// Zero-token human decision gate ("Needs You" inbox item).
/// Because Rita spawns CLI processes per turn and exits cleanly when awaiting human input,
/// waiting items consume zero idle tokens and zero background CPU.
public enum NeedsYouStatus: String, Codable, Sendable {
    case pending
    case resolved
    case dismissed
}

public struct NeedsYouItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let botID: String?
    public let threadID: String?
    public let title: String
    public let question: String
    public let status: NeedsYouStatus
    public let resolution: String?
    public let createdAt: Date
    public let resolvedAt: Date?

    public init(
        id: String = UUID().uuidString,
        botID: String? = nil,
        threadID: String? = nil,
        title: String,
        question: String,
        status: NeedsYouStatus = .pending,
        resolution: String? = nil,
        createdAt: Date = Date(),
        resolvedAt: Date? = nil
    ) {
        self.id = id
        self.botID = botID
        self.threadID = threadID
        self.title = title
        self.question = question
        self.status = status
        self.resolution = resolution
        self.createdAt = createdAt
        self.resolvedAt = resolvedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, title, question, status, resolution
        case botID = "bot_id"
        case threadID = "thread_id"
        case createdAt = "created_at"
        case resolvedAt = "resolved_at"
    }
}

/// Local zero-cloud recurring trigger for a Bot (morning brief, CI triage, uncommitted diff patrol).
public struct BotScheduleRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let botID: String
    public let projectID: String?
    public let name: String
    public let intervalSeconds: Int
    public let prompt: String
    public let enabled: Bool
    public let lastRunAt: Date?
    public let nextRunAt: Date?

    public init(
        id: String = UUID().uuidString,
        botID: String,
        projectID: String? = nil,
        name: String,
        intervalSeconds: Int,
        prompt: String,
        enabled: Bool = true,
        lastRunAt: Date? = nil,
        nextRunAt: Date? = nil
    ) {
        self.id = id
        self.botID = botID
        self.projectID = projectID
        self.name = name
        self.intervalSeconds = max(60, intervalSeconds)
        self.prompt = prompt
        self.enabled = enabled
        self.lastRunAt = lastRunAt
        self.nextRunAt = nextRunAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, prompt, enabled
        case botID = "bot_id"
        case projectID = "project_id"
        case intervalSeconds = "interval_seconds"
        case lastRunAt = "last_run_at"
        case nextRunAt = "next_run_at"
    }
}

/// Result of dispatching an isolated Git Worktree worker child thread.
public struct WorkerDispatchResult: Codable, Sendable, Equatable {
    public let workerThreadID: String
    public let parentThreadID: String?
    public let worktreePath: String
    public let branchName: String
    public let inboxItemID: String?

    public init(
        workerThreadID: String,
        parentThreadID: String?,
        worktreePath: String,
        branchName: String,
        inboxItemID: String? = nil
    ) {
        self.workerThreadID = workerThreadID
        self.parentThreadID = parentThreadID
        self.worktreePath = worktreePath
        self.branchName = branchName
        self.inboxItemID = inboxItemID
    }

    enum CodingKeys: String, CodingKey {
        case workerThreadID = "worker_thread_id"
        case parentThreadID = "parent_thread_id"
        case worktreePath = "worktree_path"
        case branchName = "branch_name"
        case inboxItemID = "inbox_item_id"
    }
}

/// Result of preflighting & merging an isolated Git Worktree worker branch back into the main repo branch.
public struct WorktreeMergeResult: Codable, Sendable, Equatable {
    public let merged: Bool
    public let branchName: String
    public let targetBranch: String
    public let cleanedWorktree: Bool
    public let conflictSummary: String?

    public init(
        merged: Bool,
        branchName: String,
        targetBranch: String,
        cleanedWorktree: Bool,
        conflictSummary: String? = nil
    ) {
        self.merged = merged
        self.branchName = branchName
        self.targetBranch = targetBranch
        self.cleanedWorktree = cleanedWorktree
        self.conflictSummary = conflictSummary
    }

    enum CodingKeys: String, CodingKey {
        case merged
        case branchName = "branch_name"
        case targetBranch = "target_branch"
        case cleanedWorktree = "cleaned_worktree"
        case conflictSummary = "conflict_summary"
    }
}

/// Reconciles concurrent line-level edits to `MEMORY.md` without clobbering lines added by another session.
public enum BotMemoryReconciler {
    /// Applies line-level `addLines` / `removeLines` against `currentText` while preserving
    /// any concurrent lines that appeared in `currentText` after `baseText`.
    public static func reconcile(
        baseText: String,
        currentText: String,
        change: BotMemoryChange
    ) -> String {
        func normalize(_ text: String) -> [String] {
            text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }

        let baseLines = normalize(baseText)
        let currentLines = normalize(currentText)
        let baseSet = Set(baseLines)
        let removeSet = Set(change.removeLines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })

        // Start from current lines minus explicitly removed lines (preserving concurrent additions!)
        var merged: [String] = []
        var seen: Set<String> = []
        for line in currentLines {
            if removeSet.contains(line) { continue }
            if seen.insert(line).inserted {
                merged.append(line)
            }
        }
        // Re-ensure any non-removed base lines aren't accidentally dropped if base != current
        for line in baseLines where !removeSet.contains(line) && !baseSet.isEmpty {
            // Only keep lines already present in current (respects other writers' intentional deletions)
            _ = line
        }
        // Append newly added lines deduplicated
        for raw in change.addLines {
            let clean = raw.trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty, !removeSet.contains(clean) else { continue }
            if seen.insert(clean).inserted {
                merged.append(clean)
            }
        }
        return merged.isEmpty ? "" : (merged.joined(separator: "\n") + "\n")
    }
}
