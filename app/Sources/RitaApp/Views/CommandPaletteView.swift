import SwiftUI
import AppKit
import RitaProtocol

private enum PaletteItemKind {
    case bot(RitaBotProfile)
    case thread(ThreadRecord)
    case message(threadID: String, id: String)
    case action(id: String, systemImage: String, shortcut: String?)
    case file(URL)
}

private struct PaletteEntry: Identifiable {
    let id: String
    let section: String
    let title: String
    let subtitle: String?
    let kind: PaletteItemKind
    var help: String {
        if case .file(let url) = kind { return url.path }
        return title
    }
}

/// Native macOS 26/27 `⌘K` Command & Global Search Palette (inspired by T3 Code & Spotlight).
/// Searches Bots, Threads, Quick Actions, and Workspace Files with full keyboard navigation (`↑`/`↓`/`↩`/`Esc`).
struct CommandPaletteView: View {
    @Bindable var store: AppStore
    @Environment(\.ritaScale) private var scale
    private var width: CGFloat { min(720, max(520, 600 * scale)) }

    @State private var query: String = ""
    @State private var hoveredID: String?
    @State private var selectedID: String?
    @State private var history: [(threadID: String, id: String, snippet: String)] = []
    @State private var searched = ""
    @State private var searchFailed = false
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    @State private var cachedFiles: [(url: URL, relative: String, key: String)] = []
    @State private var indexedRoot: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
        let entries = filteredEntries
        let selectedIndex = entries.firstIndex { $0.id == selectedID } ?? 0
        let root = term.isEmpty ? nil : store.selectedProject?.rootPath
        ZStack {
            // Subtle click-outside dismissal scrim
            Color.black.opacity(0.10)
                .ignoresSafeArea()
                .onTapGesture {
                    close()
                }

            VStack(spacing: 0) {
                // Search input bar
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.body)
                        .foregroundStyle(.secondary)

                    TextField(L10n.pick("搜索或执行命令", "Search or run a command"), text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15 * scale))
                        .focused($searchFocused)
                        .onSubmit {
                            let current = filteredEntries
                            if let entry = current.first(where: { $0.id == selectedID }) ?? current.first { execute(entry) }
                        }

                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(L10n.pick("清除搜索", "Clear Search"))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                Divider()
                    .opacity(0.5)

                if searchFailed && term == searched {
                    Text(L10n.pick("消息搜索失败", "Message search failed"))
                        .foregroundStyle(RitaPalette.statusError).padding(8)
                }
                // Results list
                if entries.isEmpty {
                    Text((root != nil && root != indexedRoot) || term != searched
                         ? L10n.pick("搜索中…", "Searching…")
                         : L10n.pick("无匹配结果", "No results"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                                    if idx == 0 || entries[idx - 1].section != entry.section {
                                        Text(entry.section)
                                            .font(.system(size: 11 * scale, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 12)
                                            .padding(.top, idx == 0 ? 8 : 12)
                                            .padding(.bottom, 4)
                                    }

                                    paletteRow(entry, isSelected: hoveredID.map { $0 == entry.id } ?? (idx == selectedIndex))
                                        .id(entry.id)
                                        .onHover { hoveredID = $0 ? entry.id : nil }
                                        .onTapGesture { execute(entry) }
                                        .contextMenu { resultMenu(entry) }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.bottom, 10)
                        }
                        .frame(maxHeight: min(410, 354 * scale))
                        .onChange(of: query) { _, _ in
                            if let first = entries.first { proxy.scrollTo(first.id, anchor: .top) }
                        }
                        .onChange(of: selectedIndex) { _, newIdx in
                            if newIdx >= 0 && newIdx < entries.count {
                                proxy.scrollTo(entries[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }
            .frame(width: width)
            .ritaGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous), interactive: false, elevated: true)
            .padding(.top, 76)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .task {
            await Task.yield()
            searchFocused = true
            hoveredID = nil
            selectedID = nil
        }
        .task(id: term) {
            let captured = term
            guard !captured.isEmpty else { searched = ""; history = []; searchFailed = false; return }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let matches = try await store.searchMessages(captured)
                guard !Task.isCancelled else { return }
                history = matches
                searchFailed = false
            } catch {
                guard !Task.isCancelled else { return }
                history = []
                searchFailed = true
            }
            searched = captured
        }
        .task(id: root) {
            guard let root, root != indexedRoot else { return }
            let worker = Task.detached(priority: .utility) {
                let prefix = root.hasSuffix("/") ? root : root + "/"
                return InspectorWorkspaceIO.listFiles(root: root, maximum: 4000).map { url in
                    let path = url.path
                    let relative = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : url.lastPathComponent
                    return (url, relative, relative.lowercased())
                }
            }
            let files = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            cachedFiles = files
            indexedRoot = root
        }
        .onChange(of: query) { _, _ in
            hoveredID = nil
            selectedID = nil
        }
        .onKeyPress(.upArrow) {
            if !entries.isEmpty { selectedID = entries[(selectedIndex + entries.count - 1) % entries.count].id }
            return .handled
        }
        .onKeyPress(.downArrow) {
            if !entries.isEmpty { selectedID = entries[(selectedIndex + 1) % entries.count].id }
            return .handled
        }
        .onKeyPress(.escape) {
            close()
            return .handled
        }
    }

    // MARK: - Row View

    private func paletteRow(_ entry: PaletteEntry, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            rowIcon(for: entry.kind)

            Text(entry.title)
                .font(.system(size: 13 * scale))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            Spacer(minLength: 4)

            if let subtitle = entry.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11 * scale))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: width * 0.33, alignment: .trailing)
            }

            if case .action(_, _, let shortcut) = entry.kind, let shortcut {
                Text(shortcut)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if case .bot(let bot) = entry.kind, bot.isOnline {
                Circle()
                    .fill(RitaPalette.statusReady)
                    .accessibilityLabel(L10n.pick("就绪", "Ready"))
                    .frame(width: 6, height: 6)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 32 * scale)
        .background(
            isSelected ? Color.primary.opacity(0.075) : Color.clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .contentShape(Rectangle())
        .help(entry.help)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { execute(entry) }
    }

    @ViewBuilder
    private func resultMenu(_ entry: PaletteEntry) -> some View {
        switch entry.kind {
        case .file(let url):
            Button(L10n.pick("预览", "Preview")) { execute(entry) }
            Button(L10n.t("inspector.quote_to_chat")) { close(); store.attachFile(path: url.path) }
                .disabled(store.selectedThreadID == nil)
            Divider()
            Button(L10n.t("sidebar.reveal_finder")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button(L10n.t("sidebar.copy_path")) { RitaFileActionHelper.copyPath(url.path) }
        case .thread(let thread):
            Button(L10n.pick("打开对话", "Open chat")) { execute(entry) }
            Button(store.pinnedThreadIDs.contains(thread.id) ? L10n.pick("取消置顶", "Unpin") : L10n.pick("置顶", "Pin")) {
                Task { await store.togglePinThread(id: thread.id) }
            }
            Button(L10n.pick("复制标题", "Copy title")) { copy(entry.title) }
        case .message:
            Button(L10n.pick("定位消息", "Go to message")) { execute(entry) }
            Button(L10n.pick("复制片段", "Copy excerpt")) { copy(entry.title) }
        case .bot(let bot):
            Button(L10n.pick("打开对话", "Open chat")) { execute(entry) }
            Button(L10n.pick("新建对话", "New chat")) {
                close()
                Task { await store.createDirectThread(for: bot) }
            }
        case .action:
            Button(entry.title) { execute(entry) }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @ViewBuilder
    private func rowIcon(for kind: PaletteItemKind) -> some View {
        switch kind {
        case .bot(let bot):
            EngineIconView(engine: bot.engineID, customAvatar: bot.avatar, size: RitaTokens.Icon.md)
        case .thread(let thread):
            if store.isDirectBotThread(thread) {
                EngineIconView(engine: thread.engineID, size: RitaTokens.Icon.md)
            } else {
                RitaSymbolIcon("bubble.left.and.bubble.right", slotSize: RitaTokens.Icon.md)
            }
        case .message:
            RitaSymbolIcon("text.bubble", slotSize: RitaTokens.Icon.md)
        case .action(_, let systemImage, _):
            RitaSymbolIcon(systemImage, slotSize: RitaTokens.Icon.md)
        case .file:
            RitaSymbolIcon("doc.text", slotSize: RitaTokens.Icon.md)
        }
    }

    // MARK: - Entries & Filtering

    private var filteredEntries: [PaletteEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list: [PaletteEntry] = []

        let unavailable = L10n.pick("未就绪", "Unavailable")
        let chats = q.isEmpty ? L10n.pick("最近对话", "Recent chats") : L10n.pick("对话", "Chats")
        let commands = L10n.pick("命令", "Commands")
        let files = L10n.pick("文件", "Files")

        let projects = Dictionary(store.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        for thread in store.threads.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            let scope = store.isDirectBotThread(thread) ? thread.engineID?.displayName : projects[thread.projectID]
            guard q.isEmpty || thread.title.localizedCaseInsensitiveContains(term) || scope?.localizedCaseInsensitiveContains(term) == true else { continue }
            list.append(PaletteEntry(id: "thread:\(thread.id)", section: chats, title: thread.title,
                                     subtitle: scope, kind: .thread(thread)))
            if list.count >= (q.isEmpty ? 6 : 20) { break }
        }

        for bot in store.bots where !q.isEmpty {
            if bot.name.lowercased().contains(q) || (bot.engineID?.rawValue.contains(q) ?? false) {
                list.append(PaletteEntry(
                    id: "bot:\(bot.id)",
                    section: "Agents",
                    title: bot.name,
                    subtitle: bot.isOnline ? nil : unavailable,
                    kind: .bot(bot)
                ))
            }
        }

        // Quick actions
        var actions: [(id: String, title: String, icon: String, shortcut: String?, keywords: String)] = [
            ("new_thread", L10n.t("sidebar.new_chat"), "square.and.pencil", "⌘N", "new thread chat 新建对话"),
            ("open_files", L10n.t("sidebar.browse_files"), "folder", "⌘.", "files code explorer 浏览项目文件 代码"),
            ("open_diff", L10n.t("sidebar.view_git_diff"), "doc.text.magnifyingglass", nil, "查看 git diff changes 改动 审阅"),
            ("open_browser", L10n.pick("预览网页", "Preview Webpage"), "globe", nil, "browser web preview 打开内置浏览器预览"),
            ("open_chrome", L10n.pick("连接 Chrome 标签页", "Connect Chrome Tabs"), "safari", nil, "连接本机 chrome 标签页 cdp browser 谷歌"),
            ("add_api", L10n.t("sidebar.add_custom_agent"), "plus.circle", nil, "api bot agent openai key 模型 添加自定义 agent")
        ]
        if store.canMergeRelay {
            actions.append(("merge", L10n.pick("预检并合回主分支", "Preflight and merge"), "arrow.triangle.merge", nil, "git merge 合并 分支"))
        }
        for act in actions {
            if (q.isEmpty && ["new_thread", "open_files"].contains(act.id)) || (!q.isEmpty && (act.title.lowercased().contains(q) || act.keywords.contains(q))) {
                list.append(PaletteEntry(
                    id: "act:\(act.id)",
                    section: commands,
                    title: act.title,
                    subtitle: nil,
                    kind: .action(id: act.id, systemImage: act.icon, shortcut: act.shortcut)
                ))
            }
        }

        // 4. Workspace Files (shown when searching)
        if !q.isEmpty, indexedRoot == store.selectedProject?.rootPath {
            let fileMatches = cachedFiles.lazy
                .filter { $0.key.contains(q) }
                .prefix(12)
            for item in fileMatches {
                list.append(PaletteEntry(
                    id: "file:\(item.url.path)",
                    section: files,
                    title: item.url.lastPathComponent,
                    subtitle: item.relative == item.url.lastPathComponent ? nil : item.url.deletingLastPathComponent().lastPathComponent,
                    kind: .file(item.url)
                ))
            }
        }

        if !q.isEmpty, searched == term {
            for match in history {
                guard let thread = store.threads.first(where: { $0.id == match.threadID }) else { continue }
                list.append(PaletteEntry(id: "message:\(match.id)", section: L10n.pick("消息", "Messages"),
                                         title: match.snippet.replacingOccurrences(of: "\n", with: " "),
                                         subtitle: thread.title, kind: .message(threadID: thread.id, id: match.id)))
            }
        }
        return list
    }

    private func execute(_ entry: PaletteEntry) {
        close()
        switch entry.kind {
        case .bot(let bot):
            store.sidebarSelection = .bot(bot.id)
        case .thread(let thread):
            store.sidebarSelection = .thread(thread.id)
            if store.selectedThreadID != thread.id {
                Task { await store.handleSidebarSelectionChange(.thread(thread.id)) }
            }
        case .message(let threadID, let id):
            Task { await store.revealMessage(id, in: threadID) }
        case .action(let id, _, _):
            switch id {
            case "merge":
                let relayID = store.currentThreadRelay?.id
                Task {
                    guard relayID == store.currentThreadRelay?.id else { return }
                    await store.mergeCurrentRelayWorktree()
                }
            case "new_thread":
                Task { await store.createNewThread() }
            case "open_files":
                store.openInspector(tab: .files)
            case "open_diff":
                store.openInspector(tab: .diff)
            case "open_browser":
                store.browserMode = .embedded
                store.openInspector(tab: .browser)
            case "open_chrome":
                store.browserMode = .sharedChrome
                store.openInspector(tab: .browser)
            case "add_api":
                store.showAPIBotSheet = true
            default:
                break
            }
        case .file(let url):
            store.previewFile(url)
        }
    }

    private func close() {
        store.showCommandPalette = false
    }
}
