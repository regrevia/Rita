import SwiftUI
import AppKit
import RitaProtocol

/// Full-height translucent macOS sidebar modeled after ChatGPT / Codex Desktop:
/// - Quick top actions (`新建会话` + `添加工作区`)
/// - Unified `Agents` list (local CLIs + custom API Agents with avatars)
/// - Automatic `置顶` section when threads are pinned
/// - Multi-workspace collapsible folder groups (`工作区`) with per-workspace compose button & `展开显示`
/// - Bottom Liquid Glass Quota Pill with auto-rotating carousel across all quota-bearing engines
struct SidebarView: View {
    @Bindable var store: AppStore
    @State private var renamingBot: RitaBotProfile?
    @State private var renamingThread: ThreadRecord?
    @State private var pendingDeleteProject: ProjectRecord?
    @State private var pendingDeleteThread: ThreadRecord?
    @State private var renameDraft: String = ""
    @State private var hoveredProjectID: String?
    @State private var hoveredBotID: String?
    @State private var isPinnedCollapsed: Bool = false
    @State private var showAllPluginTopItems: Bool = false
    @State private var isNewChatHovered: Bool = false

    // Quota carousel state
    @State private var quotaCarouselIndex: Int = 0
    @State private var isFooterHovered: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let maxVisibleThreadsPerWorkspace = 5

    var body: some View {
        List(selection: $store.sidebarSelection) {
            // MARK: - Top Navigation (Core + Plugin-Extensible `sidebar.top` Slot)
            Section {
                Button {
                    Task { await store.createNewThread() }
                } label: {
                    HStack(spacing: RitaTokens.Space.sm) {
                        RitaSymbolIcon("square.and.pencil", slotSize: RitaTokens.Icon.sm, color: isNewChatHovered ? .primary : .secondary)
                        Text(L10n.t("sidebar.new_chat"))
                            .font(.body)
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RitaTactileIconButtonStyle(isHovered: isNewChatHovered))
                .onHover { isNewChatHovered = $0 }

                HStack(spacing: RitaTokens.Space.sm) {
                    RitaSymbolIcon("clock.arrow.circlepath", slotSize: RitaTokens.Icon.sm)
                    Text(L10n.t("sidebar.automation"))
                        .font(.body)
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .tag(SidebarSelection.automation)

                HStack(spacing: RitaTokens.Space.sm) {
                    RitaSymbolIcon("puzzlepiece.extension", slotSize: RitaTokens.Icon.sm)
                    Text(L10n.t("sidebar.plugins"))
                        .font(.body)
                        .foregroundStyle(.primary)
                    Spacer()
                    if !store.pluginConflicts.isEmpty {
                        Circle()
                            .fill(RitaPalette.statusWarning)
                            .frame(width: 6, height: 6)
                    }
                }
                .tag(SidebarSelection.marketplace)

                // Plugin-registered `sidebar.top` items (like DSH's plugin nav entries)
                let pluginItems = store.pluginSidebarItems
                let visiblePluginItems = showAllPluginTopItems ? pluginItems : Array(pluginItems.prefix(3))
                ForEach(visiblePluginItems) { item in
                    HStack(spacing: RitaTokens.Space.sm) {
                        RitaSymbolIcon(item.systemImage, slotSize: RitaTokens.Icon.sm)
                        Text(item.title)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .tag(SidebarSelection.pluginView(pluginID: item.pluginID, itemID: item.panelID, title: item.title))
                }

                if pluginItems.count > 3 {
                    Button {
                        showAllPluginTopItems.toggle()
                    } label: {
                        HStack(spacing: RitaTokens.Space.sm) {
                            RitaSymbolIcon(showAllPluginTopItems ? "chevron.up" : "square.grid.2x2", slotSize: RitaTokens.Icon.sm)
                            Text(showAllPluginTopItems ? L10n.t("sidebar.collapse") : L10n.t("sidebar.more"))
                                .font(.body)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            // MARK: - Agents (Collapsible Multi-Chat Standalone Sessions)
            Section {
                ForEach(store.bots) { bot in
                    agentHeaderRow(bot)

                    if store.expandedAgentIDs.contains(bot.id) {
                        let allDirect = store.directThreads(for: bot)
                        let isListExpanded = store.expandedAgentThreadListIDs.contains(bot.id)
                        let visibleDirect = isListExpanded
                            ? allDirect
                            : Array(allDirect.prefix(maxVisibleThreadsPerWorkspace))

                        if visibleDirect.isEmpty {
                            Button {
                                Task { await store.createDirectThread(for: bot) }
                            } label: {
                                Text(L10n.t("sidebar.no_threads"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 22)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else {
                            ForEach(visibleDirect) { thread in
                                directThreadRow(thread, bot: bot)
                            }

                            if allDirect.count > maxVisibleThreadsPerWorkspace {
                                Button {
                                    store.toggleAgentThreadsListExpanded(id: bot.id)
                                } label: {
                                    Text(isListExpanded ? L10n.t("sidebar.collapse") : L10n.t("sidebar.expand"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(.leading, 22)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            } header: {
                HStack(spacing: 4) {
                    Text("Agents")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    RitaIconButton("plus", help: L10n.t("sidebar.add_custom_agent")) {
                        store.showAPIBotSheet = true
                    }
                    .padding(.trailing, 4)
                }
            }

            // MARK: - Pinned Threads (shown when any thread is pinned)
            if !store.pinnedThreads.isEmpty {
                Section {
                    if !isPinnedCollapsed {
                        ForEach(store.pinnedThreads) { thread in
                            threadRow(thread, indented: false)
                        }
                    }
                } header: {
                    Button {
                        isPinnedCollapsed.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text(L10n.t("sidebar.pinned"))
                                .font(.caption.weight(.medium))
                            Image(systemName: isPinnedCollapsed ? "chevron.right" : "chevron.down")
                                .font(.caption2)
                            Spacer()
                        }
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            // MARK: - Workspaces (ChatGPT / Codex Desktop Folder Groups)
            Section {
                ForEach(store.projects) { project in
                    workspaceFolderHeader(project)

                    if !store.collapsedProjectIDs.contains(project.id) {
                        let allThreads = projectThreads(for: project.id)
                        let isExpanded = store.expandedProjectThreadIDs.contains(project.id)
                        let visibleThreads = isExpanded
                            ? allThreads
                            : Array(allThreads.prefix(maxVisibleThreadsPerWorkspace))

                        if visibleThreads.isEmpty {
                            Button {
                                Task { await store.createNewThread(in: project.id) }
                            } label: {
                                Text(L10n.t("sidebar.no_threads"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 22)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else {
                            ForEach(visibleThreads) { thread in
                                threadRow(thread, indented: true)
                            }

                            if allThreads.count > maxVisibleThreadsPerWorkspace {
                                Button {
                                    store.toggleProjectThreadsExpanded(id: project.id)
                                } label: {
                                    Text(isExpanded ? L10n.t("sidebar.collapse") : L10n.t("sidebar.expand"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(.leading, 22)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            } header: {
                HStack(spacing: 4) {
                    Text(L10n.t("sidebar.workspaces"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    RitaIconButton("plus", help: L10n.t("sidebar.add_workspace")) {
                        chooseAndAddWorkspace()
                    }
                    .padding(.trailing, 4)
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: store.sidebarSelection) { _, newValue in
            Task { await store.handleSidebarSelectionChange(newValue) }
        }
        .onChange(of: store.activeEngineID) { _, newEngine in
            if let idx = store.carouselQuotas.firstIndex(where: { $0.engineID == newEngine }) {
                quotaCarouselIndex = idx
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarFooter
        }
        .sheet(item: $renamingBot) { bot in
            renameSheet(title: L10n.t("sidebar.rename_agent")) {
                await store.renameBot(id: bot.id, newName: renameDraft)
                renamingBot = nil
            } onCancel: {
                renamingBot = nil
            }
        }
        .sheet(item: $renamingThread) { thread in
            renameSheet(title: L10n.t("sidebar.rename_thread")) {
                await store.renameThread(id: thread.id, newTitle: renameDraft)
                renamingThread = nil
            } onCancel: {
                renamingThread = nil
            }
        }
        .confirmationDialog(
            L10n.fmt("sidebar.confirm_remove_workspace", pendingDeleteProject?.name ?? ""),
            isPresented: Binding(
                get: { pendingDeleteProject != nil },
                set: { if !$0 { pendingDeleteProject = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L10n.t("sidebar.confirm_remove_workspace_action"), role: .destructive) {
                if let proj = pendingDeleteProject {
                    pendingDeleteProject = nil
                    Task { await store.removeWorkspace(id: proj.id) }
                }
            }
            Button(L10n.t("sidebar.cancel"), role: .cancel) {
                pendingDeleteProject = nil
            }
        } message: {
            Text(L10n.t("sidebar.confirm_remove_workspace_msg"))
        }
        .confirmationDialog(
            L10n.fmt("sidebar.confirm_delete_thread", pendingDeleteThread?.title ?? ""),
            isPresented: Binding(
                get: { pendingDeleteThread != nil },
                set: { if !$0 { pendingDeleteThread = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L10n.t("sidebar.delete_thread"), role: .destructive) {
                if let thread = pendingDeleteThread {
                    pendingDeleteThread = nil
                    Task { await store.deleteThread(id: thread.id) }
                }
            }
            Button(L10n.t("sidebar.cancel"), role: .cancel) {
                pendingDeleteThread = nil
            }
        } message: {
            Text(L10n.t("sidebar.confirm_delete_thread_msg"))
        }
        .navigationSplitViewColumnWidth(min: 236, ideal: 262, max: 320)
    }

    // MARK: - Workspace Folder Header Row

    private func workspaceFolderHeader(_ project: ProjectRecord) -> some View {
        let isCollapsed = store.collapsedProjectIDs.contains(project.id)
        let isHovered = hoveredProjectID == project.id

        return HStack(spacing: 6) {
            Button {
                store.toggleProjectCollapsed(id: project.id)
            } label: {
                HStack(spacing: RitaTokens.Space.sm) {
                    RitaSymbolIcon(isCollapsed ? "folder" : "folder.fill", slotSize: RitaTokens.Icon.sm)
                    Text(project.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            RitaIconButton("square.and.pencil", help: L10n.fmt("sidebar.new_thread_in", project.name)) {
                Task { await store.createNewThread(in: project.id) }
            }
            .opacity(isHovered || store.selectedProjectID == project.id ? 1 : 0.45)
        }
        .padding(.top, 4)
        .onHover { hovering in
            hoveredProjectID = hovering ? project.id : (hoveredProjectID == project.id ? nil : hoveredProjectID)
        }
        .contextMenu {
            Button(L10n.t("sidebar.new_thread_here")) {
                Task { await store.createNewThread(in: project.id) }
            }
            Button(L10n.t("sidebar.browse_files")) {
                store.selectedProjectID = project.id
                store.openInspector(tab: .files)
            }
            Button(L10n.t("sidebar.view_git_diff")) {
                store.selectedProjectID = project.id
                store.openInspector(tab: .diff)
            }
            Divider()
            Button(L10n.t("sidebar.reveal_finder")) {
                NSWorkspace.shared.open(URL(fileURLWithPath: project.rootPath))
            }
            Button(L10n.t("sidebar.copy_path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(project.rootPath, forType: .string)
            }
            if store.projects.count > 1 {
                Divider()
                Button(L10n.t("sidebar.remove_workspace"), role: .destructive) {
                    pendingDeleteProject = project
                }
            }
        }
    }

    // MARK: - Thread Row

    private func threadRow(_ thread: ThreadRecord, indented: Bool) -> some View {
        let isPinned = store.pinnedThreadIDs.contains(thread.id)
        let customAvatar: String? = thread.apiBotID.map { store.agentAvatars["api:\($0)"] ?? "sparkles" }

        return HStack(spacing: RitaTokens.Space.sm) {
            EngineIconView(engine: thread.engineID, customAvatar: customAvatar, size: RitaTokens.Icon.sm)
            Text(thread.title)
                .font(.body)
                .lineLimit(1)
            Spacer(minLength: RitaTokens.Space.xxs)
            if store.runningThreadIDs.contains(thread.id) {
                ProgressView()
                    .controlSize(.mini)
            } else if store.unreadThreadIDs.contains(thread.id) {
                Circle()
                    .fill(RitaPalette.statusReady)
                    .frame(width: 6, height: 6)
            } else if isPinned && indented {
                Image(systemName: "pin.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, indented ? 12 : 0)
        .tag(SidebarSelection.thread(thread.id))
        .contextMenu {
            Button(isPinned ? L10n.t("sidebar.unpin") : L10n.t("sidebar.pin")) {
                Task { await store.togglePinThread(id: thread.id) }
            }
            Button(L10n.t("sidebar.rename_thread_ellipsis")) {
                renamingThread = thread
                renameDraft = thread.title
            }
            Button(L10n.t("sidebar.copy_title")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(thread.title, forType: .string)
            }
            Divider()
            Button(L10n.t("sidebar.browse_files")) {
                store.openInspector(tab: .files)
            }
            Button(L10n.t("sidebar.view_git_diff")) {
                store.openInspector(tab: .diff)
            }
            Divider()
            Button(L10n.t("sidebar.clear_messages"), role: .destructive) {
                Task { await store.clearCurrentThread(threadID: thread.id) }
            }
            Button(L10n.t("sidebar.delete_thread"), role: .destructive) {
                pendingDeleteThread = thread
            }
        }
    }

    // MARK: - Agent Header & Standalone Direct Thread Rows

    private func agentHeaderRow(_ bot: RitaBotProfile) -> some View {
        let isExpanded = store.expandedAgentIDs.contains(bot.id)
        let isHovered = hoveredBotID == bot.id
        let count = store.directThreads(for: bot).count

        return HStack(spacing: 6) {
            Button {
                let willExpand = !isExpanded
                store.toggleAgentExpanded(id: bot.id)
                if willExpand {
                    Task { await store.openDirectChat(with: bot) }
                }
            } label: {
                HStack(spacing: RitaTokens.Space.sm) {
                    Circle()
                        .fill(bot.isOnline ? RitaPalette.statusReady : Color.secondary.opacity(0.32))
                        .frame(width: RitaTokens.StatusDot.size, height: RitaTokens.StatusDot.size)

                    EngineIconView(engine: bot.engineID, customAvatar: bot.avatar, size: RitaTokens.Icon.sm)
                        .opacity(bot.isOnline ? 1.0 : 0.45)

                    Text(bot.name)
                        .font(.body)
                        .foregroundStyle(bot.isOnline ? .primary : .secondary)
                        .lineLimit(1)

                    if count > 0 {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            RitaIconButton("square.and.pencil", help: L10n.fmt("sidebar.new_thread_in", bot.name)) {
                Task { await store.createDirectThread(for: bot) }
            }
            .opacity(isHovered || isExpanded ? 1 : 0.0)
        }
        .onHover { hovering in
            hoveredBotID = hovering ? bot.id : (hoveredBotID == bot.id ? nil : hoveredBotID)
        }
        .contextMenu {
            Button(L10n.pick("新建独立对话", "New Standalone Chat")) {
                Task { await store.createDirectThread(for: bot) }
            }
            Button(L10n.pick("新建对话并指定目录…", "New Chat in Folder…")) {
                chooseDirectoryForNewDirectChat(bot)
            }
            Divider()
            Button(L10n.t("sidebar.rename")) {
                renamingBot = bot
                renameDraft = bot.name
            }
            Button(L10n.t("sidebar.reprobe")) {
                Task { await store.probeEngines() }
            }
        }
    }

    private func directThreadRow(_ thread: ThreadRecord, bot: RitaBotProfile) -> some View {
        let isLegacyBotNamed = (thread.title == bot.name || thread.title == thread.engineID?.displayName)
        let displayTitle = isLegacyBotNamed ? L10n.t("composer.new_session") : thread.title

        return HStack(spacing: RitaTokens.Space.xs) {
            Text(displayTitle)
                .font(.subheadline)
                .lineLimit(1)
            Spacer(minLength: RitaTokens.Space.xxs)
            if store.runningThreadIDs.contains(thread.id) {
                ProgressView()
                    .controlSize(.mini)
            } else if store.unreadThreadIDs.contains(thread.id) {
                Circle()
                    .fill(RitaPalette.statusReady)
                    .frame(width: 6, height: 6)
            }
        }
        .padding(.leading, 22)
        .tag(SidebarSelection.thread(thread.id))
        .contextMenu {
            Button(L10n.t("sidebar.rename_thread_ellipsis")) {
                renamingThread = thread
                renameDraft = isLegacyBotNamed ? "" : thread.title
            }
            Button(L10n.pick("绑定工作目录…", "Choose Working Folder…")) {
                chooseWorkingDirectory(for: thread)
            }
            if let dir = thread.worktreePath, !dir.isEmpty, dir != "__direct_bot__" {
                Button(L10n.t("sidebar.reveal_finder")) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: dir))
                }
            }
            Divider()
            Button(L10n.t("sidebar.clear_messages"), role: .destructive) {
                Task { await store.clearCurrentThread(threadID: thread.id) }
            }
            Button(L10n.t("sidebar.delete_thread"), role: .destructive) {
                pendingDeleteThread = thread
            }
        }
    }

    private func chooseDirectoryForNewDirectChat(_ bot: RitaBotProfile) {
        let panel = NSOpenPanel()
        panel.title = L10n.pick("选择此对话的工作目录", "Choose Working Directory")
        panel.prompt = L10n.pick("新建对话", "New Chat")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            Task { await store.createDirectThread(for: bot, workingDirectory: url.path) }
        }
    }

    private func chooseWorkingDirectory(for thread: ThreadRecord) {
        let panel = NSOpenPanel()
        panel.title = L10n.pick("为会话指定工作目录", "Assign Working Directory")
        panel.prompt = L10n.t("sidebar.save")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            Task { await store.assignWorkingDirectory(url, toThreadID: thread.id) }
        }
    }

    // MARK: - Helpers

    private func chooseAndAddWorkspace() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("sidebar.choose_workspace_title")
        panel.prompt = L10n.t("sidebar.choose_workspace_prompt")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            Task { await store.addWorkspace(url: url) }
        }
    }

    private func renameSheet(
        title: String,
        onSave: @escaping () async -> Void,
        onCancel: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)

            TextField(L10n.t("apibot.name"), text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    Task { await onSave() }
                }

            HStack {
                Spacer()
                Button(L10n.t("sidebar.cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)

                Button(L10n.t("sidebar.save")) {
                    Task { await onSave() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 300)
    }

    private func projectThreads(for projectID: String) -> [ThreadRecord] {
        store.threads.filter { $0.projectID == projectID && !store.isDirectBotThread($0) }
    }

    // MARK: - Bottom Quota Carousel Pill

    private var sidebarFooter: some View {
        let quotas = store.carouselQuotas
        let safeIndex = quotas.isEmpty ? 0 : (quotaCarouselIndex % quotas.count)
        let currentQuota: EngineQuotaInfo? = quotas.isEmpty ? nil : quotas[safeIndex]

        return RitaGlassContainer(spacing: 8) {
            VStack(spacing: 0) {
                Button {
                    store.showQuotaPopover.toggle()
                } label: {
                    HStack(spacing: 8) {
                        if let quota = currentQuota {
                            QuotaRingView(
                                engine: quota.engineID,
                                title: quota.engineID.displayName,
                                remainingRatio: quota.remainingRatio,
                                resetCountdown: quota.formattedResetCountdown,
                                compact: true
                            )
                            .id(quota.engineID)
                            .transition(.opacity)
                        } else {
                            Circle()
                                .fill(store.readyEngineCount > 0 ? RitaPalette.statusReady : RitaPalette.statusWarning)
                                .frame(width: 7, height: 7)
                            Text("\(store.readyEngineCount)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.primary)
                            Text("就绪")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }

                        if quotas.count > 1 {
                            VStack(spacing: 3) {
                                ForEach(Array(quotas.enumerated()), id: \.element.engineID) { idx, _ in
                                    Circle()
                                        .fill(idx == safeIndex ? Color.primary.opacity(0.6) : Color.primary.opacity(0.18))
                                        .frame(width: 3.5, height: 3.5)
                                }
                            }
                            .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                }
                .buttonStyle(.plain)
                .ritaGlass(in: Capsule(), interactive: true)
                .onHover { hovering in
                    isFooterHovered = hovering
                }
                .task(id: quotas.map(\.engineID)) {
                    guard quotas.count > 1 else { return }
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(5))
                        guard !Task.isCancelled else { break }
                        if !isFooterHovered && !store.showQuotaPopover && !reduceMotion {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                quotaCarouselIndex = (quotaCarouselIndex + 1) % quotas.count
                            }
                        }
                    }
                }
                .contextMenu {
                    if quotas.count > 1 {
                        Button("切换下一个额度") {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                quotaCarouselIndex = (quotaCarouselIndex + 1) % quotas.count
                            }
                        }
                    }
                    Button("刷新额度") {
                        Task { await store.probeEngines() }
                    }
                    Button("查看全部用量") {
                        store.showQuotaPopover = true
                    }
                }
                .popover(isPresented: $store.showQuotaPopover, arrowEdge: .trailing) {
                    QuotaPopoverView(store: store)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .padding(.top, 6)
        }
    }
}
