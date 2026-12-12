import Foundation
import RitaProtocol
import RitaRuntime
import XCTest
@testable import RitaApp

@MainActor
final class AppStoreCancellationTests: XCTestCase {
    func testParallelStopPersistsPartialTextAndCancelledRuns() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let thread = fixture.thread
        store.composerText = "@Claude @DSH 请提供一个离线片段"
        await store.sendMessage()
        defer { store.stopStreaming() }

        let started = await waitUntil {
            let messages = store.messagesByThread[thread.id] ?? []
            return messages.contains { $0.content.contains("CLAUDE_PARTIAL") }
                && messages.contains { $0.content.contains("DSH_PARTIAL") }
        }
        XCTAssertTrue(started, "两个离线 Agent 都应当已产生部分文本")
        guard started else { return }
        store.stopStreaming()
        XCTAssertFalse(store.isStreaming)
        let settled = await waitUntil { !store.runningThreadIDs.contains(thread.id) }
        XCTAssertTrue(settled, "界面应在并行任务退出后清除运行状态")
        guard settled else { return }

        let runs = try await fixture.core.listRuns(threadID: thread.id)
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(Set(runs.map(\.status)), [.cancelled])
        XCTAssertEqual(Set(runs.compactMap(\.exitCode)), [130])
        let persisted = try await fixture.core.listMessages(threadID: thread.id).filter { $0.role == .assistant }
        XCTAssertEqual(persisted.count, 2)
        XCTAssertTrue(persisted.contains { $0.content.contains("CLAUDE_PARTIAL") })
        XCTAssertTrue(persisted.contains { $0.content.contains("DSH_PARTIAL") })
        XCTAssertFalse(persisted.contains { $0.content.contains("UNEXPECTED_TAIL") })
    }

    func testSingleStopPersistsPartialTextAndValidSessionWatermark() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        store.activeEngineID = .claude
        store.composerText = "请输出一个可停止的离线片段"
        await store.sendMessage()
        defer { store.stopStreaming() }

        let started = await waitUntil {
            (store.messagesByThread[fixture.thread.id] ?? []).contains { $0.content.contains("CLAUDE_PARTIAL") }
        }
        XCTAssertTrue(started)
        guard started else { return }
        let messageID = try XCTUnwrap(store.messagesByThread[fixture.thread.id]?.last(where: { $0.role == .assistant })?.id)
        store.stopStreaming()
        let settled = await waitUntil { !store.runningThreadIDs.contains(fixture.thread.id) }
        XCTAssertTrue(settled)
        guard settled else { return }

        let runs = try await fixture.core.listRuns(threadID: fixture.thread.id)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.status, .cancelled)
        XCTAssertEqual(runs.first?.exitCode, 130)
        XCTAssertNil(store.lastErrorMessage)
        let persisted = try await fixture.core.listMessages(threadID: fixture.thread.id)
        let assistant = try XCTUnwrap(persisted.first { $0.id == messageID })
        XCTAssertTrue(assistant.content.contains("CLAUDE_PARTIAL"))
        let binding = try await fixture.core.getSessionBinding(threadID: fixture.thread.id, participantKey: "engine:claude")
        XCTAssertEqual(binding?.externalSessionID, "offline-claude-session")
        XCTAssertEqual(binding?.lastSyncedMessageID, assistant.id)
        XCTAssertTrue(persisted.contains { $0.id == binding?.lastSyncedMessageID })
    }

    private func makeStore() async throws -> (
        core: RitaRuntimeCore, store: AppStore, thread: ThreadRecord, root: URL
    ) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let claude = root.appendingPathComponent("claude-stub")
        let dsh = root.appendingPathComponent("dsh-stub")
        let claudeScript = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then printf 'offline-claude\\n'; exit 0; fi
        trap 'exit 0' TERM INT
        printf '%s\\n' '{"session_id":"offline-claude-session","type":"stream_event","event":{"delta":{"text":"CLAUDE_PARTIAL"}}}'
        sleep 20
        printf '%s\\n' '{"session_id":"offline-claude-session","type":"stream_event","event":{"delta":{"text":"UNEXPECTED_TAIL"}}}'
        """
        let dshScript = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then printf 'offline-dsh\\n'; exit 0; fi
        trap 'exit 0' TERM INT
        printf 'DSH_PARTIAL'
        sleep 20
        printf 'UNEXPECTED_TAIL'
        """
        try Data(claudeScript.utf8).write(to: claude)
        try Data(dshScript.utf8).write(to: dsh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dsh.path)
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = root.path
        environment["RITA_CLI_CLAUDE_PATH"] = claude.path
        environment["RITA_CLI_DSH_PATH"] = dsh.path
        let core = try RitaRuntimeCore(
            config: RuntimeConfig(
                dataDir: root,
                dbPath: root.appendingPathComponent("fixture.sqlite").path,
                socketPath: nil,
                tcpAddress: nil,
                authToken: "offline-cancellation-test"
            ),
            prober: EngineProber(environment: environment, homeDirectory: root.path)
        )
        let project = try await core.createProject(CreateProjectRequest(name: "Offline", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Cancel test"))
        let store = AppStore(runtimeCore: core)
        store.projects = [project]
        store.threads = [thread]
        store.selectedProjectID = project.id
        store.selectedThreadID = thread.id
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return (core, store, thread, root)
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        _ condition: @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}
