import SwiftUI
import AppKit
import RitaProtocol
import RitaRuntime

/// Native macOS Plugin Manager & Official Marketplace view (accessible from top sidebar `插件`).
/// Follows Rita's 4-layer UI spec: zero card soup, 860pt centered reading column,
/// static preflight conflict advisories, and one-click install/uninstall/toggle.
struct PluginMarketplaceView: View {
    @Bindable var store: AppStore
    @State private var selectedTab: Int = 0 // 0 = 插件市场, 1 = 已安装
    @State private var searchQuery: String = ""
    @State private var installingID: String?
    @State private var statusBanner: String?
    @State private var statusIsError: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Header
                HStack(alignment: .center, spacing: 12) {
                    Text(L10n.t("plugins.title"))
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.primary)

                    Spacer()

                    Button {
                        importLocalPlugin()
                    } label: {
                        Label(L10n.t("plugins.import_local"), systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.bordered)
                }

                // Segmented switcher + Search
                HStack(spacing: 12) {
                    Picker("", selection: $selectedTab) {
                        Text(L10n.t("plugins.tab_marketplace")).tag(0)
                        Text(L10n.fmt("plugins.tab_installed", store.discoveredPlugins.count)).tag(1)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)

                    Spacer()

                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(L10n.t("plugins.search"), text: $searchQuery)
                            .textFieldStyle(.plain)
                            .font(.subheadline)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(width: 220)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if let banner = statusBanner {
                    HStack(spacing: 8) {
                        Image(systemName: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(statusIsError ? RitaPalette.statusError : RitaPalette.statusReady)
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
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                // Active multi-plugin conflict summary
                if !store.pluginConflicts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(RitaPalette.statusWarning)
                            Text("多插件兼容性提示（\(store.pluginConflicts.count)）")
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
                    marketplaceList
                } else {
                    installedList
                }
            }
            .frame(maxWidth: RitaTokens.Layout.readingColumnMaxWidth, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task {
            await store.loadMarketplace()
            await store.loadPlugins()
        }
    }

    // MARK: - Marketplace List

    private var filteredMarketplace: [PluginRegistryEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.marketplaceEntries }
        return store.marketplaceEntries.filter {
            $0.name.lowercased().contains(q)
                || $0.summary.lowercased().contains(q)
                || $0.id.lowercased().contains(q)
                || $0.category.lowercased().contains(q)
        }
    }

    private var marketplaceList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(filteredMarketplace) { entry in
                let isInstalled = store.discoveredPlugins.contains(where: { $0.id == entry.id })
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

                        if !entry.slots.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(entry.slots, id: \.self) { slot in
                                    Text(slot)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                }
                            }
                            .padding(.top, 2)
                        }
                    }

                    Spacer()

                    if isInstalled {
                        Text(L10n.t("plugins.installed_badge"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                    } else if installingID == entry.id {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.trailing, 8)
                    } else {
                        Button(L10n.t("plugins.install")) {
                            Task {
                                installingID = entry.id
                                defer { installingID = nil }
                                if let res = await store.installPlugin(source: entry.repoURL) {
                                    statusIsError = false
                                    let warnCount = res.report.conflicts.count
                                    statusBanner = warnCount == 0
                                        ? "已安装并启用 \(res.plugin.manifest.name)"
                                        : "已安装 \(res.plugin.manifest.name)（检测到 \(warnCount) 项兼容性提示，已自动隔离处理）"
                                } else {
                                    statusIsError = true
                                    statusBanner = store.lastErrorMessage ?? "安装失败"
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 14)

                Divider().opacity(0.45)
            }
        }
    }

    // MARK: - Installed List

    private var installedList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.discoveredPlugins.isEmpty {
                Text(L10n.t("plugins.empty"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 24)
            } else {
                ForEach(store.discoveredPlugins) { plugin in
                    HStack(alignment: .center, spacing: 14) {
                        RitaSymbolIcon("puzzlepiece.extension", slotSize: 24, weight: .medium, color: plugin.enabled ? RitaPalette.slateIndigo : .secondary)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(plugin.manifest.name)
                                    .font(.headline)
                                Text("v\(plugin.manifest.version)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let desc = plugin.manifest.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Text(plugin.directoryPath)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary.opacity(0.75))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer()

                        Toggle("", isOn: Binding(
                            get: { plugin.enabled },
                            set: { newVal in
                                Task { await store.togglePlugin(id: plugin.id, enabled: newVal) }
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()

                        RitaIconButton("trash", help: L10n.t("plugins.uninstall")) {
                            Task {
                                await store.uninstallPlugin(id: plugin.id)
                                statusIsError = false
                                statusBanner = "已卸载 \(plugin.manifest.name)"
                            }
                        }
                    }
                    .padding(.vertical, 12)

                    Divider().opacity(0.45)
                }
            }
        }
    }

    private func importLocalPlugin() {
        let panel = NSOpenPanel()
        panel.title = "选择包含 plugin.json 的插件目录"
        panel.prompt = "静态预检并导入"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                if let res = await store.installPlugin(source: url.path) {
                    statusIsError = false
                    selectedTab = 1
                    statusBanner = "已导入并启用 \(res.plugin.manifest.name)"
                } else {
                    statusIsError = true
                    statusBanner = store.lastErrorMessage ?? "导入失败"
                }
            }
        }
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
