import XCTest
import RitaProtocol
import RitaRuntime
@testable import RitaApp

@MainActor
final class ComposerToolsTests: XCTestCase {
    func testOnlyDeclaredOwnerPanelCanOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try RitaRuntimeCore(config: RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
            socketPath: nil, tcpAddress: nil, authToken: "offline"))
        let store = AppStore(runtimeCore: core)
        let project = ProjectRecord(name: "One", rootPath: root.path)
        store.projects = [project]
        store.selectedProjectID = project.id
        store.composerText = "PRIVATE_DRAFT"
        _ = try await store.createPlugin(id: "composer-test")
        let enabled = await store.togglePlugin(id: "composer-test", enabled: true)
        XCTAssertTrue(enabled)
        let tool = try XCTUnwrap(store.composerTools(group: true).first { $0.owner == "composer-test" })
        let revision = store.pluginRevision
        store.openComposerTool(tool, revision: revision)
        XCTAssertEqual(store.activeInspectorTab?.panelID, "composer-test:preview")
        store.openNewInspectorStartTab()
        store.openComposerTool(tool, revision: revision)
        XCTAssertEqual(store.inspectorTabs.filter { $0.panelID == tool.id }.count, 1)
        let result = try await store.renderPluginPanel(pluginID: "composer-test", panelID: tool.id)
        XCTAssertEqual(result, .label(text: "Hello from composer-test"))
        _ = try await store.createPlugin(id: "peer")
        let peerEnabled = await store.togglePlugin(id: "peer", enabled: true)
        XCTAssertTrue(peerEnabled)
        let peer = try XCTUnwrap(store.composerTools(group: true).first { $0.owner == "peer" })
        store.openNewInspectorStartTab()
        store.openComposerTool(peer, revision: store.pluginRevision)
        XCTAssertEqual(store.activeInspectorTab?.panelID, "peer:preview")
        XCTAssertTrue(store.inspectorTabs.contains { $0.panelID == tool.id })
        let disabled = await store.togglePlugin(id: "composer-test", enabled: false)
        XCTAssertTrue(disabled)
        XCTAssertFalse(store.inspectorTabs.contains { $0.panelID == tool.id })
        store.openComposerTool(tool, revision: revision)
        XCTAssertNotEqual(store.activeInspectorTab?.panelID, tool.id)
        XCTAssertFalse(store.composerTools(group: true).contains(tool))
        XCTAssertTrue(store.inspectorTabs.contains { $0.panelID == peer.id })
        let reenabled = await store.togglePlugin(id: "composer-test", enabled: true)
        XCTAssertTrue(reenabled)
        store.openComposerTool(tool, revision: revision)
        XCTAssertFalse(store.inspectorTabs.contains { $0.panelID == tool.id })
        store.openComposerTool(tool, revision: store.pluginRevision)
        XCTAssertEqual(store.activeInspectorTab?.panelID, tool.id)
        store.openNewInspectorStartTab()
        store.openComposerTool(tool, revision: store.pluginRevision)
        XCTAssertEqual(store.inspectorTabs.filter { $0.panelID == tool.id }.count, 1)
        XCTAssertEqual(store.composerText, "PRIVATE_DRAFT")
    }

    func testRejectAmbiguousActions() async {
        let panel = PluginInspectorPanelManifest(id: "test", title: "Test")
        let action = PluginComposerActionManifest(id: "test", title: "Test")
        func ids(_ actions: [PluginComposerActionManifest]) -> [String] {
            let manifest = PluginManifest(id: "third", name: "Test", version: "1", entrypoint: "run.py",
                                          inspectorPanels: [panel], composerActions: actions)
            return ComposerTool.menu(plugins: [.init(manifest: manifest, directoryPath: "/fixture")], group: true).map(\.id)
        }
        let base = ["core.attachments", "core.goal"]
        XCTAssertEqual(ids([action]), base + ["third:test"])
        XCTAssertEqual(ids([action, action]), base)
        XCTAssertEqual(ids([.init(id: "test", title: "目标")]), base)
        XCTAssertEqual(ids([.init(id: "other:test", title: "Other")]), base)
        XCTAssertEqual(ids([.init(id: "core.goal", title: "Other")]), base)
    }
}
