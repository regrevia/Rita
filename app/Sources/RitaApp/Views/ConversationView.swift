import SwiftUI
import AppKit
import UniformTypeIdentifiers
import RitaProtocol
import RitaRuntime

// Only the two overlays observe hover changes, never the transcript or the editor.
@MainActor @Observable
private final class DropFeedback {
    var targeted = false
}

private struct DropDimmer: View {
    let feedback: DropFeedback
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Color(nsColor: .textBackgroundColor)
            .opacity(feedback.targeted && !reduceTransparency ? 0.38 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct DropOutline: View {
    let feedback: DropFeedback

    var body: some View {
        RoundedRectangle(cornerRadius: RitaTokens.Radius.dock, style: .continuous)
            .strokeBorder(feedback.targeted ? Color.accentColor.opacity(0.65) : .clear, lineWidth: 1.5)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Codex Desktop-inspired native macOS 26/27 conversation canvas:
/// - Pure adaptive canvas (`textBackgroundColor`) with soft translucent scroll edges.
/// - 800pt centered editorial reading column (zero structural card soup).
/// - Right-aligned soft-tinted user pills + clean full-width assistant flow + hover action bar.
/// - Real-time exhausted quota notice + floating Liquid Glass composer dock.
struct ConversationView: View {
    @Bindable var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.ritaScale) private var scale
    @FocusState private var composerFocused: Bool
    @State private var editingMember: EngineID?
    @State private var choosingMembers = false
    @State private var showInvitePopover = false
    @State private var showTokenPie = false
    @State private var showAdd = false
    @State private var showGoal = false
    @State private var showModels = false
    @State private var decisionReply = ""
    @State private var savingMembers = false
    @State private var isLoadingOlderMessages = false
    @State private var dropFeedback = DropFeedback()
    @State private var transcriptSelection = TranscriptSelection()
    @State private var visibleMessageLimit = 30
    @State private var hasAnchoredBottom = false

    private var visibleMessages: [PrototypeMessage] {
        Self.transcript(store.currentMessages.suffix(visibleMessageLimit))
    }

    // Older runtimes also persisted relay events as chat messages. Leave the audit log intact.
    static func transcript(_ messages: ArraySlice<PrototypeMessage>) -> [PrototypeMessage] {
        messages.filter { message in
            guard message.role == .system else { return true }
            return !["↳ 接力", "↳ Relay paused", "↳ 交接给", "↳ Handoff to", "↳ 已由你暂停",
                     "↳ 本轮接力", "↳ 检测到上次接力", "检测到上次多 Agent 接力", "圆桌已暂停"].contains {
                message.content.hasPrefix($0)
            }
        }
    }

    private var pendingQuestion: String? {
        guard let relay = store.currentThreadRelay, relay.status == .waitingUser,
              relay.stopReason == .needsUser || relay.stopReason == .pingPongGuard || relay.stopReason == .maxRounds,
              !relay.hasEmptyReplyNotice else { return nil }
        return relay.lastHandoffReason
    }

    private func hasMoreAbove(in threadID: String) -> Bool {
        store.currentMessages.count > visibleMessageLimit || store.hasOlderMessages(threadID: threadID)
    }

    private func loadMoreAbove(threadID: String, proxy: ScrollViewProxy) {
        guard !isLoadingOlderMessages else { return }
        let anchorID = visibleMessages.first?.id
        if store.currentMessages.count > visibleMessageLimit {
            isLoadingOlderMessages = true
            visibleMessageLimit += 30
            DispatchQueue.main.async {
                if let anchorID {
                    proxy.scrollTo(anchorID, anchor: .top)
                }
                isLoadingOlderMessages = false
            }
            return
        }
        guard store.hasOlderMessages(threadID: threadID) else { return }
        isLoadingOlderMessages = true
        Task {
            await store.loadOlderMessages(threadID: threadID)
            guard store.selectedThreadID == threadID else { return }
            visibleMessageLimit += 30
            await MainActor.run {
                if let anchorID {
                    proxy.scrollTo(anchorID, anchor: .top)
                }
                isLoadingOlderMessages = false
            }
        }
    }

    var body: some View {
        @Bindable var feedback = dropFeedback
        ZStack(alignment: .bottom) {
            Color(nsColor: .textBackgroundColor)
                .ignoresSafeArea()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if let threadID = store.selectedThreadID, hasMoreAbove(in: threadID) {
                            Button {
                                loadMoreAbove(threadID: threadID, proxy: proxy)
                            } label: {
                                if isLoadingOlderMessages {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label(L10n.pick("更早的消息", "Load Earlier Messages"), systemImage: "arrow.up")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(isLoadingOlderMessages)
                            .frame(maxWidth: .infinity)
                            .onAppear {
                                guard hasAnchoredBottom else { return }
                                loadMoreAbove(threadID: threadID, proxy: proxy)
                            }
                        }

                        let rows = visibleMessages
                        if rows.isEmpty {
                            if let id = store.selectedThreadID, store.historyRequests[id] != nil {
                                ProgressView(L10n.pick("加载会话中", "Loading conversation"))
                                    .controlSize(.small).frame(maxWidth: .infinity)
                            } else if groupThreadID == nil, let bot = store.activeBot, !bot.isOnline {
                                Text(L10n.pick("未就绪，请检查 CLI 安装和登录状态", "Check CLI installation and sign-in"))
                                    .font(.subheadline)
                                    .foregroundStyle(RitaPalette.statusError)
                            }
                        } else {
                            let latestID = rows.last?.id
                            let targets = groupThreadID.map { id in
                                store.orderedOnlineEngines(in: id).map { HandoffTarget(id: $0, title: store.roomName($0, in: id)) }
                            } ?? store.bots.filter(\.isOnline).compactMap { bot in
                                bot.engineID.map { HandoffTarget(id: $0, title: bot.name) }
                            }
                            let mentionNames = store.roomBots.map(\.name)
                            ForEach(rows) { message in
                                let msgAvatar: String? = message.engineID == nil
                                    ? (message.authorKey.flatMap { store.agentAvatars[$0] } ?? "sparkles")
                                    : nil
                                MessageRowView(
                                    message: message,
                                    customAvatar: msgAvatar,
                                    mentionNames: message.role == .user ? mentionNames : [],
                                    isLatest: message.id == latestID,
                                    phase: store.replyPhases[message.id],
                                    onQuote: { store.quotedMessage = message },
                                    onQuoteFile: { path in store.attachFile(path: path) },
                                    targets: targets,
                                    onHandoff: { target in
                                        store.handoffMessage(message, to: target)
                                        composerFocused = true
                                    }
                                )
                                .equatable()
                                .environment(\.transcriptMessageID, message.id)
                                .background(store.searchTargetID == message.id ? Color.yellow.opacity(0.15) : Color.clear)
                                .id(message.id)
                                if let relay = store.currentThreadRelay, relay.isDiscussion, !relay.isOpenFloor, relay.status == .done,
                                   relay.activeParticipant?.turns?.last?.messageID == message.id {
                                    DiscussionActions(run: relay, conclusion: message.content) { id in
                                        Task { await store.revealMessage(id, in: relay.threadID) }
                                    }
                                    .id(relay.id)
                                }
                            }
                        }

                        Color.clear
                            .frame(height: store.currentThreadRelay?.sharedGoal == nil ? 168 : 212)
                            .id("bottom-anchor")
                    }
                    .frame(maxWidth: RitaTokens.Layout.readingColumnMaxWidth, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.top, store.runningMemberIDs.isEmpty && store.turnPlans[store.selectedThreadID ?? ""]?.isEmpty != false && store.toolHistory[store.selectedThreadID ?? ""] == nil ? 20 : 20 + 34 * scale)
                    .frame(maxWidth: .infinity)
                }
                .environment(\.transcriptSelection, transcriptSelection)
                .onChange(of: visibleMessages.map(\.id), initial: true) { _, ids in transcriptSelection.order = ids }
                .clipped()
                .defaultScrollAnchor(.bottom)
                .defaultScrollAnchor(.top, for: .alignment)
                .ritaSoftScrollEdge()
                .task(id: store.searchTargetID) {
                    guard let id = store.searchTargetID,
                          let index = store.currentMessages.firstIndex(where: { $0.id == id }) else { return }
                    visibleMessageLimit = max(visibleMessageLimit, store.currentMessages.count - index)
                    try? await Task.sleep(for: .milliseconds(60))
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(id, anchor: .top)
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled && store.searchTargetID == id { store.searchTargetID = nil }
                }
                .task(id: store.selectedThreadID) {
                    transcriptSelection.clear()
                    isLoadingOlderMessages = false
                    guard store.searchTargetID == nil else { hasAnchoredBottom = true; return }
                    hasAnchoredBottom = false
                    visibleMessageLimit = 30
                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled else { return }
                    if store.searchTargetID == nil { proxy.scrollTo("bottom-anchor", anchor: .bottom) }
                    hasAnchoredBottom = true
                }
                .onChange(of: store.currentMessages.last?.id) { _, newID in
                    guard !transcriptSelection.active, store.searchTargetID == nil, newID != nil, !isLoadingOlderMessages else { return }
                    if hasAnchoredBottom {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            proxy.scrollTo("bottom-anchor", anchor: .bottom)
                        }
                    } else {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
                .onChange(of: store.currentMessages.last?.content.utf8.count ?? 0) { _, newLen in
                    guard !transcriptSelection.active, store.searchTargetID == nil, store.isStreaming, newLen > 0 else { return }
                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                }
            }
            .id(store.selectedThreadID)
            .overlay { DropDimmer(feedback: dropFeedback) }

            VStack(spacing: 10) {
                if let threadID = groupThreadID, !store.isStreaming, activityRelay?.sharedGoal == nil {
                    WorkflowDraft(store: store, threadID: threadID).id(threadID)
                }

                if let err = store.currentThreadError, !err.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(RitaPalette.statusError)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(RitaPalette.statusError)
                            .lineLimit(3)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        RitaIconButton("xmark", help: L10n.t("sidebar.cancel")) {
                            store.clearCurrentError()
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .ritaGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous), interactive: false, elevated: true)
                }

                if let quota = store.activeEngineQuota, quota.isExhausted {
                    exhaustedQuotaBanner(quota)
                }

                if pendingQuestion == nil, let query = store.mentionQuery {
                    mentionSuggestionBar(query: query.lowercased())
                }

                if let run = store.currentThreadRelay, run.sharedGoal != nil {
                    SharedGoalBar(store: store, run: run) { showGoal = true }.id(run.id)
                }
                floatingComposer
            }
            .frame(maxWidth: RitaTokens.Layout.composerMaxWidth)
            .padding(.horizontal, 28)
            .padding(.bottom, 18)

            if let id = store.selectedThreadID {
                AgentActivity(store: store, threadID: id, group: groupThreadID != nil)
                    .id(id)
                    .padding(.trailing, 16)
                    .padding(.top, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .environment(store)
        .sheet(item: $store.memoryDraft) { MemoryReview(store: store, draft: $0) }
        .sheet(isPresented: $showGoal) {
            if let id = groupThreadID {
                let run = store.currentThreadRelay
                SharedGoalEditor(store: store, threadID: id,
                                 run: run?.sharedGoal != nil && (run?.canResume == true || run?.status == .running) ? run : nil,
                                 objective: run?.sharedGoal ?? "")
            }
        }
        .onDrop(of: pendingQuestion != nil ? [] : (groupThreadID == nil ? [UTType.fileURL] : [.fileURL, .json]),
                isTargeted: $feedback.targeted, perform: receiveDrop)
        .onDisappear { dropFeedback.targeted = false }
        .toolbar {
            if let threadID = store.selectedThreadID {
                ToolbarItem(placement: .primaryAction) {
                    tokenPieButton(threadID: threadID)
                }
            }
            if let threadID = groupThreadID {
                ToolbarItem(placement: .primaryAction) {
                    roomMembersButton(threadID: threadID)
                }
            }
        }
        .onChange(of: store.selectedThreadID) {
            showInvitePopover = false
            showTokenPie = false
            showModels = false
        }
    }

    private var groupThreadID: String? {
        guard let thread = store.selectedThread, !store.isDirectBotThread(thread) else { return nil }
        return thread.id
    }

    private func roomMembersButton(threadID: String) -> some View {
        let members = store.roomMembers(for: threadID)
        let title = L10n.pick("群聊成员", "Group Members")
        let custom = store.roomAPIBots(in: threadID)
        let available = store.bots.filter { $0.apiBotID != nil }
        let names = (members.map { store.roomName($0, in: threadID) } + custom.map(\.name)).joined(separator: L10n.pick("、", ", "))
        return Button {
            editingMember = nil
            choosingMembers = false
            showInvitePopover.toggle()
        } label: {
            HStack(spacing: -6 * scale) {
                ForEach(members) { engine in
                    EngineIconView(engine: engine, size: RitaTokens.Icon.md)
                        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 5 * scale))
                }
                ForEach(custom) { bot in
                    EngineIconView(engine: nil, customAvatar: bot.avatar, size: RitaTokens.Icon.md)
                }
            }
            .fixedSize()
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .contextMenu {
            if store.currentThreadRelay?.canResume == true, store.currentThreadRelay?.sharedGoal == nil {
                Button(L10n.pick("继续接力", "Resume relay")) { Task { await store.resumeCurrentRelay() } }
                Button(L10n.pick("结束接力", "End relay")) { Task { await store.dismissCurrentRelay() } }
            }
        }
        .accessibilityValue(names)
        .help(L10n.pick("群成员与工作情况", "Members and activity"))
        .popover(isPresented: $showInvitePopover, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            if let engine = editingMember {
                RoomCardEditor(store: store, threadID: threadID, engine: engine,
                               draft: store.roomCards[threadID]?[engine.rawValue] ?? RoomCard()) { editingMember = nil }
            } else {
                RitaMenuList(width: 316 * scale) {
                    RoomOffice(store: store, threadID: threadID)
                    HStack {
                        RitaMenuSectionHeader(title)
                        Spacer()
                        RitaIconButton(choosingMembers ? "checkmark" : "person.2.badge.plus",
                                       help: choosingMembers ? L10n.pick("完成", "Done") : L10n.pick("添加成员", "Add members")) {
                            choosingMembers.toggle()
                        }
                        .padding(.trailing, 8)
                    }
                    ForEach(choosingMembers ? available : custom) { bot in
                        let joined = custom.contains { $0.id == bot.id }
                        RitaMenuRow(title: bot.name, isSelected: choosingMembers && joined) {
                            editMembers { await store.toggleRoomAPI(bot, in: threadID) }
                        } leading: {
                            EngineIconView(engine: nil, customAvatar: bot.avatar, size: RitaTokens.Icon.sm)
                        } trailing: {
                            if joined { ActivityLabel(running: store.activeOfficeMembers(in: threadID).contains(bot.id)) }
                        }
                        .disabled(!choosingMembers)
                        .accessibilityLabel(!choosingMembers ? bot.name : joined ? "移除 \(bot.name)" : "加入 \(bot.name)")
                    }
                    ForEach(choosingMembers ? EngineID.allCases : members) { engine in
                        let inRoom = members.contains(engine)
                        HStack(spacing: 2) {
                            if inRoom && !choosingMembers {
                                Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                                    .frame(width: 22, height: 26).contentShape(Rectangle())
                                    .draggable(threadID + ":" + engine.rawValue)
                                    .help(L10n.pick("拖动排序", "Drag to reorder"))
                            }
                            RitaMenuRow(title: store.roomName(engine, in: threadID), isSelected: choosingMembers && inRoom) {
                                editMembers { await store.toggleRoomMember(engine, in: threadID) }
                            } leading: {
                                EngineIconView(engine: engine, size: RitaTokens.Icon.sm)
                            } trailing: {
                                if inRoom {
                                    ActivityLabel(running: store.activeOfficeMembers(in: threadID).contains("engine:\(engine.rawValue)"))
                                }
                            }
                            .accessibilityLabel(choosingMembers && !inRoom ? L10n.pick("加入 \(engine.displayName)", "Add \(engine.displayName)") : store.roomName(engine, in: threadID))
                            .accessibilityAddTraits(inRoom ? .isSelected : [])
                            .disabled(!choosingMembers || (inRoom && members.count == 1))
                            if inRoom && !choosingMembers {
                                RitaIconButton("pencil", help: L10n.pick("编辑 \(engine.displayName) 的群名片", "Edit \(engine.displayName) group profile")) {
                                    editingMember = engine
                                }.disabled(store.isStreaming || store.isSending || store.queuedPreview != nil)
                            }
                        }
                        .dropDestination(for: String.self) { values, _ in
                            guard !choosingMembers, inRoom, let item = values.first,
                                  let source = members.first(where: { threadID + ":" + $0.rawValue == item }) else { return false }
                            editMembers { await store.moveMember(source, onto: engine, in: threadID) }
                            return true
                        }
                    }
                }
                .disabled(savingMembers)
            }
        }
    }

    private func tokenPieButton(threadID: String) -> some View {
        let title = L10n.pick("会话 Token 统计", "Session Token Breakdown")
        return Button {
            showTokenPie.toggle()
        } label: {
            Image(systemName: "chart.pie")
                .font(.body)
        }
        .accessibilityLabel(title)
        .help(title)
        .popover(isPresented: $showTokenPie, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            ThreadTokenPiePopover(store: store, threadID: threadID)
        }
    }

    private func editMembers(_ update: @escaping @MainActor () async -> Void) {
        guard !savingMembers else { return }
        savingMembers = true
        Task {
            defer { savingMembers = false }
            await update()
        }
    }

    private func shortHandle(for engine: EngineID) -> String {
        switch engine {
        case .claude: return "Claude"
        case .antigravity: return "Antigravity"
        case .dsh: return "DSH"
        case .codex: return "Codex"
        case .workbuddy: return "WorkBuddy"
        }
    }

    private func exhaustedQuotaBanner(_ quota: EngineQuotaInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(RitaPalette.statusError)

            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.pick("\(quota.engineID.displayName) 额度已用完", "\(quota.engineID.displayName) quota exhausted"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)

                if let reset = quota.formattedResetCountdown {
                    Text(reset)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            let candidates = store.selectedThread.flatMap { thread in
                store.isDirectBotThread(thread) ? nil : store.roomMembers(for: thread.id)
            } ?? EngineID.allCases
            if let alternative = store.availableAlternative(in: candidates) {
                Button(L10n.pick("切换到 \(shortHandle(for: alternative))", "Switch to \(shortHandle(for: alternative))")) {
                    store.activeAPIBotID = nil
                    store.activeEngineID = alternative
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .ritaGlassCapsule(interactive: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .ritaGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous), interactive: false, elevated: true)
    }

    @ViewBuilder
    private func mentionSuggestionBar(query: String) -> some View {
        let choosing = store.isStreaming && groupThreadID != nil &&
            store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "@" + query
        let showAllOption = !choosing && (query.isEmpty
            || "all".contains(query)
            || "所有人".contains(query)
            || "全体".contains(query)
            || "全部".contains(query))
        let matches = store.roomBots.filter { bot in
            if choosing, let id = groupThreadID, !store.canChooseSpeaker(bot, in: id) { return false }
            return query.isEmpty || bot.mentionNames.contains { $0.lowercased().contains(query) }
        }
        if showAllOption || !matches.isEmpty {
            let onlineCount = groupThreadID.map { store.orderedOnlineEngines(in: $0).count } ?? 0
            let menu = RitaMenuList(width: 232) {
                if showAllOption {
                    RitaMenuRow(
                        title: L10n.pick("所有人", "All Agents"),
                        action: {
                            store.insertMentionAll()
                            composerFocused = true
                        },
                        leading: {
                            Image(systemName: "person.3.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: RitaTokens.Icon.sm, height: RitaTokens.Icon.sm)
                        },
                        trailing: {
                            if onlineCount > 0 {
                                Text("\(onlineCount)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    )
                    .accessibilityLabel(L10n.pick("所有人", "All Agents"))
                    if !matches.isEmpty {
                        Divider().padding(.vertical, 2)
                    }
                }
                ForEach(matches) { bot in
                    RitaMenuRow(title: bot.name) {
                        store.insertMention(bot)
                        composerFocused = true
                    } leading: {
                        EngineIconView(engine: bot.engineID, customAvatar: bot.avatar, size: RitaTokens.Icon.sm)
                    }
                }
            }
            ViewThatFits(in: .vertical) {
                menu.fixedSize(horizontal: false, vertical: true)
                ScrollView { menu }
            }
            .frame(width: 232)
            .frame(maxHeight: 240, alignment: .bottom)
            .ritaGlass(in: RoundedRectangle(cornerRadius: 14), interactive: false, elevated: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // Older agents sometimes bundled a documentation decision with a request to change CLI permissions.
    static func documentDecision(_ raw: String) -> String? {
        guard let match = raw.firstMatch(of: /以授权把\s*([^，。？?]+?)写入\s*`?docs\/([a-zA-Z0-9_-]+?)_SPEC\.md`?[？?]$/),
              raw.contains("bypassPermissions") || raw.contains("permissions.allow") else { return nil }
        let topic = match.2.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        let module = topic.lowercased() == "round table" ? "圆桌协作" : topic.capitalized
        return "是否将\(module)方案 \(match.1)写入项目文档？"
    }

    private func decisionRow(_ raw: String, relay: RelayRunRecord) -> some View {
        let summary = Self.documentDecision(raw)
        let yes = summary == nil ? L10n.pick("是", "Yes") : "同意写入这份项目文档，不更改或绕过权限。"
        let name = relay.activeParticipant?.engineID?.displayName ?? relay.activeParticipant?.displayName ?? "Rita"
        let placeholder = L10n.pick("回复 \(name)", "Reply to \(name)")
        let submit: () -> Void = {
            let answer = decisionReply
            Task { await store.answerDecision(relay, answer: answer) }
        }
        return VStack(alignment: .leading, spacing: 12) {
            let question = Text(verbatim: summary ?? raw)
                .font(.system(size: 14 * scale, weight: .medium))
                .help(raw)
                .fixedSize(horizontal: false, vertical: true)
            // Keep narrow split-view size probes from turning every word into a required line.
            ViewThatFits(in: .vertical) {
                question
                ScrollView { question }
            }
            .frame(maxHeight: 144 * scale)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                decisionButton("checkmark", label: L10n.pick("同意", "Yes"), answer: yes, relay: relay)
                decisionButton("xmark", label: L10n.pick("不同意", "No"), answer: L10n.pick("否", "No"), relay: relay)
                TextField(placeholder, text: $decisionReply)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13 * scale))
                    .focused($composerFocused)
                    .onSubmit(submit)
                    .padding(.leading, 6)
                RitaIconButton("return", help: L10n.pick("提交答复", "Submit answer")) { submit() }
                    .disabled(decisionReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(store.isSending || store.isStreaming || store.showCommandPalette)
        }
        .onChange(of: relay.id) { decisionReply = "" }
        .onDisappear { decisionReply = "" }
    }

    private func decisionButton(_ symbol: String, label: String, answer: String, relay: RelayRunRecord) -> some View {
        Button {
            Task { await store.answerDecision(relay, answer: answer) }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 13 * scale, weight: .semibold))
                .frame(width: 30 * scale, height: 30 * scale)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .ritaGlass(in: Circle(), interactive: true)
        .accessibilityLabel(label)
        .help(label)
    }

    static func droppedAgents(_ providers: [NSItemProvider]) async -> [String] {
        var keys: [String] = []
        for provider in providers {
            let item: AgentDrag? = await withCheckedContinuation { continuation in
                _ = provider.loadTransferable(type: AgentDrag.self) { result in
                    continuation.resume(returning: try? result.get())
                }
            }
            guard let item, item.source == AgentDrag.session else { return [] }
            keys.append(item.botID)
        }
        return keys
    }

    private func receiveDrop(_ providers: [NSItemProvider]) -> Bool {
        dropFeedback.targeted = false
        guard pendingQuestion == nil else { return false }
        if handleFileDrop(providers) { return true }
        guard let id = groupThreadID, !providers.isEmpty else { return false }
        let stream = store.speakerStreamID
        Task { @MainActor in
            let keys = await Self.droppedAgents(providers)
            guard groupThreadID == id, pendingQuestion == nil, store.speakerStreamID == stream else { return }
            if await store.dropSpeakers(keys, in: id) { composerFocused = true }
        }
        return true
    }

    private var floatingComposer: some View {
        RitaGlassContainer(spacing: 10) {
            composerContent
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .ritaGlass(in: RoundedRectangle(cornerRadius: RitaTokens.Radius.dock, style: .continuous), interactive: false, elevated: true)
            .overlay { DropOutline(feedback: dropFeedback) }
        }
    }

    @ViewBuilder
    private var composerContent: some View {
        if let pendingQuestion, let relay = store.currentThreadRelay {
            decisionRow(pendingQuestion, relay: relay)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                let speakers = store.nextSpeakers
                if !speakers.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                        ForEach(speakers) { bot in
                            EngineIconView(engine: bot.engineID, customAvatar: bot.avatar)
                                .accessibilityLabel(bot.name)
                            if speakers.count <= 2 { Text(bot.name).lineLimit(1) }
                            RitaIconButton("xmark", help: L10n.pick("取消指定", "Cancel handoff")) { store.cancelSpeaker(bot.id) }
                        }
                    }.font(.callout)
                }
                if let preview = store.queuedPreview, let id = store.selectedThreadID {
                    HStack(spacing: 8) {
                        Image(systemName: "text.append")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(L10n.pick("下一条", "Next"))
                        Text(preview).lineLimit(1).truncationMode(.tail)
                        if store.queuedPreviews.count > 1 {
                            Menu {
                                ForEach(Array(store.queuedPreviews.enumerated()), id: \.offset) { index, text in
                                    Button { store.cancelNextTurn(at: index) } label: {
                                        Label(L10n.pick("取消", "Cancel") + " " + String(text.prefix(48)), systemImage: "xmark")
                                    }
                                }
                            } label: {
                                Text("+\(store.queuedPreviews.count - 1)")
                            }.fixedSize()
                        }
                        Spacer()
                        if !store.isStreaming {
                            RitaIconButton("arrow.up", help: L10n.pick("发送下一条", "Send next")) { Task { await store.sendNextTurn(in: id) } }
                                .disabled(store.isSending)
                        }
                        RitaIconButton("xmark", help: L10n.pick("取消排队", "Cancel queued message")) { store.cancelNextTurn() }
                    }
                    .font(.caption.monospacedDigit())
                }
                if let quoted = store.quotedMessage?.quoteText {
                    HStack(spacing: 8) {
                        Rectangle()
                            .fill(RitaPalette.slateIndigo)
                            .frame(width: 2.5, height: 18)
                        Text(quoted)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        RitaIconButton("xmark", help: L10n.pick("取消引用", "Remove quote")) {
                            store.quotedMessage = nil
                        }
                    }
                    .padding(.horizontal, 4)
                }
                if !store.pendingAttachments.isEmpty {
                    AttachmentStrip(items: store.pendingAttachments, quote: { store.attachFile(path: $0) },
                                    remove: { store.removePendingAttachment(id: $0) })
                }
                let recipients = store.recipients
                if !recipients.isEmpty {
                    let chips = HStack(spacing: 6) {
                            ForEach(recipients) { bot in
                                HStack(spacing: 5) {
                                    EngineIconView(engine: bot.engineID, customAvatar: bot.avatar, size: RitaTokens.Icon.sm)
                                    Text(bot.name).font(.callout.weight(.medium)).lineLimit(1)
                                    Button {
                                        store.removeRecipient(bot.id)
                                        composerFocused = true
                                    } label: {
                                        Image(systemName: "xmark").font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary).frame(width: 18, height: 20)
                                    }.buttonStyle(.plain)
                                    .actionHint(L10n.pick("移除 \(bot.name)", "Remove \(bot.name)"))
                                }.padding(.leading, 7).padding(.trailing, 3).padding(.vertical, 3)
                                    .background(.quaternary, in: Capsule())
                            }
                        }
                    ViewThatFits(in: .horizontal) {
                        chips.fixedSize()
                        ScrollView(.horizontal) { chips }.scrollIndicators(.hidden)
                    }.frame(height: 30)
                }
                HStack(alignment: .bottom, spacing: 10) {
                    MentionComposerTextView(
                        text: $store.composerBody,
                        placeholder: L10n.t("composer.placeholder"),
                        scale: scale,
                        onPaste: { store.pasteAttachments($0) },
                        onSubmit: {
                            Task { await store.sendMessage() }
                        }
                    )
                    .focused($composerFocused)
                    .disabled(store.showCommandPalette)
                    let runningRelay = store.currentThreadRelay?.status == .running
                    if (runningRelay || store.isStreaming) && !(runningRelay && store.currentThreadRelay?.sharedGoal != nil) {
                        let action = runningRelay ? L10n.pick("暂停接力", "Pause relay") : L10n.t("composer.stop")
                        Button {
                            if runningRelay {
                                Task { await store.pauseCurrentRelay() }
                            } else {
                                store.stopStreaming()
                            }
                        } label: {
                            Image(systemName: runningRelay ? "pause.fill" : "stop.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(runningRelay ? Color.primary : RitaPalette.statusError)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)
                        .ritaGlass(in: Circle(), interactive: true)
                        .accessibilityLabel(action)
                        .help(action)
                    }
                    let isEmptyInput = store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && store.pendingAttachments.isEmpty
                    if (!runningRelay && !store.canQueue) || (store.canQueue && !isEmptyInput) {
                        if isEmptyInput, let assignment = store.recoverableAssignment {
                            Button { store.composerText = assignment } label: {
                                Image(systemName: "pencil").frame(width: 30, height: 30)
                            }
                            .buttonStyle(.plain)
                            .ritaGlass(in: Circle(), interactive: true)
                            .help(L10n.pick("重新编辑上条任务", "Edit last task"))
                            .accessibilityLabel(L10n.pick("重新编辑上条任务", "Edit last task"))
                        } else if isEmptyInput, let relay = activityRelay, relay.sharedGoal == nil, relay.canResume {
                            let paused = relay.stopReason == .humanInterrupt
                            let action = paused ? L10n.pick("继续接力", "Resume relay") : L10n.pick("重试当前成员", "Retry current agent")
                            let name = relay.activeParticipant?.displayName ?? ""
                            let detail = relay.stopReason == .timedOut ? L10n.pick("响应超时", "timed out")
                                : relay.hasEmptyReplyNotice ? L10n.pick("未返回正文", "no reply") : ""
                            Button {
                                Task { await store.resumeCurrentRelay() }
                            } label: {
                                Image(systemName: paused ? "play.fill" : "arrow.clockwise")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 30, height: 30)
                            }
                            .buttonStyle(.plain)
                            .ritaGlass(in: Circle(), interactive: true)
                            .help([action, name, detail].filter { !$0.isEmpty }.joined(separator: " "))
                            .accessibilityLabel(action)
                            .disabled(store.isSending)
                        } else {
                            let action = store.canQueue ? L10n.pick("排到下一条", "Queue next") : L10n.pick("发送", "Send")
                            Button {
                                Task { await store.sendMessage() }
                            } label: {
                                Image(systemName: store.canQueue ? "text.append" : "arrow.up")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(
                                        isEmptyInput
                                        ? Color.secondary.opacity(0.6)
                                        : Color.primary
                                    )
                                    .frame(width: 30, height: 30)
                            }
                            .buttonStyle(.plain)
                            .ritaGlass(in: Circle(), interactive: true)
                            .help(action)
                            .accessibilityLabel(action)
                            .disabled(isEmptyInput || store.isSending)
                            .keyboardShortcut(.return, modifiers: .command)
                        }
                    }
                }
                HStack(spacing: 8) {
                    Button { showAdd.toggle() } label: {
                        Image(systemName: "plus")
                            .font(.body.weight(.medium))
                            .frame(width: 30, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .ritaGlassCapsule(interactive: true)
                    .accessibilityLabel("添加")
                    .help("添加")
                    .background {
                        Button("文件和文件夹", action: pickAttachments)
                            .keyboardShortcut("u", modifiers: .command).frame(width: 0, height: 0).opacity(0)
                    }
                    .popover(isPresented: $showAdd, arrowEdge: .bottom) {
                        let revision = store.pluginRevision
                        let tools = store.composerTools(group: groupThreadID != nil)
                        let menu = RitaMenuList(width: 286 * scale) {
                            ForEach(tools) { tool in
                                RitaMenuRow(title: tool.action.title) {
                                    showAdd = false
                                    DispatchQueue.main.async {
                                        switch tool.id {
                                        case "core.attachments": pickAttachments()
                                        case "core.goal": showGoal = true
                                        default: store.openComposerTool(tool, revision: revision)
                                        }
                                    }
                                } leading: { Image(systemName: tool.action.systemImage) }
                                trailing: {
                                    Text(tool.owner ?? (tool.id == "core.attachments" ? "⌘U" : L10n.pick("设置要持续追求的目标", "Set a shared goal")))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        if tools.count > 8 { ScrollView { menu }.frame(height: 320 * scale) }
                        else { menu }
                    }
                    // Quick @Mention button (replaces legacy single-chat Agent dropdown)
                    Button {
                        if store.mentionQuery == "" {
                            store.composerText.removeLast()
                        } else if store.mentionQuery == nil {
                            let prefix = store.composerText.last.map { $0.isWhitespace ? "" : " " } ?? ""
                            store.composerText += prefix + "@"
                        }
                        composerFocused = true
                    } label: {
                        Image(systemName: "at")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .ritaGlassCapsule(interactive: true)
                    .accessibilityLabel(L10n.t("composer.mention_help"))
                    .help(L10n.t("composer.mention_help"))
                    if let thread = store.selectedThread, groupThreadID != nil || thread.apiBotID == nil {
                        let target = store.composerText.contains("@")
                            ? store.resolveMentionTarget(from: store.composerText).bot ?? store.activeBot
                            : store.activeBot
                        let label = L10n.pick("模型", "Model")
                        Button {
                            showModels.toggle()
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .ritaGlassCapsule(interactive: true)
                        .help(label)
                        .accessibilityLabel(label)
                        .popover(isPresented: $showModels, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                            ThreadModelPicker(store: store, threadID: thread.id, initial: target, isGroup: groupThreadID != nil)
                        }
                    }
                    Spacer()
                }
            }
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        let threadID = store.selectedThreadID
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let u = item as? URL {
                    url = u
                } else {
                    url = nil
                }
                if let url, url.isFileURL {
                    Task { @MainActor in
                        guard store.selectedThreadID == threadID else { return }
                        store.attachFile(path: url.path)
                    }
                }
            }
        }
        return accepted
    }

    private var activityRelay: RelayRunRecord? {
        guard let relay = store.currentThreadRelay else { return nil }
        if relay.status == .running { return relay }
        return !store.isStreaming && store.currentTypingEngines.isEmpty && relay.canResume ? relay : nil
    }

    private func pickAttachments() {
        let panel = NSOpenPanel()
        panel.title = L10n.pick("文件和文件夹", "Files and Folders")
        panel.prompt = L10n.pick("添加附件", "Add Attachments")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        let threadID = store.selectedThreadID
        panel.begin { response in
            guard response == .OK, threadID == store.selectedThreadID else { return }
            for url in panel.urls {
                store.attachFile(path: url.path)
            }
        }
    }
}

private struct ThreadTokenPiePopover: View {
    let store: AppStore
    let threadID: String

    private static let palette: [Color] = [
        RitaPalette.slateIndigo,
        Color.teal,
        Color.orange,
        Color.indigo,
        Color.pink,
        Color.mint
    ]

    var body: some View {
        let stats = store.tokenBreakdown(for: threadID)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.pick("会话 Token", "Session Tokens"))
                    .font(.headline)
                Spacer()
                Text(formatCompact(stats.total))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }

            if stats.slices.isEmpty {
                Text(L10n.pick("暂无消息统计", "No messages yet"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                HStack(alignment: .center, spacing: 16) {
                    ZStack {
                        ForEach(Array(segments(for: stats.slices).enumerated()), id: \.element.slice.id) { idx, seg in
                            Circle()
                                .trim(from: seg.start, to: max(seg.start + 0.008, seg.end))
                                .stroke(
                                    Self.palette[idx % Self.palette.count],
                                    style: StrokeStyle(lineWidth: 14, lineCap: .butt)
                                )
                                .rotationEffect(.degrees(-90))
                        }

                        VStack(spacing: 1) {
                            Text(formatCompact(stats.total))
                                .font(.callout.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.primary)
                            Text("tok")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 84, height: 84)
                    .padding(7)

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(stats.slices.enumerated()), id: \.element.id) { idx, slice in
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Self.palette[idx % Self.palette.count])
                                    .frame(width: 7, height: 7)
                                Text(slice.label)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text(formatCompact(slice.tokens))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text("\(Int((slice.share * 100).rounded()))%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 30, alignment: .trailing)
                            }
                        }
                    }
                }
            }
        }
        .padding(RitaMetrics.popoverPadding)
        .frame(width: 300)
    }

    private func segments(for slices: [ThreadTokenSlice]) -> [(slice: ThreadTokenSlice, start: Double, end: Double)] {
        var cursor = 0.0
        return slices.map { slice in
            let start = cursor
            let end = min(1.0, cursor + slice.share)
            cursor = end
            return (slice, start, end)
        }
    }

    private func formatCompact(_ n: Int) -> String {
        if n >= 10_000 {
            return String(format: "%.1fk", Double(n) / 1000.0)
        }
        return n.formatted()
    }
}

private struct ThreadModelPicker: View {
    let store: AppStore
    let threadID: String
    let initial: RitaBotProfile?
    let isGroup: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ritaScale) private var scale
    @State private var hovered: String?
    @State private var selectedID = ""
    @State private var choices: [String] = []
    @State private var editingCustom = false
    @State private var loading = false
    @State private var customID = ""
    @State private var saving = false
    @State private var failed = false

    private var targets: [RitaBotProfile] {
        isGroup ? store.roomBots.filter { $0.engineID != nil } : [initial].compactMap { $0 }
    }

    private var selectedBot: RitaBotProfile? {
        isGroup ? targets.first { $0.id == selectedID } : initial
    }

    private func value(for bot: RitaBotProfile) -> String {
        store.modelOverride(threadID: threadID, botID: bot.id) ?? ""
    }

    private func choose(_ model: String, for bot: RitaBotProfile) {
        guard !saving else { return }
        saving = true
        failed = false
        Task {
            if model != value(for: bot) {
                failed = !(await store.setModels([bot.id: model], threadID: threadID))
            }
            saving = false
            guard !failed, store.selectedThreadID == threadID else { return }
            if isGroup { selectedID = "" } else { dismiss() }
        }
    }

    private func row(_ key: String, selected: Bool = false, action: @escaping () -> Void,
                     @ViewBuilder content: () -> some View) -> some View {
        Button(action: action) {
            HStack(spacing: 9) { content() }
                .padding(.horizontal, 9)
                .padding(.vertical, 5 * scale)
                .frame(maxWidth: .infinity, minHeight: 32 * scale, alignment: .leading)
                .background(Color.primary.opacity(hovered == key ? 0.09 : selected ? 0.055 : 0),
                            in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = key } else if hovered == key { hovered = nil }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func modelRow(_ id: String, bot: RitaBotProfile) -> some View {
        let selected = value(for: bot) == id
        let title = id.isEmpty ? L10n.pick("默认模型", "Default model") : id
        return row(id, selected: selected, action: {
            editingCustom = false
            choose(id, for: bot)
        }) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(selected ? .medium : .regular)
                if id.isEmpty, let inherited = store.inheritedModel(threadID: threadID, botID: bot.id) {
                    Text(inherited).foregroundStyle(.secondary).font(.system(size: 11 * scale))
                }
            }
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if selected { Image(systemName: "checkmark").font(.system(size: 11 * scale, weight: .semibold)) }
        }
        .accessibilityLabel(title)
    }

    private func menuList(@ViewBuilder content: () -> some View) -> some View {
        let rows = VStack(spacing: 2, content: content)
        return ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollView { rows }
        }
        .frame(maxHeight: 226 * scale)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func memberRow(_ bot: RitaBotProfile) -> some View {
        let value = value(for: bot)
        let inherited = store.inheritedModel(threadID: threadID, botID: bot.id)
        let model = bot.engineID == .dsh ? L10n.pick("本机默认", "Local default")
            : value.isEmpty ? inherited ?? L10n.pick("默认", "Default") : value
        return row(bot.id, action: { selectedID = bot.id }) {
            EngineIconView(engine: bot.engineID, customAvatar: bot.avatar, size: RitaTokens.Icon.md)
            Text(bot.name).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 0)
            Text(model).font(.system(size: 11 * scale)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).monospacedDigit()
            Image(systemName: "chevron.right").font(.system(size: 10 * scale)).foregroundStyle(.tertiary)
        }
        .accessibilityLabel(bot.name)
        .accessibilityValue(model)
        .help(bot.name + "  " + model)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if let bot = selectedBot {
                    if isGroup {
                        RitaIconButton("chevron.left", help: L10n.pick("返回成员", "Back to members")) {
                            selectedID = ""
                        }
                    }
                    EngineIconView(engine: bot.engineID, customAvatar: bot.avatar, size: RitaTokens.Icon.sm)
                    Text(bot.name).lineLimit(1)
                } else {
                    Text(L10n.pick("会话模型", "Chat models"))
                }
                Spacer()
                if loading || saving { ProgressView().controlSize(.small) }
                if let bot = selectedBot, bot.engineID != .dsh {
                    RitaIconButton(editingCustom ? "chevron.up" : "pencil",
                                   help: L10n.pick("自定义模型 ID", "Custom model ID")) {
                        customID = value(for: bot)
                        failed = false
                        editingCustom.toggle()
                    }
                }
            }
            .fontWeight(.semibold)
            .padding(.horizontal, 8)
            .frame(height: 26 * scale)

            if let bot = selectedBot {
                if bot.engineID == .dsh {
                    Text(L10n.pick("使用本机 DSH 默认模型", "Uses the local DSH default"))
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(9)
                } else {
                    let current = value(for: bot)
                    menuList {
                        modelRow("", bot: bot)
                        if !editingCustom, !current.isEmpty, !choices.contains(current) {
                            modelRow(current, bot: bot)
                        }
                        ForEach(choices, id: \.self) { id in modelRow(id, bot: bot) }
                    }
                    .id(bot.id)
                    if editingCustom {
                        TextField(L10n.pick("自定义模型 ID", "Custom model ID"), text: $customID)
                        .onSubmit { choose(customID.trimmingCharacters(in: .whitespacesAndNewlines), for: bot) }
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 10)
                        .frame(height: 32 * scale)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
                    }
                }
            } else {
                menuList {
                    ForEach(targets) { memberRow($0) }
                }
            }
            if failed {
                Text(L10n.pick("保存失败，请检查模型 ID 和写入权限", "Check the model ID and write access"))
                    .font(.system(size: 11 * scale)).foregroundStyle(RitaPalette.statusError)
            }
        }
        .disabled(saving)
        .font(.system(size: 12 * scale).monospacedDigit())
        .frame(width: 306 * scale)
        .padding(10)
        .task(id: selectedBot?.id) {
            hovered = nil
            failed = false
            editingCustom = false
            choices = []
            loading = false
            guard let bot = selectedBot, bot.engineID != .dsh else { return }
            loading = true
            let ids = await store.modelChoices(for: bot)
            if !Task.isCancelled {
                choices = ids
                loading = false
            }
        }
    }
}

private struct ActivityLabel: View {
    @Environment(\.ritaScale) private var scale
    let running: Bool

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(running ? RitaPalette.statusReady : Color.secondary.opacity(0.35))
                .frame(width: 6 * scale, height: 6 * scale)
            Text(running ? L10n.pick("运行中", "Running") : L10n.pick("空闲中", "Idle"))
                .foregroundStyle(running ? Color.primary : .secondary)
        }
        .font(.system(size: 11 * scale))
        .fixedSize()
    }
}

private struct ActivityOutsideClick: NSViewRepresentable {
    let dismiss: () -> Void

    final class Monitor: NSView {
        var token: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Monitor {
        let view = Monitor()
        view.token = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak view] event in
            if let view, let window = view.window, event.window === window,
               !view.bounds.contains(view.convert(event.locationInWindow, from: nil)) {
                dismiss()
            }
            return event
        }
        return view
    }

    func updateNSView(_ view: Monitor, context: Context) {}

    static func dismantleNSView(_ view: Monitor, coordinator: ()) {
        if let token = view.token { NSEvent.removeMonitor(token) }
    }
}

struct AgentActivity: View {
    let store: AppStore
    let threadID: String
    let group: Bool
    @Environment(\.ritaScale) private var scale
    @State private var pinned = false
    @State private var hovering = false
    @State private var preview = false
    @State private var detailedMember: String?
    @State private var hoverOrder: [String] = []
    private var expanded: Bool { pinned || preview }

    var body: some View {
        let running = store.activeOfficeMembers(in: threadID)
        let history = store.toolHistory[threadID] ?? [:]
        let plans = store.turnPlans[threadID] ?? [:]
        if expanded || !running.isEmpty || !plans.isEmpty || !history.isEmpty {
            let room = group ? store.roomMembers(for: threadID) : []
            let members = store.roomBots.filter { running.contains($0.id) || plans[$0.id] != nil || history[$0.id] != nil || $0.engineID.map(room.contains) == true || (group && $0.apiBotID != nil) }
            let active = members.filter { running.contains($0.id) }
            let reporting = members.filter { !running.contains($0.id) && (plans[$0.id] != nil || history[$0.id] != nil) }
            let idle = members.filter { !running.contains($0.id) && plans[$0.id] == nil && history[$0.id] == nil }
            let steps = active.flatMap { plans[$0.id] ?? [] }
            let done = steps.filter { $0.status == .completed }.count
            let title = L10n.pick("Agent 活动", "Agent activity")
            VStack(spacing: 0) {
                Button { pinned.toggle(); preview = false } label: {
                    HStack(spacing: 8) {
                        if expanded {
                            Text(steps.isEmpty ? title : L10n.pick("任务单", "Tasks")).font(.system(size: 12 * scale, weight: .semibold))
                            Spacer()
                        } else {
                            HStack(spacing: -4) {
                                ForEach(active) { bot in
                                    EngineIconView(engine: bot.engineID, customAvatar: bot.avatar, size: RitaTokens.Icon.sm)
                                }
                            }
                        }
                        if !steps.isEmpty {
                            Image(systemName: "checklist").foregroundStyle(.secondary)
                            Text(L10n.pick("已完成 \(done) 项，共 \(steps.count) 项", "\(done) of \(steps.count) done"))
                                .font(.caption.monospacedDigit()).fixedSize()
                        } else if !expanded, active.count == 1, let bot = active.first {
                            status(bot)
                        } else if !expanded {
                            if active.isEmpty {
                                Label(L10n.pick("执行记录", "Activity"), systemImage: "list.bullet").font(.caption)
                            } else { ActivityLabel(running: true) }
                        }
                        Image(systemName: pinned ? "pin.fill" : expanded ? "pin" : "chevron.down")
                            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    }
                    .frame(height: 28 * scale).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .help(pinned ? L10n.pick("取消固定", "Unpin activity") : L10n.pick("固定工作情况", "Pin activity"))
                .accessibilityValue(active.map(\.name).joined(separator: ", "))
                if expanded {
                    let ordered = active + reporting + idle
                    let visible = hoverOrder.isEmpty ? ordered : ordered.sorted {
                        (hoverOrder.firstIndex(of: $0.id) ?? Int.max) < (hoverOrder.firstIndex(of: $1.id) ?? Int.max)
                    }
                    let content = VStack(spacing: 4) {
                        ForEach(visible) { bot in
                            member(bot, running: running.contains(bot.id), items: plans[bot.id] ?? [], rows: history[bot.id] ?? [])
                        }
                    }
                    .onChange(of: hovering, initial: true) { _, inside in
                        hoverOrder = inside ? ordered.map(\.id) : []
                    }
                    if plans.isEmpty && history.isEmpty {
                        content
                        if group { RoomOffice(store: store, threadID: threadID) }
                    } else {
                        ViewThatFits(in: .vertical) {
                            content.fixedSize(horizontal: false, vertical: true)
                            ScrollView { content }
                        }.frame(maxHeight: 350 * scale).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, expanded ? 14 : 10)
            .padding(.vertical, expanded ? 8 : 3)
            .frame(width: expanded ? 316 * scale : nil)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onChange(of: running) { previous, current in
                if let detailedMember, previous.contains(detailedMember), !current.contains(detailedMember) {
                    self.detailedMember = nil
                }
            }
            .background {
                if expanded {
                    ActivityOutsideClick { pinned = false; preview = false }
                }
            }
            .onChange(of: expanded) { _, open in
                if !open { detailedMember = nil; hoverOrder = [] }
            }
            .task(id: hovering) {
                do { try await Task.sleep(for: .milliseconds(hovering ? 100 : 140)) } catch { return }
                preview = hovering && !pinned
            }
            .ritaGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), elevated: true)
        }
    }

    @ViewBuilder private func member(_ bot: RitaBotProfile, running: Bool, items: [AgentStep], rows: [ToolLine]) -> some View {
        let detailed = detailedMember == bot.id
        let current = items.first { $0.status == .inProgress } ?? items.first { $0.status == .pending }
        let hasDetails = !items.isEmpty || !rows.isEmpty
        let header = HStack(spacing: 8) {
            EngineIconView(engine: bot.engineID, customAvatar: bot.avatar, size: RitaTokens.Icon.sm)
            Text(bot.name).font(.system(size: 12 * scale, weight: running ? .semibold : .regular)).lineLimit(1)
            Spacer()
            status(bot)
            if hasDetails {
                Image(systemName: detailed ? "chevron.up" : "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
        }.frame(height: 28 * scale).contentShape(Rectangle())
        VStack(alignment: .leading, spacing: 0) {
            if hasDetails {
                let hint = detailed ? L10n.pick("收起", "Collapse") : L10n.pick("查看过程", "Show activity")
                Button { detailedMember = detailed ? nil : bot.id } label: { header }
                    .buttonStyle(.plain).actionHint(hint + " " + bot.name)
            } else { header }
            if detailed && !items.isEmpty {
                AgentChecklist(items: items, running: running)
            } else if running, let current {
                Text(verbatim: current.title).font(.caption).lineLimit(1).padding(.leading, 22)
                    .help(current.title)
            }
            if detailed && !rows.isEmpty {
                ToolTimeline(rows: rows, running: running)
            } else if running {
                let pending = rows.filter { $0.end == nil }
                if !pending.isEmpty { ToolTimeline(rows: pending, running: true, compact: true) }
            }
        }
    }

    @ViewBuilder private func status(_ bot: RitaBotProfile) -> some View {
        let running = store.activeOfficeMembers(in: threadID).contains(bot.id)
        if running, let clock = store.memberClocks[threadID]?[bot.id] {
            let working = store.toolHistory[threadID]?[bot.id]?.contains { $0.end == nil } == true
            ReplyClock(phase: working ? .tool : store.replyPhases[clock.id] ?? .waiting, started: clock.start,
                       queued: store.isWaitingForWorkspace(threadID, member: bot.id))
        } else {
            ActivityLabel(running: running)
        }
    }
}

private struct AgentChecklist: View {
    let items: [AgentStep]
    let running: Bool
    @State private var unfolded = false

    var body: some View {
        let prefix = items.prefix { $0.status == .completed }.count
        let hiddenCount = items.count > 8 && !unfolded ? max(0, prefix - 1) : 0
        VStack(alignment: .leading, spacing: 7) {
            if hiddenCount > 0 {
                Button(L10n.pick("展开已完成的 \(hiddenCount) 项", "Show \(hiddenCount) completed")) { unfolded = true }
                    .buttonStyle(.link)
            }
            ForEach(hiddenCount..<items.count, id: \.self) { index in
                let item = items[index]
                let done = item.status == .completed
                let current = running && item.status == .inProgress
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: done ? "checkmark.circle.fill" : current ? "circle.inset.filled" : "circle")
                        .foregroundStyle(done ? RitaPalette.statusReady : current ? Color.accentColor : Color.secondary)
                        .accessibilityLabel(done ? L10n.pick("已完成", "Done") : current ? L10n.pick("进行中", "In progress") : L10n.pick("未完成", "Incomplete"))
                    Text(verbatim: item.title).fontWeight(current ? .medium : .regular)
                        .foregroundStyle(done ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 4).padding(.bottom, 8)
    }

}

private struct WorkflowDraft: View {
    let store: AppStore
    let threadID: String
    @State private var settled = ""

    var body: some View {
        let text = store.composerText
        VStack(alignment: .leading, spacing: 0) {
            if !settled.isEmpty, !text.isEmpty, !store.resumesRelay(settled) {
                WorkflowPrediction(store: store, threadID: threadID, text: settled)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: text) {
            if !text.isEmpty { try? await Task.sleep(for: .milliseconds(130)) }
            if !Task.isCancelled { settled = text.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
    }
}

private struct WorkflowPrediction: View {
    let store: AppStore
    let threadID: String
    let text: String

    var body: some View {
        let route = store.collaborationRoute(text, in: threadID)
        if let plan = route.plan {
            if let flow = RoundWorkflow(plan.participants) {
                let online = store.orderedOnlineEngines(in: threadID)
                HStack(spacing: 8) {
                    ForEach([flow.readers, flow.writers], id: \.first?.id) { group in
                        let read = group == flow.readers
                        if !read { Image(systemName: "arrow.right").foregroundStyle(.tertiary) }
                        ForEach(group) { member in
                            EngineIconView(engine: member.engineID, size: RitaTokens.Icon.sm).help(member.displayName)
                            if member.engineID.map(online.contains) != true {
                                Image(systemName: "exclamationmark.triangle").foregroundStyle(RitaPalette.statusWarning)
                            }
                        }
                        Text(read ? L10n.pick("讨论 ×\(flow.discussions)", "Discuss ×\(flow.discussions)") :
                                L10n.pick("开发 ×\(flow.builds)", "Build ×\(flow.builds)")).monospacedDigit()
                    }
                }.font(.callout).foregroundStyle(.secondary)
            } else if plan.mode == .discussion {
                let eligible = store.discussionMembers(plan)
                WorkflowSteps(members: plan.participants,
                              mode: plan.participants.first?.openFloor == true ? .floor : .discussion,
                              unavailable: plan.participants.filter { !eligible.contains($0) })
            } else {
                let online = store.orderedOnlineEngines(in: threadID)
                WorkflowSteps(members: plan.participants, mode: .relay,
                              unavailable: plan.participants.filter { $0.engineID.map(online.contains) != true })
            }
        } else if route.parallel.count == 1, let engine = route.parallel.first,
                  store.orderedOnlineEngines(in: threadID).contains(engine), !text.contains("@") {
            HStack(spacing: 5) {
                EngineIconView(engine: engine, size: RitaTokens.Icon.sm)
                Text(store.roomName(engine, in: threadID)).lineLimit(1)
            }.font(.caption).foregroundStyle(.secondary)
        } else if !route.parallel.isEmpty && route.parallel.count + store.allMentionBots(text, in: threadID).count > 1 {
            let extras = store.allMentionBots(text, in: threadID).compactMap { bot in
                bot.apiBotID.map { RelayParticipant(apiBotID: $0, displayName: bot.name, role: "") }
            }
            HStack {
                WorkflowSteps(members: route.parallel.map { RelayParticipant(engineID: $0, role: "") } + extras, mode: .parallel)
                if let owner = store.assignment(text, workers: route.parallel, in: threadID).owner {
                    Image(systemName: "arrow.right")
                    Text(store.roomName(owner, in: threadID) + L10n.pick(" 汇总", " reports")).lineLimit(1)
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct WorkflowSteps: View {
    enum Mode { case relay, discussion, floor, parallel }
    let members: [RelayParticipant]
    let mode: Mode
    var unavailable: [RelayParticipant] = []

    private var title: String {
        switch mode {
        case .relay: L10n.pick("接力", "Relay")
        case .discussion: L10n.pick("圆桌讨论", "Discussion")
        case .floor: L10n.pick("自由发言", "Open floor")
        case .parallel: L10n.pick("并行回答", "Parallel replies")
        }
    }

    static func step(_ p: RelayParticipant) -> String {
        switch p.role {
        case "方案设计": L10n.pick("设计", "Design")
        case "开发实现": L10n.pick("实现", "Build")
        case "代码审阅与静态检查": L10n.pick("审阅", "Review")
        case "测试验证": L10n.pick("验证", "Test")
        case "文案与文档": L10n.pick("文档", "Docs")
        case "分析与总结": L10n.pick("分析", "Analysis")
        default: p.displayName
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(labels: true).fixedSize()
            row(labels: false)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func row(labels: Bool) -> some View {
        HStack(spacing: 8) {
            Text(title)
            ForEach(Array(members.enumerated()), id: \.element.id) { index, p in
                if index > 0 && mode == .relay {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                }
                let blocked = unavailable.contains(p)
                let info = [p.displayName, mode == .relay ? Self.step(p) : nil, blocked ? L10n.pick("不可用", "Unavailable") : nil]
                    .compactMap { $0 }.joined(separator: " ")
                HStack(spacing: 4) {
                    EngineIconView(engine: p.engineID, size: RitaTokens.Icon.sm)
                    if labels && mode == .relay { Text(Self.step(p)) }
                    if blocked { Image(systemName: "exclamationmark.triangle").foregroundStyle(RitaPalette.statusWarning) }
                }
                .accessibilityElement(children: .ignore).accessibilityLabel(info).help(info)
            }
        }
    }
}

struct ReplyDocument: View {
    // Bound live layout even for a single unterminated code fence. Keep the full
    // message in the store for copy, persistence and the finished document.
    nonisolated static func liveTail(_ text: String) -> String? {
        guard text.utf8.count > 24_000 else { return nil }
        let tail = text.utf8.suffix(4096).drop(while: { $0 & 0xC0 == 0x80 })
        return "… " + String(decoding: tail, as: UTF8.self)
    }

    let text: String
    @State private var expanded = false
    @Environment(\.ritaScale) private var scale

    private var excerpt: String {
        MarkdownParser().blocks(for: String(text.prefix(640))).compactMap { block -> String? in
            switch block {
            case .heading(_, _, let title): "**\(title)**"
            case .bullet(_, let body): "• " + body
            case .numbered(_, let number, let body): number + ". " + body
            case .paragraph(_, let body), .blockquote(_, let body), .code(_, _, let body): body
            case .table(_, let headers, _): headers.joined(separator: "  ")
            case .divider: nil
            }
        }.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if expanded {
                RitaMarkdownView(markdown: text)
            } else {
                SelectableReply(blocks: [.paragraph(id: 0, text: excerpt)], scale: scale, lineLimit: 5)
            }
            RitaIconButton(expanded ? "chevron.up" : "chevron.down",
                           help: expanded ? L10n.pick("收起", "Collapse") : L10n.pick("展开全文", "Show full reply")) {
                expanded.toggle()
            }
        }
    }
}

struct ReplyClock: View {
    let phase: AgentPhase
    let started: Date
    var queued = false

    var body: some View {
        TimelineView(.periodic(from: started, by: 1)) { tick in
            Text(label(at: tick.date))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    func label(at now: Date) -> String {
        let state: String
        switch phase {
        case _ where queued: state = L10n.pick("等待工作区", "Workspace queued")
        case .waiting: state = L10n.pick("等待响应", "Awaiting response")
        case .thinking: state = L10n.pick("思考中", "Thinking")
        case .tool: state = L10n.pick("执行中", "Working")
        case .replying: state = L10n.pick("回复中", "Replying")
        }
        let seconds = max(0, Int(now.timeIntervalSince(started)))
        return "\(state) \(seconds)s"
    }
}

private struct HandoffTarget: Identifiable, Equatable {
    let id: EngineID
    let title: String
}

private struct MessageRowView: View, Equatable {
    @Environment(\.ritaScale) private var scale
    let message: PrototypeMessage
    let customAvatar: String?
    let mentionNames: [String]
    let isLatest: Bool
    let phase: AgentPhase?
    private var streaming: Bool { phase != nil }
    let onQuote: () -> Void
    let onQuoteFile: (String) -> Void
    let targets: [HandoffTarget]
    let onHandoff: (EngineID) -> Void

    nonisolated static func == (lhs: MessageRowView, rhs: MessageRowView) -> Bool {
        lhs.message == rhs.message
            && lhs.customAvatar == rhs.customAvatar && lhs.mentionNames == rhs.mentionNames
            && lhs.targets == rhs.targets && lhs.isLatest == rhs.isLatest && lhs.phase == rhs.phase
    }

    @State private var isHovered = false
    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if message.role == .user {
                userBubbleRow
            } else if message.role == .system {
                Text(message.content)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 8)
                    .padding(.vertical, 2)
            } else {
                assistantEditorialRow
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            messageActions
            handoffMenu
        }
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovered = hovering
                }
            }
        }
    }

    @ViewBuilder
    private var messageActions: some View {
        Button(L10n.t("composer.copy"), systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message.content, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                copied = false
            }
        }
        .disabled(message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .help(L10n.t("composer.copy"))
        Button(L10n.t("composer.reply"), systemImage: "quote.bubble", action: onQuote)
            .help(L10n.t("composer.reply"))
            .disabled(message.quoteText == nil)
    }

    private var handoffMenu: some View {
        Menu(L10n.t("composer.handoff"), systemImage: "arrowshape.turn.up.right") {
            ForEach(targets) { item in
                Button(item.title) { onHandoff(item.id) }
            }
        }
        .disabled(targets.isEmpty || message.quoteText == nil)
        .help(L10n.t("composer.handoff"))
    }

    private var replyActions: some View {
        HStack(spacing: 12) {
            handoffMenu
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
            messageActions
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .symbolRenderingMode(.monochrome)
        .foregroundStyle(.secondary)
        .frame(height: 22)
        .fixedSize()
        .opacity(isLatest || isHovered ? 1 : 0)
        .allowsHitTesting(isLatest || isHovered)
    }

    private var userBubbleRow: some View {
        HStack {
            Spacer(minLength: 120)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.attachments.isEmpty {
                    AttachmentStrip(items: message.attachments, quote: onQuoteFile)
                        .defaultScrollAnchor(.trailing)
                }

                if let replyPreview = message.replyPreview, !replyPreview.isEmpty {
                    Text(replyPreview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 4)
                }

                if !message.content.isEmpty {
                    SelectableReply(blocks: [], scale: scale, plain: message.content, mentionNames: mentionNames)
                        .padding(.horizontal, 16 * scale)
                        .padding(.vertical, 11 * scale)
                        .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            }
        }
    }

    private var assistantEditorialRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                EngineIconView(engine: message.engineID, customAvatar: customAvatar, size: RitaTokens.Icon.sm)

                Text(message.authorName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                if let phase {
                    if message.content.isEmpty {
                        ProgressView().controlSize(.mini)
                    }
                    ReplyClock(phase: phase, started: message.timestamp)
                } else if message.engineID == .workbuddy, let cost = message.workBuddyCredits, !copied {
                    let amount = cost.formatted(.number.precision(.fractionLength(0...6)))
                    Text(L10n.pick("消耗 \(amount) 积分", "Used \(amount) credits"))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if copied || message.latencyText != nil || isLatest || isHovered {
                    Text(copied ? L10n.pick("已复制", "Copied") : message.latencyText.map {
                        L10n.pick("用时 \($0)", "Took \($0)")
                    } ?? relativeTimeString(from: message.timestamp))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

                Spacer()
            }
            .accessibilityElement(children: .contain)

            if !message.content.isEmpty {
                if !streaming && message.content.utf8.count > 3000 {
                    ReplyDocument(text: message.content)
                } else if streaming, let tail = ReplyDocument.liveTail(message.content) {
                    SelectableReply(blocks: [], scale: scale, plain: tail)
                } else {
                    RitaMarkdownView(markdown: message.content)
                }
            }

            if !streaming {
                MarkdownAttachments(text: message.content, quote: onQuoteFile, attached: message.attachments)
            }

            if let errorText = message.errorText, !errorText.isEmpty {
                Text(errorText)
                    .font(.callout)
                    .foregroundStyle(RitaPalette.statusError)
                    .textSelection(.enabled)
            }

            if let code = message.codeSnippet, !code.isEmpty {
                RitaMarkdownView(
                    markdown: "```\(message.codeLanguage ?? "")\n\(code)\n```"
                )
            }

            if !streaming, !message.content.isEmpty { replyActions }
        }
    }

    private func relativeTimeString(from date: Date) -> String {
        let secs = Int(Date().timeIntervalSince(date))
        if secs < 60 { return L10n.pick("刚刚", "Just now") }
        let mins = secs / 60
        if mins < 60 { return L10n.pick("\(mins) 分钟前", "\(mins)m ago") }
        let hours = mins / 60
        if hours < 24 { return L10n.pick("\(hours) 小时前", "\(hours)h ago") }
        let days = hours / 24
        return L10n.pick("\(days) 天前", "\(days)d ago")
    }
}

/// Highlights recognized `@mention` tokens in both the live composer and user message bubbles.
enum MentionHighlighter {
    static let regex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_.+@-])(?:@所有人|@全体|@全部|@(?:All|GPT|ChatGPT|Claude\s+Code|DeepSeek\s+Harness|Claude|Codex|DSH|Antigravity|Agy|WorkBuddy|DeepSeek|Opus|Sonnet|Haiku|GPT-5(?:\.4)?)\b)"#,
        options: [.caseInsensitive]
    )

    static func matches(in text: String, names: [String] = []) -> [NSRange] {
        guard text.contains("@"), let regex else { return [] }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        var matches = regex.matches(in: text, range: range).map(\.range)
        for name in names where !name.isEmpty && text.contains("@" + name) {
            let pattern = #"(?<![A-Za-z0-9_.+@-])@"# + NSRegularExpression.escapedPattern(for: name) + #"(?=$|[\s，。,:：!?！？])"#
            if let alias = try? NSRegularExpression(pattern: pattern) {
                for match in alias.matches(in: text, range: range) where !matches.contains(match.range) {
                    matches.append(match.range)
                }
            }
        }
        return matches
    }

    static func attributedString(for text: String) -> AttributedString {
        var result = AttributedString(text)
        let ranges = matches(in: text)
        guard !ranges.isEmpty else { return result }
        for nsRange in ranges {
            guard let swiftRange = Range(nsRange, in: text),
                  let lower = AttributedString.Index(swiftRange.lowerBound, within: result),
                  let upper = AttributedString.Index(swiftRange.upperBound, within: result) else { continue }
            result[lower..<upper].foregroundColor = Color.accentColor
            result[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
        }
        return result
    }
}

/// Lightweight, IME-safe native `NSTextView` composer that highlights `@mentions` in real time,
/// sends on `Enter`, inserts newline on `Shift+Enter`, and auto-sizes cleanly from 1 to 6 lines.
final class AttachmentTextView: NSTextView {
    var onPaste: ((NSPasteboard) -> Bool)?

    override func paste(_ sender: Any?) {
        if onPaste?(.general) != true { super.paste(sender) }
    }

    private func isPaste(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard event.type == .keyDown, flags == .control || flags == .command else { return false }
        let key = event.charactersIgnoringModifiers?.lowercased()
        return key == "v" || (flags == .control && key == "\u{16}")
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, isPaste(event) {
            paste(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if isPaste(event) { paste(nil) } else { super.keyDown(with: event) }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)),
           NSPasteboard.general.availableType(from: [.fileURL] + AppStore.pasteImageTypes) != nil { return true }
        return super.validateUserInterfaceItem(item)
    }
}

private struct MentionComposerTextView: View {
    @Binding var text: String
    let placeholder: String
    let scale: CGFloat
    let onPaste: (NSPasteboard) -> Bool
    let onSubmit: () -> Void
    @State private var measuredHeight: CGFloat = 24

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.system(size: NSFont.systemFontSize * scale))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 2)
                    .padding(.leading, 2)
                    .allowsHitTesting(false)
            }
            MentionComposerRepresentable(
                text: $text,
                measuredHeight: $measuredHeight,
                scale: scale, onPaste: onPaste, onSubmit: onSubmit
            )
            .frame(height: min(max(measuredHeight, 24 * scale), 124 * scale))
        }
    }
}

private struct MentionComposerRepresentable: NSViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    let scale: CGFloat
    let onPaste: (NSPasteboard) -> Bool
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true

        let textView = AttachmentTextView()
        textView.onPaste = { [weak coordinator = context.coordinator] board in coordinator?.parent.onPaste(board) ?? false }
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = NSFont.systemFont(ofSize: NSFont.systemFontSize * scale)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.applyHighlighting(to: textView)
        context.coordinator.updateHeight(for: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let resized = context.coordinator.parent.scale != scale
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        if resized {
            context.coordinator.applyHighlighting(to: textView)
            context.coordinator.updateHeight(for: textView)
        }
        if !textView.hasMarkedText(), textView.string != text {
            textView.string = text
            context.coordinator.applyHighlighting(to: textView)
            textView.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
            context.coordinator.updateHeight(for: textView)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MentionComposerRepresentable
        weak var textView: NSTextView?

        init(parent: MentionComposerRepresentable) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            guard !textView.hasMarkedText() else { return }
            if parent.text != textView.string {
                parent.text = textView.string
            }
            if textView.string.contains("@") || hadMention { applyHighlighting(to: textView) }
            updateHeight(for: textView)
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
                if flags.contains(.shift) || flags.contains(.option) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                if textView.hasMarkedText() {
                    return false
                }
                parent.onSubmit()
                return true
            }
            return false
        }

        private var hadMention = false

        func applyHighlighting(to textView: NSTextView) {
            guard !textView.hasMarkedText(), let storage = textView.textStorage else { return }
            let raw = textView.string
            hadMention = raw.contains("@")
            let fullRange = NSRange(location: 0, length: (raw as NSString).length)
            let baseFont = NSFont.systemFont(ofSize: NSFont.systemFontSize * parent.scale)
            let mentionFont = NSFont.systemFont(ofSize: NSFont.systemFontSize * parent.scale, weight: .semibold)
            let mentionBg = NSColor.controlAccentColor.withAlphaComponent(0.11)

            storage.beginEditing()
            storage.setAttributes([
                .font: baseFont,
                .foregroundColor: NSColor.labelColor
            ], range: fullRange)
            for range in MentionHighlighter.matches(in: raw) {
                storage.addAttributes([
                    .font: mentionFont,
                    .foregroundColor: NSColor.controlAccentColor,
                    .backgroundColor: mentionBg
                ], range: range)
            }
            storage.endEditing()
            textView.typingAttributes = [
                .font: baseFont,
                .foregroundColor: NSColor.labelColor
            ]
        }

        func updateHeight(for textView: NSTextView) {
            guard let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height + 6
            let target = min(max(ceil(used), 24 * parent.scale), 124 * parent.scale)
            if abs(parent.measuredHeight - target) > 0.5 {
                DispatchQueue.main.async {
                    self.parent.measuredHeight = target
                }
            }
            textView.enclosingScrollView?.hasVerticalScroller = used > 124 * parent.scale
        }
    }
}


private struct DiscussionActions: View {
    let run: RelayRunRecord
    let conclusion: String
    let reveal: (String) -> Void
    @State private var draft = ""
    @State private var editing = false
    @State private var saveError: String?

    var body: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(run.participants) { member in
                    ForEach(member.turns ?? [], id: \.round) { turn in
                        if turn.round < run.currentRound {
                            Button {
                                if let id = turn.messageID { reveal(id) }
                            } label: {
                                Text("\(member.displayName)  \(turn.round)  \(turn.failure ?? String(turn.excerpt.prefix(24)))")
                                    .monospacedDigit()
                            }
                            .disabled(turn.messageID == nil)
                        }
                    }
                }
            } label: {
                Label(L10n.pick("发言依据", "Sources"), systemImage: "text.quote")
            }
            .fixedSize()
            RitaIconButton("square.and.pencil", help: L10n.pick("编辑并导出结论", "Edit and export summary")) {
                draft = conclusion
                saveError = nil
                editing = true
            }
            .sheet(isPresented: $editing) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.pick("主持人建议", "Moderator proposal")).font(.headline)
                    TextEditor(text: $draft).font(.body)
                    if let saveError { Text(saveError).foregroundStyle(RitaPalette.statusError) }
                    HStack {
                        Button(L10n.pick("关闭", "Close")) { editing = false }.keyboardShortcut(.cancelAction)
                        Spacer()
                        Button(L10n.pick("复制", "Copy")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(draft, forType: .string)
                        }
                        Button(L10n.pick("保存 Markdown", "Save Markdown")) {
                            let panel = NSSavePanel()
                            panel.nameFieldStringValue = "Rita.md"
                            guard panel.runModal() == .OK, let url = panel.url else { return }
                            do {
                                try draft.write(to: url, atomically: true, encoding: .utf8)
                                editing = false
                            } catch { saveError = error.localizedDescription }
                        }
                    }
                }
                .padding(20)
                .frame(width: 540, height: 380)
            }
        }
    }
}
