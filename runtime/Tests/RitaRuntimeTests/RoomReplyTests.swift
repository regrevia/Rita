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

    func testProtocolFragmentsAndCost() {
        var reply = WorkBuddyReply()
        for part in ["I'll inspect.</thi", "nk:6124c78e><tool_calls:6124c78e>", "private", "</tool_calls:6124c78e>"] {
            XCTAssertEqual(reply.consume(part), "")
        }
        XCTAssertTrue(reply.rejected)
        var ordinary = WorkBuddyReply()
        XCTAssertEqual(ordinary.consume("a < b and <div>hello</div>", final: true), "a < b and <div>hello</div>")
        let meter = WorkBuddyMeter()
        meter.record(#"{"type":"result","_meta":{"codebuddy.ai/turnUsage":{"scope":"turn","total":{"credits":0,"creditStatus":"known"}}}}"#)
        XCTAssertEqual(meter.lastCost, 0)
        meter.record(#"{"type":"result","_meta":{"codebuddy.ai/turnUsage":{"scope":"turn","total":{"credits":3,"creditStatus":"unknown"}}}}"#)
        XCTAssertNil(meter.lastCost)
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
    func testProjectSnapshot() throws {
        XCTAssertTrue(ProjectBrief.requested("你们看看这个项目"))
        XCTAssertFalse(ProjectBrief.requested("不要读取这个项目"))
        XCTAssertFalse(ProjectBrief.requested("你好"))
        XCTAssertTrue(ProjectBrief.requested("现在呢？", previous: ["看看这个项目", "再看看"]))
        XCTAssertFalse(ProjectBrief.requested("现在呢", previous: ["看看这个项目", "不要看了"]))
        XCTAssertFalse(ProjectBrief.requested("现在呢"))
        XCTAssertTrue(ProjectBrief.snapshot(nil).contains("选择工作区"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for file in ["Package.swift", ".env", "secret.txt"] {
            try "sensitive".write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let brief = ProjectBrief.snapshot(root.path)
        XCTAssertTrue(brief.contains("Package.swift"))
        for value in ["secret", ".env", "sensitive", root.path] { XCTAssertFalse(brief.contains(value)) }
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
                                       plan: .sharedGoal("初稿", engines: [.codex, .claude], cycles: 1, allowEdits: edits))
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
        let limit = try await step(next, "缺少依据")
        XCTAssertEqual(limit.stopReason, .maxRounds)
        XCTAssertNotEqual(limit.status, .done)
        let second = try await begin()
        let blocked = try await step(second, "[NEEDS_USER: 是否验收？]")
        XCTAssertTrue(blocked.canResume)
        let edited = try await relay.changeGoal(blocked, objective: "新目标")
        XCTAssertEqual(edited.sharedGoal, "新目标")
        let resumed = try await core.resumeRelay(threadID: thread.id, humanPrompt: "用样本")
        let prompt = RelayLifecycle.buildRelayPromptHarness(run: resumed, participant: resumed.participants[0], deltaContext: "", gitDiffStat: nil)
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
