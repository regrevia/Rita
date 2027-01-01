import Foundation
import RitaProtocol
import Synchronization

/// A single sleeper per turn. Text deltas only move an in-memory deadline.
public final class RelayProgress: Sendable {
    public static let defaultIdleSeconds: TimeInterval = 180
    static let maximumWindows = 3
    private let idle: Duration
    private let limit: ContinuousClock.Instant
    private let deadline: Mutex<ContinuousClock.Instant>

    init(seconds: TimeInterval) {
        let start = ContinuousClock.now
        idle = .seconds(max(0.05, seconds))
        limit = start + idle * Self.maximumWindows
        deadline = Mutex(start + idle)
    }

    public func record(_ event: CLIStreamEvent) {
        switch event {
        case .text(let text) where text.contains(where: { !$0.isWhitespace }): break
        case .phase(.tool), .activity, .plan: break
        default: return
        }
        deadline.withLock { end in
            let now = ContinuousClock.now
            if now < end { end = min(limit, now + idle) }
        }
    }

    func waitForTimeout() async throws -> Never {
        while true {
            let (end, expired) = deadline.withLock { ($0, ContinuousClock.now >= $0) }
            if expired {
                let reason = end == limit ? "已达到本轮时间上限" : "长时间没有新输出或工具活动"
                throw NSError(domain: "RitaRelay", code: 408, userInfo: [NSLocalizedDescriptionKey: reason])
            }
            try await Task.sleep(until: end, clock: .continuous)
        }
    }
}

/// Coordinates Lightweight Relay Workflows across multiple local CLI engines & API Bots:
/// - Single authoritative state in SQLite (`relay_runs`) with partial unique index (`status = 'running'`)
/// - Relay-scoped serialization via `ParticipantTurnSerializer` covering BOTH CLI engines and API Bots (R16)
/// - Pins `threads.worktree_path` ONCE at relay start so `SessionLifecycle` stays stable across rounds (R9)
/// - Per-round wall-clock deadline + heartbeat refresh + startup stale recovery (P0-1 / R10 / R11)
/// - Instant human interrupt (`generation += 1` + task cancellation) & deterministic resume without consuming `maxRounds` (P0-3 / R5 / R15)
public actor RelayCoordinator {
    private let store: SQLiteStore
    private let worktreeManager: WorktreeManager
    private let turnSerializer: ParticipantTurnSerializer
    private let eventBus: EventBus

    /// Active in-flight Swift tasks keyed by `threadID` so human interrupt immediately cancels the running subprocess.
    private var activeTasks: [String: Task<Void, Never>] = [:]

    public init(
        store: SQLiteStore,
        worktreeManager: WorktreeManager,
        turnSerializer: ParticipantTurnSerializer,
        eventBus: EventBus
    ) {
        self.store = store
        self.worktreeManager = worktreeManager
        self.turnSerializer = turnSerializer
        self.eventBus = eventBus
    }

    /// P0-1 / R11: Called at runtime bootstrap to recover any `status = 'running'` rows left by a prior crash.
    @discardableResult
    public func recoverStaleRelays(staleThresholdSeconds: TimeInterval = 120, now: Date = Date()) async throws -> [RelayRunRecord] {
        let recovered = try await store.recoverStaleRelayRuns(staleThresholdSeconds: staleThresholdSeconds, now: now)
        for run in recovered {
            await publishRelayEvent(run)
        }
        return recovered
    }

    public func activeRelay(threadID: String) async throws -> RelayRunRecord? {
        try await store.getActiveRelayRun(threadID: threadID)
    }

    public func latestRelay(threadID: String) async throws -> RelayRunRecord? {
        try await store.getLatestRelayRun(threadID: threadID)
    }

    /// Starts a new relay run in `threadID`, pinning a single shared worktree on `threads.worktree_path`
    /// if the project is a git repository and the thread does not already have a pinned worktree (R9).
    public func beginRelay(
        threadID: String,
        projectID: String,
        repoPath: String?,
        plan: RelayIntentPlan,
        createIsolatedWorktree: Bool = true
    ) async throws -> RelayRunRecord {
        var pinnedWorktree: String? = nil
        var pinnedBranch: String? = nil

        // Text-only plans never borrow or clean up the thread’s worktree.
        let isolated = plan.participants.contains { $0.isolatedReply == true }
        if plan.mode == .discussion {
            guard plan.maxRounds >= plan.participants.count + (plan.participants.first?.openFloor == true ? 0 : 1) else {
                throw NSError(domain: "RitaRelay", code: 422, userInfo: [NSLocalizedDescriptionKey: "请增加发言预算或减少参与者"])
            }
        } else if !isolated, let thread = try await store.listThreads(projectID: projectID).first(where: { $0.id == threadID }),
           let existingWT = thread.worktreePath,
           !existingWT.isEmpty,
           FileManager.default.fileExists(atPath: existingWT) {
            // Reuse already-pinned thread worktree (R9: never create a second worktree)
            pinnedWorktree = existingWT
        } else if !isolated, createIsolatedWorktree, let repoPath, FileManager.default.fileExists(atPath: "\(repoPath)/.git") {
            let wtID = "relay-\(UUID().uuidString.prefix(8).lowercased())"
            let info = try worktreeManager.createWorktree(repoPath: repoPath, threadID: wtID)
            pinnedWorktree = info.path
            pinnedBranch = info.branch
            try await store.setThreadWorktreePath(threadID: threadID, worktreePath: info.path)
        }

        if plan.participants.first?.sharedGoal != nil && plan.participants.contains(where: { $0.allowsEdits == true }) {
            guard let pinnedWorktree, let repoPath,
                  Self.isGoalWorktree(pinnedWorktree, repo: repoPath) else {
                throw NSError(domain: "RitaRelay", code: 422, userInfo: [NSLocalizedDescriptionKey: "无法建立独立工作树，请使用 Git 项目或只读目标。"])
            }
        }
        let initialHash = pinnedWorktree.map { worktreeManager.computeProgressHash(in: $0) }
        let now = Date()
        let run = RelayRunRecord(
            threadID: threadID,
            projectID: projectID,
            goal: plan.goal,
            participants: plan.participants,
            status: .running,
            currentRound: 1,
            maxRounds: plan.maxRounds,
            activeParticipantKey: plan.participants.first?.participantKey,
            worktreePath: pinnedWorktree,
            branchName: pinnedBranch,
            generation: 1,
            progressHash: initialHash,
            noProgressStreak: 0,
            lastHandoffReason: nil,
            stopReason: nil,
            heartbeatAt: now,
            roundDeadlineAt: now.addingTimeInterval(RelayProgress.defaultIdleSeconds * Double(RelayProgress.maximumWindows)),
            createdAt: now,
            updatedAt: now
        )
        let saved = try await store.createRelayRun(run)
        await publishRelayEvent(saved)
        return saved
    }

    /// A read-only barrier. All members see the same input, then publish in plan order.
    public func discussStep(_ run: RelayRunRecord, models: [EngineID: String], context: String,
                            core: RitaRuntimeCore, directory: String?, instructions: [EngineID: String] = [:], nextSpeaker: @escaping @Sendable () async -> String? = { nil }) async throws -> (RelayRunRecord, [MessageRecord]) {
        try await turnSerializer.withLock(key: "relay:\(run.id)") { [store] in
            guard let flow = RoundWorkflow(run.participants), run.currentRound <= flow.discussions,
                  let live = try await store.getActiveRelayRun(threadID: run.threadID),
                  live.id == run.id, live.generation == run.generation, live.currentRound == run.currentRound else {
                throw CancellationError()
            }
            let reads = flow.readers
            let records = reads.map { RunRecord(threadID: run.threadID, targetKind: "engine",
                                                 targetID: $0.engineID?.rawValue ?? "", status: .running) }
            do {
                for record in records { _ = try await store.insertRun(record) }
                let replies = try await withThrowingTaskGroup(of: (Int, String).self) { group in
                    for (index, reader) in reads.enumerated() {
                        guard let engine = reader.engineID else { throw CancellationError() }
                        let prompt = (instructions[engine] ?? "") + RelayLifecycle.buildRelayPromptHarness(run: run, participant: reader,
                                                                          deltaContext: context, gitDiffStat: nil)
                        group.addTask {
                            let text = try await core.readOnlyReply(engine, model: models[engine], prompt: prompt, timeout: 100, directory: directory)
                            return (index, text)
                        }
                    }
                    var result = Array(repeating: "", count: reads.count)
                    for try await (index, text) in group { result[index] = text }
                    return result
                }
                try Task.checkCancellation()
                let choice = run.currentRound == flow.discussions ? await nextSpeaker() : nil
                guard var fresh = try await store.getActiveRelayRun(threadID: run.threadID),
                      fresh.id == run.id, fresh.generation == run.generation else { throw CancellationError() }
                var messages: [MessageRecord] = []
                var request: (Int, String)?
                for (i, text) in replies.enumerated() {
                    let (signal, output) = RelayLifecycle.parseSignalAndStrip(from: text, allowedParticipants: reads)
                    if case .needsUser(let question) = signal {
                        if request == nil { request = (i, question) }
                    } else if output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        throw CLIRunnerError.processFailed(exitCode: 1, stderr: "\(reads[i].displayName) 未返回讨论内容")
                    }
                    if !output.isEmpty {
                        messages.append(MessageRecord(threadID: run.threadID, role: .assistant, content: output,
                                                      runID: records[i].id, authorKey: reads[i].participantKey))
                    }
                }
                if let (i, question) = request {
                    fresh.status = .waitingUser
                    fresh.stopReason = .needsUser
                    fresh.lastHandoffReason = question
                    fresh.activeParticipantKey = reads[i].participantKey
                } else {
                    if let choice { fresh.prioritizeNext(choice) }
                    fresh.currentRound += 1
                    fresh.activeParticipantKey = RoundWorkflow(fresh.participants)?.members(at: fresh.currentRound).first?.participantKey
                    fresh.lastHandoffReason = nil
                }
                fresh.updatedAt = Date()
                fresh.heartbeatAt = fresh.updatedAt
                try Task.checkCancellation()
                try await store.commitDiscussionStep(fresh, previous: run, messages: messages, records: records)
                await self.publishRelayEvent(fresh)
                return (fresh, messages)
            } catch {
                for record in records {
                    try? await store.finishRun(id: record.id, status: Task.isCancelled ? .cancelled : .failed,
                                               exitCode: nil, errorMessage: nil)
                }
                throw error
            }
        }
    }

    /// Executes a single relay turn serialized under `"relay:\(run.id)"` (protects BOTH CLI engines & API Bots — R16),
    /// enforces per-round timeout (R10), parses & strips protocol markers (R12), updates `progressHash` (R6),
    /// and returns the next deterministic `RelayNextAction`.
    public func executeSerializedRound(
        runID: String,
        threadID: String,
        roundTimeoutSeconds: TimeInterval = RelayProgress.defaultIdleSeconds,
        messageID: String? = nil,
        model: String? = nil,
        spokenParticipantKeys _: Set<String> = [],
        runner: @escaping @Sendable (RelayRunRecord, RelayParticipant) async throws -> String
    ) async throws -> (run: RelayRunRecord, cleanedOutput: String, action: RelayNextAction) {
        try await executeSerializedRound(runID: runID, threadID: threadID, roundTimeoutSeconds: roundTimeoutSeconds,
                                         messageID: messageID, model: model) { run, participant, _ in
            try await runner(run, participant)
        }
    }

    public func executeSerializedRound(
        runID: String,
        threadID: String,
        roundTimeoutSeconds: TimeInterval = RelayProgress.defaultIdleSeconds,
        messageID: String? = nil,
        model: String? = nil,
        nextSpeaker: @escaping @Sendable () async -> String? = { nil },
        runner: @escaping @Sendable (RelayRunRecord, RelayParticipant, RelayProgress) async throws -> String
    ) async throws -> (run: RelayRunRecord, cleanedOutput: String, action: RelayNextAction) {
        return try await turnSerializer.withLock(key: "relay:\(runID)") { [store, worktreeManager] in
            guard var current = try await store.getActiveRelayRun(threadID: threadID),
                  current.id == runID,
                  let participant = current.activeParticipant else {
                throw NSError(domain: "RitaRelay", code: 409, userInfo: [NSLocalizedDescriptionKey: "接力已结束或被中断"])
            }

            guard roundTimeoutSeconds.isFinite, roundTimeoutSeconds > 0, roundTimeoutSeconds < Double(Int.max / RelayProgress.maximumWindows) else {
                throw NSError(domain: "RitaRelay", code: 422, userInfo: [NSLocalizedDescriptionKey: "无效的接力超时时间"])
            }
            if let flow = RoundWorkflow(current.participants), current.currentRound <= flow.discussions {
                throw NSError(domain: "RitaRelay", code: 409, userInfo: [NSLocalizedDescriptionKey: "请先完成并行讨论"])
            }
            let capturedGeneration = current.generation
            let hardTimeout = max(0.05, roundTimeoutSeconds) * Double(RelayProgress.maximumWindows)
            let roundStart = Date()
            current.heartbeatAt = roundStart
            current.roundDeadlineAt = roundStart.addingTimeInterval(hardTimeout)
            try await store.updateRelayRun(current)
            await self.publishRelayEvent(current)

            let progress = RelayProgress(seconds: roundTimeoutSeconds)
            let runSnapshot = current
            let rawOutput: String
            var missed: String?
            do {
                rawOutput = try await withThrowingTaskGroup(of: String.self) { group in
                    group.addTask {
                        try await runner(runSnapshot, participant, progress)
                    }
                    group.addTask {
                        try await progress.waitForTimeout()
                    }
                    guard let first = try await group.next() else {
                        throw NSError(domain: "RitaRelay", code: 500, userInfo: [NSLocalizedDescriptionKey: "接力轮次未返回结果"])
                    }
                    group.cancelAll()
                    return first
                }
            } catch {
                // Re-read to see if human interrupted while running
                let latest = try await store.getLatestRelayRun(threadID: threadID) ?? current
                if latest.id != runID || latest.generation != capturedGeneration || latest.status != .running {
                    return (latest, "", .discardStale)
                }
                var timedOutRun = latest
                let isTimeout: Bool
                if case CLIRunnerError.processFailed(124, _) = error {
                    isTimeout = true
                } else {
                    isTimeout = (error as NSError).domain == "RitaRelay" && (error as NSError).code == 408
                }
                if latest.isDiscussion && latest.currentRound < latest.synthesisRound && !Task.isCancelled && !(error is CancellationError) {
                    missed = isTimeout ? "超时" : "未回应"
                    rawOutput = ""
                } else {
                    let question = isTimeout
                        ? "\(participant.displayName) 超时，\(error.localizedDescription)。发送「继续」可重试。"
                        : error.localizedDescription
                    timedOutRun.roundDeadlineAt = nil
                    timedOutRun.status = .waitingUser
                    timedOutRun.stopReason = isTimeout ? .timedOut : .engineError
                    timedOutRun.generation += 1
                    timedOutRun.updatedAt = Date()
                    try await store.updateRelayRun(timedOutRun)
                    await self.publishRelayEvent(timedOutRun)
                    return (
                        timedOutRun,
                        "",
                        .waitForUser(question: question, stopReason: timedOutRun.stopReason ?? .engineError)
                    )
                }
            }

            let choice = await nextSpeaker()
            // Re-read authoritative row after slow execution for Freshness Check (R5)
            guard var fresh = try await store.getLatestRelayRun(threadID: threadID), fresh.id == runID else {
                return (current, "", .discardStale)
            }

            let (signal, cleaned) = RelayLifecycle.parseSignalAndStrip(
                from: rawOutput,
                allowedParticipants: fresh.participants
            )

            if fresh.isDiscussion, fresh.generation == capturedGeneration, fresh.status == .running,
               let index = fresh.participants.firstIndex(where: { $0.participantKey == participant.participantKey }) {
                let empty = cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                var followUp: String?
                var question: String?
                if !empty, fresh.currentRound <= fresh.participants.count,
                   case .handoff(let target, let reason) = signal, target != participant.participantKey {
                    question = reason
                    followUp = target
                }
                let turn = DiscussionTurn(round: fresh.currentRound, messageID: empty ? nil : messageID,
                                          model: model, text: cleaned, followUp: followUp,
                                          failure: empty ? (missed ?? "未回应") : nil, question: question)
                var turns = fresh.participants[index].turns ?? []
                turns.removeAll { $0.round == fresh.currentRound }
                turns.append(turn)
                fresh.participants[index].turns = turns
            }
            // Compare completed reviews only. A read-only goal can progress without any Git changes.
            let nextHash: String?
            if fresh.sharedGoal != nil {
                if participant.isReadOnlyReviewer {
                    let changes = fresh.worktreePath.map { worktreeManager.computeProgressHash(in: $0) } ?? ""
                    nextHash = BotHomeManager.sha256Hex(Data((changes + "\n" + cleaned).utf8))
                } else {
                    nextHash = nil
                }
            } else {
                nextHash = fresh.isDiscussion ? nil : fresh.worktreePath.map { worktreeManager.computeProgressHash(in: $0) }
            }

            var proposed = fresh
            if let choice { proposed.prioritizeNext(choice) }
            let action = RelayLifecycle.decide(
                run: proposed,
                capturedGeneration: capturedGeneration,
                signal: signal,
                currentProgressHash: nextHash,
                hasOutput: !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )

            let now = Date()
            fresh.roundDeadlineAt = nil
            fresh.heartbeatAt = now
            fresh.updatedAt = now
            if let nextHash {
                if fresh.progressHash == nextHash {
                    fresh.noProgressStreak += 1
                } else {
                    fresh.progressHash = nextHash
                    fresh.noProgressStreak = 0
                }
            }

            switch action {
            case .discardStale:
                return (fresh, "", .discardStale)
            case .dispatch(let nextKey, let nextRound, let reason):
                fresh.participants = proposed.participants
                fresh.activeParticipantKey = nextKey
                fresh.currentRound = nextRound
                fresh.lastHandoffReason = reason
                fresh.roundDeadlineAt = now.addingTimeInterval(hardTimeout)
                try await store.updateRelayRun(fresh)
                await self.publishRelayEvent(fresh)
            case .waitForUser(let question, let stopReason):
                fresh.status = .waitingUser
                fresh.stopReason = stopReason
                fresh.lastHandoffReason = question
                try await store.updateRelayRun(fresh)
                _ = try? await store.createNeedsYouItem(
                    NeedsYouItem(
                        threadID: threadID,
                        title: "接力需要你确认",
                        question: question
                    )
                )
                let waitNotice = "↳ 接力已暂停等待你指示：\(question)"
                _ = try? await store.insertMessage(MessageRecord(threadID: threadID, role: .system, content: waitNotice))
                await self.publishRelayEvent(fresh)
            case .complete(let stopReason):
                fresh.status = stopReason == .done ? .done : .aborted
                fresh.stopReason = stopReason
                // Lazy cleanup: if worktree has zero changes (pure discussion), clean it quietly
                if fresh.sharedGoal == nil, !fresh.isDiscussion, fresh.status == .done, let wt = fresh.worktreePath,
                   worktreeManager.isWorkingTreeClean(in: wt),
                   let project = try? await store.listProjects().first(where: { $0.id == fresh.projectID }) {
                    try? worktreeManager.removeWorktree(repoPath: project.rootPath, worktreePath: wt, force: true)
                    try? await store.setThreadWorktreePath(threadID: threadID, worktreePath: nil)
                    fresh.worktreePath = nil
                    fresh.branchName = nil
                }
                try await store.updateRelayRun(fresh)
                if !fresh.isOpenFloor {
                    let doneNotice = fresh.sharedGoal != nil ? "↳ 目标已验收。" :
                        Self.humanReadableStopNotice(stopReason: stopReason, rounds: fresh.currentRound, maxRounds: fresh.maxRounds)
                    _ = try? await store.insertMessage(MessageRecord(threadID: threadID, role: .system, content: doneNotice))
                }
                await self.publishRelayEvent(fresh)
            }

            return (fresh, cleaned, action)
        }
    }

    public static func humanReadableStopNotice(stopReason: RelayStopReason, rounds: Int, maxRounds: Int) -> String {
        switch stopReason {
        case .done:
            return "↳ 接力已完成（共 \(rounds) 轮）。"
        case .maxRounds:
            return "↳ 轮次预算不足，接力已停止，尚未验收（上限 \(maxRounds) 轮）。"
        case .implicitStop:
            return "↳ 接力已结束，尚未验收。"
        case .pingPongGuard:
            return "↳ 连续多轮无新增改动，已触发防空转保护并暂停。"
        case .timedOut:
            return "↳ 本轮接力超时，已暂停等待你指示。"
        case .humanInterrupt:
            return "↳ 已由你暂停接力。"
        case .staleRecovered:
            return "↳ 检测到上次接力异常中断，已自动恢复并释放锁。"
        case .needsUser:
            return "↳ 接力已暂停，等待你的答复。"
        case .engineError:
            return "↳ 接力因引擎异常中止，锁已释放。"
        }
    }

    /// P1-2: Refreshes heartbeat timestamp during streaming deltas.
    public func touchHeartbeat(runID: String) async {
        try? await store.touchRelayHeartbeat(runID: runID)
    }

    /// P0-2: Immediately aborts an active relay and releases `ux_active_relay_per_thread`.
    @discardableResult
    public func abortRelay(
        threadID: String,
        stopReason: RelayStopReason = .engineError,
        message: String? = nil
    ) async throws -> RelayRunRecord? {
        if let task = activeTasks.removeValue(forKey: threadID) {
            task.cancel()
        }
        let notice = message ?? Self.humanReadableStopNotice(stopReason: stopReason, rounds: 0, maxRounds: 0)
        guard let aborted = try await store.abortActiveRelay(
            threadID: threadID,
            stopReason: stopReason,
            systemNotice: notice
        ) else {
            return nil
        }
        await publishRelayEvent(aborted)
        return aborted
    }

    /// P0-3 / R5: Human chime-in or pause button immediately cancels the active task & bumps `generation += 1`.
    @discardableResult
    public func interruptRelay(threadID: String) async throws -> RelayRunRecord? {
        let interruptedTask = activeTasks.removeValue(forKey: threadID)
        guard let paused = try await store.interruptActiveRelay(threadID: threadID) else {
            return nil
        }
        interruptedTask?.cancel()
        await publishRelayEvent(paused)
        return paused
    }

    public static func isGoalWorktree(_ path: String, repo: String) -> Bool {
        let dir = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var directory: ObjCBool = false
        return dir != URL(fileURLWithPath: repo).resolvingSymlinksInPath()
            && FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path, isDirectory: &directory)
            && !directory.boolValue
    }

    public func changeGoal(_ original: RelayRunRecord, objective: String?) async throws -> RelayRunRecord {
        try await turnSerializer.withLock(key: "relay:\(original.id)") { [store] in
            guard var run = try await store.getLatestRelayRun(threadID: original.threadID),
                  run.id == original.id, run.generation == original.generation, run.sharedGoal != nil,
                  run.status != .running, objective == nil || (run.canResume && objective?.isEmpty == false) else {
                throw NSError(domain: "RitaRelay", code: 409, userInfo: [NSLocalizedDescriptionKey: "目标状态已变化，请刷新后重试。"])
            }
            run.participants[0].sharedGoal = objective
            if objective == nil {
                run.status = .aborted
                run.stopReason = .humanInterrupt
                run.lastHandoffReason = nil
            }
            run.generation += 1
            run.updatedAt = Date()
            try await store.updateRelayRun(run)
            return run
        }
    }

    /// P0-3 / R15: Resumes a waiting relay after human chime-in without consuming `maxRounds`,
    /// deterministically selecting the next participant via `RelayResumeTarget`.
    public func resumeRelay(
        threadID: String,
        humanPrompt: String?,
        target: RelayResumeTarget = .humanThenPrevious
    ) async throws -> RelayRunRecord {
        guard var latest = try await store.getLatestRelayRun(threadID: threadID), latest.canResume else {
            throw NSError(domain: "RitaRelay", code: 404, userInfo: [NSLocalizedDescriptionKey: "当前会话没有可恢复的接力"])
        }
        let prompt = humanPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let prompt, !prompt.isEmpty, !latest.participants.isEmpty {
            var revisions = latest.participants[0].revisions ?? []
            revisions.append(String(prompt.prefix(1200)))
            latest.participants[0].revisions = Array(revisions.suffix(4))
        }
        if latest.hasEmptyReplyNotice {
            latest.lastHandoffReason = nil
        } else if latest.stopReason == .needsUser, let question = latest.lastHandoffReason {
            // Keep the referent of a short answer without treating the agent's question as an instruction.
            latest.lastHandoffReason = "此前提问：" + String(question.prefix(320))
        }
        if latest.sharedGoal != nil {
            latest.progressHash = nil
            if latest.stopReason == .maxRounds {
                latest.activeParticipantKey = latest.participants.first?.participantKey
                latest.currentRound += 1
            }
        }
        let nextParticipant = RelayLifecycle.nextParticipantAfterHumanInterrupt(run: latest, target: target)
        latest.status = .running
        latest.stopReason = nil
        latest.activeParticipantKey = nextParticipant?.participantKey ?? latest.participants.first?.participantKey
        latest.generation += 1
        latest.heartbeatAt = Date()
        latest.roundDeadlineAt = Date().addingTimeInterval(RelayProgress.defaultIdleSeconds * Double(RelayProgress.maximumWindows))
        latest.updatedAt = Date()
        // Notice: `currentRound` is NOT incremented for the human round (R15)!
        try await store.commitRelayResume(latest, prompt: prompt)
        await publishRelayEvent(latest)
        return latest
    }

    public func registerActiveTask(_ task: Task<Void, Never>, for threadID: String) {
        activeTasks[threadID]?.cancel()
        activeTasks[threadID] = task
    }

    public func clearActiveTask(for threadID: String) {
        activeTasks.removeValue(forKey: threadID)
    }

    private func publishRelayEvent(_ run: RelayRunRecord) async {
        var payload: [String: JSONValue] = [
            "relay_id": .string(run.id),
            "thread_id": .string(run.threadID),
            "status": .string(run.status.rawValue),
            "current_round": .int(Int64(run.currentRound)),
            "max_rounds": .int(Int64(run.maxRounds)),
            "generation": .int(Int64(run.generation))
        ]
        if let active = run.activeParticipantKey {
            payload["active_participant_key"] = .string(active)
        }
        if let activeName = run.activeParticipant?.displayName {
            payload["active_display_name"] = .string(activeName)
        }
        if let reason = run.lastHandoffReason {
            payload["handoff_reason"] = .string(reason)
        }
        if let stop = run.stopReason {
            payload["stop_reason"] = .string(stop.rawValue)
        }
        if let wt = run.worktreePath {
            payload["worktree_path"] = .string(wt)
        }
        if let br = run.branchName {
            payload["branch_name"] = .string(br)
        }
        await eventBus.publish(topic: .relayUpdated, threadID: run.threadID, payload: .object(payload))
    }
}
