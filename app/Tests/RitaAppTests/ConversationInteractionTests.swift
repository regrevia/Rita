import AppKit
import SwiftUI
import XCTest
import RitaProtocol
import RitaRuntime
@testable import RitaApp

@MainActor
final class ConversationInteractionTests: XCTestCase {
    func testCustomModelCancelSaveAndSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = root.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$@" > "$0.args"
        echo '{"type":"result","result":"fixture response","session_id":"fixture"}'
        """
        try script.write(to: engine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let prober = EngineProber(environment: [EngineID.claude.envOverrideKey: engine.path], homeDirectory: root.path)
        let core = try RitaRuntimeCore(config: config, prober: prober)
        let project = try await core.createProject(CreateProjectRequest(name: "Test", rootPath: root.path))
        let store = AppStore(runtimeCore: core)
        store.projects = [project]
        store.selectedProjectID = project.id
        let bot = try XCTUnwrap(store.bots.first { $0.engineID == .claude })
        await store.createDirectThread(for: bot, workingDirectory: root.path)
        let id = try XCTUnwrap(store.selectedThreadID)
        store.composerText = "fixture request"

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ConversationView(store: store).environment(\.accessibilityEnabled, true))
        window.center()
        window.makeKeyAndOrderFront(nil)

        let model = L10n.pick("模型", "Model")
        try await press(model)
        let draft = try await control(.textField)
        draft.setAccessibilityValue?("discarded")
        let save = L10n.pick("保存", "Save")
        _ = try await control(.button, label: save)
        try await press(L10n.pick("取消", "Cancel"))
        try await waitForDismissal()
        XCTAssertNil(store.modelOverride(threadID: id, botID: bot.id))

        try await press(model)
        let field = try await control(.textField)
        XCTAssertEqual((field as? NSAccessibilityProtocol)?.accessibilityValue() as? String, "")
        field.setAccessibilityValue?("sonnet")
        try await press(save)
        try await waitForDismissal()
        XCTAssertEqual(store.modelOverride(threadID: id, botID: bot.id), "sonnet")
        try await press(L10n.pick("发送", "Send"))
        for _ in 0..<150 where store.currentMessages.last?.content != "fixture response" || store.isStreaming {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(store.currentMessages.last?.content, "fixture response")
        XCTAssertFalse(store.isStreaming)
        let args = try String(contentsOf: engine.appendingPathExtension("args"), encoding: .utf8)
        XCTAssertTrue(args.hasPrefix("-p\nfixture request\n"))
        XCTAssertTrue(args.contains("--model\nsonnet\n"))
    }

    private func waitForDismissal() async throws {
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(40))
            if !NSApp.windows.contains(where: { $0.isVisible && $0.accessibilityRole() == .popover }) { return }
        }
        XCTFail("Model popover did not close")
    }

    private func press(_ label: String) async throws {
        let button = try await control(.button, label: label)
        XCTAssertTrue(button.accessibilityPerformPress?() == true, label)
    }

    private func control(_ role: NSAccessibility.Role, label: String? = nil) async throws -> AnyObject {
        // SwiftUI controls expose AppKit accessibility selectors without always conforming to NSAccessibilityProtocol.
        func find(_ node: AnyObject) -> AnyObject? {
            if node.accessibilityRole?() == role, node.isAccessibilityEnabled?() != false,
               label == nil || node.accessibilityLabel?() == label || node.accessibilityTitle?() == label {
                return node
            }
            for child in node.accessibilityChildren?() ?? [] {
                if let match = find(child as AnyObject) { return match }
            }
            return nil
        }
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(40))
            for window in NSApp.windows where window.isVisible {
                if let match = find(window) { return match }
            }
        }
        throw NSError(domain: "Missing control", code: 1, userInfo: [NSLocalizedDescriptionKey: label ?? role.rawValue])
    }
}
