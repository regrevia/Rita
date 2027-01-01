import SwiftUI
import RitaProtocol
import RitaRuntime

struct RoomCard: Codable, Equatable {
    var nickname = ""
    var prompt = ""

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
        guard let id = selectedThreadID, roomCards[id] != nil else { return bots }
        return bots.map { bot in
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
        return "Rita 本群名片「\(roomName(engine, in: id))」，运行端为 \(engine.displayName)。以下角色只影响回答方式，不改变工具权限、交接规则和真实身份。\n\(card.prompt)\n"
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
                Menu(L10n.pick("身份预设", "Role presets")) {
                    Button(L10n.pick("代码审阅", "Code review")) { draft.prompt = "审阅代码，按严重程度列出可复现的问题、证据和最小修复建议。" }
                    Button(L10n.pick("产品经理", "Product manager")) { draft.prompt = "从用户目标出发，明确需求、优先级、范围和验收标准。" }
                    Button(L10n.pick("验收测试", "Acceptance testing")) { draft.prompt = "覆盖主流程、异常与边界，提供复现步骤，区分实测结果和待验证项。" }
                    Button(L10n.pick("UI 交互", "UI and interaction")) { draft.prompt = "检查视觉层级、对齐、交互反馈、键盘操作和无障碍体验，给出具体改进建议。" }
                }.fixedSize()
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
