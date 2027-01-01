import Foundation
import RitaProtocol
import RitaRuntime

struct ComposerTool: Identifiable, Equatable {
    let action: PluginComposerActionManifest
    let owner: String?
    var id: String { owner.map { "\($0):\(action.id)" } ?? "core.\(action.id)" }

    static func menu(plugins: [DiscoveredPlugin], group: Bool) -> [ComposerTool] {
        var tools = [ComposerTool(action: .init(id: "attachments", title: L10n.pick("文件和文件夹", "Files and Folders"), systemImage: "paperclip"), owner: nil)]
        if group {
            tools.append(.init(action: .init(id: "goal", title: L10n.pick("目标", "Goal"), systemImage: "target"), owner: nil))
        }
        var added: [ComposerTool] = []
        for plugin in plugins where plugin.enabled && PluginInstaller.isValidPluginID(plugin.id) {
            let panels = Dictionary(grouping: plugin.manifest.inspectorPanels, by: \.id)
            let actions = Dictionary(grouping: plugin.manifest.composerActions, by: \.id)
            for action in plugin.manifest.composerActions {
                guard actions[action.id]?.count == 1, !action.id.isEmpty, !action.id.contains(":"),
                      !action.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !["目标", "文件和文件夹", "goal", "files and folders"].contains(action.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
                      let matches = panels[action.id], matches.count == 1, matches.first?.renderMode == .declarative else { continue }
                added.append(.init(action: action, owner: plugin.id))
            }
        }
        return tools + added.sorted { ($0.action.priority, $0.id) < ($1.action.priority, $1.id) }
    }
}

extension AppStore {
    func composerTools(group: Bool) -> [ComposerTool] {
        ComposerTool.menu(plugins: pluginRoot == selectedProject?.rootPath ? discoveredPlugins : [], group: group)
    }

    func openComposerTool(_ tool: ComposerTool, revision: Int) {
        guard revision == pluginRevision, let owner = tool.owner, composerTools(group: false).contains(tool),
              let panel = registeredInspectorPanels.first(where: { $0.id == tool.id && $0.pluginID == owner && $0.builtInTab == nil }) else { return }
        activatePanelInCurrentOrNewTab(panel)
    }
}
