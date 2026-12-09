import SwiftUI
import AppKit
import RitaProtocol

/// Codex Desktop-inspired native macOS 26/27 conversation canvas:
/// - Pure adaptive canvas (`textBackgroundColor`) with soft translucent scroll edges.
/// - 800pt centered editorial reading column (zero structural card soup).
/// - Right-aligned soft-tinted user pills + clean full-width assistant flow + hover action bar.
/// - Real-time exhausted quota notice + floating Liquid Glass composer dock.
struct ConversationView: View {
    @Bindable var store: AppStore
    @FocusState private var composerFocused: Bool
    @State private var showModelPopover = false
    @State private var showInvitePopover = false
    @State private var showCustomModelSheet = false
    @State private var customModelDraft = ""

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(nsColor: .textBackgroundColor)
                .ignoresSafeArea()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if let threadID = store.selectedThreadID,
                           let thread = store.threads.first(where: { $0.id == threadID }),
                           !store.isDirectBotThread(thread) {
                            roomParticipantsBar(threadID: threadID)
                        }

                        if store.currentMessages.isEmpty {
                            emptyState
                        } else {
                            ForEach(store.currentMessages) { message in
                                let msgAvatar: String? = message.engineID == nil
                                    ? (store.bots.first(where: { $0.name == message.authorName })?.avatar ?? "sparkles")
                                    : nil
                                MessageRowView(
                                    message: message,
                                    customAvatar: msgAvatar,
                                    isLatest: message.id == store.currentMessages.last?.id,
                                    onQuote: { store.quotedMessage = message },
                                    onQuoteFile: { path in store.attachFile(path: path) },
                                    onHandoff: { target in store.handoffMessage(message, to: target) },
                                    onReviewDiff: { target in store.handoffDiffReview(message: message, to: target) },
                                    onRollback: { store.rollbackTurn(message: message) },
                                    onOpenInspector: { tab in store.openInspector(tab: tab) }
                                )
                                .id(message.id)
                            }
                        }

                        if store.isStreaming {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("\(store.activeTargetDisplayName) 正在响应")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 2)
                        }

                        Color.clear.frame(height: 152)
                    }
                    .frame(maxWidth: RitaTokens.Layout.readingColumnMaxWidth, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.top, 20)
                    .frame(maxWidth: .infinity)
                }
                .ritaSoftScrollEdge()
                .onChange(of: store.currentMessages.count) { _, _ in
                    if let lastID = store.currentMessages.last?.id {
                        withAnimation(.easeOut(duration: 0.18)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            VStack(spacing: 10) {
                if let quota = store.activeEngineQuota, quota.isExhausted {
                    exhaustedQuotaBanner(quota)
                }

                if store.composerText.hasPrefix("@") && !store.composerText.contains(" ") {
                    mentionSuggestionBar
                }

                floatingComposer
            }
            .frame(maxWidth: RitaTokens.Layout.readingColumnMaxWidth)
            .padding(.horizontal, 28)
            .padding(.bottom, 18)
        }
    }

    private func roomParticipantsBar(threadID: String) -> some View {
        let members = store.roomMembers(for: threadID)
        return HStack(spacing: 6) {
            ForEach(members) { engine in
                let handle = shortHandle(for: engine)
                Button {
                    let prefix = store.composerText.isEmpty || store.composerText.hasSuffix(" ") ? "" : " "
                    store.composerText += "\(prefix)@\(handle) "
                    composerFocused = true
                } label: {
                    HStack(spacing: 5) {
                        EngineIconView(engine: engine, size: RitaTokens.Icon.sm)
                        Text(handle)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.055), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("点击在输入框点名 @\(handle)")
            }

            Button {
                showInvitePopover.toggle()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.05), in: Circle())
            }
            .buttonStyle(.plain)
            .help("拉入或管理群聊 Agent")
            .popover(isPresented: $showInvitePopover, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                RitaMenuList(width: 220) {
                    RitaMenuSectionHeader("群聊成员")
                    ForEach(EngineID.allCases) { engine in
                        let inRoom = members.contains(engine)
                        RitaMenuRow(title: engine.displayName, isSelected: inRoom) {
                            showInvitePopover = false
                            Task { await store.toggleRoomMember(engine, in: threadID) }
                        } leading: {
                            EngineIconView(engine: engine, size: RitaTokens.Icon.sm)
                        }
                    }
                }
            }

            Spacer()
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

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: RitaTokens.Space.sm) {
            HStack(spacing: RitaTokens.Space.md) {
                EngineIconView(
                    engine: store.activeAPIBotID == nil ? store.activeEngineID : nil,
                    customAvatar: store.activeBot?.avatar,
                    size: RitaTokens.Icon.lg
                )

                Text(store.activeTargetDisplayName)
                    .font(.title.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            if let bot = store.activeBot, !bot.isOnline {
                Text("本机尚未检测到该 CLI，安装后即可直接对话。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 64)
    }

    private func exhaustedQuotaBanner(_ quota: EngineQuotaInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(RitaPalette.statusError)

            VStack(alignment: .leading, spacing: 1) {
                Text("\(quota.engineID.displayName) 额度已用完")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)

                if let reset = quota.formattedResetCountdown {
                    Text(reset)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button("切换引擎") {
                store.activeAPIBotID = nil
                store.activeEngineID = .claude
            }
            .buttonStyle(.plain)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .ritaGlassCapsule(interactive: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .ritaGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous), interactive: false, elevated: true)
    }

    private var mentionSuggestionBar: some View {
        let query = String(store.composerText.dropFirst()).lowercased()
        let matches = store.bots.filter { bot in
            query.isEmpty || bot.name.lowercased().contains(query) || (bot.engineID?.rawValue.contains(query) ?? false)
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(matches) { bot in
                    Button {
                        if let apiID = bot.apiBotID {
                            store.activeAPIBotID = apiID
                        } else if let eng = bot.engineID {
                            store.activeAPIBotID = nil
                            store.activeEngineID = eng
                        }
                        store.composerText = "@\(bot.name) "
                        composerFocused = true
                    } label: {
                        HStack(spacing: RitaTokens.Space.xs) {
                            EngineIconView(engine: bot.engineID, customAvatar: bot.avatar, size: RitaTokens.Icon.xs)
                            Text(bot.name)
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                    .ritaGlassCapsule(interactive: true)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private var floatingComposer: some View {
        RitaGlassContainer(spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                if let quoted = store.quotedMessage {
                    HStack(spacing: 8) {
                        Rectangle()
                            .fill(RitaPalette.slateIndigo)
                            .frame(width: 2.5, height: 18)
                        Text(quoted.content)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            store.quotedMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 4)
                }

                if !store.pendingAttachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(store.pendingAttachments) { item in
                                RitaAttachmentThumbnail(
                                    attachment: item,
                                    onQuoteToComposer: { store.attachFile(path: $0) },
                                    onRemove: { store.removePendingAttachment(id: item.id) }
                                )
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.top, 2)
                    }
                }

                HStack(alignment: .bottom, spacing: 10) {
                    TextField(L10n.t("composer.placeholder"), text: $store.composerText, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .lineLimit(1...6)
                        .focused($composerFocused)
                        .onSubmit {
                            Task { await store.sendMessage() }
                        }

                    if store.isStreaming {
                        Button {
                            store.stopStreaming()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(RitaPalette.statusError)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)
                        .ritaGlass(in: Circle(), interactive: true)
                        .help(L10n.t("composer.stop"))
                    } else {
                        let isEmptyInput = store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && store.pendingAttachments.isEmpty
                        Button {
                            Task { await store.sendMessage() }
                        } label: {
                            Image(systemName: "arrow.up")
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
                        .disabled(isEmptyInput)
                        .keyboardShortcut(.return, modifiers: .command)
                    }
                }

                HStack(spacing: 8) {
                    // Attach file / image button
                    Button {
                        pickAttachments()
                    } label: {
                        Image(systemName: "paperclip")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.plain)
                    .ritaGlassCapsule(interactive: true)
                    .help(L10n.t("composer.attach"))

                    // Quick @Mention button (replaces legacy single-chat Agent dropdown)
                    Button {
                        let prefix = store.composerText.isEmpty || store.composerText.hasSuffix(" ") ? "" : " "
                        store.composerText += "\(prefix)@"
                        composerFocused = true
                    } label: {
                        Text("@")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.plain)
                    .ritaGlassCapsule(interactive: true)
                    .help(L10n.t("composer.mention_help"))

                    // Unified Liquid Glass Model Picker Popover
                    Button {
                        showModelPopover.toggle()
                    } label: {
                        HStack(spacing: RitaTokens.Space.xs) {
                            Text(store.activeModel ?? store.discoveredDefaultModelForActiveTarget ?? L10n.t("composer.model_default"))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary.opacity(0.8))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .ritaGlassCapsule(interactive: true)
                    .help(L10n.t("composer.model_pref"))
                    .popover(isPresented: $showModelPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                        RitaMenuList(width: 264) {
                            RitaMenuSectionHeader(L10n.t("composer.model_pref"))
                            RitaMenuRow(
                                title: L10n.t("composer.follow_default"),
                                isSelected: store.activeModel == nil,
                                action: {
                                    showModelPopover = false
                                    Task { await store.setActiveModel(nil) }
                                },
                                leading: { EmptyView() },
                                trailing: {
                                    if let defModel = store.discoveredDefaultModelForActiveTarget {
                                        Text(defModel)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            )

                            if !store.discoveredModelsForActiveTarget.isEmpty {
                                RitaMenuDivider()
                                ForEach(store.discoveredModelsForActiveTarget) { model in
                                    let rowTitle = model.displayName ?? model.id
                                    RitaMenuRow(
                                        title: rowTitle,
                                        isSelected: store.activeModel == model.id,
                                        action: {
                                            showModelPopover = false
                                            Task { await store.setActiveModel(model.id) }
                                        },
                                        leading: { EmptyView() },
                                        trailing: {
                                            if let firstEffort = model.reasoningEfforts.last, !firstEffort.isEmpty {
                                                Text(firstEffort)
                                                    .font(.caption2)
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                    )
                                }
                            }

                            RitaMenuDivider()

                            RitaMenuRow(title: L10n.t("composer.custom_model")) {
                                showModelPopover = false
                                customModelDraft = store.activeModel ?? ""
                                showCustomModelSheet = true
                            } leading: {
                                RitaSymbolIcon("slider.horizontal.3", slotSize: RitaTokens.Icon.sm)
                            }
                        }
                    }

                    // Compact Git Ground-Truth Context Toggle (Synced with Web)
                    Button {
                        store.includeGitContext.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 10, weight: .semibold))
                            Text(L10n.pick("Git 状态", "Git Context"))
                                .font(.caption.weight(store.includeGitContext ? .semibold : .regular))
                        }
                        .foregroundStyle(store.includeGitContext ? .primary : .secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .ritaGlassCapsule(interactive: true)
                    .help(L10n.pick("发送时附带当前工作区 Git 状态与 Diff 统计", "Attach current workspace Git status & diff summary"))

                    Spacer()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .ritaGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), interactive: false, elevated: true)
            .sheet(isPresented: $showCustomModelSheet) {
                VStack(alignment: .leading, spacing: 14) {
                    Text(L10n.t("composer.custom_model_title"))
                        .font(.headline)

                    TextField(L10n.pick("模型 ID（留空则跟随 CLI 默认）", "Model ID (leave blank for CLI default)"), text: $customModelDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            Task {
                                await store.setActiveModel(customModelDraft)
                                showCustomModelSheet = false
                            }
                        }

                    HStack {
                        Spacer()
                        Button(L10n.t("sidebar.cancel")) {
                            showCustomModelSheet = false
                        }
                        .keyboardShortcut(.cancelAction)

                        Button(L10n.t("sidebar.save")) {
                            Task {
                                await store.setActiveModel(customModelDraft)
                                showCustomModelSheet = false
                            }
                        }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(18)
                .frame(width: 340)
            }
        }
    }

    private func pickAttachments() {
        let panel = NSOpenPanel()
        panel.title = "选择图片或文件"
        panel.prompt = "添加附件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            for url in panel.urls {
                store.attachFile(path: url.path)
            }
        }
    }
}

private struct MessageRowView: View {
    let message: PrototypeMessage
    let customAvatar: String?
    let isLatest: Bool
    let onQuote: () -> Void
    let onQuoteFile: (String) -> Void
    let onHandoff: (EngineID) -> Void
    let onReviewDiff: (EngineID) -> Void
    let onRollback: () -> Void
    let onOpenInspector: (InspectorTab) -> Void

    @State private var isHovered = false
    @State private var copied = false
    @State private var showHandoffPopover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if message.role == .user {
                userBubbleRow
            } else {
                assistantEditorialRow
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("复制内容") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.content, forType: .string)
            }
            Button("引用回复", action: onQuote)
            Menu("转交给其他 Bot") {
                ForEach(EngineID.allCases) { engine in
                    Button(engine.displayName) {
                        onHandoff(engine)
                    }
                }
            }
            Divider()
            Button("在右侧查看 Diff") {
                onOpenInspector(.diff)
            }
            Button("在右侧打开浏览器") {
                onOpenInspector(.browser)
            }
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

    private var userBubbleRow: some View {
        HStack {
            Spacer(minLength: 120)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.attachments.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(message.attachments) { item in
                            RitaAttachmentThumbnail(
                                attachment: item,
                                onQuoteToComposer: onQuoteFile
                            )
                        }
                    }
                }

                if let replyPreview = message.replyPreview, !replyPreview.isEmpty {
                    Text(replyPreview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 4)
                }

                if !message.content.isEmpty {
                    Text(message.content)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(
                            Color.primary.opacity(0.055),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                        )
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

                if let latency = message.latencyText {
                    Text("已执行 \(latency)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary.opacity(0.85))
                }

                Spacer()
            }

            if !message.content.isEmpty {
                RitaMarkdownView(markdown: message.content, onQuoteFile: onQuoteFile)
            }

            if let errorText = message.errorText, !errorText.isEmpty {
                Text(errorText)
                    .font(.callout)
                    .foregroundStyle(RitaPalette.statusError)
                    .textSelection(.enabled)
            }

            if let code = message.codeSnippet, !code.isEmpty {
                RitaMarkdownView(
                    markdown: "```\(message.codeLanguage ?? "")\n\(code)\n```",
                    onQuoteFile: onQuoteFile
                )
            }

            // Antigravity-style inline turn diff pill + one-click checkpoint rollback
            if let diff = message.diffInfo {
                HStack(spacing: 10) {
                    Text("\(diff.filesChanged) 个文件变更")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.primary)

                    if diff.insertions > 0 {
                        Text("+\(diff.insertions)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(RitaPalette.statusReady)
                    }

                    if diff.deletions > 0 {
                        Text("-\(diff.deletions)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(RitaPalette.statusError)
                    }

                    Spacer()

                    if diff.rolledBack {
                        Text(L10n.pick("已撤回", "Undone"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        if diff.checkpointRef != nil {
                            Button {
                                onRollback()
                            } label: {
                                Label(L10n.t("composer.undo"), systemImage: "arrow.uturn.backward")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help(L10n.pick("一键恢复到本轮修改之前", "Restore workspace to before this turn"))
                        }

                        Button {
                            onOpenInspector(.diff)
                        } label: {
                            Label(L10n.t("composer.review_diff"), systemImage: "doc.text.magnifyingglass")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                )
            }

            // Antigravity-style subtle bottom action bar with relative timestamp
            HStack(spacing: 12) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.content, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.2))
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(L10n.t("composer.copy"))

                Button(action: onQuote) {
                    Image(systemName: "quote.opening")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(L10n.t("composer.reply"))

                Button {
                    showHandoffPopover.toggle()
                } label: {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption)
                        .foregroundStyle(showHandoffPopover ? .primary : .secondary)
                }
                .buttonStyle(.borderless)
                .help(L10n.t("composer.handoff"))
                .popover(isPresented: $showHandoffPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                    RitaMenuList(width: 220) {
                        RitaMenuSectionHeader(message.diffInfo != nil ? L10n.pick("请其他 Agent 审阅改动", "Ask another Agent to review") : L10n.pick("转交给", "Handoff to"))
                        ForEach(EngineID.allCases) { engine in
                            RitaMenuRow(title: engine.displayName) {
                                showHandoffPopover = false
                                if message.diffInfo != nil {
                                    onReviewDiff(engine)
                                } else {
                                    onHandoff(engine)
                                }
                            } leading: {
                                EngineIconView(engine: engine, size: RitaTokens.Icon.sm)
                            }
                        }
                    }
                }

                Text(relativeTimeString(from: message.timestamp))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary.opacity(0.75))
            }
            .padding(.top, 2)
            .opacity((isHovered || showHandoffPopover || isLatest) ? 1 : 0)
            .allowsHitTesting(isHovered || showHandoffPopover || isLatest)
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
