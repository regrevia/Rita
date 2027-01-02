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
public enum RelayMode: String, Codable, Sendable { case discussion, workflow }

public struct DiscussionTurn: Codable, Sendable, Equatable {
    public let round: Int
    public let messageID: String?
    public let model: String?
    public let excerpt: String
    public let followUp: String?
    public let failure: String?
    public let question: String?

    public static func brief(_ text: String) -> String {
        text.dropFirst(1500).isEmpty ? text : String(text.prefix(1100)) + "…[截断]…" + text.suffix(400)
    }

    public init(round: Int, messageID: String?, model: String?, text: String, followUp: String?, failure: String?, question: String? = nil) {
        self.round = round
        self.messageID = messageID
        self.model = model
        self.excerpt = Self.brief(text)
        self.followUp = followUp
        self.failure = failure
        self.question = question.map { String($0.prefix(300)) }
    }
}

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
    public var mode: RelayMode?
    public var allowsEdits: Bool?
    /// Planner-selected steps run in the same isolated mode as independent replies.
    public var isolatedReply: Bool?
    public var turns: [DiscussionTurn]?
    /// Like revisions, the shared objective lives on the first member of the persisted roster.
    public var sharedGoal: String?
    public var revisions: [String]?
    public var moderatorKey: String?
    public var rounds: Int?
    public var openFloor: Bool?
    public var isDiscussion: Bool { mode == .discussion || (mode == nil && role == "圆桌讨论") }

    public init(
        engineID: EngineID,
        role: String,
        mode: RelayMode = .workflow,
        allowsEdits: Bool = false,
        isReadOnlyReviewer: Bool = false,
        modelHint: String? = nil
    ) {
        self.participantKey = "engine:\(engineID.rawValue)"
        self.mode = mode
        self.allowsEdits = allowsEdits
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
    public var participants: [RelayParticipant]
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
    /// Hard deadline for the current turn. A shorter idle timeout may fire first.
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
        // Zero denotes an unbounded shared goal, including goals restored from older builds.
        self.maxRounds = participants.first?.sharedGoal == nil ? max(2, min(maxRounds, 12)) : 0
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

    public var isDiscussion: Bool { participants.contains(where: \.isDiscussion) }
    public func permissionMode(for participant: RelayParticipant) -> BotPermissionMode {
        guard !isDiscussion, participant.isolatedReply != true, !participant.isReadOnlyReviewer,
              participant.mode != nil, !BotPermissionMode.requiresReadOnly(goal) else { return .ask }
        return .full
    }

    public var isOpenFloor: Bool { isDiscussion && participants.first?.openFloor == true }
    public var followUps: [String] {
        var keys: [String] = []
        for member in participants {
            if let key = member.turns?.first?.followUp, !keys.contains(key) { keys.append(key) }
        }
        return Array(keys.prefix(min(2, max(0, maxRounds - participants.count - 1))))
    }
    public var synthesisRound: Int { participants.count + followUps.count + 1 }
    public var discussionContext: String {
        let evidence = participants.flatMap { member in
            (member.turns ?? []).map { turn in
                let question = turn.question.map { " 追问 \(turn.followUp ?? "")：\($0)" } ?? ""
                return "[\(turn.messageID ?? "—")] \(member.displayName) #\(turn.round) \(turn.failure ?? turn.excerpt)\(question)"
            }
        }
        return (evidence + (participants.first?.revisions ?? []).map { "用户修订：\($0)" }).joined(separator: "\n")
    }

    // Older stores encoded an empty reply as a user question, even across subsequent timeouts.
    public var hasEmptyReplyNotice: Bool {
        guard let reason = lastHandoffReason else { return false }
        return reason.hasPrefix("本轮没有交付内容") || reason.hasSuffix("未返回正文，发送「继续」可重试该成员。")
    }

    public var sharedGoal: String? { participants.first?.sharedGoal }

    public var canResume: Bool {
        status == .waitingUser || (status == .aborted &&
            ((sharedGoal != nil && stopReason == .maxRounds) || stopReason == .staleRecovered || stopReason == .timedOut || stopReason == .engineError))
    }

    // Only the unstarted suffix can move. The first member owns revisions and moderation.
    public var nextCandidates: ArraySlice<RelayParticipant> {
        guard sharedGoal == nil, status == .running, currentRound < maxRounds, currentRound > 0 else { return [] }
        if let flow = RoundWorkflow(participants) {
            return currentRound <= flow.discussions ? participants.suffix(flow.writers.count) : []
        }
        guard let index = participants.firstIndex(where: { $0.participantKey == activeParticipantKey }),
              !isDiscussion || currentRound == index + 1 else { return [] }
        return participants.dropFirst(index + 1)
    }

    public mutating func prioritizeNext(_ key: String) {
        let candidates = nextCandidates
        guard let index = candidates.firstIndex(where: { $0.participantKey == key }),
              index != candidates.startIndex else { return }
        let member = participants.remove(at: index)
        participants.insert(member, at: candidates.startIndex)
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
public struct RelayIntentPlan: Codable, Sendable, Equatable {
    public var mode: RelayMode { participants.contains(where: \.isDiscussion) ? .discussion : .workflow }
    public let goal: String
    public let participants: [RelayParticipant]
    public let maxRounds: Int

    public static func sharedGoal(_ objective: String, engines: [EngineID], allowEdits: Bool) -> Self {
        let members = engines.enumerated().map { index, engine in
            let reviewer = index == engines.count - 1
            var member = RelayParticipant(engineID: engine, role: reviewer ? "目标验收" : "目标推进",
                                          allowsEdits: allowEdits && !reviewer, isReadOnlyReviewer: reviewer)
            member.isolatedReply = !allowEdits
            if index == 0 { member.sharedGoal = objective }
            return member
        }
        return Self(goal: objective, participants: members, maxRounds: 0)
    }

    public init(goal: String, participants: [RelayParticipant], maxRounds: Int = 6) {
        self.goal = goal
        self.participants = participants
        self.maxRounds = maxRounds
    }
}

/// Minimal control-plane snapshot. Excludes prompts, paths and model output.
public struct RelaySelection: Codable, Equatable, Sendable {
    public let threadID: String
    public let runID: String
    public let generation: Int
    public let round: Int
    public let status: RelayStatus
    public let active: [EngineID]
    public let candidates: [EngineID]
    public let next: EngineID?

    public init(parallelIn threadID: String, stream: UUID, status: RelayStatus, active: [EngineID]) {
        self.threadID = threadID
        runID = stream.uuidString
        generation = 0
        round = 1
        self.status = status
        self.active = active
        candidates = []
        next = nil
    }

    public init(run: RelayRunRecord, candidates: [EngineID], next: EngineID?) {
        threadID = run.threadID
        runID = run.id
        generation = run.generation
        round = run.currentRound
        status = run.status
        let members = RoundWorkflow(run.participants)?.members(at: run.currentRound) ?? [run.activeParticipant].compactMap { $0 }
        active = run.status == .running ? members.compactMap(\.engineID) : []
        self.candidates = candidates
        self.next = next
    }
}

public struct RelayChoice: Codable, Sendable {
    public let snapshot: RelaySelection
    public let engine: EngineID?

    public init(snapshot: RelaySelection, engine: EngineID?) {
        self.snapshot = snapshot
        self.engine = engine
    }
}
