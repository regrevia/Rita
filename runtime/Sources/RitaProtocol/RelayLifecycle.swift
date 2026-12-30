import Foundation

/// Pure, zero-IO decision engine for Rita's Lightweight Relay Workflow.
/// Covers:
/// - Natural-language role/sequence intent detection with parallel-comparison false-positive rejection (R1)
/// - Fenced-code-block-safe protocol marker parsing and content stripping (R12)
/// - Generation freshness check, round cap, progressHash ping-pong guard, and ordered handoffs (R3-R7)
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
        "写文案", "文案", "文档", "写文档", "总结", "汇总", "翻译", "润色", "分析", "调研", "策划",
        "然后", "接着", "再让", "交给", "接力", "分工",
        "implement", "build", "review", "audit", "fix", "test", "plan", "design",
        "copy", "copywriting", "docs", "write", "summarize", "translate", "analyze", "research",
        "then", "handoff"
    ]

    /// Words that indicate a live multi-turn round-table discussion between agents.
    private static let discussionKeywords: [String] = [
        "讨论", "辩论", "聊聊", "聊会天", "聊聊天", "聊天", "商量", "探讨", "互相点评", "互相回应", "直接讨论", "圆桌",
        "你们俩", "你们几个", "一起聊", "一起讨论", "各抒己见", "头脑风暴",
        "discuss", "debate", "brainstorm", "roundtable", "talk to each other"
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

        // Must express either a coding workflow/role intent or a round-table discussion intent.
        let isDiscussion = discussionKeywords.contains(where: { lowered.contains($0) })
        let hasRelayIntent = relayRoleKeywords.contains(where: { lowered.contains($0) })
        guard hasRelayIntent || isDiscussion else { return nil }

        // Find all distinct mentioned engines (including model aliases like opus/sonnet/gpt-5) in order of appearance
        let engineAliases: [(EngineID, [(alias: String, modelHint: String?)])] = [
            (.claude, [
                ("@claude code", nil), ("claude code", nil), ("claudecode", nil), ("@claude", nil), ("claude", nil),
                ("@opus", "opus"), ("opus", "opus"),
                ("@sonnet", "sonnet"), ("sonnet", "sonnet"),
                ("@haiku", "haiku"), ("haiku", "haiku")
            ]),
            (.codex, [
                ("@codex", nil), ("codex", nil),
                ("@gpt-5.4", "gpt-5.4"), ("gpt-5.4", "gpt-5.4"),
                ("@gpt-5", "gpt-5"), ("gpt-5", "gpt-5")
            ]),
            (.dsh, [("deepseek harness", nil), ("deepseek", nil), ("@dsh", nil), ("dsh", nil)]),
            (.antigravity, [("@antigravity", nil), ("@agy", nil), ("antigravity", nil), ("agy", nil)]),
            (.workbuddy, [("@workbuddy", nil), ("workbuddy", nil)])
        ]

        let mentionsAll = ["@所有人", "@全体", "@全部"].contains(where: { lowered.contains($0) })
            || lowered.range(of: #"(?<![\w.+-])@all\b"#, options: .regularExpression) != nil

        var matched: [(engine: EngineID, range: Range<String.Index>, modelHint: String?)] = []
        if mentionsAll {
            for engine in availableEngines {
                matched.append((engine, lowered.startIndex..<lowered.startIndex, nil))
            }
        } else {
            for (engine, aliases) in engineAliases {
                guard availableEngines.contains(engine) else { continue }
                var earliest: (range: Range<String.Index>, modelHint: String?)?
                for entry in aliases {
                    if let range = lowered.range(of: entry.alias) {
                        if earliest == nil || range.lowerBound < earliest!.range.lowerBound {
                            earliest = (range, entry.modelHint)
                        }
                    }
                }
                if let hit = earliest {
                    matched.append((engine, hit.range, hit.modelHint))
                }
            }
        }

        // Check if the user explicitly assigned distinct roles to individual agents (e.g. "Codex 开发，Claude 审阅").
        let hasPerAgentRoleAssignment: Bool = {
            guard !mentionsAll, matched.count >= 2 else { return false }
            let ordered = matched.sorted { $0.range.lowerBound < $1.range.lowerBound }
            var assignedCount = 0
            for (index, item) in ordered.enumerated() {
                let end = index + 1 < ordered.count ? ordered[index + 1].range.lowerBound : lowered.endIndex
                let snippet = lowered[item.range.upperBound..<end].prefix(24).prefix { !"，,。.;；\n".contains($0) }
                if relayRoleKeywords.contains(where: { snippet.contains($0) }) {
                    assignedCount += 1
                }
            }
            return assignedCount >= 2
        }()

        // Round-table discussion: trigger read-only round-table when discussion intent is present
        // without explicit per-agent role assignments (e.g. "@所有人 聊会天 给一个开发 spec").
        if isDiscussion && !hasPerAgentRoleAssignment {
            let chosen: [(EngineID, String?)]
            if matched.count >= 2 {
                chosen = matched.sorted { $0.range.lowerBound < $1.range.lowerBound }.map { ($0.engine, $0.modelHint) }
            } else if availableEngines.count >= 2 {
                var picks: [(EngineID, String?)] = matched.map { ($0.engine, $0.modelHint) }
                for eng in availableEngines where !picks.contains(where: { $0.0 == eng }) {
                    picks.append((eng, nil))
                    if picks.count >= 2 { break }
                }
                chosen = picks
            } else {
                return nil
            }
            let participants = chosen.map {
                RelayParticipant(engineID: $0.0, role: "圆桌讨论", isReadOnlyReviewer: true, modelHint: $0.1)
            }
            return RelayIntentPlan(goal: trimmed, participants: participants, maxRounds: min(maxRounds, max(4, participants.count)))
        }

        guard matched.count >= 2 else { return nil }
        matched.sort { $0.range.lowerBound < $1.range.lowerBound }

        var participants: [RelayParticipant] = matched.enumerated().map { index, item in
            // A following name ends the role even when there is no punctuation.
            let end = index + 1 < matched.count ? matched[index + 1].range.lowerBound : lowered.endIndex
            let snippet = lowered[item.range.upperBound..<end].prefix(24).prefix { !"，,。.;；\n".contains($0) }
            let isReview = reviewRoleKeywords.contains(where: { snippet.contains($0) })
            let isImpl = implementRoleKeywords.contains(where: { snippet.contains($0) })
            let isCopywriting = ["写文案", "文案", "文档", "写文档", "翻译", "润色", "copy", "docs", "write", "translate"].contains(where: { snippet.contains($0) })
            let isAnalysis = ["总结", "汇总", "分析", "调研", "策划", "summarize", "analyze", "research"].contains(where: { snippet.contains($0) })
            let roleLabel: String
            if isReview && !isImpl {
                roleLabel = "代码审阅与静态检查"
            } else if isImpl {
                roleLabel = "开发实现"
            } else if isCopywriting {
                roleLabel = "文案与文档"
            } else if isAnalysis {
                roleLabel = "分析与总结"
            } else if ["方案", "设计", "design", "plan"].contains(where: { snippet.contains($0) }) {
                roleLabel = "方案设计"
            } else {
                roleLabel = "协同处理"
            }
            return RelayParticipant(
                engineID: item.engine,
                role: roleLabel,
                isReadOnlyReviewer: isReview && !isImpl,
                modelHint: item.modelHint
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
        spokenParticipantKeys _: Set<String> = [],
        hasOutput: Bool = true
    ) -> RelayNextAction {
        // 1. Freshness Check (P0-3 / R5): discard stale turn if human interrupted or paused
        if capturedGeneration != run.generation || run.status != .running {
            return .discardStale
        }

        if case .needsUser(let question) = signal {
            return .waitForUser(question: question, stopReason: .needsUser)
        }
        guard let index = run.participants.firstIndex(where: { $0.participantKey == run.activeParticipantKey }) else {
            return .waitForUser(question: "找不到当前成员，请确认分工。", stopReason: .engineError)
        }
        let current = run.participants[index]
        let next = run.participants.dropFirst(index + 1).first
        let unchanged = run.progressHash != nil && run.progressHash == currentProgressHash
        let missingChange = current.role == "开发实现" && unchanged
        if missingChange && run.noProgressStreak >= 2 {
            return .waitForUser(question: "多轮未检测到代码变化，请确认下一步。", stopReason: .pingPongGuard)
        }
        if !hasOutput || missingChange {
            let question = missingChange ? "实现阶段未检测到代码变化，请确认是否继续。" : "本轮没有交付内容，请确认是否重试。"
            return .waitForUser(question: question, stopReason: .needsUser)
        }

        // Round-table discussion: ping-pong cleanly across participants until maxRounds or [DONE].
        let isDiscussion = !run.participants.isEmpty && run.participants.allSatisfy { $0.role == "圆桌讨论" }
        if isDiscussion {
            if signal == .done { return .complete(stopReason: .done) }
            guard run.currentRound < run.maxRounds else { return .complete(stopReason: .maxRounds) }
            let nextParticipant = next ?? run.participants.first!
            return .dispatch(
                participantKey: nextParticipant.participantKey,
                nextRound: run.currentRound + 1,
                handoffReason: "请回应上一轮观点"
            )
        }

        // The plan owns the order. Only the final reviewer may return work to an implementer.
        if next == nil && signal == .done { return .complete(stopReason: .done) }
        guard run.currentRound < run.maxRounds else { return .complete(stopReason: .maxRounds) }
        if case .handoff(let key, let reason) = signal {
            if key == current.participantKey || (unchanged && run.noProgressStreak >= 2 && next == nil) {
                return .waitForUser(question: "交接未推进，请确认下一步。", stopReason: .pingPongGuard)
            }
            if next == nil, current.isReadOnlyReviewer,
               let target = run.participants.firstIndex(where: { $0.participantKey == key && $0.role == "开发实现" }) {
                // Never start a fix if no round remains to review it.
                guard run.currentRound + run.participants.count - target <= run.maxRounds else {
                    return .complete(stopReason: .maxRounds)
                }
                return .dispatch(participantKey: key, nextRound: run.currentRound + 1, handoffReason: reason)
            }
            if key == next?.participantKey {
                return .dispatch(participantKey: key, nextRound: run.currentRound + 1, handoffReason: reason)
            }
        }
        if let next {
            return .dispatch(participantKey: next.participantKey, nextRound: run.currentRound + 1, handoffReason: next.role)
        }
        return .waitForUser(question: "末轮未确认完成，请核对结果。", stopReason: .needsUser)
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
        if participant.role == "圆桌讨论" {
            let peers = run.participants.filter { $0.participantKey != participant.participantKey }.map(\.displayName).joined(separator: "、")
            var lines = [
                "议题：\(run.goal)",
                "身份：你是群聊圆桌中的 \(participant.displayName)（其他成员：\(peers)），当前第 \(run.currentRound)/\(run.maxRounds) 轮。只读讨论，不要修改文件，不要代其他成员发言。"
            ]
            if run.currentRound <= 1 {
                lines.append("请直接亮出你的核心观点与依据，简明扼要。")
            } else if run.currentRound >= run.maxRounds {
                lines.append("这是收尾轮：请综合各方已发表的观点，直接给出共同结论、核心分歧与可执行建议，末行写 [DONE]。")
            } else {
                lines.append("请直接回应上一位成员的观点（赞同、反驳或补充盲区），不要重复已说过的内容。若已达成共识，末行写 [DONE]。")
            }
            if !deltaContext.isEmpty { lines.append("前面发言：\n\(deltaContext.suffix(3600))") }
            return lines.joined(separator: "\n")
        }

        var lines = ["目标：\(run.goal)", "职责：\(participant.role)。只交付本阶段结果和依据。"]
        if participant.isReadOnlyReviewer {
            let target = run.participants.last(where: { $0.role == "开发实现" })?.engineID
            lines.append("只读审阅，通过时末行写 [DONE]。" + (target.map { "需修复写 [HANDOFF: @\($0.rawValue) 问题]。" } ?? ""))
        } else if participant.participantKey == run.participants.last?.participantKey {
            lines.append("完成时末行写 [DONE]。")
        }
        lines.append("受阻时末行写 [NEEDS_USER: 问题]。")
        if let reason = run.lastHandoffReason, reason != participant.role {
            lines.append("交接：\(reason.prefix(360))")
        }
        if let diff = gitDiffStat, !diff.isEmpty { lines.append("Git：\(diff.prefix(800))") }
        if !deltaContext.isEmpty { lines.append("上下文：\(deltaContext.suffix(3600))") }
        return lines.joined(separator: "\n")
    }
}
