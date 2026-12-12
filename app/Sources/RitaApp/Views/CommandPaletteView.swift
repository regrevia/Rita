import SwiftUI
import AppKit
import RitaProtocol

private enum PaletteItemKind {
    case bot(RitaBotProfile)
    case thread(ThreadRecord)
    case action(id: String, systemImage: String, shortcut: String?)
    case file(URL, relativePath: String)
}

private struct PaletteEntry: Identifiable {
    let id: String
    let section: String
    let title: String
    let subtitle: String?
    let kind: PaletteItemKind
}

/// Native macOS 26/27 `⌘K` Command & Global Search Palette (inspired by T3 Code & Spotlight).
/// Searches Bots, Threads, Quick Actions, and Workspace Files with full keyboard navigation (`↑`/`↓`/`↩`/`Esc`).
struct CommandPaletteView: View {
    @Bindable var store: AppStore

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var cachedFiles: [(url: URL, relative: String, key: String)] = []
    @State private var indexedRoot: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
        let entries = filteredEntries
        let root = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : store.selectedProject?.rootPath
        ZStack {
            // Subtle click-outside dismissal scrim
            Color.black.opacity(0.16)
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

                    TextField(L10n.pick("搜索 Agent、对话、文件或命令…", "Search agents, chats, files or commands…"), text: $query)
                        .textFieldStyle(.plain)
                        .font(.title3)
                        .focused($searchFocused)
                        .onSubmit {
                            if entries.indices.contains(selectedIndex) { execute(entries[selectedIndex]) }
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

                    Text("ESC")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                Divider()
                    .opacity(0.5)

                // Results list
                if entries.isEmpty {
                    Text(root != nil && root != indexedRoot
                         ? L10n.pick("正在搜索文件…", "Searching files…")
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
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 12)
                                            .padding(.top, idx == 0 ? 8 : 12)
                                            .padding(.bottom, 4)
                                    }

                                    paletteRow(entry, isSelected: idx == selectedIndex)
                                        .id(entry.id)
                                        .onTapGesture {
                                            selectedIndex = idx
                                            execute(entry)
                                        }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.bottom, 10)
                        }
                        .frame(maxHeight: 360)
                        .onChange(of: selectedIndex) { _, newIdx in
                            if newIdx >= 0 && newIdx < entries.count {
                                proxy.scrollTo(entries[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }
            .frame(width: 580)
            .ritaGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: false, elevated: true)
            .padding(.top, 76)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .onAppear {
            searchFocused = true
            selectedIndex = 0
        }
        .task(id: root) {
            guard let root, root != indexedRoot else { return }
            let worker = Task.detached(priority: .utility) {
                let prefix = root.hasSuffix("/") ? root : root + "/"
                return InspectorWorkspaceIO.listFiles(root: root, maximum: 400).map { url in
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
            selectedIndex = 0
        }
        .onKeyPress(.upArrow) {
            moveSelection(-1, count: entries.count)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelection(1, count: entries.count)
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

            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let subtitle = entry.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer()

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
        .padding(.vertical, 8)
        .background(
            isSelected ? Color.accentColor.opacity(0.16) : Color.clear,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func rowIcon(for kind: PaletteItemKind) -> some View {
        switch kind {
        case .bot(let bot):
            EngineIconView(engine: bot.engineID, customAvatar: bot.avatar, size: RitaTokens.Icon.md)
        case .thread(let thread):
            EngineIconView(engine: thread.engineID, size: RitaTokens.Icon.md)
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
        let chats = L10n.pick("对话", "Chats")
        let commands = L10n.pick("命令", "Commands")
        let files = L10n.pick("文件", "Files")

        // 1. Bots
        for bot in store.bots {
            if q.isEmpty || bot.name.lowercased().contains(q) || (bot.engineID?.rawValue.contains(q) ?? false) {
                list.append(PaletteEntry(
                    id: "bot:\(bot.id)",
                    section: "Agents",
                    title: bot.name,
                    subtitle: bot.isOnline ? nil : unavailable,
                    kind: .bot(bot)
                ))
            }
        }

        // 2. Project Threads
        for thread in store.threads where !store.isDirectBotThread(thread) {
            if q.isEmpty || thread.title.lowercased().contains(q) {
                list.append(PaletteEntry(
                    id: "thread:\(thread.id)",
                    section: chats,
                    title: thread.title,
                    subtitle: thread.engineID?.displayName,
                    kind: .thread(thread)
                ))
            }
        }

        // 3. Quick Actions
        let actions: [(id: String, title: String, icon: String, shortcut: String?, keywords: String)] = [
            ("new_thread", L10n.t("sidebar.new_chat"), "square.and.pencil", "⌘N", "new thread chat 新建对话"),
            ("open_files", L10n.t("sidebar.browse_files"), "folder", "⌘.", "files code explorer 浏览项目文件 代码"),
            ("open_diff", L10n.t("sidebar.view_git_diff"), "doc.text.magnifyingglass", nil, "查看 git diff changes 改动 审阅"),
            ("open_browser", L10n.pick("预览网页", "Preview Webpage"), "globe", nil, "browser web preview 打开内置浏览器预览"),
            ("open_chrome", L10n.pick("连接 Chrome 标签页", "Connect Chrome Tabs"), "safari", nil, "连接本机 chrome 标签页 cdp browser 谷歌"),
            ("add_api", L10n.t("sidebar.add_custom_agent"), "plus.circle", nil, "api bot agent openai key 模型 添加自定义 agent")
        ]
        for act in actions {
            if q.isEmpty || act.title.lowercased().contains(q) || act.keywords.contains(q) {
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
                    subtitle: item.relative == item.url.lastPathComponent ? nil : item.relative,
                    kind: .file(item.url, relativePath: item.relative)
                ))
            }
        }

        return list
    }

    private func moveSelection(_ delta: Int, count: Int) {
        guard count > 0 else { return }
        selectedIndex = (selectedIndex + delta + count) % count
    }

    private func execute(_ entry: PaletteEntry) {
        close()
        switch entry.kind {
        case .bot(let bot):
            store.sidebarSelection = .bot(bot.id)
        case .thread(let thread):
            store.sidebarSelection = .thread(thread.id)
        case .action(let id, _, _):
            switch id {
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
        case .file(_, let relativePath):
            store.appendToComposer("请查看 `\(relativePath)`：")
            store.openInspector(tab: .files)
        }
    }

    private func close() {
        store.showCommandPalette = false
    }
}
