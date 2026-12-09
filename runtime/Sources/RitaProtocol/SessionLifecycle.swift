import Foundation

/// Distinguishes project threads (longer-lived, drift-sensitive) from 1v1 direct bot chats
/// (shorter-lived to prevent context rot, no workspace drift semantics).
public struct SessionPolicy: Codable, Sendable, Equatable {
    public var maxTurns: Int
    public var idleTTL: TimeInterval
    public var rotateOnWorkspaceDrift: Bool
    /// Anti-flap window: if the user switches back to a recently retired same-fingerprint
    /// session within this interval, revive it instead of spawning a brand new epoch.
    public var reuseRetiredWindow: TimeInterval

    public init(
        maxTurns: Int,
        idleTTL: TimeInterval,
        rotateOnWorkspaceDrift: Bool,
        reuseRetiredWindow: TimeInterval = 15 * 60
    ) {
        self.maxTurns = maxTurns
        self.idleTTL = idleTTL
        self.rotateOnWorkspaceDrift = rotateOnWorkspaceDrift
        self.reuseRetiredWindow = reuseRetiredWindow
    }

    /// Project thread defaults: 40 turns, 72h idle TTL (survives Fri->Mon weekend), drift rotation ON.
    public static let project = SessionPolicy(
        maxTurns: 40,
        idleTTL: 72 * 3600,
        rotateOnWorkspaceDrift: true,
        reuseRetiredWindow: 15 * 60
    )

    /// Direct 1v1 bot defaults: 12 turns, 12h idle TTL (prevents snowballing), drift rotation OFF.
    public static let directBot = SessionPolicy(
        maxTurns: 12,
        idleTTL: 12 * 3600,
        rotateOnWorkspaceDrift: false,
        reuseRetiredWindow: 15 * 60
    )
}

/// Canonical workspace identity WITHOUT HEAD sha (normal commits on the same branch do not trigger rotation).
public struct WorkspaceFingerprint: Codable, Sendable, Hashable, CustomStringConvertible {
    public let repoRoot: String
    public let branch: String
    public let worktreePath: String

    public init(repoRoot: String, branch: String, worktreePath: String) {
        self.repoRoot = repoRoot
        self.branch = branch
        self.worktreePath = worktreePath
    }

    public var rawValue: String {
        "\(repoRoot)|\(branch)|\(worktreePath)"
    }

    public var description: String { rawValue }

    public static func parse(_ raw: String) -> WorkspaceFingerprint {
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        return WorkspaceFingerprint(
            repoRoot: parts.count > 0 ? parts[0] : "",
            branch: parts.count > 1 ? parts[1] : "",
            worktreePath: parts.count > 2 ? parts[2] : ""
        )
    }
}

public enum SessionState: String, Codable, Sendable {
    case active
    case retired
}

public enum SessionRetireReason: String, Codable, Sendable {
    case turnCap = "turn_cap"
    case idleTTL = "idle_ttl"
    case drift
    case manual
    case resumeFailed = "resume_failed"

    public var displayLabel: String {
        switch self {
        case .turnCap: return "达到轮次上限"
        case .idleTTL: return "空闲超时"
        case .drift: return "工作区或分支切换"
        case .manual: return "手动重置"
        case .resumeFailed: return "旧会话恢复失败"
        }
    }
}

/// Persisted row in `thread_sessions` (enforced by partial unique index `WHERE state = 'active'`).
public struct ThreadSessionRecord: Codable, Sendable, Equatable {
    public let threadID: String
    public let participantKey: String
    public let epoch: Int
    public let sessionID: String
    public let state: SessionState
    public let turnCount: Int
    public let startedAt: Date
    public let lastActiveAt: Date
    public let workspaceFingerprint: String
    public let lastSyncedMessageID: String?
    public let retireReason: SessionRetireReason?

    public init(
        threadID: String,
        participantKey: String,
        epoch: Int,
        sessionID: String,
        state: SessionState,
        turnCount: Int,
        startedAt: Date,
        lastActiveAt: Date,
        workspaceFingerprint: String,
        lastSyncedMessageID: String? = nil,
        retireReason: SessionRetireReason? = nil
    ) {
        self.threadID = threadID
        self.participantKey = participantKey
        self.epoch = epoch
        self.sessionID = sessionID
        self.state = state
        self.turnCount = turnCount
        self.startedAt = startedAt
        self.lastActiveAt = lastActiveAt
        self.workspaceFingerprint = workspaceFingerprint
        self.lastSyncedMessageID = lastSyncedMessageID
        self.retireReason = retireReason
    }

    enum CodingKeys: String, CodingKey {
        case epoch, state
        case threadID = "thread_id"
        case participantKey = "participant_key"
        case sessionID = "session_id"
        case turnCount = "turn_count"
        case startedAt = "started_at"
        case lastActiveAt = "last_active_at"
        case workspaceFingerprint = "workspace_fingerprint"
        case lastSyncedMessageID = "last_synced_message_id"
        case retireReason = "retire_reason"
    }
}

/// Deterministic, byte-budgeted handoff payload (ZERO LLM summarization calls):
/// - Recent 4 turns truncated to ~1800 chars
/// - Last full assistant message up to ~4000 chars
/// - Compact git ground truth (`branch` + `status --short` + `diff --stat`)
public struct SessionHandoff: Codable, Sendable, Equatable {
    public let reason: SessionRetireReason
    public let previousEpoch: Int
    public let promptBlock: String

    public init(reason: SessionRetireReason, previousEpoch: Int, promptBlock: String) {
        self.reason = reason
        self.previousEpoch = previousEpoch
        self.promptBlock = promptBlock
    }

    public static func buildDeterministic(
        reason: SessionRetireReason,
        previousEpoch: Int,
        recentMessages: [(role: MessageRole, author: String, content: String)],
        gitGroundTruth: String?,
        recentTurnsCharBudget: Int = 1800,
        lastAssistantCharBudget: Int = 4000
    ) -> SessionHandoff {
        var sections: [String] = []
        sections.append("[上下文已轮转（原因：\(reason.displayLabel)，原第 \(previousEpoch) 段）]")

        if let git = gitGroundTruth?.trimmingCharacters(in: .whitespacesAndNewlines), !git.isEmpty {
            sections.append(git)
        }

        if let lastAssistant = recentMessages.last(where: {
            $0.role == .assistant && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            let clipped = clip(lastAssistant.content, limit: lastAssistantCharBudget)
            sections.append("上一条结论（\(lastAssistant.author)）：\n\(clipped)")
        }

        let recentWindow = recentMessages.suffix(8).filter {
            !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !recentWindow.isEmpty {
            var lines: [String] = []
            var used = 0
            for item in recentWindow.reversed() {
                let entry = "\(item.author): \(item.content.trimmingCharacters(in: .whitespacesAndNewlines))"
                if used + entry.count > recentTurnsCharBudget {
                    let remaining = max(0, recentTurnsCharBudget - used)
                    if remaining >= 80 {
                        lines.append(clip(entry, limit: remaining))
                    }
                    break
                }
                lines.append(entry)
                used += entry.count + 2
            }
            if !lines.isEmpty {
                sections.append("最近对话摘录：\n" + lines.reversed().joined(separator: "\n\n"))
            }
        }

        return SessionHandoff(
            reason: reason,
            previousEpoch: previousEpoch,
            promptBlock: sections.joined(separator: "\n\n")
        )
    }

    private static func clip(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        if text.count <= limit { return text }
        let idx = text.index(text.startIndex, offsetBy: max(0, limit - 1))
        return String(text[..<idx]) + "…"
    }
}

/// Output of `SessionLifecycle.decide(...)`. Pure value type, zero IO.
public struct SessionDecision: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// Resume the current active session without rotating.
        case resumeActive
        /// Start a brand-new session (either first turn or after retiring active).
        case startFresh
        /// Revive a recently retired session matching the current workspace fingerprint (anti-flap).
        case reviveRetired(epoch: Int)
    }

    public let action: Action
    public let resumeSessionID: String?
    public let nextEpoch: Int
    public let retireReason: SessionRetireReason?
    public let needsDeterministicHandoff: Bool

    public init(
        action: Action,
        resumeSessionID: String?,
        nextEpoch: Int,
        retireReason: SessionRetireReason?,
        needsDeterministicHandoff: Bool
    ) {
        self.action = action
        self.resumeSessionID = resumeSessionID
        self.nextEpoch = nextEpoch
        self.retireReason = retireReason
        self.needsDeterministicHandoff = needsDeterministicHandoff
    }
}

/// Pure, deterministic session lifecycle decision engine shared by macOS Desktop, Web, and CLI.
/// Zero IO, zero wall-clock reads (`now` injected), zero network calls.
public enum SessionLifecycle {
    public static func decide(
        active: ThreadSessionRecord?,
        retiredMatching: ThreadSessionRecord? = nil,
        policy: SessionPolicy,
        now: Date,
        workspace: WorkspaceFingerprint
    ) -> SessionDecision {
        // Case 1: No active session yet
        guard let active else {
            if let retired = retiredMatching,
               retired.state == .retired,
               retired.workspaceFingerprint == workspace.rawValue,
               retired.retireReason == .drift,
               now.timeIntervalSince(retired.lastActiveAt) <= policy.reuseRetiredWindow,
               retired.turnCount < policy.maxTurns {
                return SessionDecision(
                    action: .reviveRetired(epoch: retired.epoch),
                    resumeSessionID: retired.sessionID,
                    nextEpoch: retired.epoch,
                    retireReason: nil,
                    needsDeterministicHandoff: false
                )
            }
            let baseEpoch = (retiredMatching?.epoch ?? 0) + 1
            return SessionDecision(
                action: .startFresh,
                resumeSessionID: nil,
                nextEpoch: baseEpoch,
                retireReason: nil,
                needsDeterministicHandoff: false
            )
        }

        // Case 2: Evaluate retirement triggers in strict deterministic priority order:
        // 1) Workspace drift -> 2) Idle TTL -> 3) Turn cap
        if policy.rotateOnWorkspaceDrift && active.workspaceFingerprint != workspace.rawValue {
            // Anti-flap: if user switched back to a branch/worktree retired within `reuseRetiredWindow`, revive it!
            if let retired = retiredMatching,
               retired.state == .retired,
               retired.workspaceFingerprint == workspace.rawValue,
               retired.retireReason == .drift,
               now.timeIntervalSince(retired.lastActiveAt) <= policy.reuseRetiredWindow,
               retired.turnCount < policy.maxTurns {
                return SessionDecision(
                    action: .reviveRetired(epoch: retired.epoch),
                    resumeSessionID: retired.sessionID,
                    nextEpoch: retired.epoch,
                    retireReason: .drift,
                    needsDeterministicHandoff: false
                )
            }
            return SessionDecision(
                action: .startFresh,
                resumeSessionID: nil,
                nextEpoch: max(active.epoch, retiredMatching?.epoch ?? 0) + 1,
                retireReason: .drift,
                needsDeterministicHandoff: true
            )
        }

        let idleSeconds = now.timeIntervalSince(active.lastActiveAt)
        if idleSeconds >= policy.idleTTL {
            return SessionDecision(
                action: .startFresh,
                resumeSessionID: nil,
                nextEpoch: active.epoch + 1,
                retireReason: .idleTTL,
                needsDeterministicHandoff: true
            )
        }

        if active.turnCount >= policy.maxTurns {
            return SessionDecision(
                action: .startFresh,
                resumeSessionID: nil,
                nextEpoch: active.epoch + 1,
                retireReason: .turnCap,
                needsDeterministicHandoff: true
            )
        }

        // Case 3: Healthy active session -> resume cleanly
        return SessionDecision(
            action: .resumeActive,
            resumeSessionID: active.sessionID,
            nextEpoch: active.epoch,
            retireReason: nil,
            needsDeterministicHandoff: false
        )
    }
}
