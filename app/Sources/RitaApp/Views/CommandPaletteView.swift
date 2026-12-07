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
    @State private var cachedFiles: [(url: URL, relative: String)] = []
    @FocusState private var searchFocused: Bool

    var body: some View {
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

                    TextField("搜索 Agent、会话、文件或命令…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.title3)
                        .focused($searchFocused)
                        .onSubmit {
                            executeSelected()
                        }

                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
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
                let entries = filteredEntries
                if entries.isEmpty {
                    Text("没有匹配项")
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
            loadFiles()
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.upArrow) {
            moveSelection(-1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelection(1)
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
            EngineIconView(engine: bot.engineID, size: 15)
        case .thread(let thread):
            EngineIconView(engine: thread.engineID, size: 14)
        case .action(_, let systemImage, _):
            Image(systemName: systemImage)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 16)
        case .file:
            Image(systemName: "doc.text")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 16)
        }
    }

    // MARK: - Entries & Filtering

    private var filteredEntries: [PaletteEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list: [PaletteEntry] = []

        // 1. Bots
        for bot in store.bots {
            if q.isEmpty || bot.name.lowercased().contains(q) || (bot.engineID?.rawValue.contains(q) ?? false) {
                list.append(PaletteEntry(
                    id: "bot:\(bot.id)",
                    section: "Agents",
                    title: bot.name,
                    subtitle: bot.isOnline ? "在线" : "未安装",
                    kind: .bot(bot)
                ))
            }
        }

        // 2. Project Threads
        let projectThreads = store.threads.filter { !store.isDirectBotThread($0) }
        for thread in projectThreads {
            if q.isEmpty || thread.title.lowercased().contains(q) {
                list.append(PaletteEntry(
                    id: "thread:\(thread.id)",
                    section: "会话",
                    title: thread.title,
                    subtitle: thread.engineID?.displayName,
                    kind: .thread(thread)
                ))
            }
        }

        // 3. Quick Actions
        let actions: [(id: String, title: String, icon: String, shortcut: String?, keywords: String)] = [
            ("new_thread", "新建会话", "square.and.pencil", "⌘N", "new thread chat 新建"),
            ("open_files", "浏览项目文件", "folder", "⌘.", "files code explorer 文件 代码"),
            ("open_diff", "查看 Git Diff", "doc.text.magnifyingglass", nil, "git diff changes 改动 审阅"),
            ("open_browser", "打开内置浏览器预览", "globe", nil, "browser web preview 浏览器 预览"),
            ("open_chrome", "连接本机 Chrome 标签页", "safari", nil, "chrome cdp browser 谷歌"),
            ("add_api", "添加自定义 API Bot", "plus.circle", nil, "api bot openai key 模型"),
            ("refresh_quota", "刷新额度与本机引擎", "arrow.clockwise", nil, "quota probe refresh 额度 刷新")
        ]
        for act in actions {
            if q.isEmpty || act.title.lowercased().contains(q) || act.keywords.contains(q) {
                list.append(PaletteEntry(
                    id: "act:\(act.id)",
                    section: "快捷操作",
                    title: act.title,
                    subtitle: nil,
                    kind: .action(id: act.id, systemImage: act.icon, shortcut: act.shortcut)
                ))
            }
        }

        // 4. Workspace Files (shown when searching)
        if !q.isEmpty {
            let fileMatches = cachedFiles
                .filter { $0.relative.lowercased().contains(q) }
                .prefix(12)
            for item in fileMatches {
                list.append(PaletteEntry(
                    id: "file:\(item.url.path)",
                    section: "项目文件",
                    title: item.url.lastPathComponent,
                    subtitle: item.relative,
                    kind: .file(item.url, relativePath: item.relative)
                ))
            }
        }

        return list
    }

    private func moveSelection(_ delta: Int) {
        let count = filteredEntries.count
        guard count > 0 else { return }
        selectedIndex = (selectedIndex + delta + count) % count
    }

    private func executeSelected() {
        let entries = filteredEntries
        guard selectedIndex >= 0 && selectedIndex < entries.count else { return }
        execute(entries[selectedIndex])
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
            case "refresh_quota":
                Task { await store.probeEngines() }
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

    private func loadFiles() {
        guard let root = store.selectedProject?.rootPath else { return }
        let rootURL = URL(fileURLWithPath: root)
        let prefix = root.hasSuffix("/") ? root : root + "/"
        let ignored: Set<String> = [".git", ".build", "node_modules", ".swiftpm", "DerivedData"]

        var results: [(URL, String)] = []
        if let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                if ignored.contains(url.lastPathComponent) {
                    enumerator.skipDescendants()
                    continue
                }
                if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    let rel = url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : url.lastPathComponent
                    results.append((url, rel))
                    if results.count >= 400 { break }
                }
            }
        }
        cachedFiles = results
    }
}
