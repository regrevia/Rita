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
        "比较", "对比", "各自", "各给", "各提", "各答", "分别", "独立分析", "并行分析", "独立回答", "并行回答", "independently", "in parallel", "评价", "谁更好", "哪个更好",
        "compare", "comparison", "versus", " vs ", "each of you", "side by side"
    ]

    public static func requiresSequence(_ text: String) -> Bool {
        text.range(of: #"然后(?!\s*(?:我|用户))|接着|再由|再让|依次|交给|接力|基于上一步|根据(?!这些|上述|已有|以下|当前|现有|以上|该|此)[^，。！？,]{0,8}结果|先.{1,100}再|→|->|\b(?:then|afterwards|handoff|followed by)\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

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
    public static func requestsOpenFloor(_ text: String) -> Bool {
        text.range(of: #"^\s*(?:请|让|请让)?(?:你们)?(?:@?(?:所有人|全体|全员|各位|大家|all))?[，,、\s]*(?:都|来|一起)?(?:自由发言|(?:轮流|依次|逐个|挨个|每人)(?:来|都)?(?:发个?言|说|回答|介绍|讲)|open floor\b)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func explicitlyRequestsDiscussion(_ text: String) -> Bool {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !request.contains("先确认"), !request.contains("confirm first") else { return false }
        if requestsOpenFloor(request) { return true }
        return request.range(of: #"^(?:@(?:所有人|全体|全部|all)[，,、\s]*)?(?:请)?(?:大家|你们|各位|全员)?(?:一起)?(?:讨论|圆桌|自由发言|头脑风暴|辩论)|^(?:please )?(?:discuss|brainstorm|open floor|roundtable)\b"#,
                             options: .regularExpression) != nil
    }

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

    public static let synthesisGuide = "先回答原问题，合并重复意见。只写有依据的共识，分歧说明取舍和推荐理由，待决策事项只问需要用户拍板的问题。缺席不算同意，不逐人复述，不列空项。"

    public static func focus(for goal: String, index: Int, editing: Bool = false) -> String {
        guard index >= 0, goal.range(of: #"独立|交叉复核|同一(?:份|个|段)|相同任务|报到|签到|报数|自我介绍|什么模型|啥模型|负责(?!\s*(?:汇总|总结|主持))|independently|compare|side by side"#,
                                      options: [.regularExpression, .caseInsensitive]) == nil else { return "" }
        let scopes = editing
            ? ["核心实现", "回归测试", "边界条件审查", "兼容性核查", "性能验证", "使用体验核查"]
            : ["最可行的方案和关键依据", "最可能推翻方案的反例和规避办法", "如何验证结果及验收标准", "用户实际使用的影响", "成本和性能取舍", "兼容性和迁移风险"]
        let additional = ["可替代的做法", "上线和回退条件", "长期维护成本", "关键假设和依赖", "隐私和数据边界", "可观测性"]
        let scope = scopes.indices.contains(index) ? scopes[index] : additional[(index - scopes.count) % additional.count]
        let boundary = editing && index > 0 ? (index == 1 ? "仅改相关测试。" : "只核查，不改文件。") : ""
        return "用户已分工时以原话为准。未分工时只聚焦\(scope)。\(boundary)不重复完整方案，不为凑数制造问题。"
    }

    public static func namesModerator(_ text: String, aliases: [String]) -> Bool {
        let names = aliases.filter { !$0.isEmpty }.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        guard !names.isEmpty else { return false }
        let member = #"(?<![a-z0-9])@?(?:"# + names + #")(?![a-z0-9_-])"#
        let pattern = member + #"\s*(?:来|负责|担任|作为)?\s*主持|主持人\s*(?:为|是|由|[:：])?\s*"# + member
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Deterministic local intent parser (0ms, 0 extra tokens).
    /// Returns `nil` for ordinary single-agent chat or parallel comparison queries.
    public static func parseIntent(
        from prompt: String,
        availableEngines: [EngineID] = EngineID.allCases,
        maxRounds: Int? = nil,
        allowImplicitDiscussion: Bool = true
    ) -> RelayIntentPlan? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if allowImplicitDiscussion, let plan = RoundWorkflow.parse(trimmed) {
            guard maxRounds.map({ $0 >= plan.maxRounds }) ?? true else { return nil }
            return plan
        }
        let lowered = trimmed.lowercased()

        // R1: Reject parallel comparison prompts so "@Claude @Codex 比较一下" stays parallel!
        let openFloor = allowImplicitDiscussion && (requestsOpenFloor(trimmed) || lowered.contains("自由发言") || lowered.contains("open floor"))
        let sequential = requiresSequence(lowered)
        if !openFloor && !sequential && comparisonExclusionKeywords.contains(where: lowered.contains) { return nil }

        // Must express either a coding workflow/role intent or a round-table discussion intent.
        let isDiscussion = openFloor || lowered.contains("spec") && lowered.range(of: #"\bspec\b"#, options: .regularExpression) != nil || lowered.contains("开发方案") || discussionKeywords.contains(where: { lowered.contains($0) })
        let hasRelayIntent = sequential || relayRoleKeywords.contains(where: { lowered.contains($0) })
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
                ("@gpt-5", "gpt-5"), ("gpt-5", "gpt-5"),
                ("chatgpt", nil), ("gpt", nil)
            ]),
            (.dsh, [("deepseek harness", nil), ("deepseek", nil), ("@dsh", nil), ("dsh", nil)]),
            (.antigravity, [("@antigravity", nil), ("@agy", nil), ("antigravity", nil), ("agy", nil)]),
            (.workbuddy, [("@workbuddy", nil), ("workbuddy", nil)])
        ]

        let mentionsAll = ["@所有人", "@全体", "@全部"].contains(where: { lowered.contains($0) })
            || lowered.range(of: #"(?<![A-Za-z0-9_.+@-])@all\b"#, options: .regularExpression) != nil

        var matched: [(engine: EngineID, range: Range<String.Index>, modelHint: String?)] = []
        if mentionsAll {
            for engine in availableEngines {
                matched.append((engine, lowered.startIndex..<lowered.startIndex, nil))
            }
        } else {
            for (engine, aliases) in engineAliases {
                guard availableEngines.contains(engine) else { continue }
                var earliest: (range: Range<String.Index>, modelHint: String?)?
                var assigned = false
                for entry in aliases {
                    guard lowered.contains(entry.alias) else { continue }
                    let pattern = #"(?<![a-z0-9_.+-])"# + NSRegularExpression.escapedPattern(for: entry.alias) + #"(?![a-z0-9_-])"#
                    var remaining = lowered.startIndex..<lowered.endIndex
                    while let range = lowered.range(of: pattern, options: .regularExpression, range: remaining) {
                        let explicit = lowered[range.upperBound...].drop(while: \.isWhitespace).hasPrefix("负责")
                        if earliest == nil || (explicit && !assigned) ||
                            (assigned == explicit && range.lowerBound < earliest!.range.lowerBound) {
                            earliest = (range, entry.modelHint)
                            assigned = explicit
                        }
                        remaining = range.upperBound..<lowered.endIndex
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

        if !sequential, !hasPerAgentRoleAssignment, !isDiscussion, !openFloor,
           lowered.range(of: #"只读(?:审阅|复核|审查|检查)"#, options: .regularExpression) != nil {
            return nil
        }

        // Round-table discussion: trigger read-only round-table when discussion intent is present
        // without explicit per-agent role assignments (e.g. "@所有人 聊会天 给一个开发 spec").
        if openFloor || isDiscussion && (lowered.contains("轮") || !hasPerAgentRoleAssignment || lowered.contains("先讨论")) {
            let chosen: [(EngineID, String?)]
            let wholeRoom = openFloor || ["大家", "所有人", "全体", "everyone"].contains { lowered.contains($0) }
            if allowImplicitDiscussion && wholeRoom && matched.count < 2 && availableEngines.count >= 2 {
                chosen = availableEngines.map { ($0, nil) }
            } else if matched.count >= 2 {
                chosen = matched.sorted { $0.range.lowerBound < $1.range.lowerBound }.map { ($0.engine, $0.modelHint) }
            } else if allowImplicitDiscussion && availableEngines.count >= 2 {
                var picks: [(EngineID, String?)] = matched.map { ($0.engine, $0.modelHint) }
                for eng in availableEngines where !picks.contains(where: { $0.0 == eng }) {
                    picks.append((eng, nil))
                    if picks.count >= 2 { break }
                }
                chosen = picks
            } else {
                return nil
            }
            var participants = chosen.map {
                RelayParticipant(engineID: $0.0, role: "圆桌讨论", mode: .discussion, isReadOnlyReviewer: true, modelHint: $0.1)
            }
            if openFloor {
                participants[0].openFloor = true
                return RelayIntentPlan(goal: trimmed, participants: participants, maxRounds: min(maxRounds ?? participants.count, participants.count))
            }
            if let host = engineAliases.first(where: { namesModerator(trimmed, aliases: $0.1.filter { $0.modelHint == nil }.map(\.alias)) }),
               let key = participants.first(where: { $0.engineID == host.0 })?.participantKey {
                participants[0].moderatorKey = key
            }
            return RelayIntentPlan(goal: trimmed, participants: participants, maxRounds: min(maxRounds ?? 12, participants.count + 3))
        }

        guard matched.count >= 2 else { return nil }
        matched.sort { $0.range.lowerBound < $1.range.lowerBound }

        var firstStep: Int?
        var lastStep: Int?
        var participants: [RelayParticipant] = matched.enumerated().map { index, item in
            // A following name ends the role even when there is no punctuation.
            let end = index + 1 < matched.count ? matched[index + 1].range.lowerBound : lowered.endIndex
            let snippet = lowered[item.range.upperBound..<end].prefix(24).prefix { !"，,。.;；\n".contains($0) }
            let prefix = lowered[..<item.range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let action = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
            if ["先", "先让", "首先由", "first"].contains(where: prefix.hasSuffix) || action.hasPrefix("先") || action.hasSuffix("first") {
                firstStep = index
            }
            if ["最后", "最后让", "最后由", "finally"].contains(where: prefix.hasSuffix) || action.hasPrefix("最后") || action.hasSuffix("last") {
                lastStep = index
            }
            let isReview = reviewRoleKeywords.contains(where: { snippet.contains($0) })
            let isImpl = implementRoleKeywords.contains(where: { snippet.contains($0) })
            let isCopywriting = ["写文案", "文案", "文档", "写文档", "翻译", "润色", "copy", "docs", "write", "translate"].contains(where: { snippet.contains($0) })
            let isAnalysis = ["总结", "汇总", "分析", "调研", "策划", "summarize", "analyze", "research"].contains(where: { snippet.contains($0) })
            let roleLabel: String
            if isReview && !isImpl {
                roleLabel = "代码审阅与静态检查"
            } else if isImpl {
                roleLabel = "开发实现"
            } else if ["测试", "验证", "验收", "test"].contains(where: { snippet.contains($0) }) {
                roleLabel = "测试验证"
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
                allowsEdits: isImpl,
                isReadOnlyReviewer: isReview && !isImpl,
                modelHint: item.modelHint
            )
        }

        // An explicit sequence takes precedence over the default implementation-before-review order.
        let explicit = sequential || ["先", "再", "最后", "first", "before", "next"]
            .contains { lowered.contains($0) }
        if let firstStep, firstStep > 0 {
            let first = participants.remove(at: firstStep)
            participants.insert(first, at: 0)
        }
        if let lastStep, lastStep != firstStep,
           let last = participants.firstIndex(where: { $0.engineID == matched[lastStep].engine }) {
            participants.append(participants.remove(at: last))
        }
        if !explicit, firstStep == nil, lastStep == nil, participants.first?.isReadOnlyReviewer == true,
           let implIdx = participants.firstIndex(where: { $0.allowsEdits == true }) {
            let impl = participants.remove(at: implIdx)
            participants.insert(impl, at: 0)
        }

        return RelayIntentPlan(goal: trimmed, participants: participants, maxRounds: maxRounds ?? 6)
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
        if run.sharedGoal != nil {
            guard hasOutput else { return .waitForUser(question: "缺少交付或验收依据，请补充后继续。", stopReason: .engineError) }
            let next = (index + 1) % run.participants.count
            if next == 0 && signal == .done { return .complete(stopReason: .done) }
            if next == 0, let currentProgressHash, run.progressHash == currentProgressHash {
                return .waitForUser(question: "验收反馈重复，暂无新进展。请补充信息或继续。", stopReason: .pingPongGuard)
            }
            let member = run.participants[next]
            return .dispatch(participantKey: member.participantKey, nextRound: run.currentRound + 1, handoffReason: member.role)
        }
        if let workflow = RoundWorkflow(run.participants) {
            guard hasOutput else { return .waitForUser(question: "本轮没有交付内容", stopReason: .engineError) }
            let next = run.currentRound + 1
            guard next <= run.maxRounds, let member = workflow.members(at: next).first else {
                return .complete(stopReason: .done)
            }
            return .dispatch(participantKey: member.participantKey, nextRound: next, handoffReason: member.role)
        }
        if run.isDiscussion {
            if run.isOpenFloor && run.currentRound >= run.participants.count {
                let answered = hasOutput || run.participants.contains { $0.turns?.contains { $0.failure == nil } == true }
                return answered ? .complete(stopReason: .done) : .waitForUser(question: "没有有效发言，请重试。", stopReason: .engineError)
            }
            if run.currentRound >= run.synthesisRound {
                return hasOutput ? .complete(stopReason: .done)
                    : .waitForUser(question: "主持人未能综合，请重试。", stopReason: .engineError)
            }
            guard run.currentRound < run.maxRounds else {
                return .waitForUser(question: "发言预算不足，请调整名单。", stopReason: .maxRounds)
            }
            let next: String
            if run.currentRound < run.participants.count {
                next = run.participants[run.currentRound].participantKey
            } else {
                guard hasOutput || run.participants.contains(where: { $0.turns?.contains { $0.failure == nil } == true }) else {
                    return .waitForUser(question: "没有有效发言，请重试。", stopReason: .engineError)
                }
                let offset = run.currentRound - run.participants.count
                next = offset < run.followUps.count ? run.followUps[offset] : (run.participants[0].moderatorKey ?? run.participants[0].participantKey)
            }
            return .dispatch(participantKey: next, nextRound: run.currentRound + 1,
                             handoffReason: run.currentRound + 1 == run.synthesisRound ? "主持人综合" : "请回应上一轮观点")
        }
        let current = run.participants[index]
        let next = run.participants.dropFirst(index + 1).first
        let unchanged = run.progressHash != nil && run.progressHash == currentProgressHash
        let missingChange = current.role == "开发实现" && unchanged
        if missingChange && run.noProgressStreak >= 2 {
            return .waitForUser(question: "多轮未检测到代码变化，请确认下一步。", stopReason: .pingPongGuard)
        }
        if !hasOutput || missingChange {
            let question = missingChange ? "实现阶段未检测到代码变化，请确认是否继续。" : "\(current.displayName) 未返回正文，发送「继续」可重试该成员。"
            return .waitForUser(question: question, stopReason: .needsUser)
        }

        // The plan owns the order. Only the final reviewer may return work to an implementer.
        if next == nil && signal == .done { return .complete(stopReason: .done) }
        if next == nil, signal == .none, current.isReadOnlyReviewer, current.allowsEdits != true {
            let reminder = "只补审阅结论和依据，末行按要求标记。"
            guard run.currentRound < run.maxRounds, run.lastHandoffReason != reminder else {
                return .waitForUser(question: "审阅结论未确认，请核对结果。", stopReason: .needsUser)
            }
            return .dispatch(participantKey: current.participantKey, nextRound: run.currentRound + 1, handoffReason: reminder)
        }
        if next == nil, signal == .none { return .complete(stopReason: current.isolatedReply == true ? .done : .implicitStop) }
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
        let language = "Rita 群聊成员 \(participant.displayName)。沿用用户语言。"
        if let objective = run.sharedGoal {
            let assignment = participant.isReadOnlyReviewer
                ? "逐项核对验收条件并列出证据。只有全部满足才在末行单独写 [DONE]，否则说明缺口和下一步。"
                : "继续推进尚未完成的部分，给出成果、验证证据和下一步，交给下一位。不可宣布完成。"
            return """
            \(language)群共享目标：\(objective)
            \(assignment)
            \(participant.allowsEdits == true ? "仅在当前独立工作树修改并验证。" : "只读，依据所给材料核实，不可声称运行过未执行的检查。")
            用户补充：\(run.participants.first?.revisions?.joined(separator: "\n") ?? "")
            公开交接：\(deltaContext.suffix(6000))
            \(gitDiffStat ?? "")
            遇阻、无法继续推进或需要用户输入时，末行单独写 [NEEDS_USER: 具体问题]。
            """
        }
        if let flow = RoundWorkflow(run.participants) {
            let phase = run.currentRound <= flow.discussions
                ? "只读讨论，回应上轮观点，给出可执行建议。"
                : "按讨论结论推进实现，核验已有工作，勿重复修改。"
            let revision = run.participants.first?.revisions?.last ?? ""
            return """
            \(language)\(flow.label(at: run.currentRound))。\(phase)
            目标：\(run.goal)
            \(run.lastHandoffReason?.hasPrefix("此前提问") == true ? run.lastHandoffReason ?? "" : "")\(revision.isEmpty ? "" : " 用户答复：" + revision)
            上下文：\(deltaContext.suffix(4000))
            仅遇阻需用户决定时末行写 [NEEDS_USER: 模块和动作的是非题]。
            """
        }
        if run.isDiscussion {
            let instruction: String
            if run.isOpenFloor {
                instruction = "直接回应原话或前面的观点。只发言一次，不主持、不派单。"
            } else if run.currentRound >= run.synthesisRound {
                instruction = "你负责收尾。根据实际发言，\(synthesisGuide)不展示内部编号。只读讨论只能给出草案，不声称已写文件。"
            } else if run.currentRound > run.participants.count {
                instruction = "回应针对你的争议，补充证据。"
            } else if run.currentRound == 1 {
                instruction = "你先开场。提出具体建议和一个值得大家讨论的问题，不必说明还没看到其他发言，也不要提前总结。"
            } else {
                instruction = "结合已有发言，说说你赞同或不同意的地方，补充新依据。有必要时在末行写 [HANDOFF: @成员 问题]。"
            }
            let angle = !run.isOpenFloor && run.currentRound <= run.participants.count
                ? focus(for: run.goal, index: run.currentRound - 1) : ""
            let names = run.participants.compactMap { $0.engineID?.rawValue }.joined(separator: "、")
            let moderator = run.participants.first?.moderatorKey ?? run.participants.first?.participantKey
            let role = !run.isOpenFloor && participant.participantKey == moderator ? "你是本场协调者，大家发言后由你汇总。" : ""
            return "\(language)你是 Rita 群聊中的\(participant.displayName)。\(role)成员：\(names)\n议题：\(run.goal)\n只读讨论，不代他人发言。\(angle)\(instruction)\n\(run.discussionContext)"
        }

        var lines = ["目标：\(run.goal)", "职责：\(participant.role)。\(language)"]
        if participant.isReadOnlyReviewer {
            let target = run.participants.last(where: { $0.role == "开发实现" })?.engineID
            lines.append("通过写 [DONE]。" + (target.map { "需修复写 [HANDOFF: @\($0.rawValue) 问题]。" } ?? ""))
        } else if participant.participantKey == run.participants.last?.participantKey {
            lines.append("完成时末行写 [DONE]。")
        }
        if run.permissionMode(for: participant) == .ask {
            lines.append("只读，聊天交付正文。遇阻写 [NEEDS_USER: 模块级是非题]。")
        } else {
            lines.append("仅遇阻时末行写 [NEEDS_USER: 模块和动作的是非题，省略路径与命令]，勿要求绕过权限。")
        }
        if let reason = run.lastHandoffReason, reason != participant.role {
            lines.append(reason.hasPrefix("此前提问：") ? String(reason.prefix(360)) : "交接：\(reason.prefix(360))")
        }
        if let revision = run.participants.first?.revisions?.last { lines.append("用户修订：\(revision)") }
        if let diff = gitDiffStat, !diff.isEmpty { lines.append("Git：\(diff.prefix(800))") }
        if !deltaContext.isEmpty { lines.append("上下文：\(deltaContext.suffix(3600))") }
        return lines.joined(separator: "\n")
    }
}
