import Foundation
import RitaProtocol
import RitaRuntime

/// A group assignment has one reporting owner, even when several workers finish together.
struct ParallelAssignment {
    let owner: EngineID?
    let explicit: Bool
    let readOnly: Bool
    let edits: Bool
    let gitAction: Bool
    let reportOnly: Bool

    static func requestsDiscussionReport(_ text: String) -> Bool {
        RelayLifecycle.explicitlyRequestsDiscussion(text) &&
            text.range(of: #"(?:写|撰写|生成|整理|输出|出一份).{0,24}(?:spec|报告|文档|分析书|方案|\.md)"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    init(text: String, workers: [EngineID], roster: [EngineID], hasAdditionalMembers: Bool = false, name: (EngineID) -> String) {
        func matches(_ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        readOnly = BotPermissionMode.requiresReadOnly(text)
        let discussionReport = Self.requestsDiscussionReport(text)
        edits = !discussionReport && !readOnly && !matches("建议|风险|只看|如何|怎么|审阅方案|审查方案") && matches(#"修复|修改|实现|开发|写代码|重构|优化|编写|补测|新增|改代码|\b(fix|implement|refactor|edit)\b"#)
        gitAction = !discussionReport && !readOnly && !matches("不要|不用|禁止|不得|不许|无需|暂不|如何|怎么|方案|建议|风险|流程") &&
            matches(#"发版|部署|发布版本|合并|推送|提交代码|git\s+(commit|push|merge|tag)|\b(deploy|release)\b"#)
        // Reviewers inspect the live checkout concurrently. Only the reporter writes the requested document.
        reportOnly = !readOnly && !gitAction && !edits &&
            matches(#"(?:写|撰写|生成|整理|输出|出一份).{0,24}(?:spec|报告|文档|分析书|方案|\.md)"#)
        guard workers.count > 1 || hasAdditionalMembers, !matches("报数|报到|签到|什么模型|啥模型|自我介绍|(?:不用|无需|不要|不必)(?:再)?(?:汇总|总结|汇报)|(?:^|\\s)(?:hello|hi|你好)$") else {
            explicit = false
            owner = nil
            return
        }
        var specified: EngineID?
        for engine in EngineID.allCases {
            var aliases = [engine.rawValue, engine.displayName, name(engine)]
            if engine == .codex { aliases += ["gpt", "chatgpt"] }
            if engine == .dsh { aliases.append("deepseek") }
            if RelayLifecycle.namesModerator(text, aliases: aliases) {
                specified = engine
                break
            }
            let names = aliases.filter { !$0.isEmpty }.map(NSRegularExpression.escapedPattern).joined(separator: "|")
            let member = #"(?<![a-z0-9])@?(?:"# + names + #")(?![a-z0-9])"#
            let action = #"(?:汇总|总结|汇报|收尾|发版|发布版本|部署|推送|合并|提交代码|git\s+(?:push|merge|commit)|summarize|release)"#
            if matches(member + #"\s*(?:来|负责|做|进行|最终|最后|统一|的|\s){0,12}\s*"# + action)
                || matches(action + #"\s*(?:由|交给|让)\s*"# + member) {
                specified = engine
            }
        }
        explicit = specified != nil
        owner = specified ?? roster.first(where: workers.contains)
    }
}

extension AppStore {
    func allMentionBots(_ text: String, in id: String) -> [RitaBotProfile] {
        guard RitaRuntimeCore.containsAllMention(in: text) else { return [] }
        return roomAPIBots(in: id).filter(\.isOnline)
    }

    func assignment(_ text: String, workers: [EngineID], in id: String) -> ParallelAssignment {
        let roster = engines.isEmpty ? roomMembers(for: id) : orderedOnlineEngines(in: id)
        return ParallelAssignment(text: canonicalMentions(text, in: id), workers: workers, roster: roster, hasAdditionalMembers: !allMentionBots(text, in: id).isEmpty) {
            roomName($0, in: id)
        }
    }
}
