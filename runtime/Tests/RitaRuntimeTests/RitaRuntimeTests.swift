import Foundation
import XCTest
@testable import RitaProtocol
@testable import RitaRuntime

final class RitaRuntimeTests: XCTestCase {

    private func makeTempDir() throws -> URL {
        let shortID = String(UUID().uuidString.prefix(8))
        let dir = URL(fileURLWithPath: "/tmp/rita-t-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testSQLiteWALAndEightCoreTables() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("rita.db").path
        let store = try SQLiteStore(path: dbPath)

        let mode = try await store.journalMode()
        XCTAssertEqual(mode.lowercased(), "wal")

        let tables = try await store.tableNames()
        XCTAssertEqual(tables.count, 8)
        XCTAssertEqual(
            Set(tables),
            Set(["projects", "threads", "messages", "agents", "api_bots", "runs", "attachments", "plugin_state"])
        )

        let project = try await store.createProject(ProjectRecord(name: "Rita", rootPath: "/tmp/rita-demo"))
        let projects = try await store.listProjects()
        XCTAssertEqual(projects.count, 1)
        XCTAssertEqual(projects.first?.id, project.id)

        let thread = try await store.createThread(ThreadRecord(projectID: project.id, title: "Phase 1"))
        let threads = try await store.listThreads(projectID: project.id)
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(threads.first?.id, thread.id)
    }

    func testEventBusTopicAndThreadFiltering() async {
        let bus = EventBus()
        let stream = await bus.subscribe(topics: [.runDelta], threadID: "thread-1")

        let received = Task<[RuntimeEvent], Never> {
            var collected: [RuntimeEvent] = []
            for await event in stream {
                collected.append(event)
                if collected.count == 1 { break }
            }
            return collected
        }

        // Wait briefly for subscription to attach
        try? await Task.sleep(for: .milliseconds(20))

        // Filtered out (wrong topic)
        await bus.publish(topic: .engineStatus, threadID: "thread-1", payload: .object([:]))
        // Filtered out (wrong thread)
        await bus.publish(topic: .runDelta, threadID: "thread-2", payload: .object([:]))
        // Matching event
        let matching = await bus.publish(topic: .runDelta, threadID: "thread-1", payload: .object(["chunk": .string("hello")]))

        let items = await received.value
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.id, matching.id)
        XCTAssertEqual(items.first?.topic, .runDelta)
    }

    func testCodexCCSwitchOfficialChatGPTDetection() {
        let ccswitchOfficial = """
        model_provider = "custom"

        [model_providers.custom]
        name = "ccswitch-official"
        base_url = "https://chatgpt.com/backend-api/codex"
        """
        let official = EngineProber.parseCodexConfigTOML(ccswitchOfficial, hasAuthJSON: true)
        XCTAssertEqual(official.channelMode, .officialChatGPTViaCustom)
        XCTAssertEqual(official.modelProvider, "custom")
        XCTAssertTrue(official.officialQuotaSupported)

        let ccswitchImplicitOfficial = """
        model_provider = "custom"

        [model_providers.custom]
        name = "OpenAI"
        wire_api = "responses"
        """
        let implicitOfficial = EngineProber.parseCodexConfigTOML(ccswitchImplicitOfficial, hasAuthJSON: true)
        XCTAssertEqual(implicitOfficial.channelMode, .officialChatGPTViaCustom)
        XCTAssertTrue(implicitOfficial.officialQuotaSupported)

        let thirdPartyRelay = """
        model_provider = "custom"

        [model_providers.custom]
        base_url = "https://relay.example.com/v1"
        """
        let relay = EngineProber.parseCodexConfigTOML(thirdPartyRelay, hasAuthJSON: true)
        XCTAssertEqual(relay.channelMode, .customRelay)
        XCTAssertFalse(relay.officialQuotaSupported)
    }

    func testMonotonicToolGuard() {
        let rules = [
            ToolGuardRule(toolPattern: "git.*", decision: .allow),
            ToolGuardRule(toolPattern: "git.push", decision: .ask),
            ToolGuardRule(toolPattern: "git.push", decision: .deny)
        ]
        XCTAssertEqual(ToolGuardEvaluator.evaluate(toolName: "git.status", rules: rules), .allow)
        XCTAssertEqual(ToolGuardEvaluator.evaluate(toolName: "git.push", rules: rules), .deny)
        XCTAssertEqual(ToolGuardEvaluator.evaluate(toolName: "shell.exec", rules: rules), .ask)
    }

    func testLocalServerHealthEnginesAndAuth() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("runtime.sock").path
        let config = RuntimeConfig(
            dataDir: dir,
            dbPath: dir.appendingPathComponent("rita.db").path,
            socketPath: socketPath,
            tcpAddress: "127.0.0.1:0",
            authToken: "test-secret-token"
        )
        let core = try RitaRuntimeCore(config: config, secretStore: InMemorySecretStore())
        let server = LocalServer(core: core, config: config)
        let handshake = try server.start()
        defer { server.stop() }

        XCTAssertEqual(handshake.socket, socketPath)
        guard let addr = handshake.addr else {
            return XCTFail("Expected bound TCP address")
        }

        // Verify UDS permissions are 0600
        let attrs = try FileManager.default.attributesOfItem(atPath: socketPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // 1. Unauthorized request -> 401
        let unauthURL = URL(string: "http://\(addr)/v1/health")!
        let (_, unauthResp) = try await URLSession.shared.data(from: unauthURL)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // 2. Authorized /v1/health -> 200
        var req = URLRequest(url: unauthURL)
        req.setValue("Bearer test-secret-token", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)

        let health = try RitaJSON.makeDecoder().decode(HealthResponse.self, from: data)
        XCTAssertEqual(health.status, "ok")
        XCTAssertEqual(health.dbJournalMode.lowercased(), "wal")
        XCTAssertEqual(health.dbTableCount, 8)
    }

    func testCLIAndAPISSEParmers() {
        let codexLine = #"{"type":"item.completed","item":{"type":"agent_message","text":"hello codex"}}"#
        XCTAssertEqual(CLIRunner.extractStreamText(engine: .codex, line: codexLine, alreadyEmitted: false), "hello codex")

        let codexErr = #"{"type":"turn.failed","error":{"message":"You've hit your usage limit."}}"#
        let codexEvents = CLIRunner.extractStreamEvents(engine: .codex, line: codexErr, alreadyEmittedText: false)
        XCTAssertEqual(codexEvents, [.error("You've hit your usage limit.")])
        XCTAssertEqual(
            CLIRunner.formatCLIError(structuredErrors: ["You've hit your usage limit."], rawStderr: "Reading additional input from stdin...\n"),
            "You've hit your usage limit."
        )

        let claudeDelta = #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"hi claude"}}}"#
        XCTAssertEqual(CLIRunner.extractStreamText(engine: .claude, line: claudeDelta, alreadyEmitted: false), "hi claude")

        let chatSSE = #"data: {"choices":[{"delta":{"content":"hello chat"}}]}"#
        XCTAssertEqual(APIBotRunner.parseChatCompletionsSSELine(chatSSE), "hello chat")
        XCTAssertNil(APIBotRunner.parseChatCompletionsSSELine("data: [DONE]"))

        let responsesSSE = #"data: {"type":"response.output_text.delta","delta":"hello responses"}"#
        XCTAssertEqual(APIBotRunner.parseResponsesSSELine(responsesSSE), "hello responses")
    }

    func testCodexWhamUsageExhaustedParsing() {
        let sample = """
        {
          "email": "test@example.com",
          "plan_type": "plus",
          "rate_limit": {
            "allowed": false,
            "limit_reached": true,
            "primary_window": {
              "used_percent": 100,
              "limit_window_seconds": 604800,
              "reset_after_seconds": 268598
            },
            "secondary_window": null
          }
        }
        """
        let quota = CodexQuotaFetcher.parseUsageResponse(
            data: Data(sample.utf8),
            channelMode: .officialChatGPTViaCustom
        )
        XCTAssertNotNil(quota)
        XCTAssertEqual(quota?.remainingRatio, 0.0)
        XCTAssertEqual(quota?.isExhausted, true)
        XCTAssertEqual(quota?.accountLabel, "test@example.com")
        XCTAssertEqual(quota?.formattedResetCountdown, "3天2小时后重置")
    }

    func testThreadSessionBindingsAndWatermarkDeltaPrompt() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(path: dir.appendingPathComponent("rita.db").path)
        let project = try await store.createProject(ProjectRecord(name: "Rita", rootPath: "/tmp/rita-sess"))
        let thread = try await store.createThread(ThreadRecord(projectID: project.id, title: "Resume Test"))

        let binding = ThreadSessionBinding(
            participantKey: "engine:codex",
            externalSessionID: "sess-codex-123",
            lastSyncedMessageID: "m2",
            worktreePath: "/tmp/rita-sess"
        )
        try await store.upsertSessionBinding(threadID: thread.id, binding: binding)
        let loaded = try await store.getSessionBindings(threadID: thread.id)
        XCTAssertEqual(loaded["engine:codex"]?.externalSessionID, "sess-codex-123")
        XCTAssertEqual(loaded["engine:codex"]?.lastSyncedMessageID, "m2")

        // Resume CLI args verification
        let codexResume = CLIRunner.buildArguments(engine: .codex, prompt: "fix bug", workingDirectory: nil, resumeSessionID: "sess-codex-123")
        XCTAssertTrue(codexResume.prefix(2) == ["exec", "resume"])
        XCTAssertTrue(codexResume.contains("sess-codex-123"))

        let claudeResume = CLIRunner.buildArguments(engine: .claude, prompt: "review", workingDirectory: nil, resumeSessionID: "sess-claude-9")
        XCTAssertTrue(claudeResume.contains("--resume"))
        XCTAssertTrue(claudeResume.contains("sess-claude-9"))

        // Watermark delta prompt: 1v1 consecutive turn -> 0 extra context
        let prior = [
            (id: "m1", author: "你", content: "写一个接口"),
            (id: "m2", author: "Codex", content: "已写好")
        ]
        let consecutive = RitaRuntimeCore.buildDeltaPrompt(prompt: "补充测试", priorMessages: prior, lastSyncedMessageID: "m2")
        XCTAssertEqual(consecutive, "补充测试")

        // Cross-Bot relay: only unseen messages after m2 are prepended
        let relayPrior = prior + [
            (id: "m3", author: "Claude Code", content: "这里少了一个边界检查")
        ]
        let relayPrompt = RitaRuntimeCore.buildDeltaPrompt(prompt: "按意见修一下", priorMessages: relayPrior, lastSyncedMessageID: "m2")
        XCTAssertTrue(relayPrompt.contains("Claude Code: 这里少了一个边界检查"))
        XCTAssertFalse(relayPrompt.contains("写一个接口"))
        XCTAssertTrue(relayPrompt.contains("按意见修一下"))
    }

    func testSecretBrokerValidationMaskingAndRedaction() async throws {
        let store = InMemorySecretStore()
        let broker = SecretBroker(secretStore: store)

        let receipt = try await broker.bindInMemory(
            reference: "webhook:wecom_ops",
            rawSecret: "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=abcdef1234567890",
            requireHTTPSURL: true,
            allowedHosts: ["qyapi.weixin.qq.com"]
        )
        XCTAssertTrue(receipt.ok)
        XCTAssertEqual(receipt.masked, "qyapi.weixin.qq.com/***7890")
        XCTAssertFalse(receipt.masked.contains("abcdef123456"))

        // Reject HTTP / non-allowlisted host / multiline
        do {
            _ = try await broker.bindInMemory(
                reference: "webhook:bad",
                rawSecret: "http://127.0.0.1/hook",
                requireHTTPSURL: true,
                allowedHosts: ["qyapi.weixin.qq.com"]
            )
            XCTFail("Expected invalidSecretFormat")
        } catch let err as SecretBrokerError {
            XCTAssertEqual(err, .invalidSecretFormat("https_required"))
        }

        let redacted = SecretBroker.redact(
            "Request failed for sk-supersecret9988",
            secrets: ["sk-supersecret9988"]
        )
        XCTAssertEqual(redacted, "Request failed for sk-***9988")
    }

    func testPluginHostDiscoveryAndJSONRPCRenderPanel() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(path: dir.appendingPathComponent("rita.db").path)
        let host = PluginHost(store: store, homeDirectory: dir.path)

        let discovered = await host.discover(projectRoot: "/Users/apple/Desktop/2027/Rita")
        guard let metrics = discovered.first(where: { $0.id == "workspace-metrics" }) else {
            return XCTFail("Expected workspace-metrics plugin")
        }
        // P0 Zero-Trust: project-local plugins MUST default to disabled until explicitly enabled
        XCTAssertFalse(metrics.enabled)

        // Enable explicitly before invoking
        _ = try await host.setPluginEnabled(id: "workspace-metrics", enabled: true)

        let descriptor = try await host.renderInspectorPanel(
            pluginID: "workspace-metrics",
            panelID: "workspace-metrics.overview",
            projectRoot: "/Users/apple/Desktop/2027/Rita"
        )
        if case .stack(_, let items) = descriptor {
            XCTAssertGreaterThanOrEqual(items.count, 2)
        } else {
            XCTFail("Expected declarative stack descriptor from workspace-metrics plugin")
        }

        // P0 Path traversal guard
        XCTAssertThrowsError(try PluginHost.resolveSafeEntrypoint(pluginDir: dir.path, entrypoint: "../../etc/passwd"))

        // P0 Tool Guard enforcement on tool/* RPCs
        do {
            _ = try await host.invokeRPC(
                pluginID: "workspace-metrics",
                method: "tool/shell.rm",
                globalToolRules: [ToolGuardRule(toolPattern: "shell.*", decision: .deny)]
            )
            XCTFail("Expected toolDenied")
        } catch let err as PluginHostError {
            XCTAssertEqual(err, .toolDenied("shell.rm"))
        }
    }

    func testPluginHostLargeOutputZeroDeadlock() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pluginDir = dir.appendingPathComponent(".config/rita/plugins/big-out", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)
        let manifest = """
        {"id":"big-out","name":"BigOut","version":"0.1.0","entrypoint":"run.py","hooks":[],"inspector_panels":[],"tool_rules":[]}
        """
        try manifest.write(to: pluginDir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        // Emit > 160KB JSON-RPC payload (well past macOS 64KB pipe buffer)
        let script = """
        import json, sys
        _ = sys.stdin.readline()
        print(json.dumps({"jsonrpc":"2.0","id":1,"result":{"blob":"x" * 165000}}))
        """
        try script.write(to: pluginDir.appendingPathComponent("run.py"), atomically: true, encoding: .utf8)

        let store = try SQLiteStore(path: dir.appendingPathComponent("rita.db").path)
        let host = PluginHost(store: store, homeDirectory: dir.path)
        _ = await host.discover()

        let result = try await host.invokeRPC(pluginID: "big-out", method: "ping", timeoutSeconds: 5.0)
        if case .object(let dict) = result, case .string(let blob) = dict["blob"] {
            XCTAssertEqual(blob.count, 165000)
        } else {
            XCTFail("Expected 165KB blob without pipe deadlock")
        }
    }

    func testAntigravityUsageJSONParsing() {
        let sample = """
        {
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.72,"reset_time":"2026-12-13T00:20:58Z"},
                    {"id":"gemini-5h","window":"5h","remaining_fraction":0.82,"reset_time":"2026-12-07T10:54:55Z"}
                  ]
                }
              ]
            }
          }
        }
        """
        let refNow = ISO8601DateFormatter().date(from: "2026-12-07T08:00:00Z")!
        let info = AntigravityQuotaFetcher.parseUsageJSON(Data(sample.utf8), now: refNow)
        XCTAssertNotNil(info)
        XCTAssertEqual(info?.engineID, .antigravity)
        XCTAssertEqual(info?.remainingRatio ?? 0, 0.72, accuracy: 0.001)
        XCTAssertEqual(info?.isExhausted, false)
        XCTAssertNotNil(info?.formattedResetCountdown)
    }

    func testWorktreeManagerCreateListRemove() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let repoDir = dir.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

        func git(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = repoDir
            p.environment = [
                "PATH": "/usr/bin:/bin",
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": "/dev/null"
            ]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }

        try git(["init"])
        try git(["config", "user.email", "test@rita.local"])
        try git(["config", "user.name", "Rita Test"])
        try "hello\n".write(to: repoDir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try git(["add", "README.md"])
        try git(["-c", "commit.gpgsign=false", "commit", "-m", "init"])

        let manager = WorktreeManager(dataDir: dir.appendingPathComponent("data", isDirectory: true))
        let created = try manager.createWorktree(repoPath: repoDir.path, threadID: "thread-abc12345")
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.path))

        let listed = try manager.listWorktrees(repoPath: repoDir.path)
        XCTAssertEqual(listed.count, 2)

        try manager.removeWorktree(repoPath: repoDir.path, worktreePath: created.path, force: true)
        let afterRemove = try manager.listWorktrees(repoPath: repoDir.path)
        XCTAssertEqual(afterRemove.count, 1)
    }
}
