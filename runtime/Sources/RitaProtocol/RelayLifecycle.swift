import Foundation

/// Pure, zero-IO decision engine for Rita's Lightweight Relay Workflow.
/// Covers:
/// - Natural-language role/sequence intent detection with parallel-comparison false-positive rejection (R1)
/// - Fenced-code-block-safe protocol marker parsing and content stripping (R12)
/// - Generation freshness check, round cap, progressHash ping-pong guard, and conservative `.none` fallback (R3-R7)
/// - Deterministic next-speaker selection after human interrupt without consuming `maxRounds` (R15)
public enum RelayLifecycle {
    /// Words that indicate a parallel comparison rather than a sequential relay workflow (R1).
    private static let comparisonExclusionKeywords: [String] = [
        "比较", "对比", "各自", "分别", "评价", "谁更好", "哪个更好",
        "compare", "comparison", "versus", " vs ", "each of you", "side by side"
    ]

    /// Words that indicate sequential collaboration / role assignment.
    private static let relayRoleKeywords: [String] = [
        "实现", "开发", "编写", "写代码", "写测试", "修复", "重构",
        "审阅", "审查", "评审", "复审", "审计", "测试", "验证", "验收", "方案", "设计",
        "然后", "接着", "再让", "交给", "接力", "分工",
        "implement", "build", "review", "audit", "fix", "test", "plan", "then", "handoff"
    ]

    private static let reviewRoleKeywords: [String] = [
        "审阅", "审查", "评审", "复审", "审计", "review", "audit"
    ]

    private static let implementRoleKeywords: [String] = [
        "实现", "开发", "编写", "写代码", "写功能", "修复", "重构", "implement", "build", "code", "fix"
    ]

    /// Deterministic local intent parser (0ms, 0 extra tokens).
    /// Returns `nil` for ordinary single-agent chat or parallel comparison queries.
    public static func parseIntent(
        from prompt: String,
        availableEngines: [EngineID] = EngineID.allCases,
        maxRounds: Int = 6
    ) -> RelayIntentPlan? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        // R1: Reject parallel comparison prompts so "@Claude @Codex 比较一下" stays parallel!
        for kw in comparisonExclusionKeywords {
            if lowered.contains(kw) {
                return nil
            }
        }

        // Must express some role/workflow/sequence intent
        let hasRelayIntent = relayRoleKeywords.contains(where: { lowered.contains($0) })
        guard hasRelayIntent else { return nil }

        // Find all distinct mentioned engines in order of appearance
        let engineAliases: [(EngineID, [String])] = [
            (.claude, ["claude code", "claudecode", "@claude", "claude"]),
            (.codex, ["@codex", "codex"]),
            (.dsh, ["deepseek harness", "deepseek", "@dsh", "dsh"]),
            (.antigravity, ["@antigravity", "@agy", "antigravity", "agy"]),
            (.workbuddy, ["@workbuddy", "workbuddy"])
        ]

        var matched: [(engine: EngineID, index: String.Index, roleSnippet: String)] = []
        for (engine, aliases) in engineAliases {
            guard availableEngines.contains(engine) else { continue }
            var earliest: Range<String.Index>?
            for alias in aliases {
                if let range = lowered.range(of: alias) {
                    if earliest == nil || range.lowerBound < earliest!.lowerBound {
                        earliest = range
                    }
                }
            }
            if let range = earliest {
                // Inspect only up to the next clause boundary so one agent's role doesn't spill into another's
                let afterStart = range.upperBound
                let maxEnd = lowered.index(afterStart, offsetBy: 24, limitedBy: lowered.endIndex) ?? lowered.endIndex
                let rawSnippet = String(lowered[afterStart..<maxEnd])
                let clauseDelimiters = CharacterSet(charactersIn: "，,。.;；\n")
                let snippet = rawSnippet.components(separatedBy: clauseDelimiters).first ?? rawSnippet
                matched.append((engine, range.lowerBound, snippet))
            }
        }

        guard matched.count >= 2 else { return nil }
        matched.sort { $0.index < $1.index }

        var participants: [RelayParticipant] = matched.map { item in
            let isReview = reviewRoleKeywords.contains(where: { item.roleSnippet.contains($0) })
            let isImpl = implementRoleKeywords.contains(where: { item.roleSnippet.contains($0) })
            let roleLabel: String
            if isReview && !isImpl {
                roleLabel = "代码审阅与静态检查"
            } else if isImpl {
                roleLabel = "开发实现"
            } else {
                roleLabel = "协同处理"
            }
            return RelayParticipant(
                engineID: item.engine,
                role: roleLabel,
                isReadOnlyReviewer: isReview && !isImpl
            )
        }

        // Order: if user wrote "Claude Code 审阅，Codex 开发", put the implementer first!
        if participants.first?.isReadOnlyReviewer == true,
           let implIdx = participants.firstIndex(where: { !$0.isReadOnlyReviewer }) {
            let impl = participants.remove(at: implIdx)
            participants.insert(impl, at: 0)
        }

        return RelayIntentPlan(goal: trimmed, participants: participants, maxRounds: maxRounds)
    }

    /// Parses `[HANDOFF: ...]`, `[DONE]`, or `[NEEDS_USER: ...]` ONLY on the last non-empty line
    /// outside fenced code blocks, and strips that marker line from the persisted assistant text (R12).
    public static func parseSignalAndStrip(
        from assistantText: String,
        allowedParticipants: [RelayParticipant]
    ) -> (signal: RelaySignal, cleanedText: String) {
        let lines = assistantText.components(separatedBy: .newlines)

        // Track fenced code blocks so markers inside ```...``` are NEVER recognized (R12)
        var inFence = false
        var lineInFence: [Bool] = []
        lineInFence.reserveCapacity(lines.count)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
                lineInFence.append(true)
            } else {
                lineInFence.append(inFence)
            }
        }

        guard let lastNonEmptyIdx = lines.indices.reversed().first(where: {
            !lines[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else {
            return (.none, assistantText)
        }

        // If the last non-empty line is inside a code fence, treat as `.none`
        if lineInFence[lastNonEmptyIdx] {
            return (.none, assistantText)
        }

        let lastLine = lines[lastNonEmptyIdx].trimmingCharacters(in: .whitespacesAndNewlines)

        func stripLastLine() -> String {
            var copy = lines
            copy.remove(at: lastNonEmptyIdx)
            return copy.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 1. [DONE]
        if lastLine.uppercased() == "[DONE]" {
            return (.done, stripLastLine())
        }

        // 2. [NEEDS_USER: <question>]
        if lastLine.uppercased().hasPrefix("[NEEDS_USER:"), lastLine.hasSuffix("]") {
            let innerStart = lastLine.index(lastLine.startIndex, offsetBy: "[NEEDS_USER:".count)
            let innerEnd = lastLine.index(before: lastLine.endIndex)
            let question = String(lastLine[innerStart..<innerEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (.needsUser(question: question.isEmpty ? "需要你确认下一步方案" : question), stripLastLine())
        }

        // 3. [HANDOFF: @target <reason>]
        if lastLine.uppercased().hasPrefix("[HANDOFF:"), lastLine.hasSuffix("]") {
            let innerStart = lastLine.index(lastLine.startIndex, offsetBy: "[HANDOFF:".count)
            let innerEnd = lastLine.index(before: lastLine.endIndex)
            let body = String(lastLine[innerStart..<innerEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = body.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            if let rawTarget = parts.first {
                let targetToken = String(rawTarget).trimmingCharacters(in: CharacterSet(charactersIn: "@")).lowercased()
                let reason = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : "请接手处理"
                if let matched = matchParticipant(token: targetToken, in: allowedParticipants) {
                    return (.handoff(targetParticipantKey: matched.participantKey, reason: reason), stripLastLine())
                }
            }
            return (.none, stripLastLine())
        }

        return (.none, assistantText)
    }

    private static func matchParticipant(token: String, in participants: [RelayParticipant]) -> RelayParticipant? {
        for p in participants {
            if p.participantKey.lowercased() == token || p.displayName.lowercased() == token {
                return p
            }
            if let eng = p.engineID {
                let candidates: [String]
                switch eng {
                case .claude: candidates = ["claude", "claudecode", "claude-code"]
                case .codex: candidates = ["codex"]
                case .dsh: candidates = ["dsh", "deepseek", "deepseek-harness", "deepseek_harness"]
                case .antigravity: candidates = ["antigravity", "agy"]
                case .workbuddy: candidates = ["workbuddy"]
                }
                if candidates.contains(token) {
                    return p
                }
            }
        }
        return nil
    }

    /// Pure relay transition decision function.
    public static func decide(
        run: RelayRunRecord,
        capturedGeneration: Int,
        signal: RelaySignal,
        currentProgressHash: String?,
        spokenParticipantKeys: Set<String>
    ) -> RelayNextAction {
        // 1. Freshness Check (P0-3 / R5): discard stale turn if human interrupted or paused
        if capturedGeneration != run.generation || run.status != .running {
            return .discardStale
        }

        // 2. Explicit terminal or waiting signals
        switch signal {
        case .done:
            return .complete(stopReason: .done)
        case .needsUser(let question):
            return .waitForUser(question: question, stopReason: .needsUser)
        case .handoff, .none:
            break
        }

        // 3. Hard round cap (R4)
        if run.currentRound >= run.maxRounds {
            return .complete(stopReason: .maxRounds)
        }

        // 4. Progress-hash ping-pong guard (R6): 3 consecutive rounds with identical worktree hash
        if let prevHash = run.progressHash,
           let curHash = currentProgressHash,
           !prevHash.isEmpty,
           prevHash == curHash,
           run.noProgressStreak + 1 >= 3 {
            return .waitForUser(
                question: "连续 3 轮接力未产生新的代码改动，已触发防空转熔断，请指示下一步。",
                stopReason: .pingPongGuard
            )
        }

        // 5. Explicit handoff
        if case .handoff(let targetKey, let reason) = signal {
            guard run.participants.contains(where: { $0.participantKey == targetKey }) else {
                return .complete(stopReason: .implicitStop)
            }
            // Prevent self-handoff loop
            if targetKey == run.activeParticipantKey {
                return .waitForUser(
                    question: "当前 Agent 尝试连续交棒给自己，已暂停等待你确认。",
                    stopReason: .pingPongGuard
                )
            }
            return .dispatch(participantKey: targetKey, nextRound: run.currentRound + 1, handoffReason: reason)
        }

        // 6. Conservative `.none` fallback (R7):
        // Only auto-handoff ONCE on round 1 if the next teammate hasn't spoken yet; otherwise stop cleanly.
        if run.currentRound == 1,
           let nextUnspoken = run.participants.first(where: { !spokenParticipantKeys.contains($0.participantKey) }) {
            return .dispatch(
                participantKey: nextUnspoken.participantKey,
                nextRound: run.currentRound + 1,
                handoffReason: "请按你的角色（\(nextUnspoken.role)）继续处理"
            )
        }

        return .complete(stopReason: .implicitStop)
    }

    /// Deterministic next speaker after human chime-in / interrupt (P0-3 / R15).
    /// Note: Human round does NOT increment `currentRound` (does NOT consume `maxRounds`).
    public static func nextParticipantAfterHumanInterrupt(
        run: RelayRunRecord,
        target: RelayResumeTarget = .humanThenPrevious
    ) -> RelayParticipant? {
        switch target {
        case .humanThenPrevious, .previousActive:
            return run.activeParticipant ?? run.participants.first
        case .specific(let engineID):
            return run.participants.first(where: { $0.engineID == engineID })
                ?? RelayParticipant(engineID: engineID, role: "协同处理")
        }
    }

    /// Builds the compact (<220 token) relay prompt harness for the active participant.
    public static func buildRelayPromptHarness(
        run: RelayRunRecord,
        participant: RelayParticipant,
        deltaContext: String,
        gitDiffStat: String?
    ) -> String {
        let teammates = run.participants
            .filter { $0.participantKey != participant.participantKey }
            .map { p in
                let handle = p.engineID?.rawValue ?? p.displayName
                return "@\(handle) (\(p.role))"
            }
            .joined(separator: ", ")

        var lines: [String] = [
            "[Rita Relay · Round \(run.currentRound)/\(run.maxRounds)]",
            "Goal: \(run.goal)",
            "Your role: \(participant.role)\(participant.isReadOnlyReviewer ? " (static review, read-only)" : "")",
            "Teammates: \(teammates)"
        ]
        if let wt = run.worktreePath, let br = run.branchName {
            lines.append("Workspace: \(wt) (branch: \(br))")
        }
        if let diff = gitDiffStat, !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("Git diff summary:\n\(diff.prefix(1200))")
        }
        if !deltaContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("Context since your last turn:\n\(deltaContext)")
        }
        lines.append("""
        When finished, end your reply with EXACTLY ONE marker on the last line (outside any code block):
        - [HANDOFF: @<teammate> <one-line instruction>]
        - [NEEDS_USER: <question for human>]
        - [DONE]
        """)
        return lines.joined(separator: "\n")
    }
}
