import SwiftUI
import AppKit
import RitaProtocol

final class RitaAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@main
struct RitaDesktopApp: App {
    @NSApplicationDelegateAdaptor(RitaAppDelegate.self) private var appDelegate
    @State private var store = AppStore()
    @AppStorage("rita.lang") private var selectedLanguage: String = ""

    var body: some Scene {
        WindowGroup("Rita") {
            MainWorkspaceView(store: store)
                .overlay(alignment: .top) { ClipboardNotice() }
                .frame(minWidth: 960, minHeight: 640)
                .environment(\.ritaScale, store.uiScale)
                .environment(store)
                .dynamicTypeSize(RitaTokens.dynamicTypeSize(for: store.uiScale))
                .task {
                    await store.bootstrap()
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    store.phone.suspend()
                    Task { await store.phone.restoreFromDisk() }
                }
                .onChange(of: store.selectedProject?.rootPath) { _, _ in
                    Task { await store.projectRootChanged() }
                }
                .onAppear {
                    installZoomScrollMonitor()
                }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: true))
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandGroup(after: .newItem) {
                Button(L10n.t("app.new_chat")) {
                    Task { await store.createNewThread() }
                }
                .keyboardShortcut("n", modifiers: .command)

                Button(L10n.t("app.command_palette")) {
                    store.showCommandPalette.toggle()
                }
                .keyboardShortcut("k", modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Button(L10n.t("app.toggle_inspector")) {
                    store.showInspector.toggle()
                }
                .keyboardShortcut(".", modifiers: .command)

                Button(L10n.t("app.refresh_in_place")) {
                    Task { await store.performUnlagRefresh() }
                }
                .keyboardShortcut("r", modifiers: .command)

                Divider()

                Button(L10n.t("app.zoom_in")) {
                    store.adjustZoom(delta: 0.05)
                }
                .keyboardShortcut("=", modifiers: .command)

                Button(L10n.t("app.zoom_out")) {
                    store.adjustZoom(delta: -0.05)
                }
                .keyboardShortcut("-", modifiers: .command)

                Button(L10n.t("app.zoom_reset")) {
                    store.setZoom(1.05)
                }
                .keyboardShortcut("0", modifiers: .command)

                Divider()

                Button(L10n.t("app.switch_language")) {
                    selectedLanguage = (selectedLanguage == "en") ? "zh-CN" : "en"
                    store.uiGeneration += 1
                }
            }
        }

        Settings {
            RitaSettingsView(store: store)
        }
    }

    @MainActor
    private func installZoomScrollMonitor() {
        struct MonitorHolder {
            @MainActor static var installed = false
        }
        guard !MonitorHolder.installed else { return }
        MonitorHolder.installed = true

        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            if event.modifierFlags.contains(.control), event.scrollingDeltaY != 0 {
                guard event.momentumPhase.isEmpty else { return nil }
                let delta = event.hasPreciseScrollingDeltas
                    ? min(0.04, max(-0.04, event.scrollingDeltaY * 0.005))
                    : (event.scrollingDeltaY > 0 ? 0.04 : -0.04)
                store.adjustZoom(delta: delta)
                return nil
            }
            return event
        }
    }
}

@MainActor @Observable
final class ClipboardFeedback {
    static let shared = ClipboardFeedback()
    private(set) var receipt = 0

    static func copy(_ value: String) {
        let board = NSPasteboard.general
        board.clearContents()
        if board.setString(value, forType: .string) { shared.receipt += 1 }
    }

    static func copyFile(_ url: URL) {
        let board = NSPasteboard.general
        board.clearContents()
        if board.writeObjects([url as NSURL]) { shared.receipt += 1 }
    }
}

private struct ClipboardNotice: View {
    @State private var visible = false
    @Environment(\.controlActiveState) private var activity

    var body: some View {
        Color.clear.frame(height: 0)
            .overlay(alignment: .top) {
                if visible {
                    Label(L10n.pick("已复制到剪贴板", "Copied to clipboard"), systemImage: "checkmark")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 52)
                }
            }
            .allowsHitTesting(false)
            .onChange(of: ClipboardFeedback.shared.receipt) { _, _ in
                visible = activity != .inactive
            }
            .task(id: ClipboardFeedback.shared.receipt) {
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                visible = false
            }
    }
}

struct MainWorkspaceView: View {
    @Bindable var store: AppStore
    @AppStorage("rita.lang") private var selectedLanguage: String = ""
    @State private var showLanguageSheet: Bool = false
    @State private var draftLanguage: String = "zh-CN"

    private var navigationTitleText: String {
        switch store.sidebarSelection {
        case .marketplace: return L10n.t("sidebar.plugins")
        case .automation: return L10n.t("sidebar.automation")
        case .pluginView(_, _, let title): return title
        default:
            return store.isDirectBotMode
                ? store.activeTargetDisplayName
                : (store.selectedThread?.title ?? store.activeTargetDisplayName)
        }
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store)
                .id("sidebar-\(selectedLanguage)")
        } detail: {
            VStack(spacing: 0) {
                if let lease = store.activeStateLease, lease.isActive, lease.holder != "human" {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(L10n.fmt("lease.banner", lease.holder))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(L10n.t("lease.takeover")) {
                            Task { await store.releaseAgentLease() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.04))
                    Divider().opacity(0.35)
                }

                Group {
                    switch store.sidebarSelection {
                    case .marketplace:
                        PluginMarketplaceView(store: store)
                    case .automation:
                        AutomationOverviewView(store: store)
                    case .pluginView(let pluginID, let itemID, let title):
                        PluginMainCanvasView(store: store, pluginID: pluginID, panelID: itemID, title: title)
                    default:
                        ConversationView(store: store)
                    }
                }
            }
            .id("\(store.uiGeneration)-\(selectedLanguage)")
        }
        .navigationTitle(navigationTitleText)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await store.performUnlagRefresh() }
                } label: {
                    if store.isUnlagging {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label(L10n.t("toolbar.refresh"), systemImage: "arrow.clockwise")
                    }
                }
                .help(L10n.t("toolbar.refresh.help"))
                .contextMenu {
                    Button {
                        store.unlagReloadPlugins.toggle()
                    } label: {
                        if store.unlagReloadPlugins {
                            Label(L10n.t("toolbar.refresh.reload_plugins"), systemImage: "checkmark")
                        } else {
                            Text(L10n.t("toolbar.refresh.reload_plugins"))
                        }
                    }

                    Button {
                        store.unlagRebuildUI.toggle()
                    } label: {
                        if store.unlagRebuildUI {
                            Label(L10n.t("toolbar.refresh.rebuild_ui"), systemImage: "checkmark")
                        } else {
                            Text(L10n.t("toolbar.refresh.rebuild_ui"))
                        }
                    }

                    Button {
                        store.unlagRefreshQuotas.toggle()
                    } label: {
                        if store.unlagRefreshQuotas {
                            Label(L10n.t("toolbar.refresh.refresh_engines"), systemImage: "checkmark")
                        } else {
                            Text(L10n.t("toolbar.refresh.refresh_engines"))
                        }
                    }
                }

                Button {
                    selectedLanguage = (selectedLanguage == "en") ? "zh-CN" : "en"
                    store.uiGeneration += 1
                } label: {
                    Label(L10n.t("app.switch_language"), systemImage: "globe")
                }
                .help(L10n.t("app.switch_language"))

                Button {
                    store.showCommandPalette.toggle()
                } label: {
                    Label(L10n.t("toolbar.search"), systemImage: "magnifyingglass")
                }
                .help(L10n.t("toolbar.search.help"))

                Button {
                    store.showInspector.toggle()
                } label: {
                    Label(L10n.t("toolbar.inspector"), systemImage: "sidebar.right")
                }
                .help(L10n.t("toolbar.inspector.help"))
            }
        }
        .inspector(isPresented: $store.showInspector) {
            InspectorView(store: store)
                .id("inspector-\(store.uiGeneration)-\(selectedLanguage)")
                .inspectorColumnWidth(
                    min: RitaTokens.Layout.inspectorMin,
                    ideal: RitaTokens.Layout.inspectorIdeal,
                    max: RitaTokens.Layout.inspectorMax
                )
        }
        .overlay {
            if store.showCommandPalette {
                CommandPaletteView(store: store)
                    .transition(.opacity)
            }
        }
        .sheet(isPresented: $store.showAPIBotSheet) {
            APIBotSettingsView(store: store)
        }
        .sheet(isPresented: $showLanguageSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text(draftLanguage == "en" ? "Language" : "选择语言")
                    .font(.headline)

                VStack(spacing: 8) {
                    languageChoiceRow(code: "zh-CN", title: "简体中文")
                    languageChoiceRow(code: "en", title: "English")
                }

                HStack {
                    Spacer()
                    Button(draftLanguage == "en" ? "Continue" : "继续") {
                        selectedLanguage = draftLanguage
                        showLanguageSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(width: 300)
            .interactiveDismissDisabled(selectedLanguage.isEmpty)
        }
        .onAppear {
            if selectedLanguage.isEmpty {
                draftLanguage = "zh-CN"
                showLanguageSheet = true
            }
        }
    }

    private func languageChoiceRow(code: String, title: String) -> some View {
        Button {
            draftLanguage = code
        } label: {
            HStack {
                Text(title)
                    .font(.body.weight(draftLanguage == code ? .semibold : .regular))
                    .foregroundStyle(.primary)
                Spacer()
                if draftLanguage == code {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(draftLanguage == code ? Color.primary.opacity(0.08) : Color.primary.opacity(0.03))
            )
        }
        .buttonStyle(.plain)
    }
}
