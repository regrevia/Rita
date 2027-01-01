import Foundation
import XCTest
import RitaProtocol
@testable import RitaRuntime

final class RoomReplyTests: XCTestCase {
    func testLiveRollCall() async throws {
        guard ProcessInfo.processInfo.environment["RITA_LIVE_SMOKE"] == "1" else { throw XCTSkip("Live CLI smoke is opt-in") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let core = try RitaRuntimeCore(config: config)
        for engine in [EngineID.workbuddy, .antigravity, .dsh] {
            var text = ""
            let start = Date()
            do {
                for try await event in await core.freeSpeechEvents(engine, model: nil, prompt: "群内点名，请只回复 RITA_OK，不使用工具。", required: true) {
                    if case .text(let chunk) = event { text += chunk }
                }
                print("roll-call", engine.rawValue, Date().timeIntervalSince(start), text.utf8.count)
                XCTAssertTrue(text.contains("RITA_OK"), engine.rawValue)
            } catch { XCTFail("No public reply from " + engine.rawValue) }
        }
    }

    func testProtocolFragments() {
        var reply = WorkBuddyReply()
        for part in ["I'll inspect.</thi", "nk:6124c78e><tool_calls:6124c78e>", "private", "</tool_calls:6124c78e>"] {
            XCTAssertEqual(reply.consume(part), "")
        }
        XCTAssertTrue(reply.rejected)
        var ordinary = WorkBuddyReply()
        XCTAssertEqual(ordinary.consume("a < b and <div>hello</div>", final: true), "a < b and <div>hello</div>")
    }

    func testEmptyMalformedAndTimeoutRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var env = [String: String]()
        for (engine, name) in [(EngineID.workbuddy, "codebuddy"), (.dsh, "dsh"), (.antigravity, "agy")] {
            let url = root.appendingPathComponent(name)
            let script = #"""
            #!/bin/sh
            case "$*" in
                *"上一轮没有有效正文"*)
                    case "$0" in
                        */dsh) echo OK;;
                        *) echo '{"type":"result","result":"OK"}';;
                    esac;;
                *)
                    case "$0" in
                        */dsh) exit 124;;
                        */codebuddy) echo '{"type":"stream_event","event":{"delta":{"text":"private</thi"}}}'
                                     echo '{"type":"stream_event","event":{"delta":{"text":"nk:123><tool_calls:123>private"}}}';;
                        *) exit 0;;
                    esac;;
            esac
            """#
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            env[engine.envOverrideKey] = url.path
        }
        let config = RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("db").path,
                                   socketPath: nil, tcpAddress: nil, authToken: "offline")
        let core = try RitaRuntimeCore(config: config, prober: EngineProber(environment: env, homeDirectory: root.path))
        for engine in [EngineID.workbuddy, .antigravity, .dsh] {
            var text = ""
            for try await event in await core.freeSpeechEvents(engine, model: nil, prompt: "报数", required: true) {
                if case .text(let chunk) = event { text += chunk }
            }
            XCTAssertEqual(text.trimmingCharacters(in: .whitespacesAndNewlines), "OK", engine.rawValue)
        }
    }
}

extension RoomReplyTests {
    func testProjectTools() {
        for engine in [EngineID.claude, .workbuddy] {
            let args = CLIRunner.buildArguments(engine: engine, prompt: "inspect", workingDirectory: "/tmp", discussion: true, projectDiscussion: true)
            XCTAssertTrue(args.contains("Read") && args.contains("WebFetch"))
            XCTAssertFalse(args.contains("Bash") || args.contains("Edit"))
        }
        XCTAssertEqual(CLIRunner.publicReads("GitHub 上 regrevia/Rita 的 README.md"), ["curl -fsSL https://raw.githubusercontent.com/regrevia/Rita/HEAD/README.md"])
        XCTAssertEqual(CLIRunner.publicReads("讨论 1/3。https://github.com/org/repo;echo https://example.org/path ../abc https://github.com/foo/*"), [])
    }

    func testLiveProjectAccess() async throws {
        guard ProcessInfo.processInfo.environment["RITA_LIVE_ACCESS"] == "1" else { throw XCTSkip("Opt-in provider smoke") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repo = root.appendingPathComponent("sample")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = UUID().uuidString
        try "let check = \"\(marker)\"".write(to: repo.appendingPathComponent("Check.swift"), atomically: true, encoding: .utf8)
        let core = try RitaRuntimeCore(config: RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("db").path,
                                                            socketPath: nil, tcpAddress: nil, authToken: "offline"))
        let engines = ProcessInfo.processInfo.environment["RITA_TEST_ENGINES"]?.split(separator: ",").compactMap { EngineID(rawValue: String($0)) } ?? EngineID.allCases
        try await withThrowingTaskGroup(of: Void.self) { group in
            for engine in engines {
                group.addTask {
                    let prompt = "读取当前项目 Check.swift 中的 check 值，再访问 GitHub 上 regrevia/Rita 的 README.md 并找出第一张图片的相对路径。只返回这两个值。不要写文件。"
                    var text = ""
                    do {
                        for try await event in await core.freeSpeechEvents(engine, model: nil, prompt: prompt, required: true, directory: repo.path) {
                            if case .text(let chunk) = event { text += chunk }
                        }
                    } catch {
                        XCTFail("Provider failed: " + engine.rawValue)
                    }
                    XCTAssertTrue(text.contains(marker), engine.rawValue + " local file")
                    XCTAssertTrue(text.contains("brand/rita-icon.png"), engine.rawValue + " public README")
                    print("access", engine.rawValue, text.contains(marker), text.contains("brand/rita-icon.png"))
                }
            }
            try await group.waitForAll()
        }
    }

    func testAbandonedRelayDoesNotPinNewRoomTasks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try RitaRuntimeCore(config: RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("db").path,
                                                            socketPath: nil, tcpAddress: nil, authToken: "offline"))
        let project = try await core.store.createProject(ProjectRecord(name: "Demo", rootPath: root.path))
        let path = root.appendingPathComponent("old").path
        let room = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Room", worktreePath: path))
        let relay = try await core.store.createRelayRun(RelayRunRecord(threadID: room.id, projectID: project.id,
            goal: "test", participants: [.init(engineID: .codex, role: "test")], worktreePath: path))
        let before = try await core.store.listThreads()
        XCTAssertEqual(before.first?.worktreePath, path)
        let aborted = try await core.store.abortActiveRelay(threadID: room.id, stopReason: .humanInterrupt)
        XCTAssertEqual(aborted?.worktreePath, relay.worktreePath)
        let after = try await core.store.listThreads()
        XCTAssertEqual(after.count, 1)
        XCTAssertNil(after.first?.worktreePath)
        try await core.store.setThreadWorktreePath(threadID: room.id, worktreePath: root.path)
        let changed = try await core.store.listThreads()
        XCTAssertEqual(changed.first?.worktreePath, root.path)
    }

    func testSharedGoalLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try RitaRuntimeCore(config: RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("db").path,
                                                            socketPath: nil, tcpAddress: nil, authToken: "offline"))
        let project = try await core.store.createProject(ProjectRecord(name: "Demo", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        let relay = await core.relayCoordinator
        func begin(_ edits: Bool = false) async throws -> RelayRunRecord {
            try await relay.beginRelay(threadID: thread.id, projectID: project.id, repoPath: root.path,
                                       plan: .sharedGoal("初稿", engines: [.codex, .claude], allowEdits: edits))
        }
        func step(_ run: RelayRunRecord, _ output: String) async throws -> RelayRunRecord {
            try await relay.executeSerializedRound(runID: run.id, threadID: thread.id) { _, _ in output }.run
        }
        do { _ = try await begin(true); XCTFail("Must require worktree") } catch { XCTAssertTrue(error.localizedDescription.contains("工作树")) }
        let first = try await begin()
        XCTAssertNil(first.worktreePath)
        XCTAssertTrue(first.nextCandidates.isEmpty)
        let next = try await step(first, "成果\n[DONE]")
        XCTAssertEqual(next.activeParticipant?.engineID, .claude)
        var reviewTurn = next
        for i in 1...14 {
            let advancing = try await step(reviewTurn, "缺少依据 \(i)")
            XCTAssertEqual(advancing.status, .running)
            XCTAssertEqual(advancing.activeParticipant?.engineID, .codex)
            reviewTurn = try await step(advancing, "成果 \(i)")
        }
        let stalled = try await step(reviewTurn, "缺少依据 14")
        XCTAssertEqual(stalled.stopReason, .pingPongGuard)
        XCTAssertTrue(stalled.canResume)
        let retry = try await core.resumeRelay(threadID: thread.id)
        let verified = try await step(retry, "已确认交付\n[DONE]")
        XCTAssertEqual(verified.status, .done)
        var legacy = verified
        legacy.status = .aborted
        legacy.stopReason = .maxRounds
        XCTAssertTrue(legacy.canResume)
        let second = try await begin()
        let blocked = try await step(second, "[NEEDS_USER: 是否验收？]")
        XCTAssertTrue(blocked.canResume)
        let edited = try await relay.changeGoal(blocked, objective: "新目标")
        XCTAssertEqual(edited.sharedGoal, "新目标")
        let resumed = try await core.resumeRelay(threadID: thread.id, humanPrompt: "用样本")
        let prompt = RelayLifecycle.buildRelayPromptHarness(run: resumed, participant: resumed.participants[0], deltaContext: "", gitDiffStat: nil)
        XCTAssertFalse(prompt.contains("最多"))
        XCTAssertTrue(prompt.contains("新目标") && prompt.contains("用样本"))
        let paused = try await core.interruptRelay(threadID: thread.id)
        XCTAssertEqual(paused?.status, .waitingUser)
        let again = try await core.resumeRelay(threadID: thread.id)
        let review = try await step(again, "交付")
        let done = try await step(review, "样本符合条件\n[DONE]")
        XCTAssertEqual(done.status, .done)
        _ = try await relay.changeGoal(done, objective: nil)
        let latest = try await relay.latestRelay(threadID: thread.id)
        XCTAssertNil(latest?.sharedGoal)
    }
}
