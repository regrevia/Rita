import SwiftUI
import AppKit
import RitaProtocol
import RitaRuntime

struct PluginMarketplaceView: View {
    @Bindable var store: AppStore
    private static let registry = URL(string: "https://github.com/regrevia/rita-market")!
    @State private var selectedTab: Int = 0 // 0 = 插件市场, 1 = 已安装
    @State private var selectedCategory: String = ""
    @State private var searchQuery: String = ""
    @State private var installingID: String?
    @State private var statusBanner: String?
    @State private var statusIsWarning = false
    @State private var statusIsError: Bool = false

    @AppStorage("rita.plugins.developer") private var developer = false
    @State private var creating = false
    @State private var newID = ""
    @State private var removal: DiscoveredPlugin?
    @State private var preview: DiscoveredPlugin?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack { tabs; Spacer(); controls }
                VStack(alignment: .leading, spacing: 10) { tabs; controls }
            }
            if developer && selectedTab == 1 {
                developerTools
            }
            if let banner = statusBanner {
                HStack(spacing: 8) {
                    Image(systemName: statusIsError || statusIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(statusIsError ? RitaPalette.statusError : (statusIsWarning ? RitaPalette.statusWarning : RitaPalette.statusReady))
                    Text(banner)
                        .font(.callout)
                        .foregroundStyle(statusIsError ? RitaPalette.statusError : .primary)
                    Spacer()
                    Button {
                        statusBanner = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(L10n.pick("关闭", "Dismiss"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView { content }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: RitaTokens.Layout.readingColumnMaxWidth, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .frame(maxWidth: .infinity, alignment: .top)
        .background(Color(nsColor: .textBackgroundColor))
        .monospacedDigit()
        .disabled(busy)
        .onAppear { if developer { selectedTab = 1 } }
        .task { await store.loadPlugins() }
        .onChange(of: store.selectedProjectID) { _, _ in
            statusBanner = nil
            creating = false
            preview = nil
            removal = nil
        }
        .task(id: selectedTab) { if selectedTab == 0 { await store.loadMarketplace() } }
        .onChange(of: developer) { _, on in
            creating = false
            if on { selectedTab = 1 }
        }
        .onChange(of: selectedTab) { _, _ in searchQuery = ""; creating = false }
        .sheet(item: $preview) { plugin in
            PluginPreview(store: store, plugin: plugin)
        }
        .alert(L10n.pick("卸载插件？", "Uninstall plugin?"), isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { plugin in
            Button(L10n.t("plugins.uninstall"), role: .destructive) {
                perform {
                    let ok = await store.uninstallPlugin(id: plugin.id)
                    statusIsError = !ok
                    statusBanner = ok ? L10n.pick("已卸载 \(plugin.manifest.name)", "Removed \(plugin.manifest.name)") : store.lastErrorMessage
                }
            }
            Button(L10n.pick("取消", "Cancel"), role: .cancel) {}
        } message: { plugin in Text(plugin.manifest.name) }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Active multi-plugin conflict summary
            if !store.pluginConflicts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(RitaPalette.statusWarning)
                        Text(L10n.pick("多插件兼容性提示（\(store.pluginConflicts.count)）", "Plugin Compatibility Advisories (\(store.pluginConflicts.count))"))
                            .font(.subheadline.weight(.semibold))
                    }
                    ForEach(store.pluginConflicts) { conflict in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(conflict.message)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(conflict.severity == "error" ? RitaPalette.statusError : .primary)
                            Text(conflict.resolution)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RitaPalette.statusWarning.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if selectedTab == 0 {
                categoryFilterBar
                if filteredMarketplace.isEmpty { noResults } else { marketplaceList }
            } else {
                installedList
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tabs: some View {
        Picker(L10n.t("plugins.title"), selection: $selectedTab) {
            Text(L10n.t("plugins.tab_marketplace")).tag(0)
            Text(L10n.fmt("plugins.tab_installed", store.discoveredPlugins.count)).tag(1)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
    }

    private var controls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L10n.t("plugins.search"), text: $searchQuery).textFieldStyle(.plain)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(minWidth: 150, maxWidth: 220)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            Link(destination: Self.registry) {
                Label(L10n.pick("插件仓库", "Registry"), systemImage: "arrow.up.right.square")
            }.fixedSize()
            Menu {
                Link(destination: Self.registry.appendingPathComponent("edit/main/registry.json")) {
                    Label(L10n.pick("提交插件", "Submit plugin"), systemImage: "square.and.arrow.up")
                }
                Button(L10n.pick("刷新市场", "Refresh market")) { Task { await store.loadMarketplace() } }
                Divider()
                Button(L10n.t("plugins.import_local")) { chooseFolder(checkOnly: false) }
                Divider()
                Toggle(L10n.pick("开发者模式", "Developer Mode"), isOn: $developer)
            } label: { Image(systemName: "ellipsis.circle").frame(width: 26, height: 26) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(L10n.pick("更多插件操作", "More plugin actions"))
            .help(L10n.pick("导入与开发者模式", "Import and Developer Mode"))
        }
    }

    private var developerTools: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(store.selectedProject?.name ?? L10n.pick("未选择项目", "No project"), systemImage: "hammer")
                    .lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                Button(L10n.pick("检查目录…", "Check Folder…")) { chooseFolder(checkOnly: true) }
                Button(L10n.pick("新建插件", "New Plugin")) { creating = true; newID = ""; statusBanner = nil }
                    .disabled(store.selectedProject == nil || creating)
            }
            if creating {
                HStack {
                    TextField("my-plugin", text: $newID)
                        .accessibilityLabel(L10n.pick("插件 ID", "Plugin ID"))
                    Button(L10n.pick("取消", "Cancel")) { creating = false }
                    Button(L10n.pick("创建", "Create")) {
                        perform {
                            let folder = try await store.createPlugin(id: newID)
                            creating = false
                            searchQuery = ""
                            statusBanner = L10n.pick("已创建 plugins/\(folder.lastPathComponent)，尚未启用", "Created plugins/\(folder.lastPathComponent), disabled")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!PluginInstaller.isValidPluginID(newID))
                }
                if !newID.isEmpty && !PluginInstaller.isValidPluginID(newID) {
                    Text(L10n.pick("以小写字母或数字开头，可用点、短横线和下划线，最多 64 字符", "Start with a lowercase letter or digit. Use letters a–z, digits, dots, hyphens or underscores. Max 64."))
                        .foregroundStyle(RitaPalette.statusError)
                }
            }
        }
        .controlSize(.small)
        .font(.callout)
    }

    private var noResults: some View {
        Text(L10n.pick("没有匹配的插件", "No matching plugins")).foregroundStyle(.secondary).padding(.vertical, 20)
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        statusIsWarning = false
        statusIsError = false
        statusBanner = nil
        Task {
            defer { busy = false }
            do { try await action() }
            catch { statusIsError = true; statusBanner = error.localizedDescription }
        }
    }

    private func pluginSwitch(_ plugin: DiscoveredPlugin) -> some View {
        Toggle(plugin.manifest.name, isOn: Binding(get: { plugin.enabled }, set: { enabled in
            perform {
                if !(await store.togglePlugin(id: plugin.id, enabled: enabled)) {
                    statusIsError = true
                    statusBanner = store.lastErrorMessage ?? L10n.pick("操作失败", "Could not change plugin state")
                }
            }
        })).toggleStyle(.switch).labelsHidden()
    }

    // MARK: - Category Filter Bar (DSH-inspired, zero clutter)

    private var availableCategories: [String] {
        var seen = Set<String>()
        var list: [String] = []
        for entry in store.marketplaceEntries where !entry.category.isEmpty {
            if seen.insert(entry.category).inserted { list.append(entry.category) }
        }
        return list
    }

    private var categoryFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                categoryPill(title: L10n.pick("全部", "All"), value: "")
                ForEach(availableCategories, id: \.self) { cat in
                    categoryPill(title: cat, value: cat)
                }
            }
        }
    }

    private func categoryPill(title: String, value: String) -> some View {
        let active = selectedCategory == value
        return Button {
            selectedCategory = value
        } label: {
            Text(title)
                .font(.caption.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? .primary : .secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    active ? Color.primary.opacity(0.09) : Color.primary.opacity(0.03),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Marketplace List

    private var filteredMarketplace: [PluginRegistryEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.marketplaceEntries.filter { entry in
            let catOK = selectedCategory.isEmpty || entry.category == selectedCategory
            let queryOK = q.isEmpty
                || entry.name.lowercased().contains(q)
                || entry.summary.lowercased().contains(q)
                || entry.id.lowercased().contains(q)
                || entry.author.lowercased().contains(q)
                || entry.category.lowercased().contains(q)
            return catOK && queryOK
        }
    }

    private var marketplaceList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(filteredMarketplace) { entry in
                HStack(alignment: .top, spacing: 14) {
                    RitaSymbolIcon(entry.systemImage, slotSize: 28, weight: .medium, color: RitaPalette.slateIndigo)
                        .padding(6)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(entry.name)
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text("v\(entry.version)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if entry.id == "envoy-distill" {
                                Link("regrevia/Envoy", destination: URL(string: "https://github.com/regrevia/Envoy")!)
                                    .font(.caption)
                            } else if entry.repoURL.hasPrefix("https://"), let url = URL(string: entry.repoURL) {
                                Link(entry.author, destination: url).font(.caption).lineLimit(1)
                            } else {
                                Text(entry.author).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(entry.category)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.05), in: Capsule())
                        }

                        Text(entry.summary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)

                    }

                    Spacer()

                    if store.discoveredPlugins.contains(where: { $0.id == entry.id }) {
                        // Never offer to activate a project's same-ID copy under a catalog description.
                        Button(L10n.pick("已安装", "Installed")) {
                            selectedTab = 1
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else if installingID == entry.id {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.trailing, 8)
                    } else if entry.id == "envoy-distill" {
                        Link(L10n.pick("接入指南", "Setup"), destination: URL(string: "https://github.com/regrevia/Envoy#安装")!)
                    } else if PluginInstaller.defaultRegistryEntries.contains(entry) || PluginInstaller.communitySource(entry.repoURL) {
                        Button(L10n.t("plugins.install")) {
                            install(entry.repoURL, entry: entry)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel(L10n.pick("安装 ", "Install ") + entry.name)
                    } else if let url = URL(string: entry.repoURL), url.scheme == "https" {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right.square")
                        }
                        .accessibilityLabel(L10n.pick("查看项目", "View project") + " " + entry.name)
                        .help(url.absoluteString)
                    }
                }
                .padding(.vertical, 14)

                Divider().opacity(0.45)
            }
        }
    }

    // MARK: - Installed List

    private var installedList: some View {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = store.discoveredPlugins.filter { plugin in
            query.isEmpty || [plugin.id, plugin.manifest.name, plugin.manifest.description ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
        return VStack(alignment: .leading, spacing: 0) {
            if store.discoveredPlugins.isEmpty {
                Text(L10n.t("plugins.empty")).foregroundStyle(.secondary).padding(.vertical, 20)
            } else if matches.isEmpty {
                noResults
            }
            ForEach(matches) { plugin in
                let folder = URL(fileURLWithPath: plugin.directoryPath)
                let userCopy = folder.path == URL(fileURLWithPath: NSHomeDirectory())
                    .appendingPathComponent(".config/rita/plugins").appendingPathComponent(plugin.id).path
                HStack(spacing: 12) {
                    RitaSymbolIcon("puzzlepiece.extension", slotSize: 22, weight: .medium,
                                   color: plugin.enabled ? RitaPalette.slateIndigo : .secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(plugin.manifest.name).font(.headline).foregroundStyle(.primary).lineLimit(2)
                        if developer {
                            if plugin.id != plugin.manifest.name {
                                Text(plugin.id).font(.caption.monospaced()).textSelection(.enabled).lineLimit(1)
                            }
                            Text(plugin.manifest.entrypoint).font(.caption).lineLimit(1).truncationMode(.middle)
                        } else if let description = plugin.manifest.description {
                            Text(description).font(.subheadline).lineLimit(2)
                        }
                        HStack(spacing: 8) {
                            Text("v\(plugin.manifest.version)")
                            if !userCopy { Text(L10n.pick("项目插件", "Project plugin")) }
                        }.font(.caption)
                    }
                    .foregroundStyle(.secondary).help(folder.path)
                    Spacer(minLength: 0)
                    if plugin.manifest.inspectorPanels.contains(where: { $0.renderMode == .declarative }) {
                        RitaIconButton("play", help: L10n.pick("预览面板", "Preview panel")) { preview = plugin }
                            .disabled(!plugin.enabled)
                    }
                    if developer {
                        RitaIconButton("arrow.clockwise", help: L10n.pick("重新检查并加载", "Check and reload")) { check(folder) }
                    }
                    pluginSwitch(plugin)
                    Menu {
                        Button(L10n.pick("在访达中显示", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                        Button(L10n.pick("复制插件 ID", "Copy Plugin ID")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(plugin.id, forType: .string)
                        }
                        if userCopy {
                            Divider()
                            Button(L10n.t("plugins.uninstall"), role: .destructive) { removal = plugin }
                        }
                    } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(plugin.manifest.name)
                }
                .padding(.vertical, 12)
                .accessibilityElement(children: .contain)
                Divider()
            }
        }
    }

    private func check(_ folder: URL) {
        perform {
            let report = try await store.checkPlugin(path: folder.path)
            statusIsError = !report.isSafeToEnable
            statusIsWarning = !statusIsError && !report.conflicts.isEmpty
            if report.conflicts.isEmpty {
                statusBanner = L10n.pick("\(report.pluginName) 静态检查通过", "\(report.pluginName) passed static checks")
            } else {
                statusBanner = report.conflicts.prefix(3).map(\.message).joined(separator: "\n")
            }
            await store.loadPlugins()
        }
    }

    private func install(_ source: String, entry: PluginRegistryEntry? = nil) {
        perform {
            installingID = entry?.id
            defer { installingID = nil }
            if let result = await store.installPlugin(source: source, expected: entry) {
                selectedTab = 1
                searchQuery = ""
                let name = result.plugin.manifest.name
                statusBanner = L10n.pick("已安装 \(name)，尚未启用", "Installed \(name), disabled")
            } else {
                statusIsError = true
                statusBanner = store.lastErrorMessage ?? L10n.pick("安装失败", "Installation failed")
            }
        }
    }

    private func chooseFolder(checkOnly: Bool) {
        let panel = NSOpenPanel()
        panel.title = L10n.pick("选择包含 plugin.json 的目录", "Choose a folder containing plugin.json")
        panel.prompt = checkOnly ? L10n.pick("检查", "Check") : L10n.pick("导入", "Import")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            if checkOnly { check(url) } else { install(url.path) }
        }
    }
}

private struct PluginPreview: View {
    let store: AppStore
    let plugin: DiscoveredPlugin
    @Environment(\.dismiss) private var dismiss
    @State private var panelID = ""
    @State private var descriptor: UIElementDescriptor?
    @State private var failure: String?
    @State private var live = false
    @State private var revision = 0
    @State private var rendering = false

    var body: some View {
        let panels = plugin.manifest.inspectorPanels.filter { $0.renderMode == .declarative }
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(plugin.manifest.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(L10n.pick("实时预览", "Live Preview")).font(.callout).accessibilityHidden(true)
                Toggle(L10n.pick("实时预览", "Live Preview"), isOn: $live)
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                    .help(L10n.pick("保存入口文件时运行插件", "Run plugin when the entry file changes"))
                let panel = SidebarPanel(plugin, panelID: panelID)
                let pinned = store.sidebarPanel == panel
                if pinned || (store.selectedProject != nil && descriptor.map(SidebarPanel.accepts) == true) {
                    RitaIconButton(pinned ? "pin.fill" : "pin", help: pinned
                        ? L10n.pick("从侧栏移除", "Remove from Sidebar")
                        : L10n.pick("固定到项目侧栏", "Pin to Project Sidebar")) {
                        store.pinPanel(pinned ? nil : panel)
                    }
                    .disabled(rendering)
                }
                RitaIconButton("arrow.clockwise", help: L10n.pick("刷新预览", "Refresh preview")) { revision += 1 }
                    .disabled(rendering)
                Button(L10n.pick("完成", "Done")) { dismiss() }
            }
            if panels.count > 1 {
                Picker(L10n.pick("面板", "Panel"), selection: $panelID) {
                    ForEach(panels) { panel in Text(panel.title).tag(panel.id) }
                }
            }
            if let descriptor {
                ViewThatFits(in: .vertical) {
                    PluginDescriptorView(descriptor: descriptor).fixedSize(horizontal: false, vertical: true)
                    ScrollView { PluginDescriptorView(descriptor: descriptor) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if let failure {
                Text(failure)
                    .foregroundStyle(RitaPalette.statusError)
            } else { ProgressView().controlSize(.small) }
        }
        .monospacedDigit().padding(20).frame(width: 400, height: 280, alignment: .topLeading)
        .onAppear { panelID = panels.first?.id ?? "" }
        .onChange(of: panelID) { _, _ in descriptor = nil; failure = nil; revision += 1 }
        .task(id: revision) {
            guard !panelID.isEmpty else { return }
            rendering = true
            do {
                let value = try await store.previewPluginPanel(plugin, panelID: panelID)
                guard !Task.isCancelled else { return }
                descriptor = value
                failure = nil
            } catch {
                guard !Task.isCancelled else { return }
                descriptor = nil
                failure = message(for: error)
                if case .pluginDisabled = error as? PluginHostError { live = false }
            }
            rendering = false
        }
        .task(id: live) {
            guard live else { return }
            do {
                while !Task.isCancelled {
                    let path = try PluginHost.resolveSafeEntrypoint(pluginDir: plugin.directoryPath, entrypoint: plugin.manifest.entrypoint)
                    let (events, watcher) = try Self.changes(path)
                    defer { watcher.cancel() }
                    for await _ in events {
                        try await Task.sleep(for: .milliseconds(250))
                        while rendering { try await Task.sleep(for: .milliseconds(80)) }
                        revision += 1
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                live = false
                descriptor = nil
                failure = L10n.pick("无法监听入口文件，请检查路径和权限", "Cannot watch entry file. Check its path and permissions.")
            }
        }
    }

    private func message(for error: Error) -> String {
        switch error as? PluginHostError {
        case .pluginDisabled: L10n.pick("插件已停用或来源已更改", "Plugin disabled or source changed")
        case .quarantined: L10n.pick("连续失败，请稍后重试", "Repeated failures. Try again later.")
        case .timedOut: L10n.pick("面板响应超时", "Panel timed out")
        case .panelTooLarge: L10n.pick("面板超过 64 KiB", "Panel exceeds 64 KiB")
        case .invalidPanel: L10n.pick("面板格式错误，请检查 UIElementDescriptor", "Invalid panel. Check UIElementDescriptor.")
        case .rpcFailed: L10n.pick("入口执行失败或 JSON-RPC 响应无效", "Entry failed or returned invalid JSON-RPC")
        default: L10n.pick("请重新检查插件入口和面板声明", "Recheck entry file and panel declaration.")
        }
    }

    // Reopen after atomic editor saves. No watcher survives closing the sheet.
    private static func changes(_ path: String) throws -> (AsyncStream<Void>, DispatchSourceFileSystemObject) {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .revoke], queue: .main)
        source.setEventHandler {
            continuation.yield()
            if !source.data.intersection([.rename, .delete, .revoke]).isEmpty { continuation.finish() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return (events, source)
    }
}

/// Renders a plugin-registered `sidebar.top` item directly inside the main detail canvas.
struct PluginMainCanvasView: View {
    @Bindable var store: AppStore
    let pluginID: String
    let panelID: String
    let title: String

    @State private var descriptor: UIElementDescriptor?
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(title)
                    .font(.title2.weight(.semibold))

                if let errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(RitaPalette.statusError)
                } else if let descriptor {
                    PluginDescriptorView(descriptor: descriptor)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L10n.t("plugins.loading"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: RitaTokens.Layout.readingColumnMaxWidth, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: "\(pluginID):\(panelID)") {
            do {
                descriptor = try await store.renderPluginPanel(pluginID: pluginID, panelID: panelID)
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Clean native Automation view (ready for scheduled prompts & plugin automation hooks).
struct AutomationOverviewView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("automation.title"))
                .font(.title2.weight(.semibold))
            Text(L10n.t("automation.empty"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: RitaTokens.Layout.readingColumnMaxWidth, alignment: .leading)
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .textBackgroundColor))
    }
}
