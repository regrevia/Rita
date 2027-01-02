import Foundation
import RitaProtocol
import RitaRuntime
import XCTest
@testable import RitaApp

@MainActor
final class AppStoreCancellationTests: XCTestCase {
    func testAllMentionNarrationDoesNotSerializeTheTeam() async throws {
        let f = try await makeStore()
        let team: [EngineID] = [.codex, .claude, .dsh]
        f.store.threadParticipants[f.thread.id] = team.map(\.rawValue)
        f.store.engines = team.map { EngineRecord(id: $0, displayName: $0.displayName, status: .ready) }
        XCTAssertEqual(f.store.collaborationRoute("@所有人 保存素材，然后我去剪辑的时候就可以用了，值得做吗", in: f.thread.id).parallel, team)
        XCTAssertTrue(RelayLifecycle.requiresSequence("先由 Codex 开发，然后由 Claude 审阅"))
    }

    func testFiveMobileSlots() async throws {
        let hub = MobileDevices { DeviceLink(slot: $0, persist: { _ in true }) }
        XCTAssertEqual(hub.links.map(\.slot), [0, 1, 2, 3, 4])
        XCTAssertNil(hub.begin())
        await hub.restoreFromDisk(interactive: true)
        XCTAssertTrue(hub.canAdd)
    }

    func testFiveMobileRelay() async throws {
        guard ProcessInfo.processInfo.environment["RITA_TEST_RELAY"] == "1" else {
            throw XCTSkip("Requires local relay on port 29717")
        }
        let endpoint = try XCTUnwrap(URL(string: "ws://127.0.0.1:29717/link"))
        let hub = MobileDevices { DeviceLink(slot: $0, endpoint: endpoint, persist: { _ in true }) }
        await hub.restoreFromDisk(interactive: true)
        let clients = hub.links.map { _ in DeviceLink(endpoint: endpoint, side: "phone", persist: { _ in true }) }
        defer { hub.suspend(); clients.forEach { $0.suspend() } }
        for (link, client) in zip(hub.links, clients) {
            link.handler = { [weak hub, weak link] cmd in
                let packet = MobilePacket(action: "state", threadID: "chat", title: cmd.prompt, busy: cmd.action == "send")
                await hub?.publish(packet, skipUnchanged: false, source: link, broadcast: cmd.action != "sync")
            }
            let key = try XCTUnwrap(hub.begin())
            XCTAssertNil(hub.begin())
            client.begin(key)
            let connected = await waitUntil { client.connected }
            guard connected else { return XCTFail("Pairing failed") }
            XCTAssertEqual(client.state?.deviceNumber, link.slot + 1)
        }
        XCTAssertNil(hub.begin())
        await clients[2].request("send", text: "shared")
        let synced = await waitUntil { clients.allSatisfy { $0.state?.title == "shared" && $0.state?.busy == true } }
        XCTAssertTrue(synced)
        var snapshot = MobilePacket(action: "state", threadID: "chat", lines: (0..<6).map {
            MobileLine(id: String($0), author: "Agent", text: "initial", mine: false)
        })
        await hub.publish(snapshot, skipUnchanged: true)
        for i in 1...5 {
            snapshot.lines[i] = MobileLine(id: String(i), author: "Agent", text: "reply-\(i)", mine: false)
        }
        await hub.publish(snapshot, skipUnchanged: true)
        let received = await waitUntil { clients.allSatisfy { $0.state?.lines == snapshot.lines } }
        XCTAssertTrue(received)
        snapshot.projects = [PhoneProject(id: "p", title: "Project", chats: [PhonePanel(id: "chat", title: "Room")])]
        await hub.publish(snapshot, skipUnchanged: true)
        snapshot.threadID = nil
        snapshot.lines = []
        snapshot.projects = []
        await hub.publish(snapshot, skipUnchanged: true)
        snapshot.projects = nil
        snapshot.title = "Choose a chat"
        await hub.publish(snapshot, skipUnchanged: true)
        let cleared = await waitUntil {
            clients.allSatisfy { $0.state?.title == "Choose a chat" && $0.state?.projects == [] && $0.state?.threadID == nil && $0.state?.lines == [] }
        }
        XCTAssertTrue(cleared)
        await hub.links[1].unpair()
        let removed = await waitUntil { !clients[1].paired }
        XCTAssertTrue(removed)
        XCTAssertEqual(hub.devices.map(\.slot), [0, 2, 3, 4])
        XCTAssertTrue(hub.devices.allSatisfy(\.connected))
        clients[1].begin(try XCTUnwrap(hub.begin()))
        let rejoined = await waitUntil { clients[1].connected }
        XCTAssertTrue(rejoined)
        XCTAssertNil(hub.begin())
    }

    func testMobileParallelUpdatesRequireMatchingRowsAndRevision() throws {
        let lines = (0..<5).map { MobileLine(id: String($0), author: "Agent", text: "old", mine: false) }
        let base = MobilePacket(action: "state", revision: 10, threadID: "room", lines: lines)
        var next = base
        next.revision = 11
        for i in [0, 3] { next.lines[i] = MobileLine(id: String(i), author: "Agent", text: "new", mine: false) }
        XCTAssertEqual(next.compacted(after: base), next)
        let patch = next.compacted(after: base, multi: true)
        XCTAssertEqual(patch.changedIndices, [0, 3])
        XCTAssertEqual(try patch.expanded(after: base), next)
        XCTAssertThrowsError(try patch.expanded(after: next))
        for indices in [[0], [0, 0], [-1, 3], [0, 5], [3, 0], [1, 3]] {
            var bad = patch
            bad.changedIndices = indices
            XCTAssertThrowsError(try bad.expanded(after: base))
        }
        next.lines.swapAt(1, 2)
        XCTAssertEqual(next.compacted(after: base, multi: true), next)
    }

    func testMobilePreviewCountsVisibleRowsAndPreservesInterruptedText() throws {
        var messages = (0..<32).map { PrototypeMessage(role: .user, authorName: "Me", content: String($0)) }
        messages.append(PrototypeMessage(role: .system, authorName: "system", content: "hidden"))
        messages.append(PrototypeMessage(role: .assistant, authorName: "Agent", content: ""))
        messages.append(PrototypeMessage(role: .assistant, authorName: "Agent", content: "partial", errorText: "private error"))
        let lines = AppStore.mobileLines(messages)
        XCTAssertEqual(lines.count, 32)
        XCTAssertEqual(lines.first?.text, "1")
        let last = try XCTUnwrap(lines.last)
        XCTAssertEqual(last.bodyText, "partial")
        XCTAssertNotNil(last.warning)
        XCTAssertFalse(last.text.contains("private error"))
        XCTAssertTrue(last.text.hasSuffix(try XCTUnwrap(last.warning)))
        messages[messages.count - 1].content = ""
        XCTAssertEqual(AppStore.mobileLines(messages).last?.bodyText, "")
    }

    func testMobileClippingKeepsValidUnicode() {
        let tail = String(repeating: "x", count: 5999)
        XCTAssertEqual(MobileLine.preview("中" + tail), "…" + tail)
        XCTAssertEqual(MobileLine.preview("🐟" + tail), "…" + tail)
        XCTAssertEqual(MobileLine.preview("a" + tail), "a" + tail)
    }

    func testMobileActionsStayWithDisplayedChatAndStream() {
        let displayed = MobilePacket(action: "state", revision: 1, threadID: "one")
        var current = displayed
        current.revision = 2
        XCTAssertTrue(current.acceptsAction(from: displayed))
        current.threadID = "two"
        XCTAssertFalse(current.acceptsAction(from: displayed))
        current.threadID = "one"
        current.ticket = UUID().uuidString
        XCTAssertFalse(current.acceptsAction(from: displayed))
    }

    func testMobileStreamingOnlyReplacesTheMatchingLastLine() throws {
        let lines = (0...31).map { MobileLine(id: String($0), author: "agent", text: String(repeating: "x", count: 5000), mine: false) }
        let base = MobilePacket(action: "state", revision: 1, threadID: "t", lines: lines, icons: ["Codex": Data([1])])
        XCTAssertEqual(try JSONDecoder().decode(MobilePacket.self, from: JSONEncoder().encode(base)).icons, base.icons)
        var next = base
        next.revision = 2
        next.icons = nil
        next.lines[31] = MobileLine(id: "31", author: "agent", text: "new", mine: false)
        let tail = next.compacted(after: base)
        XCTAssertEqual(tail.lines.count, 1)
        XCTAssertNil(tail.icons)
        XCTAssertEqual(try tail.expanded(after: base), next)
        XCTAssertThrowsError(try tail.expanded(after: next))
        next.threadID = "other"
        XCTAssertNil(next.compacted(after: base).baseRevision)
        next.threadID = "t"
        next.lines.removeFirst()
        XCTAssertNil(next.compacted(after: base).baseRevision)
    }

    func testTrailingChineseMentionRoutesToHarnessWithoutOtherAgentsPrompt() async throws {
        let f = try await makeStore()
        let store = f.store
        store.threadParticipants[f.thread.id] = ["claude", "dsh"]
        store.engines = [EngineID.dsh, .claude].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready)
        }
        let run = RunRecord(threadID: f.thread.id, targetKind: "engine", targetID: "claude", status: .completed)
        try await f.core.store.startTurn(message: MessageRecord(threadID: f.thread.id, role: .user, content: "PRIVATE_QUESTION"), run: run)
        _ = try await f.core.insertMessage(MessageRecord(threadID: f.thread.id, role: .assistant, content: "PRIVATE_ANSWER", runID: run.id))
        try "#!/bin/sh\nfor arg do :; done\nprintf '%s' \"$arg\" > input\necho ok\n".write(to: f.root.appendingPathComponent("dsh"), atomically: false, encoding: .utf8)
        store.activeEngineID = .claude
        store.composerText = "你是啥模型@DeepSeek Harness"
        await store.sendMessage()
        let finished = await waitUntil { !store.isSending && !store.isStreaming }
        XCTAssertTrue(finished)
        XCTAssertEqual(store.currentMessages.last?.engineID, .dsh)
        let prompt = try String(contentsOf: f.root.appendingPathComponent("input"), encoding: .utf8)
        XCTAssertTrue(prompt.contains("Rita") && prompt.contains("你是啥模型"))
        XCTAssertFalse(prompt.contains("PRIVATE_"))
        let history = try await f.core.store.chatHistory(threadID: f.thread.id, participant: "engine:claude")
        XCTAssertEqual(Set(history.map(\.content)), ["PRIVATE_QUESTION", "PRIVATE_ANSWER"])
    }

    func testMobileTitleUsesProjectAndChatInsteadOfRecipients() async throws {
        let f = try await makeStore()
        let text = "@DeepSeek Harness @Claude 并行介绍 Rita 手机端"
        let thread = ThreadRecord(projectID: f.thread.projectID, title: String(text.prefix(26)) + "…")
        f.store.threads = [thread]
        f.store.messagesByThread[thread.id] = [PrototypeMessage(role: .user, authorName: "", content: text)]
        XCTAssertEqual(f.store.phoneProjects.first?.title, "Offline")
        XCTAssertEqual(f.store.phoneProjects.first?.chats.first?.title, "并行介绍 Rita 手机端")
        let custom = ThreadRecord(id: thread.id, projectID: thread.projectID, title: "@Claude 周报")
        XCTAssertEqual(f.store.phoneTitle(custom), custom.title)
    }

    func testMobileStopsOnlyDisplayedDesktopHandoff() async throws {
        let f = try await makeStore()
        let store = f.store
        let id = f.thread.id
        store.threadParticipants[id] = ["codex", "claude"]
        store.engines = [EngineID.codex, .claude].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready)
        }
        let message = MessageRecord(threadID: id, role: .assistant, content: "Review the spec")
        _ = try await f.core.insertMessage(message)
        let quote = PrototypeMessage(id: message.id, role: .assistant, authorName: "Codex", content: message.content)
        store.composerText = "更新文档"
        store.handoffMessage(quote, to: .claude)
        XCTAssertEqual(store.composerBody, "更新文档")
        XCTAssertEqual(store.recipients.compactMap(\.engineID), [.claude])
        XCTAssertEqual(store.quotedMessage?.id, message.id)
        await store.sendMessage()
        defer { store.stopStreaming() }
        let partial = await waitUntil { store.currentMessages.last?.content.contains("CLAUDE_PARTIAL") == true }
        XCTAssertTrue(partial)
        let stream = try XCTUnwrap(store.speakerStreamID)
        await store.stopFromPhone(in: id, streamID: UUID())
        await store.stopFromPhone(in: "other", streamID: stream)
        XCTAssertTrue(store.isRunning(id))
        await store.stopFromPhone(in: id, streamID: stream)
        let stopped = await waitUntil { !store.isRunning(id) }
        XCTAssertTrue(stopped)
        let runs = try await f.core.listRuns(threadID: id)
        XCTAssertEqual(runs.map(\.targetID), ["claude"])
        XCTAssertEqual(runs.map(\.status), [.cancelled])
    }

    func testNicknameMentionSurvivesSendAndReload() async throws {
        let f = try await makeStore()
        let id = f.thread.id
        let store = f.store
        store.threadParticipants[id] = ["claude", "dsh"]
        store.engines = [EngineID.claude, .dsh].map { EngineRecord(id: $0, displayName: $0.displayName, status: .ready) }
        try await store.saveCard(RoomCard(nickname: "大肥鱼"), engine: .dsh, in: id)
        try "#!/bin/sh\necho ok\n".write(to: f.root.appendingPathComponent("dsh"), atomically: false, encoding: .utf8)
        let text = "@大肥鱼 你是谁"
        store.composerText = text
        await store.sendMessage()
        XCTAssertEqual(store.currentMessages.first?.content, text)
        let done = await waitUntil { !store.isStreaming && !store.isSending }
        XCTAssertTrue(done)
        let runs = try await f.core.listRuns(threadID: id)
        XCTAssertEqual(runs.map(\.targetID), [EngineID.dsh.rawValue])
        await store.reloadThreadMessages(threadID: id)
        XCTAssertEqual(store.currentMessages.first?.content, text)
        XCTAssertEqual(MentionHighlighter.matches(in: text, names: ["大肥鱼"]), [NSRange(location: 0, length: 4)])
    }

    func testMobileRoomTargetsOverridePickerAndRespectRoster() async throws {
        let f = try await makeStore()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(runtimeCore: f.core, panelDefaults: defaults)
        store.threads = [f.thread]
        let id = f.thread.id
        store.threadParticipants[id] = ["claude", "dsh", "codex"]
        store.engines = [EngineID.dsh, .claude, .workbuddy].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready)
        }
        try await store.saveCard(RoomCard(nickname: "大肥鱼"), engine: .dsh, in: id)
        func targets(_ text: String) -> [EngineID] {
            store.phoneTargets(MobilePacket(action: "send", threadID: id, prompt: text,
                                            engine: EngineID.claude.displayName), in: f.thread)
        }
        XCTAssertEqual(targets("联系 a@example.com"), [.claude])
        XCTAssertEqual(targets("你是啥模型@DeepSeek Harness"), [.dsh])
        XCTAssertEqual(targets("@大肥鱼 @Claude @DSH"), [.dsh, .claude])
        store.selectedThreadID = id
        XCTAssertTrue(store.roomInstruction(.dsh, in: id).contains("汇报时使用「大肥鱼」"))
        for name in ["大肥鱼", "DeepSeek Harness"] {
            let prompt = "@\(name) 汇报进度"
            XCTAssertEqual(targets(prompt), [.dsh])
            XCTAssertEqual(store.resolveMentionTarget(from: prompt).bot?.engineID, .dsh)
            store.composerText = prompt
            XCTAssertEqual(store.composerBody, "汇报进度")
            XCTAssertEqual(store.collaborationRoute(prompt, in: id).parallel, [.dsh])
        }
        XCTAssertEqual(Set(targets("@所有人 请报数")), [.dsh, .claude])
        XCTAssertEqual(targets("@WorkBuddy 请报数"), [])
        XCTAssertEqual(targets("@DSH @Codex"), [])
        XCTAssertEqual(targets("@未知"), [])
        store.threadParticipants[id] = ["codex", "antigravity"]
        store.engines = [EngineID.codex, .antigravity].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready)
        }
        var request = MobilePacket(action: "send", threadID: id, prompt: "你好", engine: "Antigravity")
        XCTAssertEqual(store.phoneTargets(request, in: f.thread), [.antigravity])
        request.prompt = "@Codex 你好"
        XCTAssertEqual(store.phoneTargets(request, in: f.thread), [.codex])
        request.prompt = ""
        XCTAssertEqual(store.phoneTargets(request, in: f.thread), [.antigravity])
        store.engines.removeLast()
        XCTAssertEqual(store.phoneTargets(request, in: f.thread), [])
        request.engine = ""
        XCTAssertEqual(store.phoneTargets(request, in: f.thread), [.codex])
        store.engines = []
        XCTAssertEqual(targets("@all"), [])
    }

    func testMobileDeviceNameSurvivesDisconnectButNotUnpair() async {
        let device = DeviceLink(persist: { _ in true })
        device.updateName(" iPhone\n", asAlias: false)
        XCTAssertEqual(device.deviceName, "iPhone")
        device.updateName("测试手机", asAlias: true)
        device.updateName("iPhone", asAlias: false)
        device.suspend()
        XCTAssertEqual(device.deviceName, "测试手机")
        device.updateName("", asAlias: true)
        XCTAssertEqual(device.deviceName, "iPhone")
        await device.unpair()
        XCTAssertEqual(device.deviceName, "")
    }

    func testMobileEncryptedAttachmentTransfer() async throws {
        let f = try await makeStore()
        let id = f.thread.id
        let key = Pairing()
        let files = [MobileUpload(name: "图片.png", data: Data(repeating: 255, count: 830_000)),
                     MobileUpload(name: "图片.png", data: Data("two".utf8))]
        let request = MobilePacket(action: "send", threadID: id, uploads: files)
        let bytes = try MobileTransfer.encode(request)
        var transfer = MobileTransfer()
        var received: MobilePacket?
        for start in stride(from: 0, to: bytes.count, by: MobileTransfer.chunkSize) {
            let end = min(start + MobileTransfer.chunkSize, bytes.count)
            let frame = MobilePacket(action: "upload", ticket: request.ticket, threadID: id,
                                     chunk: bytes.subdata(in: start..<end), offset: start, final: end == bytes.count)
            let sealed = try key.seal(frame, from: "phone")
            XCTAssertLessThan(sealed.count, 524288)
            received = try transfer.append(key.open(sealed, from: "phone"))
            if end < bytes.count { XCTAssertNil(received) }
            XCTAssertThrowsError(try transfer.append(frame))
        }
        XCTAssertEqual(received, request)
        let paths = try AppStore.saveUploads(files, in: f.root)
        XCTAssertEqual(try paths.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }, files.map(\.data))
        XCTAssertThrowsError(try AppStore.saveUploads([MobileUpload(name: "../escape", data: Data([1]))], in: f.root))
        XCTAssertThrowsError(try AppStore.saveUploads(Array(repeating: files[1], count: 6), in: f.root))
        XCTAssertThrowsError(try AppStore.saveUploads([MobileUpload(name: "big", data: Data(count: MobileUpload.limit + 1))], in: f.root))
    }

    func testMobileCatalogKeepsExplicitRoomNamedLikeLegacyDirectChat() async throws {
        let f = try await makeStore()
        let store = f.store
        try await store.refreshWorkspaceCatalog(f.core)
        let legacy = ThreadRecord(projectID: f.thread.projectID, title: EngineID.codex.displayName)
        let room = ThreadRecord(projectID: f.thread.projectID, title: legacy.title)
        store.threads = [legacy, room]
        store.threadParticipants[room.id] = ["codex"]
        XCTAssertEqual(store.phoneProjects.flatMap(\.chats).map(\.id), [room.id])
    }

    func testMobileCatalogDropsWebDeletesAndSeparatesDirectChatsByID() async throws {
        let f = try await makeStore()
        let project = f.thread.projectID
        let direct = try await f.core.store.createThread(ThreadRecord(projectID: project, title: "Same", botID: "engine:codex"))
        let room = try await f.core.store.createThread(ThreadRecord(projectID: project, title: "Same"), members: [.codex])
        let web = try await f.core.dumpWorkspaceState()
        XCTAssertEqual(web.threads.filter { $0.direct == true }.map(\.id), [direct.id])
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(f.thread.id, forKey: "rita.mobile.thread")
        let store = AppStore(runtimeCore: f.core, panelDefaults: defaults)
        try await store.refreshWorkspaceCatalog(f.core)
        store.selectedThreadID = f.thread.id
        store.sidebarSelection = .thread(f.thread.id)
        XCTAssertEqual(Set(store.phoneProjects.flatMap(\.chats).map(\.id)), [room.id, f.thread.id])
        let selected = await store.selectPhoneChat(MobilePacket(action: "select", threadID: f.thread.id, prompt: direct.id, engine: project))
        XCTAssertFalse(selected)
        _ = try await f.core.deleteWorkspaceEntity(kind: "thread", id: f.thread.id, confirmed: true, actor: "human")
        try await store.refreshWorkspaceCatalog(f.core)
        XCTAssertNil(store.mobileThread)
        XCTAssertNil(store.selectedThreadID)
        XCTAssertNil(store.sidebarSelection)
        XCTAssertNil(defaults.string(forKey: "rita.mobile.thread"))
        XCTAssertEqual(store.phoneProjects.flatMap(\.chats).map(\.id), [room.id])
        let stale = await store.selectPhoneChat(MobilePacket(action: "select", prompt: f.thread.id, engine: project))
        XCTAssertFalse(stale)
        _ = try await f.core.deleteWorkspaceEntity(kind: "project", id: project, confirmed: true, actor: "human")
        await store.syncFromAuthoritativeState()
        XCTAssertTrue(store.phoneProjects.isEmpty)
    }

    func testMobileSwitchValidatesProjectAndPreservesDesktopSelection() async throws {
        let f = try await makeStore()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(runtimeCore: f.core, panelDefaults: defaults)
        let second = try await f.core.createProject(CreateProjectRequest(name: "Two", rootPath: f.root.appendingPathComponent("two").path))
        store.projects = f.store.projects + [second]
        store.threads = [f.thread]
        store.selectedThreadID = f.thread.id
        store.composerText = "Mac draft"
        let create = MobilePacket(action: "create", engine: second.id)
        let created = await store.selectPhoneChat(create)
        XCTAssertTrue(created)
        let id = try XCTUnwrap(store.mobileThread)
        XCTAssertEqual(store.phoneProjects.last?.chats.map(\.id), [id])
        let duplicate = await store.selectPhoneChat(create)
        XCTAssertFalse(duplicate)
        let invalid = await store.selectPhoneChat(MobilePacket(action: "select", threadID: id, prompt: f.thread.id, engine: second.id))
        XCTAssertFalse(invalid)
        XCTAssertEqual(store.mobileThread, id)
        _ = try await f.core.insertMessage(MessageRecord(threadID: f.thread.id, role: .user, content: "correct history"))
        let selected = await store.selectPhoneChat(MobilePacket(action: "select", threadID: id, prompt: f.thread.id, engine: f.thread.projectID))
        XCTAssertTrue(selected)
        XCTAssertEqual(store.messagesByThread[f.thread.id]?.last?.content, "correct history")
        XCTAssertEqual(store.selectedThreadID, f.thread.id)
        XCTAssertEqual(store.composerText, "Mac draft")
        XCTAssertEqual(AppStore(runtimeCore: f.core, panelDefaults: defaults).mobileThread, f.thread.id)
        await store.removeWorkspace(id: second.id)
        XCTAssertEqual(store.mobileThread, f.thread.id)
        XCTAssertFalse(store.phoneProjects.contains { $0.id == second.id })
        await store.deleteThread(id: f.thread.id)
        XCTAssertNil(store.mobileThread)
        XCTAssertNil(AppStore(runtimeCore: f.core, panelDefaults: defaults).mobileThread)
        XCTAssertFalse(store.phoneProjects.flatMap(\.chats).contains { $0.id == f.thread.id })
    }

    func testBackgroundPairingRequiresPreviouslyAuthorizedSigner() {
        XCTAssertFalse(DeviceLink.mayRestore(nil, identity: nil))
        XCTAssertFalse(DeviceLink.mayRestore(nil, identity: "new"))
        XCTAssertFalse(DeviceLink.mayRestore("old", identity: "new"))
        XCTAssertTrue(DeviceLink.mayRestore("stable", identity: "stable"))
    }

    func testReviewRootRequiresExplicitProjectAndReadOnlyRequest() {
        XCTAssertNil(AppStore.reviewRoot("修改 /tmp/project", project: "/tmp/project"))
        XCTAssertNil(AppStore.reviewRoot("只读审阅 /tmp/project-other", project: "/tmp/project"))
        XCTAssertNil(AppStore.reviewRoot("只读审阅当前工作树", project: "/tmp/project"))
        XCTAssertEqual(AppStore.reviewRoot("@Claude 只读审阅 /tmp/project 的 diff", project: "/tmp/project"), "/tmp/project")
    }

    func testPhonePairingIsDirectionalAndDoesNotReplaceAnOpenInvitation() throws {
        let key = Pairing()
        let scanned = try XCTUnwrap(Pairing(code: key.code))
        let request = MobilePacket(action: "refresh")
        let payload = try scanned.seal(request, from: "phone")
        XCTAssertEqual(try key.open(payload, from: "phone"), request)
        XCTAssertThrowsError(try key.open(payload, from: "mac"))
        XCTAssertThrowsError(try Pairing().open(payload, from: "phone"))
        let link = DeviceLink()
        link.begin(key)
        link.begin(Pairing())
        XCTAssertTrue(link.pairing)
        XCTAssertFalse(link.paired)
        link.cancelPairing()
        XCTAssertFalse(link.pairing)
    }

    func testDropInvitesOnlineAgentsAndPreservesDraft() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let id = fixture.thread.id
        store.threadParticipants[id] = ["codex"]
        store.engines = [EngineID.codex, .claude, .workbuddy].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready)
        }
        store.composerText = "draft"
        let rejected = await store.dropSpeakers(["engine:claude", "engine:dsh"], in: id)
        XCTAssertFalse(rejected)
        XCTAssertEqual(store.roomMembers(for: id), [.codex])
        XCTAssertEqual(store.composerText, "draft")
        let accepted = await store.dropSpeakers(["engine:claude", "engine:workbuddy"], in: id)
        XCTAssertTrue(accepted)
        XCTAssertEqual(Set(store.roomMembers(for: id)), [.codex, .claude, .workbuddy])
        XCTAssertEqual(store.composerText, "@Claude Code @WorkBuddy draft")
        XCTAssertNil(store.errorByThread[id])
    }

    func testIdleMentionsContinuePreviousReplyOrKeepDraftWithoutContext() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let id = fixture.thread.id
        store.threadParticipants[id] = ["dsh"]
        store.engines = [EngineID.dsh, .claude].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready)
        }
        store.composerText = "@DeepSeek Harness @Claude Code"
        await store.sendMessage()
        XCTAssertFalse(store.isStreaming)
        XCTAssertEqual(store.composerText, "@DeepSeek Harness @Claude Code")
        XCTAssertTrue(store.currentMessages.isEmpty)
        _ = try await fixture.core.insertMessage(MessageRecord(threadID: id, role: .assistant, content: "original reply"))
        _ = try await fixture.core.insertMessage(MessageRecord(threadID: id, role: .user, content: "@WorkBuddy"))
        try "#!/bin/sh\nfor arg do :; done\nprintf '%s' \"$arg\" > input\necho continued\n".write(to: fixture.root.appendingPathComponent("dsh"), atomically: false, encoding: .utf8)
        try #"""
        #!/bin/sh
        echo '{"type":"result","result":"reviewed"}'
        """#.write(to: fixture.root.appendingPathComponent("claude-stub"), atomically: false, encoding: .utf8)
        await store.sendMessage()
        let finished = await waitUntil { !store.isStreaming && !store.isSending }
        XCTAssertTrue(finished)
        let prompt = try String(contentsOf: fixture.root.appendingPathComponent("input"), encoding: .utf8)
        XCTAssertTrue(prompt.contains("original reply"))
        XCTAssertTrue(prompt.hasSuffix(L10n.pick("接着上一条继续", "Continue from the last reply")))
        XCTAssertEqual(store.currentMessages.filter { $0.role == .assistant }.compactMap(\.engineID), [.dsh, .claude])
    }

    func testHandoffWaitsForOrdinaryReplyAndPreservesDraft() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let id = fixture.thread.id
        store.threadParticipants[id] = ["claude", "dsh"]
        store.engines = [EngineID.claude, .dsh].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready)
        }
        let script = """
        #!/bin/sh
        sleep 0.3
        echo '{"type":"result","result":"first complete"}'
        """
        try script.write(to: fixture.root.appendingPathComponent("claude-stub"), atomically: false, encoding: .utf8)
        try "#!/bin/sh\necho second\n".write(to: fixture.root.appendingPathComponent("dsh"), atomically: false, encoding: .utf8)
        store.composerText = "@Claude Code hello"
        await store.sendMessage()
        store.composerText = "draft"
        XCTAssertTrue(store.chooseSpeaker("engine:dsh", in: id))
        XCTAssertTrue(store.chooseSpeaker("engine:claude", in: id))
        XCTAssertTrue(store.chooseSpeaker("engine:dsh", in: id))
        XCTAssertEqual(store.nextSpeakers.compactMap(\.engineID), [.dsh, .claude])
        let finished = await waitUntil { !store.isStreaming && !store.isSending }
        XCTAssertTrue(finished)
        let replies = store.currentMessages.filter { $0.role == .assistant }
        XCTAssertEqual(replies.compactMap(\.engineID), [.claude, .dsh, .claude])
        XCTAssertEqual(replies.first?.content, "first complete")
        XCTAssertEqual(store.composerText, "draft")
    }

    func testDraftQuoteAndAttachmentStayInOriginalThread() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let other = try await fixture.core.store.createThread(ThreadRecord(projectID: fixture.thread.projectID, title: "B"))
        store.threads.append(other)
        store.composerText = "draft A"
        let quote = PrototypeMessage(role: .assistant, authorName: "A", content: "source")
        store.quotedMessage = quote
        for body in ["", " \n\t", "\u{200B}\u{FEFF}"] {
            let empty = PrototypeMessage(role: .assistant, authorName: "B", content: body)
            store.quotedMessage = empty
            store.handoffMessage(empty, to: .claude)
            XCTAssertEqual(store.quotedMessage, quote)
            XCTAssertEqual(store.composerText, "draft A")
        }
        store.attachFile(path: fixture.root.path)
        await store.handleSidebarSelectionChange(.thread(other.id))
        XCTAssertTrue(store.composerText.isEmpty)
        XCTAssertNil(store.quotedMessage)
        XCTAssertTrue(store.pendingAttachments.isEmpty)
        store.composerText = "draft B"
        await store.handleSidebarSelectionChange(.thread(fixture.thread.id))
        XCTAssertEqual(store.composerText, "draft A")
        XCTAssertEqual(store.quotedMessage, quote)
        XCTAssertEqual(store.pendingAttachments.map(\.path), [fixture.root.path])
        await store.handleSidebarSelectionChange(.thread(other.id))
        XCTAssertEqual(store.composerText, "draft B")
        await store.handleSidebarSelectionChange(.thread(other.id))
        XCTAssertEqual(store.composerText, "draft B")
    }

    func testInlineMentionsPreserveBodyAndIgnoreEmailAddresses() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let claude = try XCTUnwrap(store.bots.first { $0.engineID == .claude })
        store.composerText = "给 a@codex.com"
        XCTAssertNil(store.mentionQuery)
        XCTAssertNil(store.resolveMentionTarget(from: store.composerText).bot)
        store.composerText += " @cl"
        XCTAssertEqual(store.mentionQuery, "cl")
        store.insertMention(claude)
        XCTAssertEqual(store.composerText, "@Claude Code 给 a@codex.com ")
        XCTAssertEqual(store.resolveMentionTarget(from: store.composerText).bot, claude)
        XCTAssertNil(store.mentionQuery)
        store.composerText += "@"
        store.insertMention(try XCTUnwrap(store.bots.first { $0.engineID == .dsh }))
        XCTAssertEqual(store.composerText, "@Claude Code @DeepSeek Harness 给 a@codex.com ")
        XCTAssertEqual(RitaRuntimeCore.parseMentionedEngines(in: store.composerText), [.claude, .dsh])
        XCTAssertNil(store.resolveMentionTarget(from: "@codex-extra").bot)
    }

    func testQueuedFollowUpKeepsTargetAndDraftWhenSelectionChanges() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let id = fixture.thread.id
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", fixture.root.path]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        let gate = fixture.root.appendingPathComponent("go")
        let script = #"""
        #!/bin/sh
        while [ ! -f go ]; do sleep 0.03; done
        printf '%s\n' "$@" >> calls
        echo '{"type":"result","result":"done"}'
        """#
        try script.write(to: fixture.root.appendingPathComponent("claude-stub"), atomically: false, encoding: .utf8)
        defer { FileManager.default.createFile(atPath: gate.path, contents: nil) }
        store.activeEngineID = .claude
        store.composerText = "first"
        await store.sendMessage()
        store.composerText = "discard"
        await store.sendMessage()
        XCTAssertEqual(store.queuedPreview, "discard")
        store.cancelNextTurn()
        XCTAssertNil(store.queuedPreview)
        store.projectModels["thread:\(id)::engine:claude"] = "queued-model"
        store.composerText = "follow-up"
        store.attachFile(path: gate.path)
        await store.sendMessage()
        XCTAssertEqual(store.queuedPreview, "follow-up")
        store.projectModels["thread:\(id)::engine:claude"] = "other-model"
        store.selectedThreadID = nil
        store.activeEngineID = .codex
        store.composerText = "unsent"
        try Data().write(to: gate)
        let done = await waitUntil {
            let runs = try? await fixture.core.listRuns(threadID: id)
            return runs?.count == 2 && runs?.allSatisfy { $0.status == .completed } == true
        }
        XCTAssertTrue(done)
        XCTAssertEqual(store.composerText, "unsent")
        let args = try String(contentsOf: fixture.root.appendingPathComponent("calls"), encoding: .utf8)
        XCTAssertTrue(args.contains("queued-model"))
        XCTAssertTrue(args.contains(gate.path))
        XCTAssertFalse(args.contains("discard"))
        XCTAssertFalse(args.contains("other-model"))
    }

    func testWaitingWriterCanBeCancelledWithoutLaunchingCLI() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent(".git"), withIntermediateDirectories: false)
        let lease = try await WorkspaceLease.acquire(directory: fixture.root.path, engine: .claude, resumeSessionID: nil)
        defer { withExtendedLifetime(lease) {} }
        store.activeEngineID = .claude
        store.composerText = "hold"
        await store.sendMessage()
        let waiting = await waitUntil { store.isWaitingForWorkspace(fixture.thread.id) }
        XCTAssertTrue(waiting)
        XCTAssertTrue(store.isWaitingForWorkspace(fixture.thread.id, member: "engine:claude"))
        XCTAssertFalse(store.isWaitingForWorkspace(fixture.thread.id, member: "engine:codex"))
        let clock = ReplyClock(phase: .waiting, started: .distantPast, queued: true)
        XCTAssertEqual(clock.label(at: .distantPast), L10n.pick("等待工作区 0s", "Workspace queued 0s"))
        store.composerText = "later"
        await store.sendMessage()
        store.stopStreaming()
        let stopped = await waitUntil { !store.isRunning(fixture.thread.id) }
        XCTAssertTrue(stopped)
        XCTAssertEqual(store.queuedPreview, "later")
        XCTAssertFalse(store.isWaitingForWorkspace(fixture.thread.id))
        let runs = try await fixture.core.listRuns(threadID: fixture.thread.id)
        XCTAssertEqual(runs.map(\.status), [.cancelled])
        XCTAssertFalse(store.currentMessages.contains { $0.content.contains("CLAUDE_PARTIAL") })
    }

    func testSwitchingAndStoppingAnotherThreadKeepsFirstTurnAlive() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let a = fixture.thread.id
        let b = try await fixture.core.store.createThread(ThreadRecord(projectID: fixture.thread.projectID, title: "Second"))
        store.threads.append(b)
        defer {
            for id in [a, b.id] {
                store.selectedThreadID = id
                store.stopStreaming()
            }
        }
        for id in [a, b.id] {
            store.selectedThreadID = id
            XCTAssertFalse(store.isStreaming)
            store.activeEngineID = .claude
            store.composerText = "start"
            await store.sendMessage()
            let started = await waitUntil { store.messagesByThread[id]?.last?.content.contains("CLAUDE_PARTIAL") == true }
            XCTAssertTrue(started)
        }
        store.stopStreaming()
        let settled = await waitUntil { !store.runningThreadIDs.contains(b.id) }
        XCTAssertTrue(settled)
        let stopped = try await fixture.core.listRuns(threadID: b.id)
        XCTAssertEqual(stopped.map(\.status), [.cancelled])
        store.selectedThreadID = a
        XCTAssertTrue(store.isStreaming)
        XCTAssertEqual(store.runningMemberIDs, ["engine:claude"])
        let live = try await fixture.core.listRuns(threadID: a)
        XCTAssertEqual(live.map(\.status), [.running])
        store.stopStreaming()
        let drained = await waitUntil { store.runningThreadIDs.isEmpty }
        XCTAssertTrue(drained)
        XCTAssertTrue(store.runningMemberIDs.isEmpty)
    }

    func testFailedParallelRepliesSurviveReloadButStayOutOfContext() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let id = fixture.thread.id
        try "#!/bin/sh\nprintf '   '\n".write(to: fixture.root.appendingPathComponent("dsh"), atomically: false, encoding: .utf8)
        try #"""
        #!/bin/sh
        echo '{"type":"result","result":"unfinished-fragment","session_id":"bad"}'
        echo interrupted >&2
        exit 7
        """#.write(to: fixture.root.appendingPathComponent("claude-stub"), atomically: false, encoding: .utf8)
        store.composerText = "@Claude @DSH review"
        await store.sendMessage()
        let done = await waitUntil { store.runningThreadIDs.isEmpty }
        XCTAssertTrue(done)
        let runs = try await fixture.core.listRuns(threadID: id)
        XCTAssertEqual(runs.map(\.status), [.failed, .failed])
        XCTAssertEqual(runs.first { $0.targetID == "claude" }?.exitCode, 7)
        await store.reloadThreadMessages(threadID: id)
        let replies = store.currentMessages.filter { $0.role == .assistant }
        XCTAssertEqual(replies.compactMap(\.errorText).count, 2)
        XCTAssertEqual(replies.first { $0.engineID == .claude }?.content, "unfinished-fragment")
        let history = try await fixture.core.store.chatHistory(threadID: id)
        XCTAssertEqual(history.map(\.role), [.user])
        let binding = try await fixture.core.getSessionBinding(threadID: id, participantKey: "engine:claude")
        XCTAssertNil(binding)
    }

    func testEmptyReplyNeverHandsOffOrDuplicatesError() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let id = fixture.thread.id
        store.threadParticipants[id] = ["claude", "dsh"]
        store.engines = [EngineID.claude, .dsh].map { EngineRecord(id: $0, displayName: $0.displayName, status: .ready) }
        try "#!/bin/sh\nsleep 0.2\nexit 0\n".write(to: fixture.root.appendingPathComponent("claude-stub"), atomically: false, encoding: .utf8)
        store.composerText = "@Claude check"
        await store.sendMessage()
        XCTAssertTrue(store.chooseSpeaker("engine:dsh", in: id))
        let done = await waitUntil { store.runningThreadIDs.isEmpty }
        XCTAssertTrue(done)
        let runs = try await fixture.core.listRuns(threadID: id)
        XCTAssertEqual(runs.map(\.status), [.failed])
        XCTAssertNil(store.currentThreadError)
        await store.reloadThreadMessages(threadID: id)
        XCTAssertEqual(store.currentMessages.compactMap(\.errorText).count, 1)
        XCTAssertNil(store.nextSpeaker)
    }

    func testFailedParallelMemberBlocksQueuedHandoffEvenWhenLastReplySucceeds() async throws {
        let fixture = try await makeStore()
        let store = fixture.store
        let id = fixture.thread.id
        store.threadParticipants[id] = ["claude", "dsh"]
        store.engines = [EngineID.claude, .dsh].map { EngineRecord(id: $0, displayName: $0.displayName, status: .ready) }
        try "#!/bin/sh\nexit 0\n".write(to: fixture.root.appendingPathComponent("claude-stub"), atomically: false, encoding: .utf8)
        try "#!/bin/sh\nsleep 0.5\necho success\n".write(to: fixture.root.appendingPathComponent("dsh"), atomically: false, encoding: .utf8)
        store.composerText = "@Claude @DSH 请提供一个离线片段"
        await store.sendMessage()
        XCTAssertTrue(store.chooseSpeaker("engine:dsh", in: id))
        let done = await waitUntil { store.runningThreadIDs.isEmpty && !store.isSending }
        XCTAssertTrue(done)
        let runs = try await fixture.core.listRuns(threadID: id)
        XCTAssertEqual(runs.count, 3)
        XCTAssertEqual(runs.filter { $0.status == .failed }.count, 2)
        XCTAssertEqual(Set(runs.map(\.status)), [.failed, .completed])
        XCTAssertNil(store.nextSpeaker)
    }

    func testParallelExternalReviewReportsOnceInRoomOrder() async throws {
        let f = try await makeStore()
        let id = f.thread.id
        f.store.threadParticipants[id] = ["claude", "dsh"]
        f.store.engines = [EngineID.dsh, .claude].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready)
        }
        for name in ["claude-stub", "dsh"] {
            let script = #"""
            #!/bin/sh
            case "$*" in
              *"--tools Read"*|*"--permission-mode read-only"*) ;;
              *) exit 9;;
            esac
            case "$*" in
              *"本轮收尾负责人"*"待决策事项"*) echo '{"type":"result","result":"summary"}';;
              *"只聚焦最可行"*) printf proposal;;
              *"只聚焦最可能"*) echo '{"type":"result","result":"risk"}';;
              *) exit 10;;
            esac
            """#
            try script.write(to: f.root.appendingPathComponent(name), atomically: false, encoding: .utf8)
        }
        _ = try await f.core.insertMessage(MessageRecord(threadID: id, role: .user, content: "earlier"))
        let control = f.store.relayControl
        let rejected = await control(id, .start("@DSH @Claude 并行修复并推送"))
        XCTAssertNil(rejected)
        let request = LocalServer.RelayCommand.start("@DSH @Claude 并行只读审阅，各给一条建议")
        let started = await control(id, request)
        XCTAssertEqual(started?.status, .running)
        XCTAssertEqual(Set(started?.active ?? []), [.claude, .dsh])
        let duplicate = await control(id, request)
        XCTAssertNil(duplicate)
        let done = await waitUntil { f.store.runningThreadIDs.isEmpty }
        XCTAssertTrue(done)
        let end = await control(id, .status)
        XCTAssertEqual(end?.runID, started?.runID)
        XCTAssertEqual(end?.status, .done)
        XCTAssertEqual(end?.active, [])
        let runs = try await f.core.listRuns(threadID: id)
        XCTAssertEqual(runs.count, 3)
        XCTAssertTrue(Set(["proposal", "risk"]).isSubset(of: Set(f.store.currentMessages.map(\.content))))
        XCTAssertEqual(f.store.currentMessages.first?.content, "earlier")
        XCTAssertEqual(f.store.currentMessages.last?.engineID, .claude)
        XCTAssertEqual(f.store.currentMessages.last?.content, "summary")
    }

    func testParallelSpecReviewAndSingleWriter() async throws {
        let f = try await makeStore()
        let id = f.thread.id
        f.store.threadParticipants[id] = ["claude", "dsh"]
        f.store.engines = [EngineID.dsh, .claude].map { EngineRecord(id: $0, displayName: $0.displayName, status: .ready) }
        try FileManager.default.createDirectory(at: f.root.appendingPathComponent(".git"), withIntermediateDirectories: false)
        for name in ["claude-stub", "dsh"] {
            let script = #"""
            #!/bin/sh
            base=$(dirname "$0")
            case "$*" in
              *"你是第"*) exit 8;;
              *"本轮收尾负责人"*)
                test -e "$base/claude-stub.ready" && test -e "$base/dsh.ready" || exit 9
                echo done >> "$base/report"
                echo '{"type":"result","result":"summary"}'
                exit 0;;
              *"--tools Read"*|*"--permission-mode read-only"*) touch "$0.ready";;
              *) exit 10;;
            esac
            for i in {1..50}; do
                if [ -e "$base/claude-stub.ready" ] && [ -e "$base/dsh.ready" ]; then
                    echo '{"type":"result","result":"review"}'
                    exit 0
                fi
                sleep 0.05
            done
            exit 11
            """#
            try script.write(to: f.root.appendingPathComponent(name), atomically: false, encoding: .utf8)
        }
        f.store.composerText = "@所有人 审阅当前项目的并行和性能问题 写一份分析 spec"
        await f.store.sendMessage()
        let done = await waitUntil { f.store.runningThreadIDs.isEmpty }
        XCTAssertTrue(done)
        XCTAssertEqual(f.store.currentMessages.filter { $0.role == .assistant }.count, 3)
        XCTAssertEqual(f.store.currentMessages.last?.content, "summary")
        XCTAssertEqual(try String(contentsOf: f.root.appendingPathComponent("report"), encoding: .utf8), "done\n")
        XCTAssertTrue(f.store.activeOfficeMembers(in: id).isEmpty)
    }

    func testParallelOwnerAndIsolatedHandoff() async throws {
        let f = try await makeStore()
        let store = f.store
        let id = f.thread.id
        store.threadParticipants[id] = ["claude", "dsh"]
        store.engines = [EngineID.dsh, .claude].map { EngineRecord(id: $0, displayName: $0.displayName, status: .ready) }
        func assignment(_ text: String) -> ParallelAssignment {
            store.assignment(text, workers: [.dsh, .claude], in: id)
        }
        XCTAssertEqual(assignment("@DSH @Claude 各给一条建议").owner, .claude)
        XCTAssertEqual(assignment("前两个修复，最后由 DeepSeek Harness 负责发版").owner, .dsh)
        XCTAssertEqual(assignment("主持人是 DeepSeek Harness").owner, .dsh)
        XCTAssertFalse(assignment("只读审查发版方案").gitAction)
        XCTAssertNil(assignment("@所有人 报数").owner)
        let git = Process()
        git.currentDirectoryURL = f.root
        git.executableURL = URL(fileURLWithPath: "/bin/sh")
        git.arguments = ["-ec", "git init -q && git -c core.hooksPath=/dev/null -c user.name=test -c user.email=test@example.org commit --allow-empty -qm initial"]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        for name in ["claude-stub", "dsh"] {
            let script = #"""
            #!/bin/sh
            base=$(dirname "$0")
            case "$*" in
              *"本轮收尾负责人"*)
                printf '%s' "$*" > "$base/closing"
                printf summary
                exit 0;;
            esac
            pwd > "$0.cwd"
            for i in {1..60}; do
              if [ -s "$base/claude-stub.cwd" ] && [ -s "$base/dsh.cwd" ]; then
                echo '{"type":"result","result":"worker-done"}'
                exit 0
              fi
              sleep 0.05
            done
            exit 9
            """#
            try script.write(to: f.root.appendingPathComponent(name), atomically: false, encoding: .utf8)
        }
        store.composerText = "前两个并行修复，最后由 @DSH 汇总"
        await store.sendMessage()
        let done = await waitUntil { store.runningThreadIDs.isEmpty }
        XCTAssertTrue(done)
        func read(_ file: String) throws -> String {
            try String(contentsOf: f.root.appendingPathComponent(file), encoding: .utf8)
        }
        XCTAssertNotEqual(try read("claude-stub.cwd"), try read("dsh.cwd"))
        let closing = try read("closing")
        XCTAssertTrue(closing.contains("核验各工作树"))
        XCTAssertTrue(closing.contains("“各限”也适用于汇总"))
        XCTAssertEqual(closing.components(separatedBy: "工作树 /").count, 3)
        let runs = try await f.core.listRuns(threadID: id)
        XCTAssertEqual(runs.count, 3)
        XCTAssertTrue(runs.allSatisfy { $0.status == .completed })
        await store.reloadThreadMessages(threadID: id)
        XCTAssertEqual(store.currentMessages.last?.engineID, .dsh)
        XCTAssertEqual(store.currentMessages.last?.content, "summary")
        try "#!/bin/sh\nexit 9\n".write(to: f.root.appendingPathComponent("claude-stub"), atomically: false, encoding: .utf8)
        store.composerText = "前两个检查，最后由 DeepSeek Harness 发版"
        await store.sendMessage()
        let finished = await waitUntil { store.runningThreadIDs.isEmpty }
        XCTAssertTrue(finished)
        XCTAssertTrue(try read("closing").contains("只读汇总"))
        XCTAssertTrue(try read("closing").contains("Claude Code（未完成）"))
    }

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
        let dsh = root.appendingPathComponent("dsh")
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
