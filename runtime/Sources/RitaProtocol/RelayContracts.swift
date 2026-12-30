import Foundation

/// Minimal, non-overlapping relay status lifecycle (P0-2: no dead `planning` state, no dual-write with `stopReason`).
public enum RelayStatus: String, Codable, Sendable, Equatable {
    case running
    case waitingUser = "waiting_user"
    case done
    case aborted
}

/// Deterministic stop/pause reason recorded alongside terminal or waiting states.
public enum RelayStopReason: String, Codable, Sendable, Equatable {
    case done
    case needsUser = "needs_user"
    case maxRounds = "max_rounds"
    case humanInterrupt = "human_interrupt"
    case pingPongGuard = "ping_pong_guard"
    case timedOut = "timed_out"
    case staleRecovered = "stale_recovered"
    case implicitStop = "implicit_stop"
    case engineError = "engine_error"
}

/// Deterministic speaker selection after a human interrupts or chimes in during a relay (P0-3 / R15).
public enum RelayResumeTarget: Codable, Sendable, Equatable {
    /// Record the human's message as a human turn (does NOT consume `maxRounds`), then hand back to the previously active engine.
    case humanThenPrevious
    /// Hand directly back to the previously active engine.
    case previousActive
    /// Hand explicitly to a chosen engine.
    case specific(EngineID)
}

/// A participant in a lightweight natural-language relay workflow.
public struct RelayParticipant: Codable, Sendable, Equatable, Identifiable {
    public var id: String { participantKey }
    /// Participant key: `"engine:codex"` or `"api:<botID>"`.
    public let participantKey: String
    public let engineID: EngineID?
    public let apiBotID: String?
    public let displayName: String
    public let role: String
    /// True when the role is a code-review/audit role (enforces `--sandbox read-only` on Codex; static review).
    public let isReadOnlyReviewer: Bool
    /// Optional model alias requested in natural language (e.g. `"opus"`, `"sonnet"`, `"gpt-5.4"`).
    public let modelHint: String?

    public init(
        engineID: EngineID,
        role: String,
        isReadOnlyReviewer: Bool = false,
        modelHint: String? = nil
    ) {
        self.participantKey = "engine:\(engineID.rawValue)"
        self.engineID = engineID
        self.apiBotID = nil
        self.displayName = modelHint.map { "\(engineID.displayName) (\($0))" } ?? engineID.displayName
        self.role = role
        self.isReadOnlyReviewer = isReadOnlyReviewer
        self.modelHint = modelHint
    }

    public init(
        apiBotID: String,
        displayName: String,
        role: String,
        isReadOnlyReviewer: Bool = false,
        modelHint: String? = nil
    ) {
        self.participantKey = "api:\(apiBotID)"
        self.engineID = nil
        self.apiBotID = apiBotID
        self.displayName = displayName
        self.role = role
        self.isReadOnlyReviewer = isReadOnlyReviewer
        self.modelHint = modelHint
    }
}

/// Authoritative SQLite-persisted record for a lightweight multi-agent relay run.
public struct RelayRunRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let threadID: String
    public let projectID: String
    public let goal: String
    public let participants: [RelayParticipant]
    public var status: RelayStatus
    public var currentRound: Int
    public let maxRounds: Int
    public var activeParticipantKey: String?
    public var worktreePath: String?
    public var branchName: String?
    /// Monotonically incremented on human interrupt/pause for Freshness Check (P0-3 / R5).
    public var generation: Int
    /// Last SHA-256 progress fingerprint over worktree status + diff stat (R6).
    public var progressHash: String?
    /// Consecutive rounds with identical `progressHash` (triggers `.pingPongGuard` at >= 3).
    public var noProgressStreak: Int
    public var lastHandoffReason: String?
    public var stopReason: RelayStopReason?
    /// Updated at round start and on streaming delta to detect crashed/hung relays (P0-1 / R10 / R11).
    public var heartbeatAt: Date
    /// Per-round wall-clock deadline (default 180s).
    public var roundDeadlineAt: Date?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = "rel_\(UUID().uuidString.prefix(12).lowercased())",
        threadID: String,
        projectID: String,
        goal: String,
        participants: [RelayParticipant],
        status: RelayStatus = .running,
        currentRound: Int = 0,
        maxRounds: Int = 6,
        activeParticipantKey: String? = nil,
        worktreePath: String? = nil,
        branchName: String? = nil,
        generation: Int = 1,
        progressHash: String? = nil,
        noProgressStreak: Int = 0,
        lastHandoffReason: String? = nil,
        stopReason: RelayStopReason? = nil,
        heartbeatAt: Date = Date(),
        roundDeadlineAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.threadID = threadID
        self.projectID = projectID
        self.goal = goal
        self.participants = participants
        self.status = status
        self.currentRound = currentRound
        self.maxRounds = max(2, min(maxRounds, 12))
        self.activeParticipantKey = activeParticipantKey ?? participants.first?.participantKey
        self.worktreePath = worktreePath
        self.branchName = branchName
        self.generation = generation
        self.progressHash = progressHash
        self.noProgressStreak = noProgressStreak
        self.lastHandoffReason = lastHandoffReason
        self.stopReason = stopReason
        self.heartbeatAt = heartbeatAt
        self.roundDeadlineAt = roundDeadlineAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var activeParticipant: RelayParticipant? {
        guard let key = activeParticipantKey else { return participants.first }
        return participants.first(where: { $0.participantKey == key })
    }
}

/// Parsed protocol marker from the last non-empty line outside fenced code blocks.
public enum RelaySignal: Sendable, Equatable {
    case handoff(targetParticipantKey: String, reason: String)
    case done
    case needsUser(question: String)
    case none
}

/// Pure decision output from `RelayLifecycle.decide`.
public enum RelayNextAction: Sendable, Equatable {
    case dispatch(participantKey: String, nextRound: Int, handoffReason: String)
    case waitForUser(question: String, stopReason: RelayStopReason)
    case complete(stopReason: RelayStopReason)
    case discardStale
}

/// Result of natural-language relay intent parsing.
public struct RelayIntentPlan: Sendable, Equatable {
    public let goal: String
    public let participants: [RelayParticipant]
    public let maxRounds: Int

    public init(goal: String, participants: [RelayParticipant], maxRounds: Int = 6) {
        self.goal = goal
        self.participants = participants
        self.maxRounds = maxRounds
    }
}
