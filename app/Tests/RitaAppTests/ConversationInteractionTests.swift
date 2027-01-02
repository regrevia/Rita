import AppKit
import SwiftUI
import WebKit
import XCTest
import RitaProtocol
import RitaRuntime
@testable import RitaApp

@MainActor
final class ConversationInteractionTests: XCTestCase {
    func testRoomBrowserTakeover() async throws {
        _ = NSApplication.shared
        let store = AppStore()
        let thread = UUID().uuidString
        store.selectedThreadID = thread
        store.openInspector(tab: .browser)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 570, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: InspectorView(store: store).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        let browser = store.browser
        try await press(L10n.pick("允许本群 Agent 操作当前页面", "Allow room agents to control this page"))
        let page = try XCTUnwrap(browser.webView)
        XCTAssertTrue(browser.page(thread) === page)
        XCTAssertTrue(page.configuration.websiteDataStore.isPersistent)
        XCTAssertEqual(page.configuration.websiteDataStore.identifier, RoomBrowser.profile(thread))
        XCTAssertNotEqual(RoomBrowser.profile(thread), RoomBrowser.profile("other"))
        page.loadHTMLString("<button onclick='this.innerText=42'>Run</button><input type=password value='hidden'>", baseURL: nil)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(40))
            if !page.isLoading { break }
        }
        let wrong = await browser.perform(["other","view"])
        XCTAssertNil(wrong)
        let snapshot = await browser.perform([browser.room,"view"])
        XCTAssertTrue(snapshot?.contains("1 BUTTON Run") == true)
        XCTAssertFalse(snapshot?.contains("hidden") == true)
        let ref = try XCTUnwrap(snapshot?.split(separator: "\n").first(where: { $0.contains(" BUTTON Run") })?.split(separator: " ").first)
        let click = await browser.perform([browser.room,"click",String(ref)])
        XCTAssertEqual(click, "ok")
        let changed = await browser.perform([browser.room,"view"])
        XCTAssertTrue(changed?.contains("42") == true)
        let stale = await browser.perform([browser.room,"click",String(ref)])
        XCTAssertNil(stale)
        try await press(L10n.pick("我来接管", "Take control"))
        let blocked = await browser.perform([browser.room,"view"])
        XCTAssertNil(blocked)
        store.selectedThreadID = UUID().uuidString
        XCTAssertFalse(browser.allowed)
        XCTAssertFalse(browser.webView === page)
    }

    func testMemoryRequiresExplicitGroupAction() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(panelDefaults: defaults)
        XCTAssertFalse(store.projectMemory)
        XCTAssertFalse(store.globalMemory)
        XCTAssertNil(MemoryDraft.parse("不需要沉淀这些", thread: "a"))
        XCTAssertNil(MemoryDraft.parse("看看上次的约定", thread: "a"))
        XCTAssertEqual(MemoryDraft.parse("沉淀：命名规范", thread: "a")?.scope, "room")
        XCTAssertEqual(MemoryDraft.parse("沉淀项目：命名规范", thread: "a")?.scope, "project")
        XCTAssertEqual(MemoryDraft.parse("沉淀全局：命名规范", thread: "a")?.scope, "global")
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        defaults.set(60, forKey: "rita.office.interval")
        func editSettings() async throws {
            window.contentView = NSHostingView(rootView: RitaSettingsView(store: store)
                .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
            window.makeKeyAndOrderFront(nil)
            let fast = try await control(.radioButton, label: L10n.pick("1 秒", "1 s"))
            _ = fast.accessibilityPerformPress?()
            try await Task.sleep(for: .milliseconds(100))
        }
        try await editSettings()
        XCTAssertEqual(defaults.integer(forKey: "rita.office.interval"), 60)
        try await press(L10n.pick("取消", "Cancel"))
        XCTAssertEqual(defaults.integer(forKey: "rita.office.interval"), 60)
        try await editSettings()
        try await press(L10n.pick("保存", "Save"))
        XCTAssertEqual(defaults.integer(forKey: "rita.office.interval"), 1)
        @Bindable var preferences = store
        window.contentView = NSHostingView(rootView: VStack {
            MemorySwitches(projectMemory: $preferences.projectMemory, globalMemory: $preferences.globalMemory)
        }.environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        let toggle = try await control(.checkBox, label: "项目记忆")
        XCTAssertTrue(toggle.accessibilityPerformPress?() == true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(store.projectMemory)
        let reopened = AppStore(panelDefaults: defaults)
        XCTAssertTrue(reopened.projectMemory)
        XCTAssertFalse(reopened.globalMemory)
    }

    func testDSHOnlyShowsFinalAndToolProgress() {
        let lines = [
            #"{"type":"thinking","text":"hidden"}"#,
            #"{"type":"text","text":"intermediate"}"#,
            #"{"type":"tool_call","tool":"read","callId":"1","input":{"path":"/tmp/a.md"}}"#,
            #"{"type":"tool_result","callId":"1","result":"hidden"}"#,
            #"{"type":"final","text":"done"}"#
        ]
        let events = lines.flatMap { CLIRunner.extractStreamEvents(engine: .dsh, line: $0, alreadyEmittedText: false) }
        XCTAssertEqual(events.compactMap { if case .text(let s) = $0 { return s }; return nil }, ["done"])
        XCTAssertTrue(events.contains(.phase(.tool)))
        XCTAssertEqual(events.count, 5)
    }

    func testLiveReadOnlyHarness() async throws {
        guard ProcessInfo.processInfo.environment["RITA_LIVE_SMOKE"] == "1" else { throw XCTSkip("Live CLI smoke is opt-in") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try RitaRuntimeCore(config: RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                                            socketPath: nil, tcpAddress: nil, authToken: "offline"))
        let reply = try await core.readOnlyReply(.dsh, model: nil, prompt: "Reply exactly RITA_OK. No tools, no files.", timeout: 45)
        XCTAssertTrue(reply.contains("RITA_OK"))
    }

    func testLiveDesktopSend() async throws {
        guard ProcessInfo.processInfo.environment["RITA_LIVE_SMOKE"] == "1" else { throw XCTSkip("Live CLI smoke is opt-in") }
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let core = try RitaRuntimeCore(config: config)
        let project = try await core.createProject(CreateProjectRequest(name: "Smoke", rootPath: root.path))
        let store = AppStore(runtimeCore: core)
        store.projects = [project]
        store.selectedProjectID = project.id
        store.engines = try await core.probeEngines()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ConversationView(store: store).environment(store).environment(\.accessibilityEnabled, true))
        window.center()
        window.makeKeyAndOrderFront(nil)
        for engine in [EngineID.dsh, .antigravity, .codex, .workbuddy, .claude] {
            let bot = try XCTUnwrap(store.bots.first { $0.engineID == engine && $0.isOnline })
            await store.createDirectThread(for: bot, workingDirectory: root.path)
            let id = try XCTUnwrap(store.selectedThreadID)
            for _ in 0..<(engine == .antigravity ? 2 : 1) {
                let start = Date()
                let count = store.currentMessages.count
                store.composerText = "Reply exactly RITA_OK. No tools, no files."
                try await press(L10n.pick("发送", "Send"))
                for _ in 0..<1450 {
                    try await Task.sleep(for: .milliseconds(100))
                    if store.currentMessages.count > count && !store.isSending && !store.isStreaming { break }
                }
                let runs = try await core.listRuns(threadID: id)
                XCTAssertEqual(runs.last?.targetID, engine.rawValue)
                XCTAssertEqual(runs.last?.status, .completed, engine.rawValue)
                let messages = try await core.store.listMessages(threadID: id)
                XCTAssertTrue(messages.last?.role == .assistant && messages.last?.content.contains("RITA_OK") == true, engine.rawValue)
                print("SMOKE", engine.rawValue, runs.last?.status.rawValue ?? "none", Date().timeIntervalSince(start))
            }
        }
    }

    func testToolCommandPreviewAndGrouping() async throws {
        func line(_ id: String, _ cmd: String, done: Bool = true, failed: Bool = false) throws -> ToolLine {
            func signal(_ phase: String) throws -> ToolActivity {
                let json = #"{"type":"item.\#(phase)","item":{"type":"command_execution","id":"\#(id)","command":"\#(cmd)","exit_code":\#(failed ? 1 : 0)}}"#
                for case .activity(let event) in CLIRunner.extractStreamEvents(engine: .codex, line: json, alreadyEmittedText: false) { return event }
                return try XCTUnwrap(nil, "Missing activity")
            }
            return ToolLine(start: try signal("started"), end: done ? try signal("completed") : nil)
        }
        let rows = try [line("a", "swift test --filter private", done: false),
                        line("b", "git status", failed: true), line("c", "git status"),
                        line("d", "/bin/zsh -lc 'git status --short && echo PRIVATE'")]
        let groups = ToolTimeline.grouped(rows, running: true)
        XCTAssertEqual(groups.map { $0.row.label }, ["swift test", "git status", "git status"])
        XCTAssertEqual(groups.map(\.count), [1, 2, 1])
        XCTAssertTrue(groups.last?.row.failed == true)
        XCTAssertNil(try line("e", "PRIVATE --secret").start.command)
        let json = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"x","name":"Bash","input":{"command":"cd /private && rg PRIVATE"}}]}}"#
        let events = CLIRunner.extractStreamEvents(engine: .claude, line: json, alreadyEmittedText: false)
        XCTAssertTrue(events.contains { if case .activity(let signal) = $0 { return signal.command == "rg" }; return false })
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 316, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let older = try line("old", "git log")
        window.contentView = NSHostingView(rootView: ToolTimeline(rows: [older] + rows, running: true)
            .environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        _ = try await control(.staticText, label: "swift test")
        try await press(L10n.pick("更早的操作", "Earlier actions"))
        _ = try await control(.staticText, label: "git log")
        try await press(L10n.pick("收起", "Collapse"))
    }

    func testPlanActivityAndExplicitAssignments() async throws {
        let store = AppStore()
        let thread = ThreadRecord(projectID: "test", title: "Team")
        store.threads = [thread]
        store.selectedThreadID = thread.id
        store.threadParticipants[thread.id] = ["codex", "claude", "dsh"]
        let prompt = "直接完成修复 ok 吗 chatgpt 和 claude 你们 gpt 负责开发 claude 负责审阅 然后最后 deepseek harness 负责验收"
        let route = try XCTUnwrap(store.collaborationRoute(prompt, in: thread.id).plan)
        XCTAssertEqual(route.participants.map(\.engineID), [.codex, .claude, .dsh])
        XCTAssertEqual(route.participants.map(\.role), ["开发实现", "代码审阅与静态检查", "测试验证"])
        XCTAssertEqual(route.participants.map { $0.allowsEdits == true }, [true, false, false])
        XCTAssertTrue(route.participants[1].isReadOnlyReviewer)
        XCTAssertNil(RelayLifecycle.parseIntent(from: "mygpt 负责开发 Claude 负责审阅"))
        XCTAssertEqual(RitaRuntimeCore.parseMentionedEngines(in: "@GPT @ChatGPT"), [.codex])

        let input = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"检查文件","status":"in_progress"}]}},{"type":"tool_use","name":"Read","id":"a","input":{"file_path":"/private/sub/test.swift","other":"hidden"}}]}}"#
        let events = CLIRunner.extractStreamEvents(engine: .claude, line: input, alreadyEmittedText: false)
        for event in events {
            switch event {
            case .plan(let steps): store.updatePlan(steps, member: "engine:claude", thread: thread.id)
            case .activity(let signal): store.recordTool(signal, member: "engine:claude", thread: thread.id)
            case .text: XCTFail("Tool details leaked")
            default: break
            }
        }
        let key = "engine:claude"
        XCTAssertEqual(store.turnPlans[thread.id]?[key]?.first?.status, .inProgress)
        XCTAssertEqual(store.toolHistory[thread.id]?[key]?.first?.start.file, "test.swift")
        let result = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"a","content":"hidden"}]}}"#
        for case .activity(let signal) in CLIRunner.extractStreamEvents(engine: .claude, line: result, alreadyEmittedText: false) {
            store.recordTool(signal, member: key, thread: thread.id)
        }
        XCTAssertNotNil(store.toolHistory[thread.id]?[key]?.first?.duration)
        let codex = #"{"type":"item.updated","item":{"type":"todo_list","items":[{"text":"编译","completed":true}]}}"#
        guard case .plan(let steps) = CLIRunner.extractStreamEvents(engine: .codex, line: codex, alreadyEmittedText: false).first else { return XCTFail() }
        XCTAssertEqual(steps.first?.status, .completed)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ConversationView(store: store).environment(store)
            .environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        let activity = L10n.pick("Agent 活动", "Agent activity")
        try await press(activity)
        try await press(L10n.pick("查看过程 Claude Code", "Show activity Claude Code"))
        _ = try await control(.staticText, label: "检查文件")
        _ = try await control(.staticText, label: "test.swift")
        let next = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","id":"b","input":{"command":"git diff"}}]}}"#
        for case .activity(let signal) in CLIRunner.extractStreamEvents(engine: .claude, line: next, alreadyEmittedText: false) {
            store.recordTool(signal, member: key, thread: thread.id)
        }
        _ = try await control(.staticText, label: "git diff")
        _ = try await control(.staticText, label: "test.swift")
        try await press(L10n.pick("收起 Claude Code", "Collapse Claude Code"))
        _ = try await control(.button, label: L10n.pick("查看过程 Claude Code", "Show activity Claude Code"))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 50, y: 360),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            NSApp.sendEvent(click)
        }
        try await Task.sleep(for: .milliseconds(200))
        try await press(activity)
        _ = try await control(.button, label: L10n.pick("查看过程 Claude Code", "Show activity Claude Code"))
    }

    func testSelectionAcrossScrollingReplies() async throws {
        _ = NSApplication.shared
        let group = TranscriptSelection()
        group.order = ["a", "b", "c"]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 170),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: ScrollView {
            VStack(spacing: 96) {
                RitaMarkdownView(markdown: "**开头**").environment(\.transcriptMessageID, "a")
                SelectableReply(blocks: [], scale: 1, plain: "继续").environment(\.transcriptMessageID, "b")
                RitaMarkdownView(markdown: "最后").environment(\.transcriptMessageID, "c")
            }
        }.environment(\.transcriptSelection, group))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(150))
        let first = try XCTUnwrap(group.readers.allObjects.first { $0.key.message == "a" })
        let last = try XCTUnwrap(group.readers.allObjects.first { $0.key.message == "c" })
        let scroll = try XCTUnwrap(first.enclosingScrollView)
        scroll.contentView.scroll(to: .zero)
        func mouse(_ kind: NSEvent.EventType, _ location: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let origin = last.convert(NSPoint(x: last.bounds.width - 1, y: 5), to: nil)
        let end = first.convert(NSPoint(x: 0, y: 4), to: nil)
        NSApp.postEvent(try mouse(.leftMouseUp, end), atStart: true)
        NSApp.postEvent(try mouse(.leftMouseDragged, end), atStart: true)
        last.mouseDown(with: try mouse(.leftMouseDown, origin))
        XCTAssertEqual(group.text, "开头\n\n继续\n\n最后")
        group.clear()
        XCTAssertTrue(group.text.isEmpty)
        XCTAssertEqual(last.selectedRange().length, 0)
    }

    func testFastMouseSelectionAcrossMarkdown() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: RitaMarkdownView(markdown: "## 标题\n\n第一段 **重点**\n\n第二段内容"))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        func reader(_ view: NSView) -> SelectableReply.Reader? {
            if let r = view as? SelectableReply.Reader { return r }
            for child in view.subviews { if let r = reader(child) { return r } }
            return nil
        }
        let view = try XCTUnwrap(reader(host))
        XCTAssertGreaterThan(view.bounds.height, 40)
        func mouse(_ kind: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: view.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let end = NSPoint(x: view.bounds.width - 4, y: view.bounds.height - 4)
        let down = try mouse(.leftMouseDown, NSPoint(x: 1, y: 6))
        NSApp.postEvent(try mouse(.leftMouseUp, end), atStart: true)
        NSApp.postEvent(try mouse(.leftMouseDragged, end), atStart: true)
        view.mouseDown(with: down)
        XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), "标题\n第一段 重点\n第二段内容")
    }

    func testFirstOnlineAndExplicitGroupRepliesAndOffice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("speaker")
        let script = #"""
        #!/bin/sh
        if [ -f Updated.swift ] || [ -f Example.swift ]; then
          case "$*" in *"private body"*|*"不要调用工具"*) exit 1;; esac
          grep -q 'private body' ./*.swift || exit 1
          [ ! -f Updated.swift ] || set -- updated
          [ ! -f Example.swift ] || set -- received
        fi
        case "$*" in
          updated) echo '{"type":"item.completed","item":{"type":"agent_message","text":"updated"}}'
                         echo '{"type":"result","result":"updated"}';;
          received) echo '{"type":"item.completed","item":{"type":"agent_message","text":"received"}}'
                         echo '{"type":"result","result":"received"}';;
          *"只返回 ID"* ) exit 1;;
          *"群内点名"*|*"@所有人 都报数"*) echo '{"type":"item.completed","item":{"type":"agent_message","text":"first"}}'
                         echo '{"type":"result","result":"second"}';;
          *"两种观点"*) sleep 1
                         echo '{"type":"item.completed","item":{"type":"agent_message","text":"first"}}'
                         echo '{"type":"result","result":"second"}';;
          *) echo '{"type":"item.completed","item":{"type":"agent_message","text":"[PASS]"}}'
             echo '{"type":"result","result":"fixture"}';;
        esac
        """#
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let prober = EngineProber(environment: [EngineID.claude.envOverrideKey: url.path,
                                               EngineID.codex.envOverrideKey: url.path], homeDirectory: root.path)
        let core = try RitaRuntimeCore(config: config, prober: prober)
        let project = try await core.createProject(CreateProjectRequest(name: "Test", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(runtimeCore: core, panelDefaults: defaults)
        store.projects = [project]
        store.threads = [thread]
        store.selectedProjectID = project.id
        store.selectedThreadID = thread.id
        store.threadParticipants[thread.id] = ["codex", "claude"]
        store.engines = [EngineID.codex, .claude].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready, executablePath: url.path)
        }
        let assignment = "上面说的性能问题 你们也每个人领取一两个任务 完成优化吧"
        let team = store.collaborationRoute(assignment, in: thread.id).parallel
        let plan = RelayIntentPlan(goal: assignment, participants: team.map { RelayParticipant(engineID: $0, role: "") })
        XCTAssertEqual(plan.participants.compactMap(\.engineID), [.codex, .claude])
        var failed = try await core.relayCoordinator.beginRelay(threadID: thread.id, projectID: project.id,
            repoPath: nil, plan: plan, createIsolatedWorktree: false)
        failed.status = .waitingUser
        failed.stopReason = .engineError
        failed.participants[0].revisions = [assignment]
        try await core.store.updateRelayRun(failed)
        store.activeRelayByThread[thread.id] = failed
        store.messagesByThread[thread.id] = [PrototypeMessage(role: .user, authorName: "You", content: assignment)]
        XCTAssertEqual(store.recoverableAssignment, assignment)
        XCTAssertTrue(store.resumesRelay("继续"))
        XCTAssertFalse(store.resumesRelay(assignment))
        store.messagesByThread[thread.id] = []
        store.composerText = "帮我看看这份设计有哪些不足"
        await store.sendMessage()
        for _ in 0..<100 where store.isStreaming { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(store.currentMessages.last?.engineID, .codex)
        XCTAssertEqual(store.currentThreadRelay?.status, .aborted)
        XCTAssertEqual(store.currentMessages.count, 2)
        let runs = try await core.listRuns(threadID: thread.id)
        XCTAssertEqual(runs.count, 1)
        XCTAssertTrue(runs.allSatisfy { $0.status == .completed })
        store.composerText = "@Unknown hello"
        await store.sendMessage()
        XCTAssertNotNil(store.currentThreadError)
        XCTAssertEqual(store.currentMessages.count, 2)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ConversationView(store: store).environment(store).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        store.composerText = "两种观点"
        await store.sendMessage()
        store.composerText = "告诉我你们是啥模型"
        let queue = try await control(.button, label: L10n.pick("排到下一条", "Queue next"))
        _ = queue.accessibilityPerformPress?()
        for _ in 0..<30 where store.queuedPreview == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.queuedPreview, "告诉我你们是啥模型")
        for prompt in ["discard", "@所有人 都报数"] {
            store.composerText = prompt
            await store.sendMessage()
        }
        store.cancelNextTurn(at: 1)
        XCTAssertEqual(store.queuedPreviews, ["告诉我你们是啥模型", "@所有人 都报数"])
        for _ in 0..<200 where store.isStreaming || store.isSending || store.queuedPreview != nil {
            try await Task.sleep(for: .milliseconds(30))
        }
        let allRuns = try await core.listRuns(threadID: thread.id)
        XCTAssertEqual(allRuns.count, 5)
        XCTAssertEqual(store.currentMessages.filter { $0.role == .user }.suffix(2).map(\.content), ["告诉我你们是啥模型", "@所有人 都报数"])
        let parallel = store.currentMessages.suffix(2)
        XCTAssertEqual(Set(parallel.compactMap(\.engineID)), [.claude, .codex])
        XCTAssertEqual(Set(parallel.map(\.content)), ["first", "second"])
        for (question, file, reply) in [("你们看看这个项目", "Example.swift", "received"), ("现在呢？", "Updated.swift", "updated")] {
            try "private body".write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
            store.composerText = question
            await store.sendMessage()
            for _ in 0..<150 where store.isStreaming || store.isSending { try await Task.sleep(for: .milliseconds(30)) }
            XCTAssertEqual(store.currentMessages.last?.content, reply)
            try FileManager.default.removeItem(at: root.appendingPathComponent(file))
        }
        let roster = try await control(.button, label: L10n.pick("群聊成员", "Group Members"))
        _ = roster.accessibilityPerformPress?()
        let before = store.roomMembers(for: thread.id)
        try await press(L10n.pick("添加成员", "Add members"))
        _ = try await control(.button, label: L10n.pick("完成", "Done"))
        XCTAssertEqual(store.roomMembers(for: thread.id), before)
        try await press(L10n.pick("加入 WorkBuddy", "Add WorkBuddy"))
        for _ in 0..<80 where !store.roomMembers(for: thread.id).contains(.workbuddy) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.roomMembers(for: thread.id), before + [.workbuddy])
        try await press(L10n.pick("完成", "Done"))
        func containsOffice(_ view: NSView) -> Bool {
            if let web = view as? WKWebView { return web.url?.lastPathComponent == "index.html" }
            return view.subviews.contains { containsOffice($0) }
        }
        let animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            let loaded = NSApp.windows.filter(\.isVisible).compactMap(\.contentView).contains { containsOffice($0) }
            if loaded == animated {
                let edit = try await control(.button, label: L10n.pick("编辑 Codex 的群名片", "Edit Codex group profile"))
                _ = edit.accessibilityPerformPress?()
                try await enter("大肥鱼", in: L10n.pick("群昵称", "Group nickname"))
                let done = try await control(.button, label: L10n.pick("完成", "Done"))
                _ = done.accessibilityPerformPress?()
                for _ in 0..<50 where store.roomName(.codex, in: thread.id) != "大肥鱼" { try await Task.sleep(for: .milliseconds(20)) }
                XCTAssertEqual(store.roomName(.codex, in: thread.id), "大肥鱼")
                XCTAssertEqual(store.resolveMentionTarget(from: "@大肥鱼 hello").bot?.engineID, .codex)
                XCTAssertEqual(store.collaborationRoute("@大肥鱼 @Claude hello", in: thread.id).parallel, [.codex, .claude])
                let other = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Second"))
                XCTAssertEqual(store.roomName(.codex, in: other.id), "Codex")
                try await store.saveCard(RoomCard(nickname: "大肥鱼", prompt: "ROLE_TEST"), engine: .codex, in: thread.id)
                let restored = AppStore(panelDefaults: defaults)
                XCTAssertEqual(restored.roomName(.codex, in: thread.id), "大肥鱼")
                XCTAssertTrue(restored.roomInstruction(.codex, in: thread.id).contains("ROLE_TEST"))
                XCTAssertTrue(store.roomInstruction(.claude, in: thread.id).isEmpty)
                XCTAssertTrue(store.roomInstruction(.codex, in: other.id).isEmpty)
                try await store.saveCard(RoomCard(), engine: .codex, in: thread.id)
                return
            }
        }
        XCTFail("Room scene visibility mismatch, expected animation: \(animated)")
    }

    func testCloseInspectorFromStart() async throws {
        _ = NSApplication.shared
        let store = AppStore()
        store.showInspector = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: InspectorView(store: store).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        try await press(L10n.pick("关闭右侧栏", "Close Inspector"))
        XCTAssertFalse(store.showInspector)
    }

    func testAttachmentKindsAndPreview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("回复全文.md")
        try "# 标题".write(to: url, atomically: true, encoding: .utf8)
        let icon = try XCTUnwrap(NSImage(systemSymbolName: "photo", accessibilityDescription: nil))
        try XCTUnwrap(icon.tiffRepresentation).write(to: root.appendingPathComponent("cover.tiff"))
        let files = ["回复全文.md", "main.swift", "data.zip", "cover.tiff", "guide.MARKDOWN", "x.ritaundefined"]
            .map { MessageAttachment.from(path: root.appendingPathComponent($0).path) }
        XCTAssertEqual(files.map(\.kind), [.markdown, .code, .archive, .image, .markdown, .unknown])
        let docs = ["README.md", "docs/README.md"].map { MessageAttachment.from(path: root.appendingPathComponent($0).path) }
        XCTAssertEqual(MarkdownFiles.distinguishNames(docs, root: root.path).map(\.displayName), ["README.md", "docs/README.md"])
        XCTAssertEqual(AttachmentStrip.columns(files).map(\.count), [3, 1, 2])
        XCTAssertEqual(MessageAttachment.from(path: root.path).kind, .folder)
        for ext in ["pdf", "pptx", "docx", "xlsx", "webp", "mov"] {
            XCTAssertTrue(AttachmentKind.detect(root.appendingPathComponent("test." + ext)).large, ext)
        }
        _ = NSApplication.shared
        let store = AppStore()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 170),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: AttachmentStrip(items: files, quote: { _ in })
            .environment(store).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(150))
        let view = try XCTUnwrap(window.contentView)
        let point = view.convert(NSPoint(x: 70, y: view.isFlipped ? 20 : view.bounds.height - 20), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(click)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.previewFileURL, url)
        XCTAssertEqual(store.inspectorTab, .files)
    }

    func testWorkBuddyOnlyReportsKnownTurnCost() {
        func events(_ engine: EngineID, _ scope: String, _ status: String, _ amount: String) -> [CLIStreamEvent] {
            let line = #"{"type":"result","_meta":{"codebuddy.ai/turnUsage":{"scope":"\#(scope)","total":{"creditStatus":"\#(status)","credits":\#(amount)}}}}"#
            return CLIRunner.extractStreamEvents(engine: engine, line: line, alreadyEmittedText: true)
        }
        XCTAssertEqual(events(.workbuddy, "turn", "known", "0"), [.workBuddyCredits(0)])
        XCTAssertEqual(events(.workbuddy, "turn", "known", "1.5"), [.workBuddyCredits(1.5)])
        XCTAssertTrue(events(.workbuddy, "turn", "unknown", "0").isEmpty)
        XCTAssertTrue(events(.workbuddy, "session", "known", "3").isEmpty)
        XCTAssertTrue(events(.claude, "turn", "known", "3").isEmpty)
        XCTAssertTrue(events(.workbuddy, "turn", "known", "true").isEmpty)
    }

    func testReplyAndSingleFileInspector() async throws {
        _ = NSApplication.shared
        let store = AppStore()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let body = String(repeating: "## 本阶段结果\n\n**讨论** 完成，已整理出可独立验证的步骤。现在可以打开附件阅读完整记录。\n\n", count: 25)
        let url = root.appendingPathComponent("Reply.md")
        try body.write(to: url, atomically: true, encoding: .utf8)
        store.previewFile(url)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 830, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: HStack {
            ReplyDocument(text: String(body.prefix(170))).padding().frame(width: 390)
            Divider()
            InspectorView(store: store)
        }.environment(store).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(380))
        func checkWidth(_ view: NSView) -> Bool {
            if let reader = view as? SelectableReply.Reader, reader.string.count > 300 {
                XCTAssertGreaterThan(reader.bounds.width, 260)
                XCTAssertEqual(reader.textContainer?.containerSize.width ?? 0, reader.bounds.width, accuracy: 1)
                return true
            }
            return view.subviews.contains(where: checkWidth)
        }
        try await press(L10n.pick("预览 Markdown", "Preview Markdown"))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(checkWidth(try XCTUnwrap(window.contentView)))
        try await press(L10n.pick("查看源码", "View Source"))
        try await press(L10n.t("inspector.quote_to_chat"))
        XCTAssertEqual(store.pendingAttachments.first?.path, url.path)
        try await press(L10n.pick("展开全文", "Show full reply"))
        try await press(L10n.pick("收起", "Collapse"))
        let html = root.appendingPathComponent("test.HTML")
        try "<h1>Preview</h1><script>document.body.innerHTML='bad'</script>".write(to: html, atomically: true, encoding: .utf8)
        store.previewFile(html)
        try await press(L10n.pick("预览 HTML", "Preview HTML"))
        func webView(_ view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view.subviews.lazy.compactMap { webView($0) }.first
        }
        try await Task.sleep(for: .milliseconds(250))
        let web = try XCTUnwrap(webView(try XCTUnwrap(window.contentView)))
        for _ in 0..<50 where web.isLoading { try await Task.sleep(for: .milliseconds(100)) }
        let heading = try await web.evaluateJavaScript("document.querySelector('h1')?.textContent")
        XCTAssertEqual(heading as? String, "Preview")
        try await press(L10n.pick("查看源码", "View Source"))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(webView(try XCTUnwrap(window.contentView)))
    }

    func testGroupIconDropAndMention() async throws {
        _ = NSApplication.shared
        let store = AppStore()
        let thread = ThreadRecord(projectID: "p", title: "Group")
        store.threads = [thread]
        store.selectedThreadID = thread.id
        store.threadParticipants[thread.id] = ["codex", "claude", "dsh"]
        store.engines = [EngineID.codex, .claude, .workbuddy].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready)
        }
        store.composerText = "draft"
        XCTAssertFalse(store.chooseSpeaker("engine:dsh", in: thread.id))
        XCTAssertFalse(store.chooseSpeaker("engine:workbuddy", in: thread.id))
        XCTAssertFalse(store.chooseSpeaker("engine:codex", in: "other"))
        XCTAssertEqual(store.composerText, "draft")
        XCTAssertTrue(store.chooseSpeaker("engine:claude", in: thread.id))
        XCTAssertEqual(store.composerText, "@Claude Code draft")
        XCTAssertTrue(store.chooseSpeaker("engine:codex", in: thread.id))
        XCTAssertTrue(store.chooseSpeaker("engine:claude", in: thread.id))
        XCTAssertEqual(store.composerText, "@Claude Code @Codex draft")
        XCTAssertEqual(store.composerBody, "draft")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ConversationView(store: store).environment(store).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        let mention = L10n.t("composer.mention_help")
        for label in [mention, L10n.pick("模型", "Model")] {
            let button = try await control(.button, label: label)
            let frame = try XCTUnwrap(button.accessibilityFrame?())
            XCTAssertGreaterThanOrEqual(frame.width, 28)
            XCTAssertGreaterThanOrEqual(frame.height, 28)
        }
        try await press(mention)
        XCTAssertEqual(store.mentionQuery, "")
        _ = try await control(.button, label: L10n.pick("所有人", "All Agents"))
        try await press(mention)
        XCTAssertNil(store.mentionQuery)
        try await press(L10n.pick("移除 Claude Code", "Remove Claude Code"))
        XCTAssertEqual(store.composerText, "@Codex draft ")
        store.composerBody = "你是啥模型"
        XCTAssertEqual(store.composerText, "@Codex 你是啥模型")
        try await press(L10n.pick("移除 Codex", "Remove Codex"))
        XCTAssertEqual(store.composerText, "你是啥模型")
        let topic = "@所有人 讨论下本项目 出一份 spec 唯一基准 引导后续 3 天的开发"
        let workers = store.collaborationRoute(topic, in: thread.id).parallel
        XCTAssertEqual(Set(workers), [.claude, .codex])
        let job = store.assignment(topic, workers: workers, in: thread.id)
        XCTAssertTrue(job.reportOnly)
        XCTAssertFalse(job.edits)
        XCTAssertTrue(RelayLifecycle.explicitlyRequestsDiscussion("@所有人 讨论方案"))
        var run = RelayRunRecord(threadID: thread.id, projectID: "p", goal: topic,
            participants: [RelayParticipant(engineID: .codex, role: "圆桌讨论", mode: .discussion), RelayParticipant(engineID: .claude, role: "圆桌讨论", mode: .discussion)],
            status: .running, currentRound: 1, maxRounds: 3, activeParticipantKey: "engine:codex")
        let opening = RelayLifecycle.buildRelayPromptHarness(run: run, participant: run.participants[0], deltaContext: "", gitDiffStat: nil)
        XCTAssertTrue(opening.contains("协调者"))
        XCTAssertFalse(AppStore.relayFailureMessage(run, member: "engine:codex").contains("暂停"))
        run.status = .waitingUser
        XCTAssertTrue(AppStore.relayFailureMessage(run, member: "engine:codex").contains("暂停"))
        let all = store.collaborationRoute("@所有人 你们各自是什么模型", in: thread.id)
        XCTAssertEqual(Set(all.parallel), [.claude, .codex])
        let floor = try XCTUnwrap(store.collaborationRoute("你们所有人轮流发个言", in: thread.id).plan)
        XCTAssertEqual(floor.participants.first?.openFloor, true)
        XCTAssertEqual(floor.maxRounds, 2)
        XCTAssertEqual(Set(floor.participants.compactMap(\.engineID)), [.claude, .codex])
        XCTAssertEqual(store.collaborationRoute("大家@所有人 先自我介绍", in: thread.id).parallel.count, 2)
        XCTAssertEqual(store.collaborationRoute("@Codex 讨论一下这个 spec", in: thread.id).parallel, [.codex])
        XCTAssertTrue(RelayLifecycle.explicitlyRequestsDiscussion("你们所有人轮流发个言"))
        let steps = try XCTUnwrap(RelayLifecycle.parseIntent(from: "先由 Codex 实现登录模块，再交给 Claude Code 审阅"))
        XCTAssertEqual(steps.participants.compactMap(\.engineID), [.codex, .claude])
        let providers = try ["engine:claude", "engine:codex"].map { key in
            NSItemProvider(item: try JSONEncoder().encode(AgentDrag(botID: key)) as NSData, typeIdentifier: "public.json")
        }
        let keys = await ConversationView.droppedAgents(providers)
        XCTAssertEqual(keys, ["engine:claude", "engine:codex"])
        let dropped = await store.dropSpeakers(keys, in: thread.id)
        XCTAssertTrue(dropped)
        XCTAssertEqual(store.composerBody, "你是啥模型")
        XCTAssertEqual(RitaRuntimeCore.parseMentionedEngines(in: store.composerText), [.claude, .codex])
    }

    func testRoundWorkflow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let tools: [(EngineID, String)] = [(.claude, "claude"), (.antigravity, "agy"), (.codex, "codex"), (.workbuddy, "codebuddy")]
        var environment: [String: String] = [:]
        let script = #"""
        #!/bin/sh
        case "${0##*/}" in
          claude)
            echo "$*" >> "$0.args"
            sleep 0.3
            printf '%s\n' '{"type":"result","result":"Claude notes\n[DONE]"}';;
          agy)
            case "$*" in *"--no-server --mode plan"*) ;; *) exit 2;; esac
            if /usr/bin/touch "$0.forbidden" 2>/dev/null; then exit 3; fi
            echo '{"event":"result","result":{"status":"SUCCESS","response":"Antigravity notes"}}';;
          codex)
            echo "$*" >> "$0.args"
            printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Codex build\n[DONE]"}}';;
          codebuddy)
            echo "$*" >> "$0.args"
            printf '%s\n' '{"type":"result","result":"WorkBuddy build\n[DONE]","_meta":{"codebuddy.ai/turnUsage":{"scope":"turn","total":{"creditStatus":"known","credits":1.25}}}}';;
        esac
        """#
        for (engine, name) in tools {
            let url = root.appendingPathComponent(name)
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            environment[engine.envOverrideKey] = url.path
        }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                   socketPath: "/tmp/rita-\(UUID().uuidString).sock", tcpAddress: nil, authToken: "offline")
        let core = try RitaRuntimeCore(config: config, prober: EngineProber(environment: environment, homeDirectory: root.path))
        let project = try await core.createProject(CreateProjectRequest(name: "Test", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Plan"))
        let store = AppStore(runtimeCore: core)
        let server = LocalServer(core: core, config: config, relayControl: store.relayControl)
        _ = try server.start()
        defer { server.stop() }
        let client = RitaRelayClient(config: config)
        store.projects = [project]
        store.threads = [thread]
        store.selectedThreadID = thread.id
        store.threadParticipants[thread.id] = tools.map { $0.0.rawValue }
        store.engines = tools.map { EngineRecord(id: $0.0, displayName: $0.1, status: .ready, executablePath: environment[$0.0.envOverrideKey]) }
        store.composerText = "Claude 和 Antigravity 讨论文档三轮，GPT 和 WorkBuddy 开发两轮"
        let plan = try XCTUnwrap(store.collaborationRoute(store.composerText, in: thread.id).plan)
        XCTAssertEqual(plan.maxRounds, 7)
        XCTAssertEqual(plan.participants.map(\.rounds), [3,3,2,2])
        XCTAssertNil(RoundWorkflow.parse("Claude 和 Antigravity 讨论文档三轮，GPT 和 WorkBuddy 不要开发两轮"))
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ConversationView(store: store).environment(store).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        _ = try await control(.staticText, label: L10n.pick("讨论 ×3", "Discuss ×3"))
        _ = try await control(.staticText, label: L10n.pick("开发 ×2", "Build ×2"))
        try await press(L10n.pick("发送", "Send"))
        for _ in 0..<200 where store.isStreaming || !store.composerText.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(store.currentThreadError)
        XCTAssertEqual(store.currentThreadRelay?.status, .done)
        let runs = try await core.store.listRuns(threadID: thread.id)
        XCTAssertEqual(runs.count, 10)
        let saved = try await core.store.listMessages(threadID: thread.id)
        XCTAssertEqual(saved.compactMap(\.workBuddyCredits), [1.25, 1.25])
        XCTAssertEqual(store.currentMessages.compactMap(\.workBuddyCredits), [1.25, 1.25])
        XCTAssertTrue(saved.allSatisfy { $0.workBuddyCredits == nil || $0.authorKey == "engine:workbuddy" })
        for step in stride(from: 0, to: 6, by: 2) where runs.count == 10 {
            let left = runs[step], right = runs[step + 1]
            XCTAssertLessThan(max(left.startedAt, right.startedAt), min(try XCTUnwrap(left.finishedAt), try XCTUnwrap(right.finishedAt)))
        }
        XCTAssertEqual(runs.suffix(4).map(\.targetID), ["codex","workbuddy","codex","workbuddy"])
        for offset in stride(from: 0, to: 6, by: 2) {
            XCTAssertEqual(Set(runs.dropFirst(offset).prefix(2).map(\.targetID)), ["claude", "antigravity"])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("agy.forbidden").path))
        let args = try String(contentsOf: root.appendingPathComponent("codex.args"), encoding: .utf8)
        XCTAssertTrue(args.contains("Antigravity notes") && args.contains("Claude notes") && args.contains("--dangerously-bypass-approvals-and-sandbox"))
        XCTAssertEqual(store.currentMessages.filter { $0.role == .assistant }.count, 10)

        let rooms = try await client.threads()
        XCTAssertEqual(rooms.map(\.id), [thread.id])
        store.composerText = "unsent"
        let started = try await client.start(threadID: thread.id, prompt: plan.goal)
        XCTAssertEqual(store.composerText, "unsent")
        let runID = started.runID
        let state = try await client.status(threadID: thread.id)
        XCTAssertEqual(state.runID, runID)
        XCTAssertEqual(state.active, [.claude, .antigravity])
        XCTAssertEqual(state.candidates, [.codex, .workbuddy])
        let chosen = try await client.choose(.workbuddy, for: state)
        XCTAssertEqual(chosen.next, .workbuddy)
        XCTAssertEqual(store.nextSpeaker?.engineID, .workbuddy)
        do {
            _ = try await client.choose(.codex, for: state)
            XCTFail("A stale client must not override a newer choice")
        } catch RelayClientError.conflict {}
        _ = try await client.choose(nil, for: chosen)
        XCTAssertNil(store.nextSpeaker)
        store.composerText = "@"
        try await press("WorkBuddy")
        XCTAssertEqual(store.nextSpeaker?.engineID, .workbuddy)
        try await press(L10n.pick("取消指定", "Cancel handoff"))
        XCTAssertNil(store.nextSpeaker)
        store.composerText = "@WorkBuddy @Codex"
        await store.sendMessage()
        XCTAssertEqual(store.composerText, "")
        XCTAssertEqual(store.nextSpeakers.compactMap(\.engineID), [.workbuddy, .codex])
        XCTAssertFalse(store.chooseSpeaker("engine:claude", in: thread.id))
        for _ in 0..<200 where store.isStreaming { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(store.currentThreadRelay?.id, runID)
        XCTAssertEqual(store.currentThreadRelay?.generation, 1)
        XCTAssertNil(store.nextSpeaker)
        let reordered = try await core.store.listRuns(threadID: thread.id)
        let final = try await client.status(threadID: thread.id)
        XCTAssertEqual(final.status, .done)
        XCTAssertTrue(final.active.isEmpty)
        XCTAssertEqual(reordered.count, 20)
        XCTAssertEqual(reordered.suffix(4).map(\.targetID), ["workbuddy","codex","workbuddy","codex"])

        store.composerText = "@WorkBuddy @Codex"
        try await press(L10n.pick("发送", "Send"))
        for _ in 0..<100 where store.isStreaming || store.isSending || !store.composerText.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        let continued = try await core.store.listRuns(threadID: thread.id)
        XCTAssertEqual(continued.count, 22)
        XCTAssertEqual(continued.suffix(2).map(\.targetID), ["workbuddy", "codex"])
        XCTAssertTrue(store.composerText.isEmpty)
        XCTAssertTrue(store.nextSpeakers.isEmpty)
    }

    func testSidebarDisclosureTargets() async throws {
        _ = NSApplication.shared
        let store = AppStore()
        let project = ProjectRecord(name: "Fixture", rootPath: "/tmp")
        store.projects = [project]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 244, height: 740),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: SidebarView(store: store)
            .environment(store).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))
        func outline(in view: NSView) -> NSOutlineView? {
            if let list = view as? NSOutlineView { return list }
            return view.subviews.compactMap { outline(in: $0) }.first
        }
        let list = try XCTUnwrap(outline(in: try XCTUnwrap(window.contentView)))
        let count = list.numberOfRows
        XCTAssertGreaterThanOrEqual(count, 4)
        // The empty project contributes a folder row and a new-chat row.
        let heading = list.rect(ofRow: count - 3)
        let point = list.convert(NSPoint(x: heading.midX, y: heading.midY), to: nil)
        for expected in [count - 2, count] {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(click)
            }
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(list.numberOfRows, expected)
        }
        XCTAssertNil(store.sidebarSelection)
    }

    func testSidebarStaysInsideWindowWithPendingDecision() async throws {
        _ = NSApplication.shared
        let store = AppStore()
        let project = ProjectRecord(name: "Fixture", rootPath: "/tmp")
        let thread = ThreadRecord(projectID: project.id, title: "Sample")
        store.projects = [project]
        store.threads = [thread]
        store.selectedProjectID = project.id
        store.selectedThreadID = thread.id
        store.sidebarSelection = .thread(thread.id)
        store.messagesByThread[thread.id] = [PrototypeMessage(role: .assistant, authorName: "Codex",
            engineID: .codex, content: String(repeating: "## Section\n\n- Item\n\n", count: 80))]
        store.activeRelayByThread[thread.id] = RelayRunRecord(threadID: thread.id, projectID: project.id,
            goal: "Review", participants: [], status: .waitingUser,
            lastHandoffReason: String(repeating: "确认继续执行下一步吗？", count: 9), stopReason: .needsUser)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 800),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "rita.builtin.office")
        let host = NSHostingView(rootView: MainWorkspaceView(store: store).defaultAppStorage(defaults)
            .environment(store).environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        for size in [CGSize(width: 1240, height: 800), CGSize(width: 960, height: 640)] {
            window.setContentSize(size)
            try await Task.sleep(for: .milliseconds(300))
            for label in [L10n.pick("群聊成员", "Group Members"), L10n.t("quota.title"), L10n.pick("同意", "Yes")] {
                let button = try await control(.button, label: label)
                let rect = try XCTUnwrap(button.accessibilityFrame?())
                XCTAssertTrue(window.frame.contains(rect), "\(label) outside window: \(rect)")
            }
            store.activeRelayByThread[thread.id]?.lastHandoffReason = String(repeating: "Review this proposal? ", count: 100)
        }
    }

    func testOfficeIntervalChangeRefreshesExternalRuns() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(60, forKey: "rita.office.interval")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let core = try RitaRuntimeCore(config: config)
        let store = AppStore(runtimeCore: core)
        let project = try await core.createProject(CreateProjectRequest(name: "Fixture", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "CLI"))
        let run = try await core.store.insertRun(RunRecord(threadID: thread.id, targetKind: "engine", targetID: "codex", status: .running))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 150),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: VStack {
            OfficeIntervalPicker(interval: Binding(get: { defaults.integer(forKey: "rita.office.interval") }, set: { defaults.set($0, forKey: "rita.office.interval") }))
            AgentOffice(store: store)
        }.defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        let name = try XCTUnwrap(store.bots.first { $0.engineID == .codex }?.name)
        try await press(name + "  " + L10n.pick("运行中", "Running"))
        XCTAssertNil(store.sidebarSelection)
        try await press(L10n.pick("运行中的会话", "Running chat"))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(store.sidebarSelection, .thread(thread.id))
        let fast = try await control(.radioButton, label: L10n.pick("1 秒", "1 s"))
        _ = fast.accessibilityPerformPress?()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(defaults.integer(forKey: "rita.office.interval"), 1)
        try await core.store.finishRun(id: run.id, status: .completed, exitCode: 0, errorMessage: nil)
        _ = try await core.store.insertRun(RunRecord(threadID: thread.id, targetKind: "engine", targetID: "claude", status: .running))
        let next = try XCTUnwrap(store.bots.first { $0.engineID == .claude }?.name)
        _ = try await control(.button, label: next + "  " + L10n.pick("运行中", "Running"))
    }

    func testOfficeStripKeepsAgentOrder() async throws {
        let store = AppStore()
        store.engines = EngineID.allCases.map { EngineRecord(id: $0, displayName: $0.displayName, status: .ready) }
        let thread = ThreadRecord(projectID: "project", title: "WorkBuddy")
        store.threads = [thread]
        let idle = AgentOffice.seats(AgentOffice.members(store, snapshot: [:]))
        store.typingAgentsByThread[thread.id] = [.workbuddy]
        let rows = AgentOffice.members(store, snapshot: ["other": ["engine:workbuddy"]])
        let seats = AgentOffice.seats(rows)
        XCTAssertEqual(seats.map(\.botID), idle.map(\.botID))
        XCTAssertEqual(rows.filter { $0.agent == "workbuddy" }.count, 2)
        XCTAssertEqual(seats.first { $0.agent == "workbuddy" }?.status, "typing")

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 212, height: 48),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: AgentOffice(store: store)
            .environment(\.ritaScale, 1.5).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        let last = try XCTUnwrap(seats.last)
        XCTAssertEqual(last.agent, "workbuddy")
        let before = store.sidebarSelection
        try await press(last.label)
        _ = try await control(.button, label: L10n.pick("新建会话", "New chat"))
        XCTAssertEqual(store.sidebarSelection, before)
        try await press(thread.title)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.sidebarSelection, .thread(thread.id))
    }

    func testOfficeGroupIsolation() {
        let store = AppStore()
        let a = ThreadRecord(projectID: "one", title: "A")
        let b = ThreadRecord(projectID: "one", title: "B")
        let direct = ThreadRecord(projectID: "one", title: "Codex", botID: "engine:codex")
        store.threads = [a, b, direct]
        store.selectedThreadID = a.id
        store.threadParticipants[a.id] = ["claude", "codex"]
        store.threadParticipants[b.id] = ["codex"]
        store.typingAgentsByThread[a.id] = [.codex]
        XCTAssertEqual(RoomOffice.members(store, in: a.id).map(\.status), ["idle", "typing"])
        XCTAssertEqual(RoomOffice.members(store, in: b.id).map(\.status), ["idle"])
        store.externalMembers[b.id] = ["engine:codex"]
        XCTAssertEqual(RoomOffice.members(store, in: b.id).map(\.status), ["typing"])
        XCTAssertTrue(RoomOffice.members(store, in: direct.id).isEmpty)
    }

    func testOfficeInteraction() async throws {
        _ = NSApplication.shared
        let store = AppStore()
        let thread = ThreadRecord(projectID: "project", title: "Sample")
        store.threads = [thread]
        store.typingAgentsByThread[thread.id] = [.codex]
        let rows = AgentOffice.members(store, snapshot: ["other": ["engine:codex"]])
        XCTAssertEqual(Set(rows.compactMap(\.thread)), ["other", thread.id])
        let row = try XCTUnwrap(rows.first { $0.thread == thread.id })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 160),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: AgentOffice(store: store).environment(\.accessibilityEnabled, true))
        window.center()
        window.makeKeyAndOrderFront(nil)
        let before = store.sidebarSelection
        try await press(row.label)
        _ = try await control(.button, label: L10n.pick("新建会话", "New chat"))
        XCTAssertEqual(store.sidebarSelection, before)
        try await press(thread.title)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.sidebarSelection, .thread(thread.id))
    }

    func testOfficeOfflineScene() async throws {
        _ = NSApplication.shared
        let page = try XCTUnwrap(OfficeScene.page)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        let web = WKWebView()
        window.contentView = web
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            if !web.isLoading { break }
        }
        _ = try await web.evaluateJavaScript("refresh([{key:'sample',name:'Sample',agent:'codex',status:'typing'}])")
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            if try await web.evaluateJavaScript("office.people.size === 1 && office.cw > 0") as? Bool == true { break }
        }
        // Off-screen windows may have requestAnimationFrame suspended.
        let hits = try await web.evaluateJavaScript("office.frame(performance.now()); office.hit.length")
        XCTAssertEqual(hits as? Int, 1)
        let count = try await web.evaluateJavaScript("office.people.size")
        XCTAssertEqual(count as? Int, 1)
        let bounded = try await web.evaluateJavaScript("""
            office.nameplates = [];
            office.bubble({s:{name:"DeepSeek Harness", status:"typing"},path:[],mode:"work"}, {x:5,y:4});
            office.nameplates.some(b=>b.yy>=8 && b.cx>=b.w/2)
            """)
        XCTAssertEqual(bounded as? Bool, true)
        let renderer = try await web.evaluateJavaScript("office instanceof Office && typeof Office3D === 'undefined'")
        XCTAssertEqual(renderer as? Bool, true)
        for asset in ["office3d.js", "models.js"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: page.deletingLastPathComponent().appendingPathComponent(asset).path))
        }
    }

    func testModelSelectionAppliesImmediatelyToNextRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = root.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$@" > "$0.args"
        case "$2" in
          *"Rita static panel"*) printf '%s\\n' '{"type":"result","result":"[\\"Build\\",\\"Ship\\"]"}'; exit 0;;
        esac
        if [ "$2" = "fixture request" ]; then
          echo '{"type":"stream_event","event":{"delta":{"type":"thinking_delta","text":"hidden"}}}'
          sleep 2
        fi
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
        store.engines = [EngineRecord(id: .claude, displayName: "Claude", status: .ready,
            quotaMetadataJSON: #"{"configured_models":[{"id":"configured-a"},{"id":"configured-b"}]}"#)]
        store.composerText = "fixture request"

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ConversationView(store: store).environment(store).environment(\.accessibilityEnabled, true))
        window.center()
        window.makeKeyAndOrderFront(nil)

        let model = L10n.pick("模型", "Model")
        try await press(model)
        let modelField = L10n.pick("自定义模型 ID", "Custom model ID")
        try await press(modelField)
        try await enter("discarded", in: modelField)
        try await press(L10n.pick("自定义模型 ID", "Custom model ID"))
        XCTAssertNil(store.modelOverride(threadID: id, botID: bot.id))
        try await press("configured-a")
        try await waitForDismissal()
        XCTAssertEqual(store.modelOverride(threadID: id, botID: bot.id), "configured-a")
        try await press(L10n.pick("发送", "Send"))
        for _ in 0..<80 where store.replyPhases.values.first != .thinking {
            try await Task.sleep(for: .milliseconds(30))
        }
        let started = try XCTUnwrap(store.currentMessages.last?.timestamp)
        let clock = ReplyClock(phase: try XCTUnwrap(store.replyPhases.values.first), started: started)
        XCTAssertEqual(clock.label(at: started.addingTimeInterval(34.8)), L10n.pick("思考中 34s", "Thinking 34s"))
        XCTAssertEqual(store.replyPhases.values.first, .thinking)
        for _ in 0..<150 where store.currentMessages.last?.content != "fixture response" || store.isStreaming {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(store.currentMessages.last?.content, "fixture response")
        XCTAssertTrue(store.replyPhases.isEmpty)
        XCTAssertFalse(store.isStreaming)
        let args = try String(contentsOf: engine.appendingPathExtension("args"), encoding: .utf8)
        XCTAssertTrue(args.hasPrefix("-p\nfixture request\n"))
        XCTAssertTrue(args.contains("--model\nconfigured-a\n"))

        try await press(model)
        try await press("configured-b")
        try await waitForDismissal()
        store.composerText = "next request"
        try await press(L10n.pick("发送", "Send"))
        for _ in 0..<150 where store.isStreaming || store.composerText != "" {
            try await Task.sleep(for: .milliseconds(30))
        }
        let switched = try String(contentsOf: engine.appendingPathExtension("args"), encoding: .utf8)
        XCTAssertTrue(switched.contains("--model\nconfigured-b\n"))
        XCTAssertFalse(switched.contains("--resume"))

        store.composerText = "/plugin release-list 发布清单"
        try await press(L10n.pick("发送", "Send"))
        for _ in 0..<150 where !store.discoveredPlugins.contains(where: { $0.id == "release-list" }) || store.isStreaming {
            try await Task.sleep(for: .milliseconds(30))
        }
        let generated = try XCTUnwrap(store.discoveredPlugins.first { $0.id == "release-list" })
        XCTAssertFalse(generated.enabled)
        let request = try String(contentsOf: engine.appendingPathExtension("args"), encoding: .utf8)
        XCTAssertTrue(request.contains("--model\nconfigured-b\n"))
        XCTAssertFalse(request.contains("--resume"))
        XCTAssertFalse(request.contains("fixture request"))
        await store.reloadThreadMessages(threadID: id)
        XCTAssertTrue(store.currentMessages.last?.content.contains("Build\nShip") == true)
    }

    func testDocumentDecisionPreservesSubjectWithoutAuthorizingPermissionChanges() {
        let question = "是否以 bypassPermissions 重跑，以授权把 v4.0 共识定稿写入 docs/ROUND_TABLE_SPEC.md？"
        XCTAssertEqual(ConversationView.documentDecision(question), "是否将圆桌协作方案 v4.0 共识定稿写入项目文档？")
        XCTAssertNil(ConversationView.documentDecision("是否删除旧的搜索索引？"))
        XCTAssertNil(ConversationView.documentDecision("修改 permissions.allow 并删除现有文档？"))
    }

    func testSharedGoalInComposer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let engine = root.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        case "$*" in
          *"新目标"*) echo '{"type":"result","result":"交付"}'
                       printf '%s\\n' '{"type":"item.completed","item":{"type":"agent_message","text":"验收有依据\\n[DONE]"}}';;
          *) sleep 5;;
        esac
        """
        try script.write(to: engine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
        let prober = EngineProber(environment: [EngineID.claude.envOverrideKey: engine.path,
                                                EngineID.codex.envOverrideKey: engine.path], homeDirectory: root.path)
        let core = try RitaRuntimeCore(config: config, prober: prober)
        let project = try await core.createProject(CreateProjectRequest(name: "Test", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Chat"))
        let store = AppStore(runtimeCore: core)
        store.projects = [project]
        store.selectedProjectID = project.id
        store.threads = [thread]
        store.selectedThreadID = thread.id
        store.threadParticipants[thread.id] = ["claude", "codex"]
        store.engines = [EngineID.claude, .codex].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready, executablePath: "/fixture/codebuddy")
        }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ConversationView(store: store).environment(store).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        await store.startGoal("初始目标", allowEdits: false)
        let pause = try await control(.button, label: "暂停目标")
        _ = pause.accessibilityPerformPress?()
        for _ in 0..<120 where store.isSending || store.isStreaming || store.currentThreadRelay?.status == .running {
            try await Task.sleep(for: .milliseconds(30))
        }
        let paused = try XCTUnwrap(store.currentThreadRelay)
        XCTAssertEqual(paused.status, .waitingUser)
        await store.changeGoal(paused, objective: "新目标")
        XCTAssertEqual(store.currentThreadRelay?.sharedGoal, "新目标")
        let resume = try await control(.button, label: "继续目标")
        _ = resume.accessibilityPerformPress?()
        for _ in 0..<150 where store.currentThreadRelay?.status != .done {
            try await Task.sleep(for: .milliseconds(30))
        }
        let completed = try XCTUnwrap(store.currentThreadRelay)
        XCTAssertEqual(completed.status, .done)
        XCTAssertEqual(completed.currentRound, 2)
        await store.changeGoal(completed, objective: nil)
        XCTAssertNil(store.currentThreadRelay?.sharedGoal)
        XCTAssertTrue(store.currentMessages.contains { $0.content.contains("验收有依据") })
    }

    func testNaturalWorkflowPreviewAndSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let engine = root.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$@" > "$0.args"
        echo '{"type":"result","result":"[NEEDS_USER: Allow Write/Edit in permissions.allow for docs/plan.md?]"}'
        """
        try script.write(to: engine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
        let prober = EngineProber(environment: [EngineID.claude.envOverrideKey: engine.path,
                                                EngineID.codex.envOverrideKey: engine.path], homeDirectory: root.path)
        let core = try RitaRuntimeCore(config: config, prober: prober)
        let project = try await core.createProject(CreateProjectRequest(name: "Test", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Chat"))
        let store = AppStore(runtimeCore: core)
        store.projects = [project]
        store.selectedProjectID = project.id
        store.threads = [thread]
        store.selectedThreadID = thread.id
        store.threadParticipants[thread.id] = ["claude", "codex", "workbuddy"]
        store.engines = [EngineID.claude, .codex, .workbuddy].map {
            EngineRecord(id: $0, displayName: $0.displayName, status: .ready, executablePath: "/fixture/codebuddy")
        }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: ConversationView(store: store).environment(store).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        store.composerText = "大家讨论一下"
        _ = try await control(.staticText, label: L10n.pick("圆桌讨论", "Discussion"))
        store.composerText = "@Claude @Codex 各自评价"
        _ = try await control(.staticText, label: L10n.pick("并行回答", "Parallel replies"))
        XCTAssertEqual(store.collaborationRoute("@Claude @Codex 独立分析这个方案", in: thread.id).parallel, [.claude, .codex])
        let dependency = store.collaborationRoute("@Claude 先对比方案，然后交给 @Codex 总结", in: thread.id)
        XCTAssertEqual(dependency.plan?.participants.map(\.engineID), [.claude, .codex])
        store.composerText = "Claude 先审阅，Codex 再修复"
        _ = try await control(.staticText, label: L10n.pick("接力", "Relay"))
        let route = store.collaborationRoute(store.composerText, in: thread.id)
        XCTAssertEqual(route.plan?.participants.map(\.engineID), [.claude, .codex])
        XCTAssertNil(store.currentThreadRelay)
        XCTAssertNil(store.collaborationRoute("/plugin demo Claude 审阅 Codex 开发", in: thread.id).plan)
        XCTAssertNil(store.collaborationRoute("你好", in: thread.id).plan)
        store.engines.removeAll { $0.id == .claude }
        store.engines.append(EngineRecord(id: .claude, displayName: "Claude", status: .notInstalled, quotaMetadataJSON: #"{"configured_models":[{"id":"sonnet"}]}"#))
        try await press(L10n.pick("发送", "Send"))
        for _ in 0..<50 where store.lastErrorMessage == nil { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(store.lastErrorMessage?.contains("Claude") == true)
        XCTAssertNil(store.currentThreadRelay)

        store.composerText = ""
        store.clearCurrentError()
        let plan = try XCTUnwrap(route.plan)
        let run = try await core.relayCoordinator.beginRelay(threadID: thread.id, projectID: project.id,
            repoPath: nil, plan: plan, createIsolatedWorktree: false)
        store.activeRelayByThread[thread.id] = run
        let activity = L10n.pick("Agent 活动", "Agent activity")
        try await press(activity)
        _ = try await control(.staticText, label: "Codex")
        let running = L10n.pick("运行中", "Running")
        let idle = L10n.pick("空闲中", "Idle")
        _ = try await control(.staticText, label: running)
        _ = try await control(.staticText, label: idle)
        XCTAssertEqual(store.runningMemberIDs, ["engine:claude"])
        try await press(L10n.pick("暂停接力", "Pause relay"))
        for _ in 0..<50 where store.currentThreadRelay?.status == .running { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(store.currentThreadRelay?.status, .waitingUser)
        XCTAssertTrue(store.runningMemberIDs.isEmpty)
        _ = try await control(.staticText, label: idle)
        try await press(activity)
        let other = ThreadRecord(projectID: project.id, title: "Other")
        store.threads.append(other)
        store.selectedThreadID = other.id
        store.typingAgentsByThread[other.id] = [.codex, .workbuddy]
        try await press(activity)
        _ = try await control(.staticText, label: "WorkBuddy")
        XCTAssertEqual(store.runningMemberIDs, ["engine:codex", "engine:workbuddy"])
        _ = try await control(.staticText, label: running)
        try await press(activity)
        store.selectedThreadID = thread.id
        XCTAssertTrue(store.runningMemberIDs.isEmpty)
        try await press(L10n.pick("继续接力", "Resume relay"))
        for _ in 0..<100 where store.currentThreadRelay?.stopReason != .needsUser { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(store.currentThreadRelay?.lastHandoffReason, "Allow Write/Edit in permissions.allow for docs/plan.md?")
        _ = try await control(.staticText, label: "Allow Write/Edit in permissions.allow for docs/plan.md?")
        XCTAssertEqual(store.currentThreadRelay?.stopReason, .needsUser)
        var timeout = try XCTUnwrap(store.currentThreadRelay)
        timeout.stopReason = .timedOut
        try await core.store.updateRelayRun(timeout)
        store.activeRelayByThread[thread.id] = timeout
        try await press(L10n.pick("重试当前成员", "Retry current agent"))
        _ = try await control(.staticText, label: "Allow Write/Edit in permissions.allow for docs/plan.md?")
        store.composerText = "draft"
        for (label, reply) in [(L10n.pick("同意", "Yes"), L10n.pick("是", "Yes")),
                               (L10n.pick("不同意", "No"), L10n.pick("否", "No"))] {
            try await press(label)
            for _ in 0..<100 where store.currentThreadRelay?.participants.first?.revisions?.last != reply || store.isStreaming {
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertEqual(store.currentThreadRelay?.participants.first?.revisions?.last, reply)
            XCTAssertEqual(store.currentThreadRelay?.id, run.id)
        }
        let prompt = "继续，直到达成共识，Codex 开发，Claude 审阅"
        let placeholder = L10n.pick("回复 Claude Code", "Reply to Claude Code")
        try await enter(prompt, in: placeholder)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        for _ in 0..<100 where store.currentThreadRelay?.participants.first?.revisions?.last != prompt || store.isStreaming {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(store.currentThreadRelay?.id, run.id)
        XCTAssertEqual(store.composerText, "draft")
        store.composerText = ""
        XCTAssertEqual(store.currentThreadRelay?.currentRound, run.currentRound)
        XCTAssertEqual(store.currentThreadRelay?.activeParticipantKey, run.activeParticipantKey)
        let args = try String(contentsOf: engine.appendingPathExtension("args"), encoding: .utf8)
        XCTAssertTrue(args.contains("用户修订：" + prompt))
        XCTAssertTrue(args.contains("此前提问：Allow Write/Edit in permissions.allow for docs/plan.md?"))
        XCTAssertFalse(args.contains("交接：Allow Write/Edit in permissions.allow for docs/plan.md?"))
        let latest = try await core.latestRelay(threadID: thread.id)
        XCTAssertEqual(latest?.participants.first?.revisions?.last, prompt)
        await store.dismissCurrentRelay()
        for _ in 0..<50 where store.currentThreadRelay?.status != .aborted { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(store.currentThreadRelay?.status, .aborted)
        let saved = try await core.store.getLatestRelayRun(threadID: thread.id)
        XCTAssertEqual(saved?.canResume, false)

        let catalog = (1...14).map { ["id": "project-very-long-model-name-with-release-number-2026-12-31-\($0)"] }
        let data = try JSONSerialization.data(withJSONObject: ["configured_models": catalog])
        store.engines.removeAll { $0.id == .codex }
        store.engines.append(EngineRecord(id: .codex, displayName: "Codex", status: .ready, quotaMetadataJSON: String(decoding: data, as: UTF8.self)))
        window.setContentSize(NSSize(width: 540, height: 510))
        window.contentView = NSHostingView(rootView: ConversationView(store: store).environment(\.ritaScale, 1.5).environment(\.accessibilityEnabled, true))
        try await press(L10n.pick("模型", "Model"))
        try await press("Claude Code")
        try await press("sonnet")
        _ = try await control(.staticText, label: L10n.pick("会话模型", "Chat models"))
        try await press("Codex")
        XCTAssertEqual(store.modelOverride(threadID: thread.id, botID: "engine:claude"), "sonnet")
        _ = try await control(.button, label: L10n.pick("返回成员", "Back to members"))
        // The scroll view's children aren't always exposed by AppKit. Click the first configured row.
        let popover = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0 != window && $0.accessibilityRole() == .popover })
        let bounds = try XCTUnwrap(popover.contentView?.bounds)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: NSPoint(x: bounds.midX, y: bounds.maxY - 145), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: popover.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            popover.sendEvent(click)
        }
        try await press("Claude Code")
        XCTAssertEqual(store.modelOverride(threadID: thread.id, botID: "engine:codex"), catalog[0]["id"])
        try await press(L10n.pick("默认模型", "Default model"))
        _ = try await control(.button, label: "Codex")
        XCTAssertNil(store.modelOverride(threadID: thread.id, botID: "engine:claude"))
        XCTAssertEqual(store.modelOverride(threadID: thread.id, botID: "engine:codex"), catalog[0]["id"])
    }

    func testMarketplaceInstallsDisabledAndPreviewsAfterConsent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let core = try RitaRuntimeCore(config: config, pluginHome: root.path)
        let project = try await core.createProject(CreateProjectRequest(name: "Workspace", rootPath: root.path))
        let store = AppStore(runtimeCore: core)
        store.projects = [project]
        store.selectedProjectID = project.id
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: PluginMarketplaceView(store: store)
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        window.center()
        window.makeKeyAndOrderFront(nil)
        try await press(L10n.pick("安装 Lite Memory", "Install Lite Memory"))
        let toggle = try await control(.checkBox, label: "Lite Memory")
        XCTAssertEqual(store.discoveredPlugins.first?.enabled, false)
        XCTAssertTrue(toggle.accessibilityPerformPress?() == true)
        try await press(L10n.pick("预览面板", "Preview panel"))
        _ = try await control(.staticText, label: "当前项目暂无 Lite Memory 记录")
    }

    func testPluginDeveloperCreatesChecksAndPreviewsProjectSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let core = try RitaRuntimeCore(config: config)
        let project = try await core.createProject(CreateProjectRequest(name: "Workspace", rootPath: root.path))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(runtimeCore: core, panelDefaults: defaults)
        store.projects = [project]
        store.selectedProjectID = project.id
        defaults.set(true, forKey: "rita.plugins.developer")
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 490),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: PluginMarketplaceView(store: store)
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        window.contentView = view
        window.center()
        window.makeKeyAndOrderFront(nil)
        try await press(L10n.pick("新建插件", "New Plugin"))
        try await enter("fixture-panel", in: "my-plugin")
        try await press(L10n.pick("创建", "Create"))
        let reload = L10n.pick("重新检查并加载", "Check and reload")
        window.setContentSize(NSSize(width: 390, height: 490))
        try await press(reload)
        let plugin = try XCTUnwrap(store.discoveredPlugins.first { $0.id == "fixture-panel" })
        XCTAssertFalse(plugin.enabled)
        let toggle = try await control(.checkBox, label: plugin.manifest.name)
        XCTAssertTrue(toggle.accessibilityPerformPress?() == true)
        let preview = L10n.pick("预览面板", "Preview panel")
        _ = try await control(.button, label: preview)
        XCTAssertTrue(store.discoveredPlugins.contains { $0.id == plugin.id && $0.enabled })
        try await press(preview)
        _ = try await control(.staticText, label: "Hello from fixture-panel")
        let pin = L10n.pick("固定到项目侧栏", "Pin to Project Sidebar")
        try await press(pin)
        XCTAssertEqual(store.sidebarPanel?.pluginID, plugin.id)
        try await press(L10n.pick("从侧栏移除", "Remove from Sidebar"))
        XCTAssertNil(store.sidebarPanel)
        try await press(pin)
        let live = try await control(.checkBox, label: L10n.pick("实时预览", "Live Preview"))
        XCTAssertTrue(live.accessibilityPerformPress?() == true)
        try await Task.sleep(for: .milliseconds(150))
        let file = URL(fileURLWithPath: plugin.directoryPath).appendingPathComponent("run.py")
        let source = try String(contentsOf: file, encoding: .utf8)
        try source.replacingOccurrences(of: "Hello from", with: "Edited").write(to: file, atomically: true, encoding: .utf8)
        _ = try await control(.staticText, label: "Edited fixture-panel")
        try source.replacingOccurrences(of: "label", with: "unknown").write(to: file, atomically: false, encoding: .utf8)
        _ = try await control(.staticText, label: L10n.pick("面板格式错误，请检查 UIElementDescriptor", "Invalid panel. Check UIElementDescriptor."))
        try source.write(to: file, atomically: true, encoding: .utf8)
        _ = try await control(.staticText, label: "Hello from fixture-panel")
        // A separate runtime uses the same database, as the installed CLI does.
        let other = try RitaRuntimeCore(config: config)
        _ = await other.discoverPlugins(projectRoot: root.path)
        _ = try await other.setPluginEnabled(id: plugin.id, enabled: false)
        try ("open('unexpected', 'w').close()\n" + source).write(to: file, atomically: true, encoding: .utf8)
        _ = try await control(.staticText, label: L10n.pick("插件已停用或来源已更改", "Plugin disabled or source changed"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().appendingPathComponent("unexpected").path))
        try await press(L10n.pick("完成", "Done"))
    }

    func testProjectSidebarPanelRestoresOffice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try RitaRuntimeCore(config: RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("test.db").path,
            socketPath: nil, tcpAddress: nil, authToken: "offline"))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(runtimeCore: core, panelDefaults: defaults)
        store.engines = [EngineRecord(id: .codex, displayName: "Codex", status: .ready)]
        let seat = try XCTUnwrap(AgentOffice.members(store, snapshot: [:]).first)
        let first = ProjectRecord(name: "First", rootPath: root.path)
        let second = ProjectRecord(name: "Second", rootPath: root.appendingPathComponent("other").path)
        store.projects = [first, second]
        store.selectedProjectID = first.id
        let folder = try await store.createPlugin(id: "sidebar-test")
        let enabled = await store.togglePlugin(id: "sidebar-test", enabled: true)
        XCTAssertTrue(enabled)
        let plugin = try XCTUnwrap(store.discoveredPlugins.first { $0.id == "sidebar-test" })
        let pin = SidebarPanel(plugin, panelID: try XCTUnwrap(plugin.manifest.inspectorPanels.first?.id))
        store.pinPanel(pin)
        XCTAssertFalse(SidebarPanel.accepts(.stack(axis: "vertical", items: [])))
        XCTAssertFalse(SidebarPanel.accepts(.actionButton(actionID: "unused", title: "Test")))
        XCTAssertTrue(SidebarPanel.accepts(.monospacedMetric(label: "Runs", value: "2")))
        XCTAssertNil(pin.plugin(in: [DiscoveredPlugin(manifest: plugin.manifest, directoryPath: second.rootPath)]))
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 210, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: SidebarActivity(store: store)
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        window.makeKeyAndOrderFront(nil)
        _ = try await control(.staticText, label: "Hello from sidebar-test")
        store.selectedProjectID = second.id
        _ = try await control(.button, label: seat.label)
        await store.loadPlugins()
        XCTAssertNil(store.sidebarPanel)
        store.selectedProjectID = first.id
        await store.loadPlugins()
        XCTAssertEqual(store.sidebarPanel, pin)
        _ = try await control(.staticText, label: "Hello from sidebar-test")
        let file = folder.appendingPathComponent("run.py")
        let source = try String(contentsOf: file, encoding: .utf8)
        try source.replacingOccurrences(of: "label", with: "unknown").write(to: file, atomically: false, encoding: .utf8)
        await store.loadPlugins()
        _ = try await control(.button, label: seat.label)
        try source.write(to: file, atomically: false, encoding: .utf8)
        await store.loadPlugins()
        _ = try await control(.staticText, label: "Hello from sidebar-test")
        let cli = try RitaRuntimeCore(config: await core.config)
        _ = await cli.discoverPlugins(projectRoot: root.path)
        _ = try await cli.setPluginEnabled(id: plugin.id, enabled: false)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        _ = try await control(.button, label: seat.label)
        XCTAssertNil(store.sidebarPanel)
    }

    private func waitForDismissal() async throws {
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(40))
            if !NSApp.windows.contains(where: { $0.isVisible && $0.accessibilityRole() == .popover }) { return }
        }
        XCTFail("Model popover did not close")
    }

    private func enter(_ text: String, in placeholder: String) async throws {
        let field = try await control(.textField, label: placeholder)
        let input = try XCTUnwrap(field as? NSTextField ?? (field as? NSTextFieldCell)?.controlView as? NSTextField)
        XCTAssertEqual(input.stringValue, "")
        let window = try XCTUnwrap(input.window)
        XCTAssertTrue(window.makeFirstResponder(input))
        let editor = try XCTUnwrap(input.currentEditor())
        editor.insertText(text)
    }

    private func press(_ label: String) async throws {
        let button = try await control(.button, label: label)
        XCTAssertTrue(button.accessibilityPerformPress?() == true, label)
    }

    private func control(_ role: NSAccessibility.Role, label: String? = nil) async throws -> AnyObject {
        // SwiftUI controls expose AppKit accessibility selectors without always conforming to NSAccessibilityProtocol.
        func find(_ node: AnyObject) -> AnyObject? {
            let value: Any? = node.accessibilityValue?() as Any?
            if node.accessibilityRole?() == role, node.isAccessibilityEnabled?() != false,
               label == nil || node.accessibilityPlaceholderValue?() == label || node.accessibilityLabel?() == label
                || node.accessibilityTitle?() == label || (node.accessibilityLabel?() == nil && value as? String == label) {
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
        XCTFail("Missing control: \(label ?? role.rawValue)")
        throw NSError(domain: "Missing control", code: 1, userInfo: [NSLocalizedDescriptionKey: label ?? role.rawValue])
    }
}
