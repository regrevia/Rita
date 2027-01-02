import SwiftUI
import RitaProtocol
import RitaRuntime

struct RoomCard: Codable, Equatable {
    var nickname = ""
    var prompt = ""

    static let roles: [(name: String, english: String, prompt: String)] = [
        ("产品经理", "Product manager", "从用户场景出发，明确需求、优先级、范围和可验证的验收标准。"),
        ("项目经理", "Project manager", "拆解交付任务，协调负责人、依赖和里程碑，及时报告阻塞和风险。"),
        ("UI 设计师", "UI designer", "设计页面布局、字号、颜色与组件状态，保持视觉层级和平台风格一致。"),
        ("交互设计师", "Interaction designer", "梳理用户路径与操作反馈，覆盖空白、加载、失败、恢复和无障碍操作。"),
        ("技术负责人", "Tech lead", "明确技术方案、模块边界与接口，协调实现和集成，核对交付风险。"),
        ("前端工程师", "Frontend engineer", "实现界面和交互，处理状态同步、适配和渲染性能，验证关键用户流程。"),
        ("后端工程师", "Backend engineer", "实现服务接口和数据存储，处理并发、权限与异常，补充集成测试。"),
        ("客户端工程师", "Client engineer", "实现原生客户端功能，处理生命周期、设备兼容和离线恢复，验证实际操作。"),
        ("全栈工程师", "Full-stack engineer", "贯通界面、服务与数据层，交付最小完整功能并验证端到端流程。"),
        ("代码审阅员", "Code reviewer", "按严重程度列出可复现的问题、代码位置、影响和最小修复建议。"),
        ("测试工程师", "QA engineer", "按验收标准覆盖主流程、异常和边界，提供复现步骤，区分实测结果和待验证项。"),
        ("运维工程师", "DevOps engineer", "核对构建、部署、监控和回滚方案，报告环境差异与发布风险。"),
        ("技术文档工程师", "Technical writer", "面向使用者编写清晰的操作步骤和示例，逐项核对命令、版本和预期结果。")
    ]

    enum Invalid: LocalizedError {
        case busy, invalid
        var errorDescription: String? {
            switch self {
            case .busy: return L10n.pick("请在本轮结束后编辑", "Wait until the turn finishes.")
            case .invalid: return L10n.pick("昵称须唯一，最多 32 字，不含空格或 @。提示词最多 2000 字。", "Use a unique name up to 32 characters without spaces or @. Prompt limit is 2000 characters.")
            }
        }
    }
}

extension AppStore {
    var roomBots: [RitaBotProfile] {
        guard let thread = selectedThread, !isDirectBotThread(thread) else { return bots }
        let id = thread.id
        return bots.filter { $0.apiBotID == nil || threadParticipants[id]?.contains($0.id) == true }.map { bot in
            var result = bot
            if let engine = bot.engineID { result.name = roomName(engine, in: id) }
            return result
        }
    }

    func roomName(_ engine: EngineID, in id: String) -> String {
        if let name = roomCards[id]?[engine.rawValue]?.nickname, !name.isEmpty { return name }
        return botAliases["engine:" + engine.rawValue] ?? engine.displayName
    }

    func validatedCard(_ draft: RoomCard, engine: EngineID, in id: String) throws -> RoomCard {
        guard let thread = threads.first(where: { $0.id == id }), !isDirectBotThread(thread),
              roomMembers(for: id).contains(engine), !isRunning(id) else { throw RoomCard.Invalid.busy }
        let name = draft.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let reserved = bots.filter { $0.engineID != engine }.map(\.name) +
            EngineID.allCases.filter { $0 != engine }.map { roomName($0, in: id) }
        guard name.count <= 32, prompt.count <= 2000,
              name.allSatisfy({ $0.isLetter || $0.isNumber || "_-".contains($0) }),
              !reserved.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }),
              !RitaRuntimeCore.containsAllMention(in: "@" + name),
              RitaRuntimeCore.parseMentionedEngines(in: "@" + name).allSatisfy({ $0 == engine })
        else { throw RoomCard.Invalid.invalid }
        return RoomCard(nickname: name, prompt: prompt)
    }

    func canonicalMentions(_ text: String, in id: String) -> String {
        guard text.contains("@"), let cards = roomCards[id] else { return text }
        return cards.reduce(text) { result, entry in
            let name = entry.value.nickname
            guard !name.isEmpty else { return result }
            let pattern = #"(?<![A-Za-z0-9_.+@-])@"# + NSRegularExpression.escapedPattern(for: name) + #"(?=$|[\s，。,:：!?！？])"#
            return result.replacingOccurrences(of: pattern, with: "@" + entry.key, options: [.regularExpression, .caseInsensitive])
        }
    }

    func roomInstruction(_ engine: EngineID, in id: String) -> String {
        guard let card = roomCards[id]?[engine.rawValue] else { return "" }
        let identity = card.nickname.isEmpty ? "" :
            "你的本群昵称是「\(card.nickname)」。在本群自称、署名和汇报时使用「\(card.nickname)」，无需重复署名。被问及实际运行端时如实说明。\n"
        return identity + "本群岗位职责不改变工具权限和交接规则。\n\(card.prompt)\n"
    }
}

struct RoomCardEditor: View {
    let store: AppStore
    let threadID: String
    let engine: EngineID
    @State var draft: RoomCard
    let close: () -> Void
    @State private var errorText = ""
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                EngineIconView(engine: engine, size: RitaTokens.Icon.sm)
                Text(engine.displayName).font(.headline)
                Spacer()
                Menu(L10n.pick("职位预设", "Role presets")) {
                    ForEach(RoomCard.roles, id: \.name) { role in
                        Button(L10n.pick(role.name, role.english)) { draft.prompt = role.prompt }
                    }
                }.fixedSize().help(L10n.pick("用职位模板替换下方提示词，填入后可编辑", "Replace the instructions with an editable role template"))
            }
            TextField(L10n.pick("群昵称", "Group nickname"), text: $draft.nickname)
            Text(L10n.pick("本群系统提示词", "Group instructions")).font(.subheadline)
            TextEditor(text: $draft.prompt).frame(height: 112)
            if !errorText.isEmpty { Text(errorText).foregroundStyle(.red).font(.caption) }
            HStack {
                Button(L10n.pick("恢复默认", "Reset")) { draft = RoomCard() }
                Spacer()
                Button(L10n.pick("取消", "Cancel"), action: close)
                Button(L10n.pick("完成", "Done")) {
                    saving = true
                    Task {
                        defer { saving = false }
                        do { try await store.saveCard(draft, engine: engine, in: threadID); close() }
                        catch { errorText = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 350).disabled(saving)
    }
}
