import Foundation
import AppKit
import RitaProtocol
import RitaRuntime
import SQLite3
import XCTest
@testable import RitaApp

@MainActor
final class AppStoreHistoryTests: XCTestCase {
    func testRelayTimeoutKeepsPartialTextButDropsStaleReplies() {
        let action = RelayNextAction.waitForUser(question: "timeout", stopReason: .timedOut)
        let partial = AppStore.relayDisplayOutput("", streamed: "partial", stop: .timedOut, action: action)
        XCTAssertTrue(partial.hasSuffix("\n\npartial"))
        XCTAssertEqual(AppStore.relayDisplayOutput("", streamed: "  ", stop: .timedOut, action: action), "")
        XCTAssertEqual(AppStore.relayDisplayOutput("old", streamed: "old", stop: .timedOut, action: .discardStale), "")
    }

    func testTranscriptHidesRelayEventsOnly() {
        let text = "↳ 接力已暂停等待你指示：需要确认"
        let first = PrototypeMessage(role: .system, authorName: "Rita", content: text)
        let last = PrototypeMessage(role: .system, authorName: "Rita", content: text)
        let user = PrototypeMessage(role: .user, authorName: "", content: text)
        let unrelated = PrototypeMessage(role: .system, authorName: "Rita", content: "File unavailable")
        let rows = ConversationView.transcript([first, last, user, first, unrelated])
        XCTAssertEqual(rows.map(\.id), [user.id, unrelated.id])
    }

    func testImagePasteShortcutsPreserveDraftAndSelection() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 150),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = AttachmentTextView()
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(view))
        view.string = "保留草稿"
        view.setSelectedRange(NSRange(location: 2, length: 0))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore()
        let image = try XCTUnwrap(NSImage(systemSymbolName: "doc", accessibilityDescription: nil)?.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: image))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        item.setData(image, forType: .tiff)
        let file = NSPasteboardItem()
        file.setString(root.appendingPathComponent("test.md").absoluteString, forType: .fileURL)
        XCTAssertTrue(board.writeObjects([item, file]))
        view.onPaste = { _ in store.pasteAttachments(board, directory: root) }
        for (flags, key) in [(NSEvent.ModifierFlags.control, "v"), (.command, "v"), (.control, "\u{16}")] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: 9))
            if key == "v" { XCTAssertTrue(view.performKeyEquivalent(with: event)) }
            else { view.keyDown(with: event) }
            XCTAssertEqual(view.string, "保留草稿")
            XCTAssertEqual(view.selectedRange().location, 2)
            XCTAssertEqual(store.pendingAttachments.count, 2)
            let attachment = try XCTUnwrap(store.pendingAttachments.first(where: \.isImage))
            XCTAssertTrue(attachment.isImage)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: attachment.path)), png)
            store.removePendingAttachment(id: attachment.id)
            XCTAssertEqual(store.pendingAttachments.count, 1)
        }
    }

    func testClipboardAttachmentsAndHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try makeCore(root: root, databaseURL: root.appendingPathComponent("history.db"))
        let project = try await core.createProject(CreateProjectRequest(name: "P", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Chat"))
        let store = AppStore(runtimeCore: core)
        store.threads = [thread]
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("normal text", forType: .string)
        XCTAssertFalse(store.pasteAttachments(board, directory: root))
        board.clearContents()
        let files = ["A B.md", "附件.unknown"].map { root.appendingPathComponent($0) }
        for url in files { try Data().write(to: url) }
        XCTAssertTrue(board.writeObjects(files as [NSURL]))
        for _ in 0..<2 { XCTAssertTrue(store.pasteAttachments(board, directory: root)) }
        XCTAssertEqual(store.pendingAttachments.count, 2)
        board.clearContents()
        let data = try XCTUnwrap(NSImage(systemSymbolName: "doc", accessibilityDescription: nil)?.tiffRepresentation)
        board.setData(data, forType: .tiff)
        XCTAssertTrue(store.pasteAttachments(board, directory: root))
        let paths = store.pendingAttachments.map(\.path)
        XCTAssertEqual(paths.count, 3)
        XCTAssertTrue(store.pendingAttachments.last?.isImage == true)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(paths.last))), data)
        let msg = try await core.insertMessage(MessageRecord(threadID: thread.id, role: .user, content: "", attachmentPaths: paths))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(msg), as: UTF8.self).contains("unknown"))
        let hits = try await store.searchMessages("附件.unknown")
        XCTAssertEqual(hits.map(\.id), [msg.id])
        XCTAssertEqual(hits.first?.snippet, "附件.unknown")
        await store.revealMessage(msg.id, in: thread.id)
        XCTAssertEqual(store.currentMessages.first?.attachments.map(\.path), paths)
        store.previewFile(files[0])
        XCTAssertTrue(store.showInspector)
        XCTAssertEqual(store.previewFileURL, files[0])
    }

    func testGlobalHistorySearchAndScopedMerge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try makeCore(root: root, databaseURL: root.appendingPathComponent("history.db"))
        let project = try await core.createProject(CreateProjectRequest(name: "Project", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Direct", engineID: .codex, botID: "engine:codex"))
        let other = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Other"))
        for n in 0..<185 {
            _ = try await core.insertMessage(MessageRecord(id: "m-\(n)", threadID: thread.id, role: .user,
                content: n == 0 ? "早期 Rita 100%_测试" : "later", createdAt: Date(timeIntervalSince1970: Double(1700000000+n))))
        }
        _ = try await core.insertMessage(MessageRecord(threadID: other.id, role: .assistant, content: "RITA 100X"))
        let store = AppStore(runtimeCore: core)
        store.threads = [thread, other]
        let hits = try await store.searchMessages("  %_测试 ")
        XCTAssertEqual(hits.map(\.id), ["m-0"])
        let more = try await store.searchMessages("rita")
        XCTAssertEqual(Set(more.map(\.threadID)), [thread.id, other.id])
        let limited = try await store.searchMessages("later")
        XCTAssertEqual(limited.count, 30)
        await store.revealMessage("m-0", in: thread.id)
        XCTAssertEqual(store.searchTargetID, "m-0")
        XCTAssertEqual(store.currentMessages.first?.id, "m-0")
        var relay = RelayRunRecord(threadID: thread.id, projectID: project.id, goal: "test", participants: [],
                                   status: .waitingUser, worktreePath: root.path, branchName: "test")
        store.activeRelayByThread[thread.id] = relay
        XCTAssertFalse(store.canMergeRelay)
        relay.status = .done
        store.activeRelayByThread[thread.id] = relay
        XCTAssertTrue(store.canMergeRelay)
        await store.handleSidebarSelectionChange(.thread(other.id))
        XCTAssertNil(store.searchTargetID)
        XCTAssertFalse(store.canMergeRelay)
    }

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
        XCTAssertEqual(store.messagesByThread[thread.id]?.count, 30)
        XCTAssertTrue(store.hasOlderMessages(threadID: thread.id))

        XCTAssertEqual(renameMessagesTable(of: databaseURL, to: "messages_unavailable"), SQLITE_OK)
        await store.loadOlderMessages(threadID: thread.id)
        XCTAssertTrue(store.hasOlderMessages(threadID: thread.id), "分页失败不能把重试游标丢掉")
        XCTAssertNotNil(store.lastErrorMessage)
        XCTAssertEqual(store.messagesByThread[thread.id]?.count, 30)

        XCTAssertEqual(renameMessagesTable(of: databaseURL, to: "messages"), SQLITE_OK)
        await store.loadOlderMessages(threadID: thread.id)
        let messages = store.messagesByThread[thread.id] ?? []
        XCTAssertEqual(messages.count, 185)
        XCTAssertEqual(Set(messages.map(\.id)).count, 185)
        XCTAssertEqual(messages.first?.content, "fixture 0")
        XCTAssertEqual(messages.last?.content, "fixture 184")
        _ = try await core.insertMessage(MessageRecord(
            id: "message-185", threadID: thread.id, role: .assistant, content: "fixture 185", createdAt: timestamp
        ))
        await store.reloadThreadMessages(threadID: thread.id)
        XCTAssertEqual(store.messagesByThread[thread.id]?.map(\.content), (0...185).map { "fixture \($0)" })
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
        XCTAssertEqual(store.latestDirectThread(for: bot)?.id, direct)
        XCTAssertEqual(store.selectedThread?.title, "1")
        await store.createNewThread(in: project.id)
        let room = try XCTUnwrap(store.selectedThreadID)
        await store.renameThread(id: room, newTitle: bot.name)
        XCTAssertFalse(store.isDirectBotThread(try XCTUnwrap(store.selectedThread)))
        store.threads = try await core.listThreads()
        XCTAssertEqual(store.directThreads(for: bot).map(\.id), [direct])
        XCTAssertEqual(store.latestDirectThread(for: bot)?.id, direct)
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
        XCTAssertEqual(saved.threadParticipants[id], EngineID.allCases.map(\.rawValue))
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
        XCTAssertEqual(restored.threadParticipants[id], ["workbuddy","codex","claude","antigravity","dsh"])
        await store.createNewThread(in: project.id)
        let other = try XCTUnwrap(store.selectedThreadID)
        await store.moveMember(.dsh, onto: .workbuddy, in: id)
        let fresh = AppStore(runtimeCore: core)
        await fresh.syncFromAuthoritativeState()
        XCTAssertEqual(fresh.roomMembers(for: id), [.dsh,.workbuddy,.codex,.claude,.antigravity])
        XCTAssertEqual(fresh.roomMembers(for: other), EngineID.allCases)
        fresh.engines = [EngineID.claude,.codex,.workbuddy].map { EngineRecord(id: $0, displayName: $0.displayName, status: .ready) }
        XCTAssertEqual(fresh.collaborationRoute("按照记忆发版", in: id).parallel, [.workbuddy])
        XCTAssertEqual(fresh.collaborationRoute("帮我看一下项目", in: other).parallel, [.codex])
        XCTAssertEqual(fresh.collaborationRoute("前 3 个修复问题", in: id).parallel, [.workbuddy,.codex,.claude])
        XCTAssertEqual(fresh.collaborationRoute("请前三个按照记忆发版", in: id).parallel, [.workbuddy,.codex,.claude])
        XCTAssertEqual(fresh.collaborationRoute("分析前三个文件", in: id).parallel, [.workbuddy])
        XCTAssertEqual(fresh.collaborationRoute("@Claude 按记忆发版", in: id).parallel, [.claude])
        let review = fresh.collaborationRoute("@Claude Code @Codex 请只读复核配对、签名和记忆修复", in: id)
        XCTAssertNil(review.plan)
        XCTAssertEqual(review.parallel, [.claude, .codex])
        fresh.engines.append(EngineRecord(id: .dsh, displayName: "DSH", status: .ready))
        XCTAssertEqual(fresh.collaborationRoute("查一下", in: id).parallel, [.dsh])
        let legacy = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Legacy", engineID: .claude))
        store.threads.append(legacy)
        XCTAssertEqual(store.roomMembers(for: legacy.id), [.claude])
        let direct = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Direct", engineID: .codex, worktreePath: "__direct_bot__"))
        let state = try await core.dumpWorkspaceState()
        XCTAssertNil(state.threadParticipants[direct.id])
        XCTAssertTrue(store.isDirectBotThread(direct))
    }

    func testAPILocalToolModesPersistPerAgent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let core = try makeCore(root: root, databaseURL: root.appendingPathComponent("room.sqlite"))
        let store = AppStore(runtimeCore: core, panelDefaults: defaults)
        let saved = await store.createAPIBot(name: "Fixture", baseURL: "https://example.invalid", apiProtocol: .responses,
            defaultModel: "test", apiKey: nil)
        XCTAssertTrue(saved)
        let id = try XCTUnwrap(store.apiBots.first?.id)
        XCTAssertEqual(store.apiAccess(id).mode, .chat)
        for mode in [APIToolPolicy.Mode.ask, .automatic, .chat] {
            var access = APIToolPolicy()
            access.mode = mode
            let ok = await store.updateAPIBot(id, model: "test", avatar: nil, access: access)
            XCTAssertTrue(ok)
            let restored = AppStore(runtimeCore: core, panelDefaults: defaults)
            XCTAssertEqual(restored.apiAccess(id).mode, mode)
            XCTAssertEqual(restored.apiAccess("another").mode, .chat)
        }
    }

    func testCustomAPIRoomMembershipAndModel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try makeCore(root: root, databaseURL: root.appendingPathComponent("room.sqlite"))
        let project = try await core.createProject(CreateProjectRequest(name: "Room", rootPath: root.path))
        let store = AppStore(runtimeCore: core)
        let saved = await store.createAPIBot(name: "Example", baseURL: "https://example.invalid", apiProtocol: .responses,
            defaultModel: "first", apiKey: nil, discoveredModels: ["first", "next"])
        XCTAssertTrue(saved)
        let bot = try XCTUnwrap(store.bots.first { $0.name == "Example" })
        let apiID = try XCTUnwrap(bot.apiBotID)
        await store.createNewThread(in: project.id)
        let id = try XCTUnwrap(store.selectedThreadID)
        XCTAssertFalse(store.isRoomMember(bot, in: id))
        XCTAssertTrue(store.allMentionBots("@所有人", in: id).isEmpty)
        await store.toggleRoomAPI(bot, in: id)
        XCTAssertEqual(store.allMentionBots("@所有人", in: id), [bot])
        XCTAssertTrue(store.allMentionBots("@Claude", in: id).isEmpty)
        await store.toggleRoomMember(.claude, in: id)
        await store.syncFromAuthoritativeState()
        XCTAssertTrue(store.isRoomMember(bot, in: id))
        let changed = await store.setModels([bot.id: "invalid"], threadID: id)
        XCTAssertFalse(changed)
        XCTAssertEqual(store.model(threadID: id, botID: bot.id, hint: "invalid"), "first")
        let updated = await store.updateAPIBot(apiID, model: "next", avatar: nil)
        XCTAssertTrue(updated)
        XCTAssertEqual(store.model(threadID: id, botID: bot.id), "next")
        await store.toggleRoomAPI(bot, in: id)
        XCTAssertFalse(store.isRoomMember(bot, in: id))
    }

    func testParallelRestrictionsRequireExplicitInstruction() {
        XCTAssertFalse(BotPermissionMode.requiresReadOnly("大家检查一下，跑测试"))
        XCTAssertTrue(BotPermissionMode.requiresReadOnly("只读复核，不能修改"))
        XCTAssertTrue(BotPermissionMode.requiresReadOnly("不调用工具"))
    }

    func testAPIMenuUsesOnlyThisBotsDiscoveredModels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try makeCore(root: root, databaseURL: root.appendingPathComponent("models.db"))
        let store = AppStore(runtimeCore: core)
        for name in ["one", "two"] {
            let saved = await store.createAPIBot(name: name, baseURL: "https://example.invalid", apiProtocol: .responses,
                defaultModel: name, apiKey: nil, discoveredModels: [name, name + "-extra", "", "__pending__"])
            XCTAssertTrue(saved)
        }
        for name in ["one", "two"] {
            let bot = try XCTUnwrap(store.bots.first { $0.name == name })
            let choices = await store.modelChoices(for: bot)
            XCTAssertEqual(choices, [name, name + "-extra"])
        }
    }

    func testModelChoiceReachesDirectAndParallelCLIWithoutLeakingAcrossThreads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-model-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("model.sqlite").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        var environment: [String: String] = [:]
        for engine in [EngineID.codex, .claude, .antigravity, .workbuddy] {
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
        let persisted = try XCTUnwrap(store.threads.first { $0.id == direct })
        let choice = try await core.store.preferredModel(thread: persisted, participant: bot.id)
        XCTAssertEqual(choice, "second-model")
        _ = try await core.insertMessage(MessageRecord(threadID: direct, role: .system, content: "do-not-send"))
        try await send("next")
        let resumed = try args("claude")
        XCTAssertTrue(resumed.contains("--dangerously-skip-permissions"))
        XCTAssertTrue(resumed.hasPrefix("-p\nnext\n"))
        XCTAssertTrue(resumed.contains("--resume\nfixture\n"))
        XCTAssertFalse(resumed.contains("do-not-send"))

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
        XCTAssertTrue(try args("codex").contains("--dangerously-bypass-approvals-and-sandbox"))
        XCTAssertTrue(try args("claude").contains("--dangerously-skip-permissions"))
        for engine in ["codex", "claude"] {
            XCTAssertTrue(try args(engine).contains("context.txt"))
            XCTAssertFalse(try args(engine).contains("请直接独立回答"))
        }
        XCTAssertTrue(try args("codex").contains("-m\nroom-codex\n"))
        XCTAssertTrue(try args("claude").contains("--model\nroom-claude\n"))
        XCTAssertEqual(store.model(threadID: direct, botID: bot.id), "second-model")
        for name in ["codex.args", "claude.args"] {
            try FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        try await send("开发登录模块，Codex 开发，Opus 审阅")
        XCTAssertEqual(store.currentThreadRelay?.participants.last?.modelHint, "opus")
        XCTAssertNotNil(store.currentThreadRelay)
        XCTAssertTrue(try args("codex").contains("-m\nroom-codex\n"))
        XCTAssertTrue(try args("claude").contains("--model\nroom-claude\n"))
        await store.reloadThreadMessages(threadID: room)
        let authors = store.currentMessages.filter { $0.role == .assistant }.compactMap(\.engineID)
        XCTAssertEqual(authors.suffix(3), [.codex, .claude, .claude])
        let latest = try await core.store.latestRelayRuns()
        XCTAssertEqual(latest[room]?.id, store.currentThreadRelay?.id)
        _ = await store.setModels([bot.id: ""], threadID: room)
        XCTAssertNil(store.model(threadID: room, botID: bot.id))
        for engine in [EngineID.antigravity, .workbuddy] {
            let member = try XCTUnwrap(store.bots.first { $0.engineID == engine })
            await store.createDirectThread(for: member, workingDirectory: root.path)
            let id = try XCTUnwrap(store.selectedThreadID)
            for model in ["model-a", "model-b"] {
                let saved = await store.setModels([member.id: model], threadID: id)
                XCTAssertTrue(saved)
                try await send("hello")
                let captured = try args(engine.rawValue)
                XCTAssertTrue(captured.contains("--model\n\(model)\n"))
                XCTAssertFalse(captured.contains("--resume"))
            }
        }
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

    func testPipelineVerificationSurvivesReloadOutsideModelHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let plugin = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("plugins/artifact-check")
        let folder = root.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: plugin, to: folder.appendingPathComponent("artifact-check"))
        let engine = root.appendingPathComponent("writer")
        try "#!/bin/sh\necho generated\n".write(to: engine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let core = try RitaRuntimeCore(config: config, prober: EngineProber(environment: ["RITA_CLI_DSH_PATH": engine.path]))
        _ = await core.discoverPlugins(projectRoot: root.path)
        _ = try await core.setPluginEnabled(id: "artifact-check", enabled: true)
        let spec = PipelineConfig(workingDirectory: root.path, isolation: .inPlace,
            verify: PipelineVerification(plugin: "artifact-check", tool: "json_object", artifact: "result.json"),
            steps: [PipelineStep(engine: .dsh, prompt: "write")])
        let file = root.appendingPathComponent("result.json")
        let outside = root.appendingPathComponent("other.json")
        try Data(#"{"valid":true}"#.utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        do {
            _ = try await PipelineRunner.executeWithRecord(core: core, config: spec) { _ in }
            XCTFail("A symlink cannot be a deliverable")
        } catch PipelineError.stepFailed { }
        let runs = try await core.store.listPipelineRuns()
        let pending = try XCTUnwrap(runs.first)
        XCTAssertEqual(pending.status, .needsHuman)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: outside, to: file)
        _ = try await PipelineRunner.resume(core: core, runID: pending.id) { _ in }
        let store = AppStore(runtimeCore: core)
        store.threads = try await core.listThreads()
        await store.reloadThreadMessages(threadID: pending.threadID)
        let messages = try XCTUnwrap(store.messagesByThread[pending.threadID])
        XCTAssertEqual(messages.map(\.role), [.assistant, .system, .system])
        XCTAssertEqual(messages.first?.engineID, .dsh)
        XCTAssertTrue(messages.last?.content.contains("artifact-check.json_object") == true)
        let history = try await core.store.chatHistory(threadID: pending.threadID)
        XCTAssertEqual(history.map(\.role), [.assistant])
    }

    func testBalanceRefreshUsesCacheUnlessExplicitlyRefreshed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-refresh-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try makeCore(root: root, databaseURL: root.appendingPathComponent("usage.sqlite"))
        let store = AppStore(runtimeCore: core)
        try await core.recordWorkBuddyCredits(8)
        await store.refreshBalances()
        try await core.recordWorkBuddyCredits(7, synced: true)
        await store.refreshBalances()
        XCTAssertEqual(store.providerBalances["engine:workbuddy"]?.remaining, 8)
        await store.refreshBalances(force: true)
        XCTAssertEqual(store.providerBalances["engine:workbuddy"]?.remaining, 7)
        XCTAssertEqual(store.providerBalances["engine:workbuddy"]?.source, "WorkBuddy")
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
