import SwiftUI
import AppKit
import WebKit
import Quartz
import UniformTypeIdentifiers
import RitaProtocol

/// DSH-inspired plugin-extensible right Inspector:
/// - Dynamic closable tab bar (`[📁 文件 ×] [🌿 Git ×] [+]`)
/// - Clean "开始" (Start) launcher when opening a new tab or when no panel is active
/// - Plugin-extensible panel registry (`store.registeredInspectorPanels`)
/// - Native AppKit `NSTextView` for crisp, top-left aligned 120Hz code & diff rendering
struct InspectorView: View {
    @Bindable var store: AppStore

    @State private var workspaceFilesGeneration = 0
    @State private var selectedFileGeneration = 0
    @State private var gitStatusGeneration = 0
    @State private var gitDiffGeneration = 0

    @State private var workspaceFiles: [URL] = []
    @State private var filePreviewContent: String = ""

    @State private var loadingGitStatus = false
    @State private var gitStatusFailed = false
    @State private var gitChangedFiles: [GitChangeItem] = []
    @State private var selectedDiffPath: String?
    @State private var diffText: String = ""

    @State private var chromeTabs: [ChromeCDPTab] = []
    @State private var chromeStatusNote: String?
    @State private var urlDraft: String = ""
    @State private var webReloadToken = UUID()
    @State private var browserController = InspectorBrowserController()
    @State private var pluginDescriptorByPanelID: [String: UIElementDescriptor] = [:]
    @State private var pluginErrorByPanelID: [String: String] = [:]
    @AppStorage("rita.builtin.marketplace") private var pluginMarketEnabled: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            tabBar

            Divider()

            if let tab = store.activeInspectorTab {
                if let panelID = tab.panelID,
                   let def = store.registeredInspectorPanels.first(where: { $0.id == panelID }) {
                    panelBody(for: def)
                } else {
                    startLauncherView
                }
            } else {
                startLauncherView
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            if store.activeInspectorTabID == nil {
                store.activeInspectorTabID = store.inspectorTabs.first?.id
            }
            urlDraft = store.browserURLString
            refreshCurrentPanel()
        }
        .onChange(of: store.activeInspectorTabID) { _, _ in
            refreshCurrentPanel()
        }
        .onChange(of: store.previewFileURL) { _, url in loadPreview(for: url) }
        .onChange(of: selectedDiffPath) { _, path in loadGitDiff(path: path) }
        .onChange(of: store.selectedProject?.rootPath) { _, _ in
            workspaceFilesGeneration += 1
            selectedFileGeneration += 1
            gitStatusGeneration += 1
            gitDiffGeneration += 1
            workspaceFiles = []
            store.previewFileURL = nil
            filePreviewContent = ""
            gitChangedFiles = []
            selectedDiffPath = nil
            diffText = ""
            loadingGitStatus = false
            gitStatusFailed = false
            refreshCurrentPanel()
        }
    }

    // MARK: - Dynamic Tab Bar ([📁 文件 ×] [+])

    private var tabBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(store.inspectorTabs) { tab in
                        let isActive = store.activeInspectorTab?.id == tab.id
                        HStack(spacing: 6) {
                            Image(systemName: tab.systemImage)
                                .font(.caption)
                                .foregroundStyle(tabIconColor(for: tab.panelID))

                            Text(tab.title)
                                .font(.caption.weight(isActive ? .medium : .regular))
                                .foregroundStyle(isActive ? .primary : .secondary)
                                .lineLimit(1)

                            if store.inspectorTabs.count > 1 || tab.panelID != nil {
                                Button {
                                    store.closeInspectorTab(id: tab.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help(L10n.pick("关闭标签页", "Close Tab"))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            isActive ? Color.primary.opacity(0.08) : Color.primary.opacity(0.03),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            store.activeInspectorTabID = tab.id
                        }
                        .contextMenu {
                            Button(L10n.t("toolbar.refresh")) { refreshCurrentPanel() }
                            Button(L10n.pick("新建标签页", "New Tab")) { store.openNewInspectorStartTab() }
                            Divider()
                            Button(L10n.pick("关闭标签页", "Close Tab")) { store.closeInspectorTab(id: tab.id) }
                        }
                    }

                    Button {
                        store.openNewInspectorStartTab()
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.pick("新建标签页", "New Tab"))
                }
                .padding(.vertical, 8)
            }

            if store.activeInspectorTab?.panelID != nil {
                Button {
                    refreshCurrentPanel()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(L10n.t("toolbar.refresh"))
            }
        }
        .padding(.horizontal, 10)
    }

    // MARK: - Minimal Flat Start Launcher (Zero Structural Cards)

    private var startLauncherView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(store.registeredInspectorPanels) { panel in
                    Button {
                        store.activatePanelInCurrentOrNewTab(panel)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: panel.systemImage)
                                .font(.callout)
                                .foregroundStyle(panelColor(panel.tint))
                                .frame(width: 18)

                            Text(panel.title)
                                .font(.callout)
                                .foregroundStyle(.primary)

                            Spacer()

                            if let shortcut = panel.shortcutHint {
                                Text(shortcut)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                if pluginMarketEnabled {
                    Divider()
                        .opacity(0.35)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 12)

                    Button {
                        store.sidebarSelection = .marketplace
                    } label: {
                        HStack(spacing: 10) {
                            RitaSymbolIcon("puzzlepiece.extension", slotSize: RitaTokens.Icon.sm)
                            Text(L10n.t("sidebar.plugins"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    @ViewBuilder
    private func panelBody(for definition: InspectorPanelDefinition) -> some View {
        switch definition.builtInTab {
        case .files:
            filesTab
        case .diff:
            diffTab
        case .browser:
            browserTab
        case nil:
            pluginPanelView(for: definition)
        }
    }

    private func pluginPanelView(for definition: InspectorPanelDefinition) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let err = pluginErrorByPanelID[definition.id] {
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(RitaPalette.statusError)
                } else if let descriptor = pluginDescriptorByPanelID[definition.id] {
                    if let sandboxURL = extractLoopbackSandboxURL(from: descriptor) {
                        PluginSandboxWebView(url: sandboxURL)
                            .frame(minHeight: 480)
                            .clipShape(RoundedRectangle(cornerRadius: RitaTokens.Radius.md, style: .continuous))
                    } else {
                        PluginDescriptorView(descriptor: descriptor)
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L10n.pick("加载插件…", "Loading plugin…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: "\(definition.id)-\(store.selectedProjectID ?? "")") {
            await loadPluginPanel(definition)
        }
    }

    private func loadPluginPanel(_ definition: InspectorPanelDefinition) async {
        guard let pluginID = definition.pluginID else { return }
        do {
            let desc = try await store.renderPluginPanel(pluginID: pluginID, panelID: definition.id)
            pluginDescriptorByPanelID[definition.id] = desc
            pluginErrorByPanelID.removeValue(forKey: definition.id)
        } catch {
            pluginErrorByPanelID[definition.id] = error.localizedDescription
        }
    }

    // MARK: - Files Tab (Native NSTextView top-left aligned)

    private var visibleFiles: [URL] {
        if let url = store.previewFileURL, !workspaceFiles.contains(url) { return [url] + workspaceFiles }
        return workspaceFiles
    }

    private var filesTab: some View {
        VSplitView {
            List(visibleFiles, id: \.self, selection: $store.previewFileURL) { fileURL in
                HStack(spacing: 6) {
                    Image(systemName: iconName(for: fileURL))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(relativePath(for: fileURL))
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .tag(fileURL)
                .contextMenu {
                    Button("引用文件到对话") {
                        store.attachFile(path: fileURL.path)
                    }
                    Button("复制路径") {
                        copyToPasteboard(fileURL.path)
                    }
                    Divider()
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                    }
                    Button("用默认应用打开") {
                        NSWorkspace.shared.open(fileURL)
                    }
                }
            }
            .listStyle(.inset)
            .frame(minHeight: 140)

            VStack(alignment: .leading, spacing: 0) {
                if let url = store.previewFileURL {
                    HStack {
                        Text(url.lastPathComponent)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(L10n.t("inspector.quote_to_chat")) {
                            store.attachFile(path: url.path)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    Divider()

                    if usesQuickLook(url) {
                        FileQuickLook(url: url).id(url)
                    } else if ["md", "markdown"].contains(url.pathExtension.lowercased()) {
                        ScrollView {
                            RitaMarkdownView(markdown: filePreviewContent, onQuoteFile: { store.attachFile(path: $0) })
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }.id(url)
                    } else {
                        NativeCodeTextView(text: filePreviewContent, isDiff: false)
                        .contextMenu {
                            Button(L10n.pick("复制预览", "Copy Preview")) { copyToPasteboard(filePreviewContent) }
                            Button("引用到对话") {
                                store.attachFile(path: url.path)
                            }
                            Button("在 Finder 中显示") {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }
                    }
                } else {
                    Text(L10n.pick("选择文件预览", "Select a file to preview"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .textBackgroundColor))
                }
            }
            .frame(minHeight: 180)
        }
    }

    // MARK: - Git Diff Tab

    private var diffTab: some View {
        VSplitView {
            Group {
                if loadingGitStatus && gitChangedFiles.isEmpty {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if gitStatusFailed {
                    Text(L10n.pick("无法读取 Git 状态", "Cannot read Git status"))
                        .foregroundStyle(RitaPalette.statusError)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if gitChangedFiles.isEmpty {
                    Text(L10n.pick("暂无改动", "No changes"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .textBackgroundColor))
                } else {
                    List(gitChangedFiles, selection: $selectedDiffPath) { item in
                        HStack(spacing: 8) {
                            Text(item.code)
                                .font(.caption2.monospaced())
                                .foregroundStyle(item.isAdded ? RitaPalette.statusReady : RitaPalette.statusWarning)
                                .frame(width: 18, alignment: .leading)
                            Text(item.path)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .tag(item.path)
                        .contextMenu {
                            Button(L10n.pick("引用改动到草稿", "Add Changes to Draft")) {
                                quoteChange(item.path)
                            }
                            Button(L10n.pick("复制路径", "Copy Path")) {
                                copyToPasteboard(item.path)
                            }
                            Divider()
                            if let root = store.selectedProject?.rootPath {
                                Button("在 Finder 中显示") {
                                    let url = URL(fileURLWithPath: root).appendingPathComponent(item.path)
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                }
                            }
                        }
                    }
                    .listStyle(.inset)
                }
            }
            .frame(minHeight: 120)

            Group {
                if gitChangedFiles.isEmpty {
                    Color.clear
                } else if diffText.isEmpty {
                    Text(L10n.pick("选择文件查看改动", "Select a file to view changes"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .textBackgroundColor))
                } else {
                    NativeCodeTextView(text: diffText, isDiff: true)
                        .contextMenu {
                            Button("复制 Diff") { copyToPasteboard(diffText) }
                            if let path = selectedDiffPath {
                                Button(L10n.pick("引用改动到草稿", "Add Changes to Draft")) {
                                    quoteChange(path)
                                }
                            }
                        }
                }
            }
            .frame(minHeight: 180)
        }
    }

    // MARK: - AI-Native Browser Tab (Built-in Preview + Snapshot/DOM Extract + Optional Chrome Mirror)

    private var browserTab: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                if store.browserMode == .embedded {
                    RitaIconButton("chevron.left", help: L10n.pick("后退", "Back")) {
                        browserController.goBack()
                    }
                    RitaIconButton("chevron.right", help: L10n.pick("前进", "Forward")) {
                        browserController.goForward()
                    }
                    RitaIconButton("arrow.clockwise", help: L10n.t("toolbar.refresh")) {
                        browserController.reload()
                    }

                    TextField("http://localhost:3000", text: $urlDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit { applyBrowserURL() }

                    RitaIconButton("camera.viewfinder", help: L10n.pick("截屏附件发给 Agent", "Snapshot Page to Chat")) {
                        Task { await browserController.captureSnapshot(into: store) }
                    }
                    RitaIconButton("doc.text", help: L10n.pick("提取网页正文给 Agent", "Extract Page Text to Chat")) {
                        Task { await browserController.extractText(into: store) }
                    }
                } else {
                    Text(L10n.pick("本机 Chrome", "Local Chrome"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                RitaIconButton(
                    store.browserMode == .embedded ? "macwindow.on.rectangle" : "globe",
                    help: store.browserMode == .embedded
                        ? L10n.pick("切换到本机 Chrome 镜像", "Switch to Local Chrome Mirror")
                        : L10n.pick("返回 AI 内置浏览器", "Back to AI Browser")
                ) {
                    store.browserMode = (store.browserMode == .embedded) ? .sharedChrome : .embedded
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            Divider()

            if store.browserMode == .embedded {
                NativeWebView(urlString: store.browserURLString, reloadToken: webReloadToken, controller: browserController)
                    .contextMenu {
                        Button(L10n.pick("截屏附件发给 Agent", "Snapshot Page to Chat")) {
                            Task { await browserController.captureSnapshot(into: store) }
                        }
                        Button(L10n.pick("提取网页正文给 Agent", "Extract Page Text to Chat")) {
                            Task { await browserController.extractText(into: store) }
                        }
                        Divider()
                        Button(L10n.pick("复制当前网址", "Copy URL")) { copyToPasteboard(store.browserURLString) }
                        Button(L10n.pick("引用网址到对话", "Quote URL to Chat")) {
                            store.appendToComposer(L10n.pick("请检查网页 \(store.browserURLString) ：", "Please check \(store.browserURLString): "))
                        }
                        Button(L10n.pick("在默认浏览器打开", "Open in Default Browser")) {
                            if let url = URL(string: store.browserURLString) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
            } else {
                sharedChromePane
            }
        }
    }

    private var sharedChromePane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button(L10n.pick("刷新标签页", "Refresh Tabs")) {
                    Task { await fetchChromeTabs() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(L10n.pick("启动独立 Chrome", "Launch Isolated Chrome")) {
                    launchIsolatedChrome()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            if let note = chromeStatusNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
            }

            List(chromeTabs) { tab in
                VStack(alignment: .leading, spacing: 2) {
                    Text(tab.title.isEmpty ? L10n.pick("无标题标签页", "Untitled Tab") : tab.title)
                        .font(.callout)
                        .lineLimit(1)
                    Text(tab.url)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    store.browserURLString = tab.url
                    urlDraft = tab.url
                    store.browserMode = .embedded
                }
                .contextMenu {
                    Button(L10n.pick("引用页面到对话", "Quote Page to Chat")) {
                        store.appendToComposer(L10n.pick("请查看 Chrome 标签页「\(tab.title)」(\(tab.url))：", "Please inspect Chrome tab \"\(tab.title)\" (\(tab.url)): "))
                    }
                    Button(L10n.pick("在内置预览中打开", "Open in Embedded Preview")) {
                        store.browserURLString = tab.url
                        urlDraft = tab.url
                        store.browserMode = .embedded
                    }
                    Button(L10n.pick("复制链接", "Copy Link")) {
                        copyToPasteboard(tab.url)
                    }
                }
            }
            .listStyle(.inset)
        }
        .task {
            await fetchChromeTabs()
        }
    }

    // MARK: - Data Loaders

    private func refreshCurrentPanel() {
        guard let panelID = store.activeInspectorTab?.panelID,
              let def = store.registeredInspectorPanels.first(where: { $0.id == panelID }) else { return }
        switch def.builtInTab {
        case .files:
            loadWorkspaceFiles()
        case .diff:
            loadGitStatus()
        case .browser:
            if store.browserMode == .embedded {
                webReloadToken = UUID()
            } else {
                Task { await fetchChromeTabs() }
            }
        case nil:
            Task { await loadPluginPanel(def) }
        }
    }

    private func applyBrowserURL() {
        var trimmed = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && !trimmed.contains("://") {
            trimmed = "https://" + trimmed
        }
        store.browserURLString = trimmed
        urlDraft = trimmed
        webReloadToken = UUID()
    }

    private func loadWorkspaceFiles() {
        guard let root = store.selectedProject?.rootPath else { loadPreview(for: store.previewFileURL); return }
        workspaceFilesGeneration += 1
        let generation = workspaceFilesGeneration
        Task {
            let files = await Task.detached(priority: .utility) {
                InspectorWorkspaceIO.listFiles(root: root)
            }.value
            guard generation == workspaceFilesGeneration, !Task.isCancelled else { return }
            workspaceFiles = files
            if let selected = store.previewFileURL {
                loadPreview(for: selected)
            } else {
                store.previewFileURL = files.first
            }
        }
    }

    private func usesQuickLook(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ["doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtf"].contains(ext) { return true }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return [UTType.image, .pdf, .movie, .audio].contains { type.conforms(to: $0) }
    }

    private func loadPreview(for url: URL?) {
        selectedFileGeneration += 1
        filePreviewContent = ""
        guard let url, !usesQuickLook(url) else { return }
        let generation = selectedFileGeneration
        Task {
            let content = await Task.detached(priority: .utility) {
                InspectorWorkspaceIO.readFilePreview(url: url)
            }.value
            guard generation == selectedFileGeneration, !Task.isCancelled else { return }
            filePreviewContent = content
        }
    }

    private func loadGitStatus() {
        gitStatusGeneration += 1
        guard let root = store.selectedProject?.rootPath else { return }
        loadingGitStatus = true
        let generation = gitStatusGeneration
        Task {
            let changes = await Task.detached(priority: .utility) {
                InspectorWorkspaceIO.gitChanges(root: root)
            }.value
            guard generation == gitStatusGeneration, !Task.isCancelled else { return }
            loadingGitStatus = false
            gitStatusFailed = changes == nil
            gitChangedFiles = changes ?? []
            if let selectedDiffPath, gitChangedFiles.contains(where: { $0.path == selectedDiffPath }) {
                loadGitDiff(path: selectedDiffPath)
            } else {
                selectedDiffPath = gitChangedFiles.first?.path
            }
        }
    }

    private func quoteChange(_ path: String) {
        guard let root = store.selectedProject?.rootPath else { return }
        let threadID = store.selectedThreadID
        Task {
            let draft = await Task.detached(priority: .userInitiated) {
                InspectorWorkspaceIO.reviewDraft(root: root, path: path)
            }.value
            guard root == store.selectedProject?.rootPath, threadID == store.selectedThreadID else { return }
            store.appendToComposer(draft)
        }
    }

    private func loadGitDiff(path: String?) {
        gitDiffGeneration += 1
        diffText = ""
        guard let root = store.selectedProject?.rootPath, let path else { return }
        let generation = gitDiffGeneration
        Task {
            let text = await Task.detached(priority: .utility) {
                InspectorWorkspaceIO.gitDiff(root: root, path: path)
            }.value
            guard generation == gitDiffGeneration, !Task.isCancelled else { return }
            diffText = text
        }
    }

    private func fetchChromeTabs() async {
        guard let url = URL(string: "http://127.0.0.1:9222/json/list") else { return }
        do {
            var req = URLRequest(url: url)
            req.timeoutInterval = 2
            let (data, _) = try await URLSession.shared.data(for: req)
            let decoded = try JSONDecoder().decode([ChromeCDPTab].self, from: data)
            chromeTabs = decoded.filter { $0.type == "page" }
            chromeStatusNote = chromeTabs.isEmpty ? "已连接 Chrome（暂无页面标签）" : nil
        } catch {
            chromeTabs = []
            chromeStatusNote = "未检测到本机 Chrome 远程调试端口（9222）。可点击「启动独立 Chrome」，或在启动 Chrome 时附加 --remote-debugging-port=9222。"
        }
    }

    private func launchIsolatedChrome() {
        let profileDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/Rita/chrome-profile")
        try? FileManager.default.createDirectory(atPath: profileDir, withIntermediateDirectories: true)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [
            "-na", "Google Chrome",
            "--args",
            "--remote-debugging-port=9222",
            "--user-data-dir=\(profileDir)",
            store.browserURLString
        ]
        try? proc.run()
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            await fetchChromeTabs()
        }
    }

    // MARK: - Helpers

    private func tabIconColor(for panelID: String?) -> Color {
        guard let panelID,
              let def = store.registeredInspectorPanels.first(where: { $0.id == panelID }) else {
            return .secondary
        }
        return panelColor(def.tint)
    }

    private func panelColor(_ tint: String) -> Color {
        switch tint {
        case "orange": return .orange
        case "green": return .green
        case "blue": return .blue
        default: return RitaPalette.slateIndigo
        }
    }

    private func relativePath(for url: URL) -> String {
        guard let root = store.selectedProject?.rootPath else { return url.lastPathComponent }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        if url.path.hasPrefix(prefix) {
            return String(url.path.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }

    private func iconName(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "swift": return "swift"
        case "md": return "doc.text"
        case "json", "toml", "yaml", "yml": return "curlybraces"
        case "sh": return "terminal"
        case "png", "jpg", "jpeg", "icns": return "photo"
        default: return "doc"
        }
    }

    private func runGit(args: [String], in directory: String) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: directory)
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct FileQuickLook: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.autostarts = false
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {}
    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}

/// Native AppKit `NSTextView` inside `NSScrollView`:
/// Guaranteed top-left alignment, 120Hz scrolling, native selection & `⌘F` find bar, and diff line coloring.
private struct NativeCodeTextView: NSViewRepresentable {
    @Environment(\.ritaScale) private var scale
    final class Coordinator {
        var previous: (String, Bool, CGFloat)?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    let text: String
    let isDiff: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.usesFindBar = true
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.backgroundColor = .textBackgroundColor
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        let previous = context.coordinator.previous
        if let previous, previous == (text, isDiff, scale) { return }
        context.coordinator.previous = (text, isDiff, scale)
        applyText(to: textView)
        if previous?.0 != text { textView.scrollToBeginningOfDocument(nil) }
    }

    private func applyText(to textView: NSTextView) {
        let font = NSFont.monospacedSystemFont(ofSize: 11.5 * scale, weight: .regular)
        let attr = NSMutableAttributedString()
        if !isDiff {
            attr.append(NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor
            ]))
        } else {
            for line in text.components(separatedBy: .newlines) {
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: NSColor.labelColor
                ]
                if line.hasPrefix("+") && !line.hasPrefix("+++") {
                    attrs[.foregroundColor] = NSColor.systemGreen
                    attrs[.backgroundColor] = NSColor.systemGreen.withAlphaComponent(0.08)
                } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                    attrs[.foregroundColor] = NSColor.systemRed
                    attrs[.backgroundColor] = NSColor.systemRed.withAlphaComponent(0.08)
                } else if line.hasPrefix("@@") {
                    attrs[.foregroundColor] = NSColor.secondaryLabelColor
                }
                attr.append(NSAttributedString(string: line + "\n", attributes: attrs))
            }
        }
        textView.textStorage?.setAttributedString(attr)
    }
}

private struct ChromeCDPTab: Codable, Identifiable {
    let id: String
    let title: String
    let url: String
    let type: String
}

@MainActor
private final class InspectorBrowserController {
    weak var webView: WKWebView?

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reload() { webView?.reload() }

    func captureSnapshot(into store: AppStore) async {
        guard let webView else { return }
        do {
            let image = try await webView.takeSnapshot(configuration: nil)
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { return }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("rita-page-\(UUID().uuidString.prefix(8)).png")
            try png.write(to: url, options: .atomic)
            store.attachFile(path: url.path)
        } catch {
            store.lastErrorMessage = error.localizedDescription
        }
    }

    func extractText(into store: AppStore) async {
        guard let webView else { return }
        let js = """
        JSON.stringify({
          title: document.title || '',
          url: location.href || '',
          text: (document.body ? document.body.innerText : '').trim().slice(0, 5000)
        })
        """
        do {
            let raw = try await webView.evaluateJavaScript(js) as? String ?? ""
            guard let data = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return }
            let title = obj["title"] ?? ""
            let url = obj["url"] ?? ""
            let text = obj["text"] ?? ""
            let block = L10n.pick(
                "网页「\(title)」(\(url)) 内容摘要：\n\(text)\n\n",
                "Page \"\(title)\" (\(url)):\n\(text)\n\n"
            )
            store.appendToComposer(block)
        } catch {
            store.lastErrorMessage = error.localizedDescription
        }
    }
}

private struct NativeWebView: NSViewRepresentable {
    let urlString: String
    let reloadToken: UUID
    let controller: InspectorBrowserController

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.allowsBackForwardNavigationGestures = true
        controller.webView = webView
        load(in: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        controller.webView = webView
        load(in: webView)
    }

    private func load(in webView: WKWebView) {
        guard let url = URL(string: urlString), url.scheme != nil else { return }
        if webView.url != url {
            webView.load(URLRequest(url: url))
        }
    }
}

/// Native SwiftUI renderer for declarative `UIElementDescriptor` emitted by JSON-RPC 2.0 plugins.
/// Enforces UI-Guard (monospaced digits, semantic colors, zero WebView).
struct PluginDescriptorView: View {
    let descriptor: UIElementDescriptor

    var body: some View {
        switch descriptor {
        case .label(let text, let tone):
            Text(text)
                .font(.callout)
                .foregroundStyle(toneColor(tone))
        case .monospacedMetric(let label, let value, let hoverDetail):
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                    if let hoverDetail, !hoverDetail.isEmpty {
                        Text(hoverDetail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                Text(value)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }
            .padding(.vertical, 4)
        case .ringGauge(let label, let ratio, _, let hoverDetail, _):
            QuotaRingView(
                title: label,
                remainingRatio: ratio,
                resetCountdown: hoverDetail,
                compact: false
            )
        case .actionButton(_, let title, let systemImage, _):
            Button {} label: {
                if let systemImage {
                    Label(title, systemImage: systemImage)
                } else {
                    Text(title)
                }
            }
            .buttonStyle(.bordered)
        case .stack(let axis, let items):
            if axis == "horizontal" {
                HStack(spacing: 12) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, child in
                        PluginDescriptorView(descriptor: child)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, child in
                        PluginDescriptorView(descriptor: child)
                        Divider().opacity(0.35)
                    }
                }
            }
        }
    }

    private func toneColor(_ tone: SemanticTone) -> Color {
        switch tone {
        case .neutral: return .secondary
        case .positive: return RitaPalette.statusReady
        case .warning: return RitaPalette.statusWarning
        case .error: return RitaPalette.statusError
        }
    }
}

/// Extracts a loopback-only sandbox URL (`127.0.0.1` or `localhost`) if a heavy interactive plugin
/// (e.g. device screen mirror / canvas) requests `sandbox_web` rendering.
private func extractLoopbackSandboxURL(from descriptor: UIElementDescriptor) -> URL? {
    if case .label(let text, _) = descriptor,
       text.hasPrefix("sandbox_url:"),
       let raw = text.dropFirst("sandbox_url:".count).trimmingCharacters(in: .whitespacesAndNewlines) as String?,
       let url = URL(string: raw),
       let host = url.host?.lowercased(),
       (host == "127.0.0.1" || host == "localhost" || host == "::1") {
        return url
    }
    return nil
}

/// Controlled sandboxed WKWebView for the 10% heavy interactive plugins (e.g. ADB screen mirroring).
/// Strictly enforces loopback-only navigation so plugins cannot hijack or exfiltrate outside localhost.
struct PluginSandboxWebView: NSViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if webView.url != url {
            webView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            if let host = navigationAction.request.url?.host?.lowercased(),
               (host == "127.0.0.1" || host == "localhost" || host == "::1") {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }
}
