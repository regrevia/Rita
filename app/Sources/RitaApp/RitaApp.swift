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

    var body: some Scene {
        WindowGroup("Rita") {
            MainWorkspaceView(store: store)
                .frame(minWidth: 960, minHeight: 640)
                .task {
                    await store.bootstrap()
                }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: true))
        .defaultSize(width: 1200, height: 780)
        .commands {
            CommandGroup(after: .newItem) {
                Button("新聊天") {
                    Task { await store.createNewThread() }
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("全局搜索与命令") {
                    store.showCommandPalette.toggle()
                }
                .keyboardShortcut("k", modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Button("切换右侧检查器") {
                    store.showInspector.toggle()
                }
                .keyboardShortcut(".", modifiers: .command)
            }
        }

        Settings {
            APIBotSettingsView(store: store)
        }
    }
}

struct MainWorkspaceView: View {
    @Bindable var store: AppStore

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store)
        } detail: {
            ConversationView(store: store)
        }
        .navigationTitle(
            store.isDirectBotMode
            ? store.activeTargetDisplayName
            : (store.selectedThread?.title ?? store.activeTargetDisplayName)
        )
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    store.showCommandPalette.toggle()
                } label: {
                    Label("搜索", systemImage: "magnifyingglass")
                }
                .help("全局搜索与命令 (⌘K)")

                Button {
                    store.showInspector.toggle()
                } label: {
                    Label("检查器", systemImage: "sidebar.right")
                }
                .help("展开/收起右侧检查器 (⌘.)")
            }
        }
        .inspector(isPresented: $store.showInspector) {
            InspectorView(store: store)
                .inspectorColumnWidth(min: 300, ideal: 380, max: 560)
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
    }
}
