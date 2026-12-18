import Foundation
import RitaProtocol
import RitaRuntime
import SQLite3
import XCTest
@testable import RitaApp

@MainActor
final class AppStoreHistoryTests: XCTestCase {
    func testOlderPageReadFailureKeepsCursorAndRetryHasNoDuplicates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("fixture.sqlite")
        let core = try makeCore(root: root, databaseURL: databaseURL)
        let project = try await core.createProject(CreateProjectRequest(name: "History", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "History"))
        let timestamp = Date(timeIntervalSince1970: 1_765_000_000)
        for index in 0..<185 {
            _ = try await core.insertMessage(MessageRecord(
                id: String(format: "message-%03d", index),
                threadID: thread.id,
                role: .user,
                content: "fixture \(index)",
                createdAt: timestamp
            ))
        }
        let store = AppStore(runtimeCore: core)
        store.threads = [thread]
        await store.reloadThreadMessages(threadID: thread.id)
        XCTAssertEqual(store.messagesByThread[thread.id]?.count, 160)
        XCTAssertTrue(store.hasOlderMessages(threadID: thread.id))

        XCTAssertEqual(renameMessagesTable(of: databaseURL, to: "messages_unavailable"), SQLITE_OK)
        await store.loadOlderMessages(threadID: thread.id)
        XCTAssertTrue(store.hasOlderMessages(threadID: thread.id), "分页失败不能把重试游标丢掉")
        XCTAssertNotNil(store.lastErrorMessage)
        XCTAssertEqual(store.messagesByThread[thread.id]?.count, 160)

        XCTAssertEqual(renameMessagesTable(of: databaseURL, to: "messages"), SQLITE_OK)
        await store.loadOlderMessages(threadID: thread.id)
        let messages = store.messagesByThread[thread.id] ?? []
        XCTAssertEqual(messages.count, 185)
        XCTAssertEqual(Set(messages.map(\.id)).count, 185)
        XCTAssertEqual(messages.first?.content, "fixture 0")
        XCTAssertEqual(messages.last?.content, "fixture 184")
        XCTAssertFalse(store.hasOlderMessages(threadID: thread.id))
    }

    func testFirstMessageRenameKeepsDirectThreadsAndProjectRoomsSeparate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-rename-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try makeCore(root: root, databaseURL: root.appendingPathComponent("rename.sqlite"))
        let project = try await core.createProject(CreateProjectRequest(name: "Rename", rootPath: root.path))
        let store = AppStore(runtimeCore: core)
        let bot = try XCTUnwrap(store.bots.first { $0.engineID == .codex })
        await store.createDirectThread(for: bot, workingDirectory: root.path)
        let direct = try XCTUnwrap(store.selectedThreadID)
        await store.renameThread(id: direct, newTitle: "新会话")
        await store.renameThread(id: direct, newTitle: "1")
        XCTAssertEqual(store.directThreads(for: bot).map(\.id), [direct])
        XCTAssertEqual(store.selectedThread?.title, "1")
        await store.createNewThread(in: project.id)
        let room = try XCTUnwrap(store.selectedThreadID)
        await store.renameThread(id: room, newTitle: bot.name)
        XCTAssertFalse(store.isDirectBotThread(try XCTUnwrap(store.selectedThread)))
        store.threads = try await core.listThreads()
        XCTAssertEqual(store.directThreads(for: bot).map(\.id), [direct])
    }

    func testProjectRoomStartsFullAndRemovalsSurviveHistoryAndReselection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-room-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try makeCore(root: root, databaseURL: root.appendingPathComponent("room.sqlite"))
        let project = try await core.createProject(CreateProjectRequest(name: "Room", rootPath: root.path))
        let store = AppStore(runtimeCore: core)
        store.activeEngineID = .codex
        await store.createNewThread(in: project.id)
        let id = try XCTUnwrap(store.selectedThreadID)
        let saved = try await core.dumpWorkspaceState()
        XCTAssertEqual(saved.threadParticipants[id], EngineID.allCases.map(\.rawValue).sorted())
        XCTAssertEqual(Set(store.roomMembers(for: id)), Set(EngineID.allCases))
        store.messagesByThread[id] = [PrototypeMessage(role: .assistant, authorName: "Claude", engineID: .claude, content: "Earlier reply")]
        store.engines = EngineID.allCases.map { EngineRecord(id: $0, displayName: $0.displayName, status: .ready) }
        store.liveQuotas = [EngineQuotaInfo(engineID: .antigravity, remainingRatio: 0, isExhausted: true)]
        await store.toggleRoomMember(.codex, in: id)
        await store.toggleRoomMember(.claude, in: id)
        await store.syncFromAuthoritativeState()
        await store.handleSidebarSelectionChange(.thread(id))
        XCTAssertEqual(Set(store.roomMembers(for: id)), [.dsh, .workbuddy, .antigravity])
        XCTAssertEqual(store.activeEngineID, .dsh, "Skip the exhausted member when picking a replacement")
        for engine in store.roomMembers(for: id) { await store.toggleRoomMember(engine, in: id) }
        XCTAssertEqual(store.roomMembers(for: id).count, 1)
        await store.ensureRoomMembers(EngineID.allCases, in: id)
        let restored = try await core.dumpWorkspaceState()
        XCTAssertEqual(restored.threadParticipants[id], saved.threadParticipants[id])
        let legacy = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Legacy", engineID: .claude))
        store.threads.append(legacy)
        XCTAssertEqual(store.roomMembers(for: legacy.id), [.claude])
        let direct = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Direct", engineID: .codex, worktreePath: "__direct_bot__"))
        let state = try await core.dumpWorkspaceState()
        XCTAssertNil(state.threadParticipants[direct.id])
        XCTAssertTrue(store.isDirectBotThread(direct))
    }

    func testModelChoiceReachesDirectAndParallelCLIWithoutLeakingAcrossThreads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-model-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("model.sqlite").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        var environment: [String: String] = [:]
        for engine in [EngineID.codex, .claude] {
            let file = root.appendingPathComponent(engine.rawValue)
            let script = """
            #!/bin/sh
            printf '%s\\n' "$@" > "$0.args"
            echo '{"type":"item.completed","item":{"type":"agent_message","text":"implementation ready"}}'
            echo '{"type":"result","result":"review ready","session_id":"fixture"}'
            """
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            environment[engine.envOverrideKey] = file.path
        }
        let core = try RitaRuntimeCore(config: config, prober: EngineProber(environment: environment, homeDirectory: root.path))
        let project = try await core.createProject(CreateProjectRequest(name: "Models", rootPath: root.path))
        let store = AppStore(runtimeCore: core)
        store.projects = [project]
        store.selectedProjectID = project.id
        let bot = try XCTUnwrap(store.bots.first { $0.engineID == .claude })
        await store.createDirectThread(for: bot, workingDirectory: root.path)
        let direct = try XCTUnwrap(store.selectedThreadID)
        func send(_ text: String) async throws {
            store.composerText = text
            await store.sendMessage()
            for _ in 0..<200 where store.isStreaming { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(store.isStreaming)
        }
        func args(_ engine: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(engine + ".args"), encoding: .utf8)
        }
        for model in ["first-model", "second-model"] {
            let saved = await store.setModels([bot.id: model], threadID: direct)
            XCTAssertTrue(saved)
            try await send("hello")
            let captured = try args("claude")
            XCTAssertTrue(captured.contains("--model\n\(model)\n"))
            XCTAssertFalse(captured.contains("--resume"))
        }
        await store.createNewThread(in: project.id)
        let room = try XCTUnwrap(store.selectedThreadID)
        XCTAssertNil(store.modelOverride(threadID: room, botID: bot.id))
        let saved = await store.setModels([bot.id: "room-claude", "engine:codex": "room-codex"], threadID: room)
        XCTAssertTrue(saved)
        let invalid = await store.setModels([bot.id: "bad-change", "engine:codex": "-invalid"], threadID: room)
        XCTAssertFalse(invalid)
        await store.syncFromAuthoritativeState()
        store.attachFile(path: root.appendingPathComponent("context.txt").path)
        try await send("@Codex @Claude hello")
        for engine in ["codex", "claude"] {
            XCTAssertTrue(try args(engine).contains("context.txt"))
        }
        XCTAssertTrue(try args("codex").contains("-m\nroom-codex\n"))
        XCTAssertTrue(try args("claude").contains("--model\nroom-claude\n"))
        XCTAssertEqual(store.model(threadID: direct, botID: bot.id), "second-model")
        for name in ["codex.args", "claude.args"] {
            try FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        try await send("开发登录模块，Codex 开发，Claude Code 审阅")
        XCTAssertNotNil(store.currentThreadRelay)
        XCTAssertTrue(try args("codex").contains("-m\nroom-codex\n"))
        XCTAssertTrue(try args("claude").contains("--model\nroom-claude\n"))
        await store.reloadThreadMessages(threadID: room)
        let authors = store.currentMessages.filter { $0.role == .assistant }.compactMap(\.engineID)
        XCTAssertEqual(authors.suffix(2), [.codex, .claude])
        let latest = try await core.store.latestRelayRuns()
        XCTAssertEqual(latest[room]?.id, store.currentThreadRelay?.id)
        _ = await store.setModels([bot.id: ""], threadID: room)
        XCTAssertNil(store.model(threadID: room, botID: bot.id))
    }

    func testHistoryRestoresAPISpeakerAcrossPagesAndLeavesUnknownRoomsNeutral() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-author-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try makeCore(root: root, databaseURL: root.appendingPathComponent("history.sqlite"))
        let project = try await core.createProject(CreateProjectRequest(name: "Authors", rootPath: root.path))
        let room = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Room", engineID: .codex))
        let run = try await core.insertRun(RunRecord(id: "api-run", threadID: room.id, targetKind: "api_bot",
                                                     targetID: "review", status: .completed))
        _ = try await core.insertMessage(MessageRecord(threadID: room.id, role: .assistant, content: "review",
                                                      runID: run.id, createdAt: Date(timeIntervalSince1970: 1_700_000_000)))
        for i in 0..<160 {
            _ = try await core.insertMessage(MessageRecord(threadID: room.id, role: .assistant, content: "\(i)"))
        }
        let store = AppStore(runtimeCore: core)
        store.threads = [room]
        store.apiBots = [APIBotRecord(id: "review", name: "Reviewer", baseURL: "https://example.invalid", keychainAccount: "fixture")]
        await store.reloadThreadMessages(threadID: room.id)
        XCTAssertEqual(store.messagesByThread[room.id]?.first?.authorName, "Agent")
        await store.loadOlderMessages(threadID: room.id)
        let first = try XCTUnwrap(store.messagesByThread[room.id]?.first)
        XCTAssertEqual(first.authorName, "Reviewer")
        XCTAssertEqual(first.authorKey, "api:review")
        XCTAssertNil(first.engineID)
    }

    func testBalanceRefreshUsesCacheUnlessExplicitlyRefreshed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-refresh-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try makeCore(root: root, databaseURL: root.appendingPathComponent("usage.sqlite"))
        let store = AppStore(runtimeCore: core)
        try await core.recordWorkBuddyCredits(8)
        await store.refreshBalances()
        try await core.recordWorkBuddyCredits(7)
        await store.refreshBalances()
        XCTAssertEqual(store.providerBalances["engine:workbuddy"]?.remaining, 8)
        await store.refreshBalances(force: true)
        XCTAssertEqual(store.providerBalances["engine:workbuddy"]?.remaining, 7)
    }

    private func makeCore(root: URL, databaseURL: URL) throws -> RitaRuntimeCore {
        try RitaRuntimeCore(config: RuntimeConfig(
            dataDir: root,
            dbPath: databaseURL.path,
            socketPath: nil,
            tcpAddress: nil,
            authToken: "offline-history-test"
        ))
    }

    private func renameMessagesTable(of databaseURL: URL, to name: String) -> Int32 {
        var database: OpaquePointer?
        let openStatus = sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil)
        guard openStatus == SQLITE_OK else {
            if let database { sqlite3_close(database) }
            return openStatus
        }
        defer { sqlite3_close(database) }
        let currentName = name == "messages" ? "messages_unavailable" : "messages"
        return sqlite3_exec(database, "ALTER TABLE \(currentName) RENAME TO \(name)", nil, nil, nil)
    }
}
