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
