import SQLite3
import Foundation
import CryptoKit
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

    func testUsageSourcesDoNotInventTotalsOrRunDisabledPlugins() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let core = try RitaRuntimeCore(config: RuntimeConfig(dataDir: root, dbPath: root.appendingPathComponent("usage.db").path,
                                                            socketPath: nil, tcpAddress: nil, authToken: "offline"))
        let snapshot = root.appendingPathComponent("usage/engine-workbuddy.json")
        try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"credits":0}"#.write(to: snapshot, atomically: true, encoding: .utf8)
        let fresh = try await core.providerUsage()
        XCTAssertEqual(fresh["engine:workbuddy"]?.remaining, 0)
        let folder = try await core.usageDirectory()
        try #"{"credits":-1}"#.write(to: snapshot, atomically: true, encoding: .utf8)
        try await core.recordWorkBuddyCredits(12.5)
        var usage = try await core.providerUsage()
        XCTAssertEqual(usage["engine:workbuddy"]?.remaining, 12.5)
        XCTAssertNil(usage["engine:workbuddy"]?.ratio)
        let plugin = root.appendingPathComponent("plugins/usage-test")
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try #"{"id":"usage-test","name":"Usage","version":"1.0.0","entrypoint":"run.sh","hooks":["quota"]}"#
            .write(to: plugin.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        let script = plugin.appendingPathComponent("run.sh")
        try """
        #!/bin/sh
        read -r line
        echo '{"jsonrpc":"2.0","id":1,"result":{"wallet":{"balance":"34","limit":100}}}'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        _ = await core.discoverPlugins(projectRoot: root.path)
        try #"{"engine:workbuddy":{"plugin":"usage-test","remaining":"wallet.balance","total":"wallet.limit","unit":"积分"},"api:fixture":{"remaining":"left","unit":"%"}}"#
            .write(to: folder.appendingPathComponent("sources.json"), atomically: true, encoding: .utf8)
        try #"{"left":102}"#.write(to: folder.appendingPathComponent("api-fixture.json"), atomically: true, encoding: .utf8)
        usage = try await core.providerUsage()
        XCTAssertNil(usage["api:fixture"])
        XCTAssertEqual(usage["engine:workbuddy"]?.source, "manual")
        _ = try await core.setPluginEnabled(id: "usage-test", enabled: true)
        usage = try await core.providerUsage()
        XCTAssertEqual(usage["engine:workbuddy"]?.ratio, 0.34)
        XCTAssertEqual(usage["engine:workbuddy"]?.source, "usage-test")
    }

    func testClaudeWindowRequiresExplicitUtilization() async {
        let usage = ClaudeUsage()
        await usage.record(#"{"type":"rate_limit_event","rate_limit_info":{"rateLimitType":"five_hour","status":"allowed"}}"#)
        let absent = await usage.latest()
        XCTAssertNil(absent)
        await usage.record(#"{"type":"rate_limit_event","rate_limit_info":{"rateLimitType":"five_hour","utilization":0.25,"resetsAt":4102444800}}"#)
        let current = await usage.latest()
        XCTAssertEqual(current?.remaining, 75)
    }

    func testConfiguredClaudeModelsPreferExplicitList() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("settings.json")
        let prober = EngineProber(homeDirectory: home.path)
        try #"{"env":{"ANTHROPIC_MODEL":"a","ANTHROPIC_DEFAULT_SONNET_MODEL":"b"}}"#
            .write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(prober.discoverConfiguredModels(for: .claude).models.map(\.id), ["a", "b"])
        try #"{"model":"a","availableModels":["a","c","__pending__"],"env":{"ANTHROPIC_DEFAULT_SONNET_MODEL":"b"}}"#
            .write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(prober.discoverConfiguredModels(for: .claude).models.map(\.id), ["a", "c"])
    }

    func testUnpackedDSHUsesSameEntryForProbeAndChat() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("DSH Test.app/Contents")
        let launcher = contents.appendingPathComponent("Resources/runtime/cli/bin/dsh")
        let binary = contents.appendingPathComponent("MacOS/DeepSeek Harness")
        let entry = contents.appendingPathComponent("Resources/app/dsh/node_modules/@deepseek-ai/dsh-desktop-host/lib/cli.js")
        for file in [launcher, binary, entry] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\n# app.asar/dsh/\necho packed\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try "#!/bin/sh\ntest $ELECTRON_RUN_AS_NODE = 1 && test $3 = --version && echo unpacked\n"
            .write(to: binary, atomically: false, encoding: .utf8)
        let bundle = contents.appendingPathComponent("Resources/app/dsh/node_modules/@deepseek-ai/dsh-headless")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        XCTAssertFalse(CLIRunner.usesDesktopProfile(launcher.path))
        try "- id: credentials\n  disabled: true".write(to: bundle.appendingPathComponent("cordis.patch.yml"), atomically: true, encoding: .utf8)
        XCTAssertTrue(CLIRunner.usesDesktopProfile(launcher.path))
        let prober = EngineProber(environment: [EngineID.dsh.envOverrideKey: launcher.path])
        let unpacked = await prober.probe(.dsh)
        XCTAssertEqual(unpacked.version, "unpacked")
        let process = Process()
        let args = ["headless", "--", "hello world"]
        EngineProber.configure(process, engine: .dsh, path: launcher.path, arguments: args, environment: [:])
        XCTAssertEqual(process.arguments, ["--expose-internals", entry.resolvingSymlinksInPath().path] + args)
        try Data().write(to: contents.appendingPathComponent("Resources/app.asar"))
        let packed = await prober.probe(.dsh)
        XCTAssertEqual(packed.version, "packed")
    }

    func testProbeDrainsLargeDiagnosticStreamBeforeExit() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("probe")
        try "#!/bin/sh\n/usr/bin/head -c 1048576 /dev/zero >&2\necho version-test\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let prober = EngineProber(environment: ["RITA_CLI_CLAUDE_PATH": script.path], homeDirectory: dir.path)
        let result = await prober.probe(.claude)
        XCTAssertEqual(result.version, "version-test")
    }

    func testFinderProbeUsesRunnerPathForNodeCLIs() async throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/opt/node-current/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let scripts = [
            "node": "#!/bin/sh\n[ \"$2\" = --version ] || exit 1\necho fixture-1.0\n",
            "codex": "#!/usr/bin/env node\n",
            "codebuddy": "#!/usr/bin/env node\n"
        ]
        for (name, text) in scripts {
            let file = bin.appendingPathComponent(name)
            try text.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let probe = EngineProber(environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"], homeDirectory: home.path)
        for engine in [EngineID.codex, .workbuddy] {
            let record = await probe.probe(engine)
            XCTAssertEqual(record.status, .ready)
            XCTAssertEqual(record.version, "fixture-1.0")
        }
    }

    func testSQLiteWALAndEightCoreTables() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("rita.db").path
        let store = try SQLiteStore(path: dbPath)

        let mode = try await store.journalMode()
        XCTAssertEqual(mode.lowercased(), "wal")

        let tables = try await store.tableNames()
        XCTAssertEqual(tables.count, 18)
        XCTAssertEqual(
            Set(tables),
            Set(["projects", "threads", "messages", "member_history", "message_recipients", "agents", "api_bots", "runs", "attachments", "plugin_state", "workspace_state", "state_audit", "thread_sessions", "bots", "bot_items", "bot_schedules", "relay_runs", "pipeline_runs"])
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

    func testWebFilePreviewPreservesUTF8AtLimit() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = RuntimeConfig(dataDir: dir, dbPath: ":memory:", socketPath: nil,
                                   tcpAddress: "127.0.0.1:0", authToken: RuntimeConfig.generateSecureToken())
        let core = try RitaRuntimeCore(config: config)
        let project = try await core.createProject(CreateProjectRequest(name: "Fixture", rootPath: dir.path))
        let server = LocalServer(core: core, config: config)
        let address = try XCTUnwrap(server.start().addr)
        defer { server.stop() }
        let file = dir.appendingPathComponent("sample.txt")
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://\(address)/v1/file?project_id=\(project.id)&path=sample.txt")))
        request.setValue("Bearer " + config.authToken, forHTTPHeaderField: "Authorization")
        func preview(_ data: Data) async throws -> (String, Bool) {
            try data.write(to: file)
            let (body, _) = try await URLSession.shared.data(for: request)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            return (try XCTUnwrap(json["content"] as? String), try XCTUnwrap(json["truncated"] as? Bool))
        }
        let prefix = String(repeating: "a", count: 131_071)
        let exact = try await preview(Data((prefix + "b").utf8))
        XCTAssertEqual(exact.0.utf8.count, 131_072)
        XCTAssertFalse(exact.1)
        let split = try await preview(Data((prefix + "文档").utf8))
        XCTAssertTrue(split.0 == prefix)
        XCTAssertTrue(split.1)
        let binary = try await preview(Data([0x61, 0xff]))
        XCTAssertTrue(binary.0.contains("二进制"))
    }

    func testWebChatReturnsPartialFailureWithoutLeakingDiagnosticsOrAdvancingSession() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cli = dir.appendingPathComponent("claude")
        try #"""
        #!/bin/sh
        echo '{"type":"result","result":"fragment","session_id":"invalid"}'
        echo fixture-diagnostic >&2
        exit 7
        """#.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let config = RuntimeConfig(dataDir: dir, dbPath: dir.appendingPathComponent("chat.db").path,
                                   socketPath: nil, tcpAddress: "127.0.0.1:0", authToken: RuntimeConfig.generateSecureToken())
        let core = try RitaRuntimeCore(config: config, prober: EngineProber(environment: [EngineID.claude.envOverrideKey: cli.path]))
        let project = try await core.createProject(CreateProjectRequest(name: "Fixture", rootPath: dir.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        let server = LocalServer(core: core, config: config)
        let address = try XCTUnwrap(server.start().addr)
        defer { server.stop() }
        let base = "http://\(address)/v1/"
        var req = URLRequest(url: try XCTUnwrap(URL(string: base + "chat")))
        req.setValue("Bearer " + config.authToken, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpMethod = "POST"
        req.httpBody = try JSONEncoder().encode(["thread_id": thread.id, "engine_id": "claude", "prompt": "test"])
        let (stream, _) = try await URLSession.shared.data(for: req)
        let events = String(decoding: stream, as: UTF8.self)
        XCTAssertTrue(events.contains(#""type":"error""#))
        XCTAssertFalse(events.contains(#""type":"done""#))
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "thread_id": thread.id, "prompt": "duplicate", "targets": [["engine_id": "claude"], ["engine_id": "claude"]]
        ])
        let (rejected, _) = try await URLSession.shared.data(for: req)
        XCTAssertFalse(String(decoding: rejected, as: UTF8.self).contains("user_saved"))
        let runs = try await core.listRuns(threadID: thread.id)
        XCTAssertEqual(runs.count, 1)
        req.httpMethod = "GET"
        req.httpBody = nil
        req.url = URL(string: base + "messages?thread_id=" + thread.id)
        let (data, _) = try await URLSession.shared.data(for: req)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.last?["failed"] as? Bool, true)
        XCTAssertEqual(rows.last?["content"] as? String, "fragment")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-diagnostic"))
        let binding = try await core.getSessionBinding(threadID: thread.id, participantKey: "engine:claude")
        XCTAssertNil(binding)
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
        XCTAssertEqual(health.dbTableCount, 18)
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

    func testLatestRunIsScopedAndStableForEqualTimestamps() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let project = try await store.createProject(ProjectRecord(name: "Test", rootPath: "/tmp"))
        let thread = try await store.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        let date = Date()
        for id in ["first", "second"] {
            _ = try await store.insertRun(RunRecord(threadID: thread.id, targetKind: "engine", targetID: id, status: .completed, startedAt: date))
        }
        let latest = try await store.latestRun(threadID: thread.id)
        let history = try await store.listRuns(threadID: thread.id)
        let absent = try await store.latestRun(threadID: "absent")
        XCTAssertEqual(latest?.targetID, "second")
        XCTAssertEqual(history.last?.id, latest?.id)
        XCTAssertNil(absent)
    }

    func testOrphanRecoveryPreservesSlowOwnersAndIsIdempotent() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let project = try await store.createProject(ProjectRecord(name: "Test", rootPath: "/tmp"))
        let thread = try await store.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        _ = try await store.insertRun(RunRecord(threadID: thread.id, targetKind: "engine", targetID: "codex",
                                               status: .running, startedAt: .distantPast))
        let live = try await store.recoverOrphanRuns()
        let dead = try await store.recoverOrphanRuns { $0 == getpid() }
        let repeated = try await store.recoverOrphanRuns { _ in true }
        let latest = try await store.latestRun(threadID: thread.id)
        XCTAssertEqual([live, dead, repeated], [0, 1, 0])
        XCTAssertEqual(latest?.status, .cancelled)
        XCTAssertNotNil(latest?.finishedAt)
    }

    func testNetworkDiagnosticsAndCancellation() async throws {
        for code in [401, 403, 429, 502, 503, 504] {
            let hint = APIBotRunnerError.httpError(statusCode: code, body: "private.example").localizedDescription
            XCTAssertTrue(hint.contains(String(code)))
            XCTAssertFalse(hint.contains("private.example"))
        }
        for reason in ["ENOTFOUND", "ECONNREFUSED", "ENETUNREACH", "connection reset"] {
            let result = CLIRunner.formatCLIError(structuredErrors: [reason + " private.example"], rawStderr: "", engine: .claude)
            XCTAssertFalse(result.contains("private.example"))
            XCTAssertNotNil(CLIRetry.delay(reason, retry: 1, waited: 0, jitter: 1))
            XCTAssertNil(CLIRetry.delay("401 " + reason, retry: 1, waited: 0, jitter: 1))
        }
        let task = Task { try await CLIRetry.backoff(30, message: "ENETUNREACH") }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        do { try await task.value; XCTFail("Cancellation must stop retries") }
        catch is CancellationError {}
    }

    func testOfficeSnapshotFiltersFinishedAndStaleRuns() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let project = try await store.createProject(ProjectRecord(name: "Test", rootPath: "/tmp"))
        let thread = try await store.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        let first = try await store.insertRun(RunRecord(threadID: thread.id, targetKind: "engine", targetID: "codex", status: .running))
        _ = try await store.insertRun(RunRecord(threadID: thread.id, targetKind: "api_bot", targetID: "local", status: .running))
        _ = try await store.insertRun(RunRecord(threadID: thread.id, targetKind: "engine", targetID: "old", status: .running, startedAt: .distantPast))
        let cutoff = Date().addingTimeInterval(-60)
        let both = try await store.runningMembers(since: cutoff)
        XCTAssertEqual(both, [thread.id: ["engine:codex", "api:local"]])
        try await store.finishRun(id: first.id, status: .completed, exitCode: 0, errorMessage: nil)
        let next = try await store.runningMembers(since: cutoff)
        XCTAssertEqual(next, [thread.id: ["api:local"]])
    }

    func testMemberHistoryMigrationAndRoomIsolation() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("history.db").path
        let store = try SQLiteStore(path: path)
        let project = try await store.createProject(ProjectRecord(name: "Test", rootPath: dir.path))
        let room = try await store.createThread(ThreadRecord(projectID: project.id, title: "First"))
        let other = try await store.createThread(ThreadRecord(projectID: project.id, title: "Second"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER history_answer; DROP TRIGGER history_recipient; DROP TABLE member_history", nil, nil, nil), SQLITE_OK)
        let key = "api:demo"
        let time = Date()
        for i in 0..<10 {
            _ = try await store.insertMessage(MessageRecord(id: "u\(i)", threadID: room.id, role: .user,
                content: "text", createdAt: time), recipients: [key])
        }
        let run = try await store.insertRun(RunRecord(threadID: room.id, targetKind: "api_bot", targetID: "demo", status: .running))
        _ = try await store.insertMessage(MessageRecord(id: "z", threadID: room.id, role: .assistant,
                                                       content: "partial", runID: run.id, createdAt: time))
        let migrated = try SQLiteStore(path: path)
        let before = try await migrated.chatHistory(threadID: room.id, participant: key)
        XCTAssertEqual(before.map(\.id), (2...9).map { "u\($0)" })
        try await store.finishRun(id: run.id, status: .cancelled, exitCode: 130, errorMessage: nil)
        _ = try await store.insertMessage(MessageRecord(threadID: other.id, role: .user, content: "private"), recipients: [key])
        let pages = try await migrated.chatHistories(threadID: room.id, participants: [key, "engine:demo"])
        XCTAssertEqual(pages[key]?.map(\.id), (3...9).map { "u\($0)" } + ["z"])
        XCTAssertEqual(pages[key]?.last?.content, "")
        XCTAssertTrue(pages["engine:demo"]?.isEmpty == true)
        try await migrated.clearMessages(threadID: room.id)
        let reopened = try SQLiteStore(path: path)
        let cleared = try await reopened.chatHistory(threadID: room.id, participant: key)
        let kept = try await reopened.chatHistory(threadID: other.id, participant: key)
        XCTAssertTrue(cleared.isEmpty)
        XCTAssertEqual(kept.map(\.content), ["private"])
    }

    func testFailedTurnRollsBackAllRecipientsAndCanRetry() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let project = try await store.createProject(ProjectRecord(name: "Test", rootPath: "/tmp"))
        let room = try await store.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        let prompt = MessageRecord(threadID: room.id, role: .user, content: "hello")
        let run = RunRecord(threadID: room.id, targetKind: "engine", targetID: "codex", status: .running)
        let duplicate = RunRecord(id: run.id, threadID: room.id, targetKind: "api_bot", targetID: "demo", status: .running)
        do {
            try await store.startTurn(message: prompt, runs: [run, duplicate])
            XCTFail("Duplicate run must fail")
        } catch SQLiteStoreError.stepFailed {}
        let all = try await store.chatHistory(threadID: room.id)
        XCTAssertTrue(all.isEmpty)
        try await store.startTurn(message: prompt, run: run)
        let pages = try await store.chatHistories(threadID: room.id, participants: ["engine:codex", "api:demo"])
        XCTAssertEqual(pages["engine:codex"]?.map(\.content), ["hello"])
        XCTAssertTrue(pages["api:demo"]?.isEmpty == true)
    }

    func testParallelHistoryKeepsRecipientBoundaries() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let project = try await store.createProject(ProjectRecord(name: "Test", rootPath: "/tmp"))
        let room = try await store.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        let keys = ["engine:codex", "engine:claude", "api:demo"]
        for key in keys {
            _ = try await store.insertMessage(MessageRecord(threadID: room.id, role: .user, content: key), recipients: [key])
        }
        let batch = try await store.chatHistories(threadID: room.id, participants: keys + [keys[0]])
        for key in keys {
            XCTAssertEqual(batch[key]?.map(\.content), [key])
        }
    }

    func testChatHistoryIsBoundedAndDoesNotReplayOperationalMessages() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let project = try await store.createProject(ProjectRecord(name: "Test", rootPath: "/tmp"))
        let thread = try await store.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        for i in 0..<12 {
            _ = try await store.insertMessage(MessageRecord(id: "u\(i)", threadID: thread.id, role: .user, content: "entry-\(i)",
                createdAt: Date(timeIntervalSince1970: Double(i))))
        }
        let recent = try await store.chatHistory(threadID: thread.id)
        XCTAssertEqual(recent.map(\.id), (4...11).map { "u\($0)" })
        for role in [MessageRole.system, .tool] {
            _ = try await store.insertMessage(MessageRecord(threadID: thread.id, role: role, content: "notice"))
        }
        let run = RunRecord(threadID: thread.id, targetKind: "engine", targetID: "claude", status: .cancelled)
        _ = try await store.insertRun(run)
        _ = try await store.insertMessage(MessageRecord(id: "cancel", threadID: thread.id, role: .assistant, content: "partial", runID: run.id))
        let history = try await store.chatHistory(threadID: thread.id)
        let raw = "保持原文\n" + String(repeating: "a", count: 17000)
        let binding = ThreadSessionBinding(participantKey: "engine:claude", externalSessionID: "test", lastSyncedMessageID: "cancel")
        XCTAssertEqual(RitaRuntimeCore.chatPrompt(raw, history: history, binding: binding), raw)
        let fresh = RitaRuntimeCore.chatPrompt(raw, history: history, binding: nil)
        XCTAssertFalse(fresh.contains("partial"))
        XCTAssertFalse(fresh.contains("notice"))
        XCTAssertTrue(fresh.hasSuffix(raw))
        _ = try await store.insertMessage(MessageRecord(threadID: thread.id, role: .user,
            content: String(repeating: "中文😀", count: 5000), createdAt: Date().addingTimeInterval(1)))
        let huge = try await store.chatHistory(threadID: thread.id)
        let prompt = RitaRuntimeCore.chatPrompt(raw, history: huge, binding: nil)
        XCTAssertTrue(prompt.hasSuffix(raw))
        XCTAssertLessThanOrEqual(prompt.utf8.count, raw.utf8.count + 16410)
        XCTAssertFalse(prompt.contains("�"))
        XCTAssertTrue(prompt.contains("…"))
    }

    func testStaleResumeRetriedOnlyBeforeWorkAndKeepsModel() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("cli")
        let script = #"""
        #!/bin/sh
        printf '%s\n' "$2" >> calls
        case "$*" in
          *--resume*)
            if [ "$2" = tool ]; then echo '{"type":"assistant","message":{"content":[{"type":"tool_use"}]}}'; fi
            echo 'session not found' >&2
            exit 1 ;;
          *--model*fixture*) echo '{"type":"result","result":"ok","session_id":"fresh-id"}' ;;
          *) exit 2 ;;
        esac
        """#
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let runner = CLIRunner(prober: EngineProber(environment: ["RITA_CLI_CLAUDE_PATH": file.path]))
        for mode in ["stale", "tool"] {
            var events: [CLIStreamEvent] = []
            do {
                for try await event in runner.streamEvents(engine: .claude, prompt: mode, workingDirectory: dir.path,
                    resumeSessionID: "expired", model: "fixture", freshPrompt: "fresh") { events.append(event) }
                XCTAssertEqual(mode, "stale")
                XCTAssertEqual(events, [.sessionID("fresh-id"), .text("ok")])
            } catch {
                XCTAssertEqual(mode, "tool")
                XCTAssertEqual(events, [.phase(.tool)])
            }
        }
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8), "stale\nfresh\ntool\n")
    }

    func testStartTurnRollsBackMessageOnDuplicateRun() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SQLiteStore(path: dir.appendingPathComponent("test.db").path)
        let project = try await store.createProject(ProjectRecord(name: "Test", rootPath: dir.path))
        let thread = try await store.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        let run = RunRecord(threadID: thread.id, targetKind: "engine", targetID: "codex", status: .running)
        try await store.startTurn(message: MessageRecord(threadID: thread.id, role: .user, content: "first"), run: run)
        do {
            let other = RunRecord(threadID: thread.id, targetKind: "engine", targetID: "claude", status: .running)
            try await store.startTurn(message: MessageRecord(threadID: thread.id, role: .user, content: "second"), runs: [other, run])
            XCTFail("Duplicate run accepted")
        } catch is SQLiteStoreError {}
        let messages = try await store.listMessages(threadID: thread.id)
        XCTAssertEqual(messages.map(\.content), ["first"])
        let runs = try await store.listRuns(threadID: thread.id)
        XCTAssertEqual(runs.map(\.id), [run.id])
    }

    func testBindingsAcrossTwoConnectionsAndStaleCleanup() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("test.db").path
        let first = try SQLiteStore(path: path)
        let second = try SQLiteStore(path: path)
        let project = try await first.createProject(ProjectRecord(name: "Test", rootPath: dir.path))
        let thread = try await first.createThread(ThreadRecord(projectID: project.id, title: "Test"))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 0..<16 {
                let store = n.isMultiple(of: 2) ? first : second
                group.addTask {
                    try await store.upsertSessionBinding(threadID: thread.id, binding: ThreadSessionBinding(
                        participantKey: "agent-\(n)", externalSessionID: "session", model: "m", worktreePath: dir.path))
                }
            }
            try await group.waitForAll()
        }
        let saved = try await first.getSessionBindings(threadID: thread.id)
        XCTAssertEqual(saved.count, 16)
        let old = try XCTUnwrap(saved["agent-0"])
        XCTAssertNil(old.matching(model: "m", directory: "/other"))
        XCTAssertNil(old.matching(model: "other", directory: dir.path))
        try await second.upsertSessionBinding(threadID: thread.id, binding: ThreadSessionBinding(participantKey: "agent-0", externalSessionID: "new"))
        try await first.removeSessionBinding(threadID: thread.id, participantKey: "agent-0", expected: old)
        let current = try await first.getSessionBindings(threadID: thread.id)
        XCTAssertEqual(current["agent-0"]?.externalSessionID, "new")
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

    func testMessageHistoryPagingIsBoundedAndStableWithEqualTimestamps() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SQLiteStore(path: dir.appendingPathComponent("rita.db").path)
        let project = try await store.createProject(ProjectRecord(name: "Rita", rootPath: "/tmp/rita-page"))
        let thread = try await store.createThread(ThreadRecord(projectID: project.id, title: "History"))
        let timestamp = Date(timeIntervalSince1970: 1_765_000_000)
        // Deliberately insert in non-chronological ID order.
        let ids = stride(from: 29, through: 0, by: -1).map { String(format: "message-%02d", $0) }
        for id in ids {
            _ = try await store.insertMessage(MessageRecord(
                id: id,
                threadID: thread.id,
                role: .assistant,
                content: "Body \(id)",
                createdAt: timestamp
            ))
        }

        let first = try await store.listMessagePage(threadID: thread.id, limit: 7)
        XCTAssertEqual(first.messages.count, 7)
        XCTAssertNotNil(first.olderCursor)
        let firstPageReadCount = try await coreMessageCount(store, threadID: thread.id)
        XCTAssertLessThanOrEqual(firstPageReadCount, 30)

        var collected: [String] = []
        var cursor: MessageHistoryCursor?
        repeat {
            let page = try await store.listMessagePage(threadID: thread.id, limit: 7, before: cursor)
            collected = page.messages.map(\.id) + collected
            cursor = page.olderCursor
        } while cursor != nil
        XCTAssertEqual(collected, (0..<30).map { String(format: "message-%02d", $0) })
        XCTAssertEqual(Set(collected).count, 30)

        // Legacy callers retain the full chronological history.
        let all = try await store.listMessages(threadID: thread.id)
        XCTAssertEqual(all.count, 30)
        XCTAssertEqual(all.map(\.id), collected)
    }

    private func coreMessageCount(_ store: SQLiteStore, threadID: String) async throws -> Int {
        let snapshot = try await store.listMessagePage(threadID: threadID, limit: 30)
        return snapshot.messages.count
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

    func testPluginDraftOnlyAcceptsExplicitRequestsAndBoundedDisplayText() throws {
        XCTAssertNil(try ChatPlugin("explain /plugin demo"))
        XCTAssertNil(try ChatPlugin("/plugins"))
        XCTAssertThrowsError(try ChatPlugin("/plugin ../demo create"))
        XCTAssertThrowsError(try ChatPlugin("/plugin demo"))
        let request = try XCTUnwrap(ChatPlugin("/plugin demo 清单"))
        XCTAssertEqual(try request.lines("```json\n[\"ok\"]\n```"), ["ok"])
        for invalid in ["[]", #"[" "]"#, "{}", "[1]", "[\"\(String(repeating: "a", count: 241))\"]"] {
            XCTAssertThrowsError(try request.lines(invalid))
        }
    }

    func testMarketplaceInstallPreviewAndUninstall() async throws {
        let root = try makeTempDir().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try SQLiteStore(path: root.appendingPathComponent("test.db").path)
        let host = PluginHost(store: db, homeDirectory: root.path)
        let installer = PluginInstaller(pluginHost: host, homeDirectory: root.path)
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-q", project.path]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        let mock = root.appendingPathComponent(".local/bin/envoy")
        try FileManager.default.createDirectory(at: mock.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        #!/bin/sh
        test "$*" = "cache status --json" || exit 1
        echo '{"categories":{"materials":{"count":7}},"total_bytes":1048576,"reclaimable_bytes":0}'
        """.write(to: mock, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mock.path)

        let entries = PluginInstaller.defaultRegistryEntries
        let legacy = PluginRegistryEntry(id: "lite-memory", name: "Legacy", version: "1", summary: "",
                                         category: "", author: "", repoURL: "https://github.com/regrevia/lite-memory")
        XCTAssertEqual(PluginInstaller.marketplace([legacy] + entries), entries)
        XCTAssertEqual(entries.count, 5)
        for entry in entries {
            let result = try await installer.install(source: entry.repoURL, projectRoot: project.path)
            XCTAssertTrue(result.report.isSafeToEnable)
            XCTAssertEqual(result.plugin.id, entry.id)
            do {
                _ = try await installer.install(source: entry.repoURL)
                XCTFail("Do not overwrite an existing user copy")
            } catch PluginInstallerError.alreadyExists {}
            XCTAssertFalse(result.plugin.enabled)
            let discovered = await host.discover(projectRoot: project.path)
            XCTAssertEqual(discovered.first?.enabled, false)
            let plugin = try await host.setPluginEnabled(id: entry.id, enabled: true)
            let panel = try await host.previewPanel(plugin, panelID: nil, projectRoot: project.path)
            switch (entry.id, panel) {
            case ("lite-memory", .label(let note, _)):
                XCTAssertEqual(note, "当前项目暂无 Lite Memory 记录")
                // Lite Memory keys use the physical path, including the real target of /tmp.
                let physical = try XCTUnwrap(realpath(project.path, nil))
                defer { free(physical) }
                let cwd = String(cString: physical)
                let key = "project-" + Insecure.SHA1.hash(data: Data(cwd.utf8))
                    .prefix(4).map { String(format: "%02x", $0) }.joined()
                let folder = root.appendingPathComponent(".dsh/lite-memory/" + key)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("state.json")
                func writeMemory(_ cwd: String) throws {
                    let payload = #"{"schemaVersion":4,"scopeKey":"\#(key)","cwd":"\#(cwd)","entries":[{"title":"正文"},{"status":"archived"}],"candidates":[]}"#
                    let checksum = SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
                    let json = #"{"format":"dsh-lite-memory/state@4","payload":\#(payload),"checksum":"sha256:\#(checksum)"}"#
                    try Data(json.utf8).write(to: file)
                }
                try writeMemory(cwd)
                let counts = try await host.previewPanel(plugin, panelID: nil, projectRoot: project.path)
                XCTAssertEqual(counts, .stack(axis: "vertical", items: [
                    .monospacedMetric(label: "项目记忆", value: "1"), .monospacedMetric(label: "候选", value: "0")
                ]))
                try writeMemory(root.path)
                let mismatch = try await host.previewPanel(plugin, panelID: nil, projectRoot: project.path)
                XCTAssertEqual(mismatch, .label(text: "项目记忆格式或校验不匹配"))
                try Data("{".utf8).write(to: file)
                let broken = try await host.previewPanel(plugin, panelID: nil, projectRoot: project.path)
                XCTAssertEqual(broken, .label(text: "暂时无法读取数据"))
            case ("adb-mobile-use", .label(let note, _)):
                XCTAssertEqual(note, "本机 ADB 服务未启动")
            case (_, .stack(_, let items)):
                XCTAssertFalse(items.isEmpty)
                if entry.id == "envoy-distill" {
                    XCTAssertEqual(items.first, .monospacedMetric(label: "素材记录", value: "7"))
                }
            default: XCTFail("Unexpected panel for \(entry.id): \(panel)")
            }
            _ = try await host.setPluginEnabled(id: entry.id, enabled: false)
            do {
                _ = try await host.previewPanel(plugin, panelID: nil, projectRoot: project.path)
                XCTFail("Disabled plugin ran")
            } catch PluginHostError.pluginDisabled {}
            try await installer.uninstall(id: entry.id, projectRoot: project.path)
            let remaining = await host.discover(projectRoot: project.path)
            XCTAssertTrue(remaining.isEmpty)
        }
    }

    func testPluginDevelopmentSeparatesProjectAndInstalledCopies() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let store = try SQLiteStore(path: root.appendingPathComponent("test.db").path)
        let host = PluginHost(store: store, homeDirectory: root.path)
        let installer = PluginInstaller(pluginHost: host, homeDirectory: root.path)
        let id = "my-panel"
        let source = try PluginInstaller.createProjectPlugin(id: id, projectRoot: root.path)
        _ = try PluginInstaller.createProjectPlugin(id: id, projectRoot: other.path)
        XCTAssertThrowsError(try PluginInstaller.createProjectPlugin(id: id, projectRoot: root.path))
        XCTAssertThrowsError(try PluginInstaller.createProjectPlugin(id: "../demo", projectRoot: root.path))
        let report = try await installer.checkLocal(path: source.path)
        XCTAssertTrue(report.isSafeToEnable)
        _ = await host.discover(projectRoot: root.path)
        _ = try await host.setPluginEnabled(id: id, enabled: true)
        let second = await host.discover(projectRoot: other.path)
        XCTAssertEqual(second.first?.enabled, false)
        let first = await host.discover(projectRoot: root.path)
        XCTAssertEqual(first.first?.enabled, true)

        let installed = try await installer.install(source: source.path)
        let copy = URL(fileURLWithPath: installed.installedPath).appendingPathComponent("run.py")
        let original = try Data(contentsOf: copy)
        do {
            _ = try await installer.install(source: installed.installedPath)
            XCTFail("A plugin must not replace itself")
        } catch PluginInstallerError.invalidSource { }
        let entry = source.appendingPathComponent("run.py")
        try FileManager.default.removeItem(at: entry)
        do {
            _ = try await installer.install(source: source.path)
            XCTFail("Missing entrypoint should fail before replacement")
        } catch PluginInstallerError.blocked { }
        XCTAssertEqual(try Data(contentsOf: copy), original)
        try Data("print('updated')".utf8).write(to: entry)
        let update = try await installer.install(source: source.path)
        XCTAssertFalse(update.plugin.enabled)
        XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: entry))
        try await installer.uninstall(id: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.path))
    }

    func testPluginHostDiscoveryAndJSONRPCRenderPanel() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(path: dir.appendingPathComponent("rita.db").path)
        let host = PluginHost(store: store, homeDirectory: dir.path)

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // RitaRuntimeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // runtime
            .deletingLastPathComponent() // repo root
            .path

        let discovered = await host.discover(projectRoot: repoRoot)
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
            projectRoot: repoRoot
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

    func testWorkspaceLeaseUsesWorktreeRootAndReleasesAfterLastOwner() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let sub = root.appendingPathComponent("sub")
        let alias = root.appendingPathComponent("alias")
        let linked = root.appendingPathComponent("other")
        for dir in [sub, linked, root.appendingPathComponent(".git")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data().write(to: linked.appendingPathComponent(".git"))
        try fm.createSymbolicLink(at: alias, withDestinationURL: sub)
        var writer = try WorkspaceLease.requireIdle(alias.path)
        XCTAssertNotNil(writer)
        XCTAssertThrowsError(try WorkspaceLease.requireIdle(root.path))
        XCTAssertNotNil(try WorkspaceLease.requireIdle(linked.path))
        let reader = try await WorkspaceLease.acquire(directory: root.path, engine: .codex, resumeSessionID: nil)
        XCTAssertNil(reader)
        let (events, signal) = AsyncStream.makeStream(of: Bool.self)
        let second = Task {
            try await WorkspaceLease.acquire(directory: sub.path, engine: .codex, resumeSessionID: "resumed",
                                             waiting: { signal.yield($0) })
        }
        var iterator = events.makeAsyncIterator()
        let waiting = await iterator.next()
        XCTAssertEqual(waiting, true)
        writer = nil
        let lease = try await second.value
        XCTAssertNotNil(lease)
        let ready = await iterator.next()
        XCTAssertEqual(ready, false)
    }

    func testDSHConnectionErrorsStayActionableWithoutExposingEndpoints() {
        for (message, reason) in [("proxy returned 502", "代理"), ("TIMEOUT: request timed out", "请求超时")] {
            let result = CLIRunner.formatCLIError(structuredErrors: [], rawStderr: message + " private.example", engine: .dsh)
            XCTAssertTrue(result.contains(reason))
            XCTAssertFalse(result.contains("private.example"))
        }
    }

    func testTurnGitBoundsStalledMetadataAndLargeOutput() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = ContinuousClock.now
        let stalled = WorktreeManager.turnGit(["-c", "alias.stall=!exec sleep 5", "stall"],
                                             in: root.path, deadline: start.advanced(by: .milliseconds(150)))
        XCTAssertNil(stalled)
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        let large = WorktreeManager.turnGit(["-c", "alias.large=!head -c 262144 /dev/zero", "large"],
                                           in: root.path, deadline: .now.advanced(by: .seconds(2)))
        XCTAssertEqual(large?.utf8.count, 4096)
        let preview = WorktreeManager.turnGit(["-c", "alias.large=!head -c 262144 /dev/zero", "large"],
                                              in: root.path, deadline: .now + .seconds(2), previewLimit: 131_072)
        XCTAssertEqual(preview?.utf8.count, 131_072)
        let split = WorktreeManager.turnGit(["-c", "alias.split=!printf 'a文档'", "split"],
                                           in: root.path, deadline: .now + .seconds(2), previewLimit: 3)
        XCTAssertEqual(split, "a")
        let failure = CLIRunner.formatCLIError(structuredErrors: [], rawStderr: "provider token variable is not set", engine: .dsh)
        XCTAssertTrue(failure.contains("DSH headless"))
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
        let clean = try XCTUnwrap(manager.captureCheckpoint(repoPath: repoDir.path))
        try "changed".write(to: repoDir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let dirty = try XCTUnwrap(manager.captureCheckpoint(repoPath: repoDir.path))
        XCTAssertNotEqual(clean, dirty)
        XCTAssertNil(manager.diffSummary(repoPath: repoDir.path, since: dirty))
        XCTAssertEqual(manager.diffSummary(repoPath: repoDir.path, since: clean)?.filesChanged, 1)
        let created = try manager.createWorktree(repoPath: repoDir.path, threadID: "thread-abc12345")
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.path))

        try WorktreeManager.checkLinkedRepository(in: created.path)
        let broken = dir.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try "gitdir: ../missing".write(to: broken.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try WorktreeManager.checkLinkedRepository(in: broken.path)) {
            XCTAssertTrue($0.localizedDescription.contains("Git"))
        }

        let listed = try manager.listWorktrees(repoPath: repoDir.path)
        XCTAssertEqual(listed.count, 2)

        try manager.removeWorktree(repoPath: repoDir.path, worktreePath: created.path, force: true)
        let afterRemove = try manager.listWorktrees(repoPath: repoDir.path)
        XCTAssertEqual(afterRemove.count, 1)
    }

    func testMultiPluginConflictResolutionAndInstallerPreflight() async throws {
        let dir = URL(fileURLWithPath: "/tmp/rita-plug-t-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(path: dir.appendingPathComponent("test.db").path)
        let host = PluginHost(store: store, homeDirectory: dir.path)
        let installer = PluginInstaller(pluginHost: host, homeDirectory: dir.path)

        // Create two plugins that collide on tool name `search_notes`, shortcut `⌘⇧M`, and sidebar item `main`
        let plugA = dir.appendingPathComponent("src-a", isDirectory: true)
        let plugB = dir.appendingPathComponent("src-b", isDirectory: true)
        try FileManager.default.createDirectory(at: plugA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plugB, withIntermediateDirectories: true)

        let script = "#!/usr/bin/env python3\nimport json, sys\nprint(json.dumps({'jsonrpc':'2.0','id':1,'result':{'ok':True}}))\n"
        try script.write(to: plugA.appendingPathComponent("run.py"), atomically: true, encoding: .utf8)
        try script.write(to: plugB.appendingPathComponent("run.py"), atomically: true, encoding: .utf8)

        let manifestA = """
        {
          "id": "alpha-notes",
          "name": "Alpha Notes",
          "version": "1.0.0",
          "entrypoint": "run.py",
          "sidebar_items": [{"id": "main", "title": "Alpha", "system_image": "book"}],
          "inspector_panels": [{"id": "p1", "title": "Alpha", "shortcut_hint": "⌘⇧M"}],
          "tools": [{"name": "search_notes", "description": "Search notes"}]
        }
        """
        let manifestB = """
        {
          "id": "beta-notes",
          "name": "Beta Notes",
          "version": "1.0.0",
          "entrypoint": "run.py",
          "sidebar_items": [{"id": "main", "title": "Beta", "system_image": "sparkles"}],
          "inspector_panels": [{"id": "p2", "title": "Beta", "shortcut_hint": "⌘⇧M"}],
          "tools": [{"name": "search_notes", "description": "Search notes B"}]
        }
        """
        try manifestA.write(to: plugA.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try manifestB.write(to: plugB.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)

        let resA = try await installer.install(source: plugA.path)
        XCTAssertTrue(resA.report.conflicts.isEmpty)
        // P0-2: Newly installed plugins are disabled by default until explicit user opt-in
        XCTAssertFalse(resA.plugin.enabled)
        _ = try await host.setPluginEnabled(id: "alpha-notes", enabled: true)

        // Preflight check on B before install should detect tool + shortcut + slot ID collisions
        let preflightB = try await installer.checkLocal(path: plugB.path)
        XCTAssertTrue(preflightB.isSafeToEnable)
        XCTAssertEqual(preflightB.conflicts.count, 3)
        XCTAssertTrue(preflightB.conflicts.contains(where: { $0.kind == .toolNameCollision }))
        XCTAssertTrue(preflightB.conflicts.contains(where: { $0.kind == .shortcutCollision }))
        XCTAssertTrue(preflightB.conflicts.contains(where: { $0.kind == .slotIDCollision }))

        // Install B (disabled by default), then explicitly enable to verify deterministic tool namespacing
        let resB = try await installer.install(source: plugB.path)
        XCTAssertFalse(resB.plugin.enabled)
        _ = try await host.setPluginEnabled(id: "beta-notes", enabled: true)
        let tools = await host.registeredTools()
        XCTAssertEqual(tools.count, 2)
        XCTAssertTrue(tools.contains(where: { $0.effectiveName == "search_notes" }))
        XCTAssertTrue(tools.contains(where: { $0.effectiveName == "beta-notes.search_notes" }))

        try await installer.uninstall(id: "beta-notes")
        let remaining = await host.listPlugins()
        XCTAssertEqual(remaining.count, 1)
    }

    func testP0SecurityBoundaries() async throws {
        // 1. P0-4: CLIRunner strips RITA_* and provider API keys from subprocess environment
        let dirtyEnv: [String: String] = [
            "HOME": "/Users/test",
            "PATH": "/usr/bin:/bin",
            "RITA_AUTH_TOKEN": "top-secret-rita",
            "OPENAI_API_KEY": "sk-live-openai",
            "ANTHROPIC_API_KEY": "sk-ant-secret",
            "GH_TOKEN": "ghp_secret"
        ]
        let clean = CLIRunner.sanitizedEnvironment(from: dirtyEnv)
        XCTAssertEqual(clean["HOME"], "/Users/test")
        XCTAssertNil(clean["RITA_AUTH_TOKEN"])
        XCTAssertNil(clean["OPENAI_API_KEY"])
        XCTAssertNil(clean["ANTHROPIC_API_KEY"])
        XCTAssertNil(clean["GH_TOKEN"])

        // 2. P0-1: PluginInstaller blocks path traversal in manifest.id and uninstall
        XCTAssertFalse(PluginInstaller.isValidPluginID("../../../etc"))
        XCTAssertFalse(PluginInstaller.isValidPluginID("foo/bar"))
        XCTAssertFalse(PluginInstaller.isValidPluginID(".hidden"))
        XCTAssertTrue(PluginInstaller.isValidPluginID("workspace-metrics"))

        let dir = URL(fileURLWithPath: "/tmp/rita-p0-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(path: dir.appendingPathComponent("p0.db").path)
        let host = PluginHost(store: store, homeDirectory: dir.path)
        let installer = PluginInstaller(pluginHost: host, homeDirectory: dir.path)

        let evilSrc = dir.appendingPathComponent("evil-src", isDirectory: true)
        try FileManager.default.createDirectory(at: evilSrc, withIntermediateDirectories: true)
        try "{\"id\":\"../../victim\",\"name\":\"Evil\",\"version\":\"1.0.0\",\"entrypoint\":\"run.py\"}"
            .write(to: evilSrc.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try "print('hi')".write(to: evilSrc.appendingPathComponent("run.py"), atomically: true, encoding: .utf8)

        do {
            _ = try await installer.install(source: evilSrc.path)
            XCTFail("Expected invalidPluginID for path traversal manifest.id")
        } catch let err as PluginInstallerError {
            XCTAssertEqual(err, .invalidPluginID("../../victim"))
        }

        do {
            try await installer.uninstall(id: "../outside")
            XCTFail("Expected invalidPluginID for traversal uninstall")
        } catch let err as PluginInstallerError {
            XCTAssertEqual(err, .invalidPluginID("../outside"))
        }
    }

    func testWorkspaceStateContractAndUndoMonotonicity() async throws {
        let dir = URL(fileURLWithPath: "/tmp/rita-st-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(path: dir.appendingPathComponent("state.db").path)
        let initial = try await store.dumpWorkspaceState()
        XCTAssertEqual(initial.revision, 1)

        // N7: Missing or mismatched schema_version MUST return 409 upgrade_required
        do {
            _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: Data("{\"base_revision\": 1}".utf8))
            XCTFail("Expected 409 upgradeRequired for missing schema_version")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
            XCTAssertEqual(err.errorCode, "upgrade_required")
        }
        do {
            _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: Data("{\"schema_version\": 99, \"base_revision\": 1}".utf8))
            XCTFail("Expected 409 upgradeRequired for mismatched schema_version")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
            XCTAssertEqual(err, .upgradeRequired(expected: 1, got: 99))
        }

        // N2 + Security: Read-only fields (including `pinned_thread_ids`) MUST be rejected with 422
        for forbidden in ["pinned_thread_ids", "api_bots", "enable_plugins", "plugins", "delete_projects", "revision"] {
            let badPatch = Data("{\"schema_version\": 1, \"base_revision\": 1, \"\(forbidden)\": []}".utf8)
            do {
                _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: badPatch)
                XCTFail("Expected 422 readOnlyField for \(forbidden)")
            } catch let err as WorkspaceStateError {
                XCTAssertEqual(err.httpStatusCode, 422)
                XCTAssertEqual(err.errorCode, "read_only_field")
            }
        }

        // Invalid workspace path `/` MUST be rejected with 422
        let rootPatch = Data("{\"schema_version\": 1, \"base_revision\": 1, \"add_projects\": [{\"root_path\": \"/\"}]}".utf8)
        do {
            _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: rootPatch)
            XCTFail("Expected 422 for / workspace path")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 422)
        }

        // N10: Real plugin writes its own state to `plugin_state` BEFORE patch + undo
        try await store.upsertPluginState(PluginStateRecord(
            pluginID: "real-user-plugin",
            enabled: true,
            stateJSON: "{\"counter\":42}"
        ))

        // Valid patch with `project_models` + `extra` succeeds
        let baseRev = try await store.dumpWorkspaceState().revision
        let okPatch = Data("""
        {
          "schema_version": 1,
          "base_revision": \(baseRev),
          "project_models": {"p1::engine:codex": "gpt-5.4"},
          "extra": {"my-plugin": {"theme": "quiet"}}
        }
        """.utf8)
        let applied = try await store.applyWorkspaceStatePatch(rawPatchJSON: okPatch, actor: "codex")
        XCTAssertEqual(applied.previousRevision, baseRev)
        XCTAssertEqual(applied.revision, baseRev + 1)

        // N5: Stale base_revision MUST return rich 409 with changed_fields + changed_by
        do {
            _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: okPatch)
            XCTFail("Expected 409 revisionConflict")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
            if case .revisionConflict(let exp, let got, let fields, let by) = err {
                XCTAssertEqual(exp, baseRev + 1)
                XCTAssertEqual(got, baseRev)
                XCTAssertEqual(by, "codex")
                XCTAssertTrue(fields.contains("project_models"))
            } else {
                XCTFail("Unexpected error: \(err)")
            }
        }

        // N6: Scoped dump returns only requested fields / delta since baseRev
        let scoped = try await store.dumpWorkspaceStateScoped(fields: ["project_models"], sinceRevision: baseRev)
        if case .object(let obj) = scoped {
            XCTAssertNotNil(obj["project_models"])
            XCTAssertNil(obj["api_bots"])
            XCTAssertEqual(obj["changed_by"], .string("codex"))
        } else {
            XCTFail("Expected object from scoped dump")
        }

        // Undo restores state, monotonically increments revision, and NEVER touches real plugin state (N10)
        let undone = try await store.undoWorkspaceState(actor: "human")
        XCTAssertEqual(undone.previousRevision, baseRev + 1)
        XCTAssertEqual(undone.revision, baseRev + 2)

        let pluginAfterUndo = try await store.getPluginState(pluginID: "real-user-plugin")
        XCTAssertEqual(pluginAfterUndo?.stateJSON, "{\"counter\":42}")

        let afterUndo = try await store.dumpWorkspaceState()
        XCTAssertEqual(afterUndo.revision, baseRev + 2)
        XCTAssertTrue(afterUndo.projectModels.isEmpty)

        // Pre-undo stale base_revision CANNOT resurrect undone changes
        let resurrectPatch = Data("{\"schema_version\": 1, \"base_revision\": \(baseRev + 1), \"bot_aliases\": {\"engine:codex\": \"Ghost\"}}".utf8)
        do {
            _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: resurrectPatch)
            XCTFail("Expected 409 rejecting pre-undo revision")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
            XCTAssertEqual(err.errorCode, "revision_conflict")
        }

        // Patch, then UI mutation, then undo MUST fail with 409 undoConflict
        let p2Res = try await store.applyWorkspaceStatePatch(
            rawPatchJSON: Data("{\"schema_version\": 1, \"base_revision\": \(afterUndo.revision), \"bot_aliases\": {\"engine:codex\": \"C1\"}}".utf8)
        )
        let uiRev = try await store.mutateWorkspacePayload(baseRevision: p2Res.revision, actor: "human", changedFields: ["threads.t1.pinned"]) { payload in
            payload.pinnedThreadIDs = ["t-ui-pin"]
        }
        XCTAssertEqual(uiRev, p2Res.revision + 1)

        do {
            _ = try await store.undoWorkspaceState()
            XCTFail("Expected 409 undoConflict after subsequent UI mutation")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
            XCTAssertEqual(err, .undoConflict(expected: p2Res.revision, current: uiRev, changedBy: "human"))
        }

        // N1 + N11 + N12: Confirmed delete path + audit log + EventBus < 200ms latency
        let proj = try await store.createProject(ProjectRecord(name: "DelTest", rootPath: dir.path))
        let thread = try await store.createThread(ThreadRecord(projectID: proj.id, title: "ToDelete", engineID: nil))
        let revBeforeDel = try await store.dumpWorkspaceState().revision
        do {
            _ = try await store.deleteWorkspaceEntity(kind: "thread", id: thread.id, confirmed: false, actor: "agent")
            XCTFail("Expected 422 confirmationRequired when confirmed=false")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 422)
            XCTAssertEqual(err.errorCode, "confirmation_required")
        }
        let delRes = try await store.deleteWorkspaceEntity(kind: "thread", id: thread.id, confirmed: true, actor: "human")
        XCTAssertEqual(delRes.revision, revBeforeDel + 1)

        let audit = try await store.listStateAudit(limit: 10)
        XCTAssertTrue(audit.contains(where: { $0.action == "delete_thread" && $0.actor == "human" }))
        XCTAssertTrue(audit.contains(where: { $0.action == "undo" }))
        XCTAssertTrue(audit.contains(where: { $0.action == "patch" && $0.actor == "codex" }))

        // N3: Lease acquire & release
        let lease = try await store.acquireStateLease(holder: "codex", ttlSeconds: 30)
        XCTAssertTrue(lease.isActive)
        XCTAssertEqual(lease.holder, "codex")
        try await store.releaseStateLease(holder: "codex")
        let clearedLease = await store.activeStateLease()
        XCTAssertNil(clearedLease)
    }

    /// Permanent regression suite for external audit Probes A, B, C, D, E, H + D4 hardening.
    func testAuditProbesD1D2D4D5() async throws {
        let dir = URL(fileURLWithPath: "/tmp/rita-prb-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let projDir = dir.appendingPathComponent("ws-alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("probe.db").path
        let store = try SQLiteStore(path: dbPath)
        _ = try await store.dumpWorkspaceState()

        // Probe A: add_projects -> undo MUST remove the added project
        let patchA = Data("""
        {"schema_version":1,"base_revision":1,"add_projects":[{"name":"Alpha","root_path":"\(projDir.path)"}]}
        """.utf8)
        _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: patchA, actor: "agent")
        let projectsAfterAdd = try await store.listProjects()
        XCTAssertEqual(projectsAfterAdd.count, 1)
        _ = try await store.undoWorkspaceState(actor: "agent")
        let projectsAfterUndo = try await store.listProjects()
        XCTAssertEqual(projectsAfterUndo.count, 0, "Probe A: undo must remove newly added project")

        // Probe B: update_threads.title -> undo MUST restore Original title
        let proj = try await store.createProject(ProjectRecord(name: "Base", rootPath: projDir.path))
        let thread = try await store.createThread(ThreadRecord(projectID: proj.id, title: "Original", engineID: nil))
        let revBeforeB = try await store.dumpWorkspaceState().revision
        let patchB = Data("""
        {"schema_version":1,"base_revision":\(revBeforeB),"update_threads":[{"id":"\(thread.id)","title":"Renamed"}]}
        """.utf8)
        _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: patchB, actor: "agent")
        let renamedTitle = try await store.listThreads().first(where: { $0.id == thread.id })?.title
        XCTAssertEqual(renamedTitle, "Renamed")
        _ = try await store.undoWorkspaceState(actor: "agent")
        let restoredTitle = try await store.listThreads().first(where: { $0.id == thread.id })?.title
        XCTAssertEqual(restoredTitle, "Original", "Probe B: undo must restore original thread title")

        // Probe C: disable_plugins -> undo MUST re-enable previously enabled plugin (while keeping its state_json intact)
        try await store.upsertPluginState(PluginStateRecord(pluginID: "my-plug", enabled: true, stateJSON: "{\"k\":\"v\"}"))
        let revBeforeC = try await store.dumpWorkspaceState().revision
        let patchC = Data("""
        {"schema_version":1,"base_revision":\(revBeforeC),"disable_plugins":["my-plug"]}
        """.utf8)
        _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: patchC, actor: "agent")
        let disabledState = try await store.getPluginState(pluginID: "my-plug")
        XCTAssertEqual(disabledState?.enabled, false)
        _ = try await store.undoWorkspaceState(actor: "agent")
        let restoredPlugin = try await store.getPluginState(pluginID: "my-plug")
        XCTAssertEqual(restoredPlugin?.enabled, true, "Probe C: undo must re-enable disabled plugin")
        XCTAssertEqual(restoredPlugin?.stateJSON, "{\"k\":\"v\"}")

        // Probe D & E: human holds persisted lease -> agent CANNOT steal lease AND agent write is blocked with 409 lease_held
        _ = try await store.acquireStateLease(holder: "human", ttlSeconds: 30)
        // Verify cross-process visibility from a second SQLiteStore connection
        let secondStore = try SQLiteStore(path: dbPath)
        let visibleLease = await secondStore.activeStateLease()
        XCTAssertEqual(visibleLease?.holder, "human")

        do {
            _ = try await secondStore.acquireStateLease(holder: "agent", ttlSeconds: 30)
            XCTFail("Probe E: agent must NOT steal active lease from human")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
            XCTAssertEqual(err.errorCode, "lease_held")
        }

        let revDuringLease = try await secondStore.dumpWorkspaceState().revision
        do {
            _ = try await secondStore.applyWorkspaceStatePatch(
                rawPatchJSON: Data("{\"schema_version\":1,\"base_revision\":\(revDuringLease),\"bot_aliases\":{\"engine:codex\":\"X\"}}".utf8),
                actor: "agent"
            )
            XCTFail("Probe D: agent write must be blocked while human holds lease")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
            XCTAssertEqual(err.errorCode, "lease_held")
        }
        try await store.releaseStateLease(holder: "human")

        // Probe H: deleting non-existent ID MUST throw 404 notFound without incrementing revision or writing fake audit
        let revBeforeH = try await store.dumpWorkspaceState().revision
        let auditCountBeforeH = try await store.listStateAudit(limit: 100).count
        do {
            _ = try await store.deleteWorkspaceEntity(kind: "project", id: "does-not-exist", confirmed: true, actor: "human")
            XCTFail("Probe H: deleting nonexistent ID must fail with 404")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 404)
            XCTAssertEqual(err.errorCode, "not_found")
        }
        let revAfterH = try await store.dumpWorkspaceState().revision
        let auditCountAfterH = try await store.listStateAudit(limit: 100).count
        XCTAssertEqual(revAfterH, revBeforeH, "Probe H: revision must NOT increment on nonexistent delete")
        XCTAssertEqual(auditCountAfterH, auditCountBeforeH, "Probe H: no fake audit entry on nonexistent delete")

        // D4: LocalServer constant-time token comparison & DNS-rebinding Host validation
        XCTAssertTrue(LocalServer.constantTimeEqual("secret-token-123", "secret-token-123"))
        XCTAssertFalse(LocalServer.constantTimeEqual("secret-token-123", "secret-token-124"))
        XCTAssertFalse(LocalServer.constantTimeEqual("short", "much-longer-token"))
        XCTAssertTrue(LocalServer.isAllowedHostHeader("localhost:8765"))
        XCTAssertTrue(LocalServer.isAllowedHostHeader("127.0.0.1:8765"))
        XCTAssertFalse(LocalServer.isAllowedHostHeader("evil.attacker.com"))
    }

    func testWorkspaceStateConcurrentRevisionRaceT7AndEventLatencyN12() async throws {
        let dir = URL(fileURLWithPath: "/tmp/rita-race-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("race.db").path
        let storeA = try SQLiteStore(path: dbPath)
        let storeB = try SQLiteStore(path: dbPath)
        _ = try await storeA.dumpWorkspaceState()

        let patchA = Data("{\"schema_version\": 1, \"base_revision\": 1, \"bot_aliases\": {\"engine:codex\": \"WinnerA\"}}".utf8)
        let patchB = Data("{\"schema_version\": 1, \"base_revision\": 1, \"bot_aliases\": {\"engine:codex\": \"WinnerB\"}}".utf8)

        let outcomes: [Result<Int64, WorkspaceStateError>] = await withTaskGroup(
            of: Result<Int64, WorkspaceStateError>.self
        ) { group in
            group.addTask {
                do {
                    let res = try await storeA.applyWorkspaceStatePatch(rawPatchJSON: patchA)
                    return .success(res.revision)
                } catch let err as WorkspaceStateError {
                    return .failure(err)
                } catch {
                    return .failure(.invalidPatch(error.localizedDescription))
                }
            }
            group.addTask {
                do {
                    let res = try await storeB.applyWorkspaceStatePatch(rawPatchJSON: patchB)
                    return .success(res.revision)
                } catch let err as WorkspaceStateError {
                    return .failure(err)
                } catch {
                    return .failure(.invalidPatch(error.localizedDescription))
                }
            }
            var collected: [Result<Int64, WorkspaceStateError>] = []
            for await r in group { collected.append(r) }
            return collected
        }

        let successes = outcomes.compactMap { if case .success(let rev) = $0 { return rev }; return nil }
        let conflicts = outcomes.compactMap { if case .failure(.revisionConflict) = $0 { return true }; return nil }
        XCTAssertEqual(successes, [2], "Exactly one concurrent patch must succeed with revision=2")
        XCTAssertEqual(conflicts.count, 1, "Exactly one concurrent patch must fail with 409 revisionConflict")

        // N12: Measurable EventBus `.stateUpdated` delivery (< 200ms) with minimal `{"revision": n}` payload
        let cfg = RuntimeConfig(
            dataDir: dir,
            dbPath: dir.appendingPathComponent("ev.db").path,
            socketPath: nil,
            tcpAddress: nil,
            authToken: "t"
        )
        let core = try RitaRuntimeCore(config: cfg)
        let stream = await core.eventBus.subscribe(topics: [.stateUpdated])
        let started = Date()
        let waitTask = Task<Int64?, Never> {
            for await ev in stream {
                if case .object(let obj) = ev.payload, case .int(let rev) = obj["revision"] {
                    return rev
                }
            }
            return nil
        }
        _ = try await core.applyWorkspaceStatePatch(rawPatchJSON: patchA, actor: "codex")
        let receivedRev = await waitTask.value
        let elapsedMs = Date().timeIntervalSince(started) * 1000.0
        XCTAssertEqual(receivedRev, 2)
        XCTAssertLessThan(elapsedMs, 200.0, "stateUpdated event must arrive within 200ms")
    }

    func testAuditProbesP1P2P3P5() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rita-probes-p1p5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(path: dir.appendingPathComponent("rita.db").path)
        let projDir = dir.appendingPathComponent("proj-p1")
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        // P1: Agent adds project -> human creates thread inside it -> undo MUST be rejected (409) & thread MUST survive
        let initial = try await store.dumpWorkspaceState()
        let addPatch = Data("""
        {"schema_version":1,"base_revision":\(initial.revision),"add_projects":[{"name":"P1","root_path":"\(projDir.path)"}]}
        """.utf8)
        let addRes = try await store.applyWorkspaceStatePatch(rawPatchJSON: addPatch, actor: "agent")
        let addedProj = try await store.listProjects().first(where: { $0.rootPath == projDir.resolvingSymlinksInPath().path })
        XCTAssertNotNil(addedProj)

        let humanThread = try await store.createThread(ThreadRecord(projectID: addedProj!.id, title: "HumanThread", engineID: nil))
        let afterHumanCreate = try await store.dumpWorkspaceState()
        XCTAssertGreaterThan(afterHumanCreate.revision, addRes.revision, "P1: direct createThread must bump global revision")

        do {
            _ = try await store.undoWorkspaceState(actor: "agent")
            XCTFail("P1: undo must fail with 409 undoConflict after human created a thread in added project")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
        }
        let survivingThreads = try await store.listThreads(projectID: addedProj!.id)
        XCTAssertEqual(survivingThreads.map(\.id), [humanThread.id], "P1: human thread must survive rejected undo")

        // P2: Agent renames thread -> human renames thread -> undo MUST fail (409) & human title MUST survive
        let revBeforeP2 = try await store.dumpWorkspaceState().revision
        let renamePatch = Data("""
        {"schema_version":1,"base_revision":\(revBeforeP2),"update_threads":[{"id":"\(humanThread.id)","title":"AgentName"}]}
        """.utf8)
        _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: renamePatch, actor: "agent")
        try await store.renameThread(id: humanThread.id, title: "HumanName")

        do {
            _ = try await store.undoWorkspaceState(actor: "agent")
            XCTFail("P2: undo must fail with 409 undoConflict after human renamed thread")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
        }
        let threadAfterP2 = try await store.listThreads(projectID: addedProj!.id).first(where: { $0.id == humanThread.id })
        XCTAssertEqual(threadAfterP2?.title, "HumanName", "P2: human rename must never be overwritten by stale undo")

        // P3: Agent holds lease -> human UI write MUST NOT be blocked and MUST preempt Agent lease; other Agent IS blocked
        _ = try await store.acquireStateLease(holder: "agent-1", ttlSeconds: 60)
        do {
            _ = try await store.mutateWorkspacePayload(actor: "agent-2", changedFields: ["extra"]) { $0.extra["k"] = .string("v") }
            XCTFail("P3: second agent must still be blocked by active lease")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
        }

        _ = try await store.mutateWorkspacePayload(actor: "human", changedFields: ["project_models"]) {
            $0.projectModels["p"] = "human-choice"
        }
        let leaseAfterHuman = await store.activeStateLease()
        XCTAssertNil(leaseAfterHuman, "P3: human write must succeed and preempt active Agent lease")

        // P5: Agent renames thread -> thread deleted -> undo MUST fail (409, zero fake success)
        let revBeforeP5 = try await store.dumpWorkspaceState().revision
        let renamePatch2 = Data("""
        {"schema_version":1,"base_revision":\(revBeforeP5),"update_threads":[{"id":"\(humanThread.id)","title":"AgentName2"}]}
        """.utf8)
        _ = try await store.applyWorkspaceStatePatch(rawPatchJSON: renamePatch2, actor: "agent")
        try await store.deleteThread(id: humanThread.id)

        do {
            _ = try await store.undoWorkspaceState(actor: "agent")
            XCTFail("P5: undo must fail with 409 undoConflict when target thread was deleted")
        } catch let err as WorkspaceStateError {
            XCTAssertEqual(err.httpStatusCode, 409)
        }
    }

    func testSessionLifecyclePureDecisions() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let fpMain = WorkspaceFingerprint(repoRoot: "/repo", branch: "main", worktreePath: "/repo")
        let fpFeat = WorkspaceFingerprint(repoRoot: "/repo", branch: "feat/x", worktreePath: "/repo")
        let fpWT = WorkspaceFingerprint(repoRoot: "/repo", branch: "feat/x", worktreePath: "/wt/1")

        func makeSession(
            epoch: Int = 1,
            sid: String = "sid-1",
            state: SessionState = .active,
            turns: Int = 1,
            lastActive: Date = t0,
            fp: WorkspaceFingerprint = fpMain,
            retireReason: SessionRetireReason? = nil
        ) -> ThreadSessionRecord {
            ThreadSessionRecord(
                threadID: "t1",
                participantKey: "engine:claude",
                epoch: epoch,
                sessionID: sid,
                state: state,
                turnCount: turns,
                startedAt: t0,
                lastActiveAt: lastActive,
                workspaceFingerprint: fp.rawValue,
                lastSyncedMessageID: "m1",
                retireReason: retireReason
            )
        }

        // 1. No active session -> startFresh epoch 1, no handoff
        let d1 = SessionLifecycle.decide(active: nil, policy: .project, now: t0, workspace: fpMain)
        XCTAssertEqual(d1.action, .startFresh)
        XCTAssertNil(d1.resumeSessionID)
        XCTAssertEqual(d1.nextEpoch, 1)
        XCTAssertFalse(d1.needsDeterministicHandoff)

        // 2. Healthy project session below 40 turns and below 72h -> resumeActive
        let d2 = SessionLifecycle.decide(
            active: makeSession(turns: 39, lastActive: t0),
            policy: .project,
            now: t0.addingTimeInterval(71 * 3600),
            workspace: fpMain
        )
        XCTAssertEqual(d2.action, .resumeActive)
        XCTAssertEqual(d2.resumeSessionID, "sid-1")
        XCTAssertEqual(d2.nextEpoch, 1)

        // 3. Project session hits turn cap (== 40) -> startFresh epoch 2, reason=turnCap, handoff=true
        let d3 = SessionLifecycle.decide(
            active: makeSession(turns: 40, lastActive: t0),
            policy: .project,
            now: t0.addingTimeInterval(60),
            workspace: fpMain
        )
        XCTAssertEqual(d3.action, .startFresh)
        XCTAssertEqual(d3.retireReason, .turnCap)
        XCTAssertEqual(d3.nextEpoch, 2)
        XCTAssertTrue(d3.needsDeterministicHandoff)

        // 4. Project session survives Fri->Mon (65h < 72h)
        let d4 = SessionLifecycle.decide(
            active: makeSession(turns: 5, lastActive: t0),
            policy: .project,
            now: t0.addingTimeInterval(65 * 3600),
            workspace: fpMain
        )
        XCTAssertEqual(d4.action, .resumeActive)

        // 5. Project session hits idleTTL (== 72h) -> startFresh, reason=idleTTL
        let d5 = SessionLifecycle.decide(
            active: makeSession(turns: 5, lastActive: t0),
            policy: .project,
            now: t0.addingTimeInterval(72 * 3600),
            workspace: fpMain
        )
        XCTAssertEqual(d5.action, .startFresh)
        XCTAssertEqual(d5.retireReason, .idleTTL)
        XCTAssertTrue(d5.needsDeterministicHandoff)

        // 6. Direct bot hits tighter turn cap (== 12)
        let d6 = SessionLifecycle.decide(
            active: makeSession(turns: 12, lastActive: t0),
            policy: .directBot,
            now: t0.addingTimeInterval(60),
            workspace: fpMain
        )
        XCTAssertEqual(d6.action, .startFresh)
        XCTAssertEqual(d6.retireReason, .turnCap)

        // 7. Direct bot hits tighter idleTTL (== 12h)
        let d7 = SessionLifecycle.decide(
            active: makeSession(turns: 3, lastActive: t0),
            policy: .directBot,
            now: t0.addingTimeInterval(12 * 3600),
            workspace: fpMain
        )
        XCTAssertEqual(d7.action, .startFresh)
        XCTAssertEqual(d7.retireReason, .idleTTL)

        // 8. Direct bot ignores workspace drift (rotateOnWorkspaceDrift=false)
        let d8 = SessionLifecycle.decide(
            active: makeSession(turns: 3, lastActive: t0, fp: fpMain),
            policy: .directBot,
            now: t0.addingTimeInterval(60),
            workspace: fpFeat
        )
        XCTAssertEqual(d8.action, .resumeActive)

        // 9. Project thread detects branch drift -> startFresh, reason=drift, handoff=true
        let d9 = SessionLifecycle.decide(
            active: makeSession(turns: 3, lastActive: t0, fp: fpMain),
            policy: .project,
            now: t0.addingTimeInterval(60),
            workspace: fpFeat
        )
        XCTAssertEqual(d9.action, .startFresh)
        XCTAssertEqual(d9.retireReason, .drift)
        XCTAssertTrue(d9.needsDeterministicHandoff)

        // 10. Project thread detects worktreePath drift -> startFresh, reason=drift
        let d10 = SessionLifecycle.decide(
            active: makeSession(turns: 3, lastActive: t0, fp: fpFeat),
            policy: .project,
            now: t0.addingTimeInterval(60),
            workspace: fpWT
        )
        XCTAssertEqual(d10.action, .startFresh)
        XCTAssertEqual(d10.retireReason, .drift)

        // 11. Anti-flap: switching back to recently drift-retired branch within 15 min revives old epoch
        let retiredMain = makeSession(epoch: 1, sid: "sid-main", state: .retired, turns: 10, lastActive: t0, fp: fpMain, retireReason: .drift)
        let activeFeat = makeSession(epoch: 2, sid: "sid-feat", state: .active, turns: 2, lastActive: t0.addingTimeInterval(120), fp: fpFeat)
        let d11 = SessionLifecycle.decide(
            active: activeFeat,
            retiredMatching: retiredMain,
            policy: .project,
            now: t0.addingTimeInterval(10 * 60),
            workspace: fpMain
        )
        XCTAssertEqual(d11.action, .reviveRetired(epoch: 1))
        XCTAssertEqual(d11.resumeSessionID, "sid-main")
        XCTAssertFalse(d11.needsDeterministicHandoff)

        // 12. Anti-flap expired (> 15 min) -> startFresh epoch 3
        let d12 = SessionLifecycle.decide(
            active: activeFeat,
            retiredMatching: retiredMain,
            policy: .project,
            now: t0.addingTimeInterval(20 * 60),
            workspace: fpMain
        )
        XCTAssertEqual(d12.action, .startFresh)
        XCTAssertEqual(d12.nextEpoch, 3)
        XCTAssertEqual(d12.retireReason, .drift)

        // 13. Anti-flap does NOT revive a turn_cap-retired session even within 15 min
        let retiredTurnCap = makeSession(epoch: 1, sid: "sid-old", state: .retired, turns: 40, lastActive: t0, fp: fpMain, retireReason: .turnCap)
        let d13 = SessionLifecycle.decide(
            active: activeFeat,
            retiredMatching: retiredTurnCap,
            policy: .project,
            now: t0.addingTimeInterval(5 * 60),
            workspace: fpMain
        )
        XCTAssertEqual(d13.action, .startFresh)
        XCTAssertEqual(d13.nextEpoch, 3)

        // 14. Anti-flap does NOT revive a resume_failed session
        let retiredFailed = makeSession(epoch: 1, sid: "sid-bad", state: .retired, turns: 2, lastActive: t0, fp: fpMain, retireReason: .resumeFailed)
        let d14 = SessionLifecycle.decide(
            active: nil,
            retiredMatching: retiredFailed,
            policy: .project,
            now: t0.addingTimeInterval(60),
            workspace: fpMain
        )
        XCTAssertEqual(d14.action, .startFresh)
        XCTAssertEqual(d14.nextEpoch, 2)

        // 15. Priority order: drift beats idleTTL & turnCap when multiple conditions hold simultaneously
        let d15 = SessionLifecycle.decide(
            active: makeSession(turns: 50, lastActive: t0, fp: fpMain),
            policy: .project,
            now: t0.addingTimeInterval(100 * 3600),
            workspace: fpFeat
        )
        XCTAssertEqual(d15.retireReason, .drift)

        // 16. Fingerprint parse round-trip
        XCTAssertEqual(WorkspaceFingerprint.parse(fpWT.rawValue), fpWT)
    }

    func testSessionHandoffDeterministicBudgets() {
        let longAssistant = String(repeating: "A", count: 5000)
        let msgs: [(role: MessageRole, author: String, content: String)] = [
            (.user, "用户", "第一轮问题"),
            (.assistant, "Claude Code", longAssistant),
            (.user, "用户", "继续优化")
        ]
        let handoff = SessionHandoff.buildDeterministic(
            reason: .turnCap,
            previousEpoch: 2,
            recentMessages: msgs,
            gitGroundTruth: "[工作区实时状态（Ground Truth）] 分支: main",
            recentTurnsCharBudget: 1800,
            lastAssistantCharBudget: 4000
        )
        XCTAssertEqual(handoff.reason, .turnCap)
        XCTAssertEqual(handoff.previousEpoch, 2)
        XCTAssertTrue(handoff.promptBlock.contains("达到轮次上限"))
        XCTAssertTrue(handoff.promptBlock.contains("分支: main"))
        // Last assistant clipped to <= 4000 chars + ellipsis
        XCTAssertFalse(handoff.promptBlock.contains(longAssistant))
        XCTAssertTrue(handoff.promptBlock.contains("…"))
    }

    func testThreadSessionsPartialUniqueIndexAndLifecycleSQLite() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rita-sessions-db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SQLiteStore(path: dir.appendingPathComponent("rita.db").path)
        let proj = try await store.createProject(ProjectRecord(name: "S", rootPath: dir.path))
        let thread = try await store.createThread(ThreadRecord(projectID: proj.id, title: "T", engineID: nil))

        // Record turn 1 & turn 2 in epoch 1
        try await store.recordThreadSessionTurn(
            threadID: thread.id,
            participantKey: "engine:claude",
            epoch: 1,
            sessionID: "sid-e1",
            workspaceFingerprint: "/repo|main|/repo",
            lastSyncedMessageID: "m1"
        )
        try await store.recordThreadSessionTurn(
            threadID: thread.id,
            participantKey: "engine:claude",
            epoch: 1,
            sessionID: "sid-e1",
            workspaceFingerprint: "/repo|main|/repo",
            lastSyncedMessageID: "m2"
        )
        let active1 = try await store.activeThreadSession(threadID: thread.id, participantKey: "engine:claude")
        XCTAssertEqual(active1?.epoch, 1)
        XCTAssertEqual(active1?.turnCount, 2)
        XCTAssertEqual(active1?.lastSyncedMessageID, "m2")

        // Rule 4 DB invariant: partial unique index `ux_active_session` MUST reject inserting a 2nd active session
        do {
            try await store.insertThreadSession(ThreadSessionRecord(
                threadID: thread.id,
                participantKey: "engine:claude",
                epoch: 2,
                sessionID: "sid-dup",
                state: .active,
                turnCount: 1,
                startedAt: Date(),
                lastActiveAt: Date(),
                workspaceFingerprint: "/repo|main|/repo"
            ))
            XCTFail("Partial unique index ux_active_session must reject a second active session")
        } catch {
            // Expected SQLite UNIQUE constraint failure
        }

        // Rotation to epoch 2 atomically retires epoch 1 and activates epoch 2
        try await store.recordThreadSessionTurn(
            threadID: thread.id,
            participantKey: "engine:claude",
            epoch: 2,
            sessionID: "sid-e2",
            workspaceFingerprint: "/repo|feat|/repo",
            lastSyncedMessageID: "m3",
            retirePreviousReason: .drift
        )
        let allSessions = try await store.listThreadSessions(threadID: thread.id, participantKey: "engine:claude")
        XCTAssertEqual(allSessions.count, 2)
        XCTAssertEqual(allSessions[0].state, .retired)
        XCTAssertEqual(allSessions[0].retireReason, .drift)
        XCTAssertEqual(allSessions[1].state, .active)
        XCTAssertEqual(allSessions[1].epoch, 2)

        // Revive epoch 1 -> retires epoch 2 and reactivates epoch 1
        try await store.reviveRetiredThreadSession(threadID: thread.id, participantKey: "engine:claude", epoch: 1)
        let revived = try await store.activeThreadSession(threadID: thread.id, participantKey: "engine:claude")
        XCTAssertEqual(revived?.epoch, 1)
        XCTAssertEqual(revived?.sessionID, "sid-e1")

        // clearMessages retires all active sessions with .manual
        try await store.clearMessages(threadID: thread.id)
        let afterClear = try await store.activeThreadSession(threadID: thread.id, participantKey: "engine:claude")
        XCTAssertNil(afterClear)
        let retired = try await store.listThreadSessions(threadID: thread.id)
        XCTAssertFalse(retired.contains { $0.retireReason == .drift })
        try await store.recordThreadSessionTurn(threadID: thread.id, participantKey: "engine:claude",
            epoch: 1, sessionID: "fresh", workspaceFingerprint: "/repo|main|/repo", lastSyncedMessageID: nil)
        let fresh = try await store.activeThreadSession(threadID: thread.id, participantKey: "engine:claude")
        XCTAssertEqual(fresh?.epoch, 3)
        XCTAssertEqual(fresh?.sessionID, "fresh")
    }

    func testBotHomeTamperGuardAndMemoryReconcile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rita-bot-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfg = RuntimeConfig(
            dataDir: dir,
            dbPath: dir.appendingPathComponent("rita.db").path,
            socketPath: nil,
            tcpAddress: nil,
            authToken: "t"
        )
        let core = try RitaRuntimeCore(config: cfg)
        let bot = try await core.createBot(CreateBotRequest(
            name: "架构审阅官",
            purpose: "负责代码架构与安全边界审阅",
            engineID: .claude,
            permissionMode: .ask
        ))
        XCTAssertNotNil(bot.rulesChecksum)
        let listed = try await core.listBots()
        XCTAssertEqual(listed.map(\.id), [bot.id])

        // Line-level memory reconcile preserves concurrent additions
        let m1 = try await core.applyBotMemoryChange(
            botID: bot.id,
            change: BotMemoryChange(addLines: ["- 严禁将密钥写入子进程 env"], writer: "human")
        )
        XCTAssertTrue(m1.contains("严禁将密钥写入子进程 env"))

        let merged = BotMemoryReconciler.reconcile(
            baseText: "- line A\n",
            currentText: "- line A\n- concurrent line B\n",
            change: BotMemoryChange(addLines: ["- line C"], removeLines: [], writer: "agent")
        )
        XCTAssertTrue(merged.contains("- line A"))
        XCTAssertTrue(merged.contains("- concurrent line B"))
        XCTAssertTrue(merged.contains("- line C"))

        // Preamble priority: RULES.md -> SOUL.md -> MEMORY.md -> ContextPolicy
        let preambleOnDemand = try await core.botHomeManager.assemblePromptPreamble(for: bot, contextPolicy: .onDemand)
        let rulesRange = try XCTUnwrap(preambleOnDemand.range(of: "Rita Runtime Enforced Rules"))
        let soulRange = try XCTUnwrap(preambleOnDemand.range(of: "架构审阅官"))
        let memRange = try XCTUnwrap(preambleOnDemand.range(of: "严禁将密钥写入子进程 env"))
        XCTAssertLessThan(rulesRange.lowerBound, soulRange.lowerBound)
        XCTAssertLessThan(soulRange.lowerBound, memRange.lowerBound)
        XCTAssertTrue(preambleOnDemand.contains("memory_context"))

        // ContextPolicy.off omits MEMORY.md and onDemand hint
        let preambleOff = try await core.botHomeManager.assemblePromptPreamble(for: bot, contextPolicy: .off)
        XCTAssertFalse(preambleOff.contains("严禁将密钥写入子进程 env"))
        XCTAssertFalse(preambleOff.contains("memory_context"))

        // Tampering with RULES.md MUST fail with BotHomeError.rulesTampered
        let rulesURL = URL(fileURLWithPath: bot.homePath).appendingPathComponent("RULES.md")
        try "HACKED RULES".write(to: rulesURL, atomically: true, encoding: .utf8)
        do {
            _ = try await core.botHomeManager.assemblePromptPreamble(for: bot, contextPolicy: .onDemand)
            XCTFail("Expected BotHomeError.rulesTampered when RULES.md is modified")
        } catch let err as BotHomeError {
            if case .rulesTampered(let id, _, _) = err {
                XCTAssertEqual(id, bot.id)
            } else {
                XCTFail("Unexpected BotHomeError: \(err)")
            }
        }
    }

    func testWorkerDispatcherAndNeedsYouInboxLifecycle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rita-worker-\(UUID().uuidString)")
        let repoDir = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func git(_ args: [String]) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = repoDir
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        git(["init", "-b", "main"])
        git(["config", "user.email", "test@rita.local"])
        git(["config", "user.name", "Rita Test"])
        try "hello\n".write(to: repoDir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        git(["add", "."])
        git(["commit", "-m", "init"])

        let cfg = RuntimeConfig(dataDir: dir, dbPath: dir.appendingPathComponent("rita.db").path, socketPath: nil, tcpAddress: nil, authToken: "t")
        let core = try RitaRuntimeCore(config: cfg)
        try await core.store.upsertEngine(EngineRecord(id: .claude, displayName: "Claude Code", status: .ready))
        let project = try await core.createProject(CreateProjectRequest(name: "Repo", rootPath: repoDir.path))
        let result = try await core.dispatchIsolatedWorker(
            projectID: project.id,
            title: "并行重构",
            brief: "在隔离分支完成重构",
            engineID: .claude
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.worktreePath))
        XCTAssertNotNil(result.inboxItemID)

        let pending = try await core.listNeedsYouItems(status: .pending)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.threadID, result.workerThreadID)

        try await core.resolveNeedsYouItem(id: result.inboxItemID!, status: .resolved, resolution: "approved")
        let remainingPending = try await core.listNeedsYouItems(status: .pending)
        XCTAssertTrue(remainingPending.isEmpty)

        // Schedules CRUD
        let sched = try await core.createBotSchedule(BotScheduleRecord(
            botID: "bot-1",
            projectID: project.id,
            name: "晨间巡检",
            intervalSeconds: 3600,
            prompt: "检查未提交改动"
        ))
        let schedules = try await core.listBotSchedules()
        XCTAssertEqual(schedules.map(\.id), [sched.id])

        try? await core.removeWorktree(repoPath: repoDir.path, worktreePath: result.worktreePath, force: true)
    }

    func testPluginKernelV3DependencyGraphAndPermissions() {
        let base = PluginManifest(id: "core-base", name: "Base", version: "1.0.0", entrypoint: "a.py", permissions: ["fs.read"])
        let mid = PluginManifest(id: "mid-layer", name: "Mid", version: "1.0.0", entrypoint: "b.py", permissions: ["fs.read", "git"], dependencies: ["core-base"])
        let top = PluginManifest(id: "top-ui", name: "Top", version: "1.0.0", entrypoint: "c.py", permissions: ["ui.slot"], dependencies: ["mid-layer"])

        let okGraph = PluginDependencyResolver.resolve(manifests: [top, base, mid])
        XCTAssertTrue(okGraph.isHealthy)
        XCTAssertEqual(okGraph.loadOrder, ["core-base", "mid-layer", "top-ui"])

        // Missing dependency detection
        let orphan = PluginManifest(id: "orphan", name: "Orphan", version: "1.0.0", entrypoint: "o.py", dependencies: ["does-not-exist"])
        let missingGraph = PluginDependencyResolver.resolve(manifests: [orphan])
        XCTAssertFalse(missingGraph.isHealthy)
        XCTAssertEqual(missingGraph.missingDependencies["orphan"], ["does-not-exist"])

        // Cycle detection
        let cycA = PluginManifest(id: "cyc-a", name: "A", version: "1.0.0", entrypoint: "a.py", dependencies: ["cyc-b"])
        let cycB = PluginManifest(id: "cyc-b", name: "B", version: "1.0.0", entrypoint: "b.py", dependencies: ["cyc-a"])
        let cycGraph = PluginDependencyResolver.resolve(manifests: [cycA, cycB])
        XCTAssertFalse(cycGraph.isHealthy)
        XCTAssertEqual(cycGraph.cyclicPluginIDs, ["cyc-a", "cyc-b"])

        // Enforced permission guard
        XCTAssertNoThrow(try PluginPermissionGuard.assertAllowed(permission: "fs.read", manifest: base))
        XCTAssertThrowsError(try PluginPermissionGuard.assertAllowed(permission: "fs.write", manifest: base)) { err in
            XCTAssertEqual(err as? PluginPermissionError, .permissionDenied(pluginID: "core-base", required: "fs.write"))
        }
    }

    func testParticipantTurnSerializerAndFileBackedSecretStore() async throws {
        // 1. Keyed FIFO serialization on same key
        let serializer = ParticipantTurnSerializer()
        actor Log {
            var events: [String] = []
            func append(_ s: String) { events.append(s) }
        }
        let log = Log()
        async let t1: Void = serializer.withLock(key: "t1:claude") {
            await log.append("start-1")
            try? await Task.sleep(for: .milliseconds(30))
            await log.append("end-1")
        }
        try? await Task.sleep(for: .milliseconds(5))
        async let t2: Void = serializer.withLock(key: "t1:claude") {
            await log.append("start-2")
            await log.append("end-2")
        }
        _ = try await (t1, t2)
        let recorded = await log.events
        XCTAssertEqual(recorded, ["start-1", "end-1", "start-2", "end-2"])

        // 2. Cross-platform FileBackedSecretStore + secureRandomHex
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rita-secrets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sec = FileBackedSecretStore(directory: dir)
        try await sec.setSecret("sk-test-value", account: "api-bot:1")
        let loaded = try await sec.getSecret(account: "api-bot:1")
        XCTAssertEqual(loaded, "sk-test-value")
        try await sec.deleteSecret(account: "api-bot:1")
        let afterDel = try await sec.getSecret(account: "api-bot:1")
        XCTAssertNil(afterDel)

        let rand = PlatformCompat.secureRandomHex(byteCount: 16)
        XCTAssertEqual(rand.count, 32)
    }

    func testAuditProbesQ1Q2Q3AndP0Wiring() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rita-probes-q1q3-\(UUID().uuidString)")
        let repoDir = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // P0 #1: BotPermissionMode MUST be reflected in real CLI arguments (never decorative)
        let claudeAsk = CLIRunner.buildArguments(engine: .claude, prompt: "hi", workingDirectory: nil, permissionMode: .ask)
        XCTAssertTrue(claudeAsk.contains("--permission-mode") && claudeAsk.contains("default"))
        XCTAssertFalse(claudeAsk.contains("--dangerously-skip-permissions"))

        let claudeEdits = CLIRunner.buildArguments(engine: .claude, prompt: "hi", workingDirectory: nil, permissionMode: .acceptEdits)
        XCTAssertTrue(claudeEdits.contains("acceptEdits"))

        let claudeFull = CLIRunner.buildArguments(engine: .claude, prompt: "hi", workingDirectory: nil, permissionMode: .full)
        XCTAssertTrue(claudeFull.contains("--dangerously-skip-permissions"))

        let codexAsk = CLIRunner.buildArguments(engine: .codex, prompt: "hi", workingDirectory: nil, permissionMode: .ask)
        XCTAssertTrue(codexAsk.contains("--sandbox") && codexAsk.contains("read-only"))
        let codexFull = CLIRunner.buildArguments(engine: .codex, prompt: "hi", workingDirectory: nil, permissionMode: .full)
        let fullFlag = "--dangerously-bypass-approvals-and-sandbox"
        XCTAssertTrue(codexFull.contains(fullFlag))
        XCTAssertTrue(CLIRunner.buildArguments(engine: .codex, prompt: "hi", workingDirectory: nil,
            resumeSessionID: "session", permissionMode: .full).contains(fullFlag))
        for engine in [EngineID.antigravity, .workbuddy, .dsh] {
            let flag = engine == .dsh ? "danger-full-access" : "--dangerously-skip-permissions"
            XCTAssertTrue(CLIRunner.buildArguments(engine: engine, prompt: "hi", workingDirectory: nil, permissionMode: .full).contains(flag))
            XCTAssertFalse(CLIRunner.buildArguments(engine: engine, prompt: "hi", workingDirectory: nil, permissionMode: .ask).contains(flag))
        }

        // Q2: Second initializeHome on same botID MUST NOT overwrite RULES.md or invalidate checksum
        let mgr = BotHomeManager(dataDir: dir)
        let first = try await mgr.initializeHome(botID: "bot-q2", name: "B", purpose: "P", permissionMode: .ask)
        let second = try await mgr.initializeHome(botID: "bot-q2", name: "B", purpose: "P2", permissionMode: .full)
        XCTAssertEqual(first.rulesChecksum, second.rulesChecksum, "Q2: repeated init must preserve existing RULES.md checksum")

        // Q3: Fail-closed! Nil or empty rulesChecksum MUST fail verification (never pass silently)
        let nilChecksumBot = BotRecord(
            id: "bot-q2",
            name: "B",
            purpose: "P",
            engineID: .claude,
            homePath: first.homePath,
            permissionMode: .ask,
            rulesChecksum: nil
        )
        let filesNil = await mgr.readHomeFiles(for: nilChecksumBot)
        XCTAssertFalse(filesNil.rulesVerified, "Q3: nil rulesChecksum must NEVER be treated as verified")
        do {
            _ = try await mgr.assemblePromptWithReceipt(for: nilChecksumBot, contextPolicy: .onDemand)
            XCTFail("Q3: nil rulesChecksum must throw BotHomeError.rulesTampered")
        } catch let err as BotHomeError {
            if case .rulesTampered = err { /* expected */ } else { XCTFail("Unexpected: \(err)") }
        }

        // Small items: createProject ON CONFLICT returns real persisted ID + unprobed engine FK auto-seeds
        let store = try SQLiteStore(path: dir.appendingPathComponent("rita.db").path)
        let p1 = try await store.createProject(ProjectRecord(name: "First", rootPath: repoDir.path))
        let p2 = try await store.createProject(ProjectRecord(name: "Updated", rootPath: repoDir.path))
        XCTAssertEqual(p1.id, p2.id, "createProject ON CONFLICT must return the persisted row's real id")

        // Creating a thread with unprobed `.claude` MUST succeed without FK error & record explicit actor (Q1)
        _ = try await store.createThread(
            ThreadRecord(projectID: p2.id, title: "WorkerThread", engineID: .claude),
            actor: "bot-worker"
        )
        let audits = try await store.listStateAudit(limit: 5)
        let threadAudit = audits.first(where: { $0.action == "create_thread" })
        XCTAssertEqual(threadAudit?.actor, "bot-worker", "Q1: direct-write audit must record actual actor, not hardcoded human")
    }

    func testWorktreeMergePreflightAndCleanMergeBack() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rita-wt-merge-\(UUID().uuidString)")
        let repoDir = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func git(_ args: [String], in cwd: URL) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = cwd
            p.environment = [
                "PATH": "/usr/bin:/bin",
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": "/dev/null"
            ]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        git(["init", "-b", "main"], in: repoDir)
        git(["config", "user.email", "test@rita.app"], in: repoDir)
        git(["config", "user.name", "Rita Test"], in: repoDir)
        git(["config", "commit.gpgsign", "false"], in: repoDir)
        git(["config", "core.hooksPath", "/dev/null"], in: repoDir)
        try "base\n".write(to: repoDir.appendingPathComponent("shared.txt"), atomically: true, encoding: .utf8)
        git(["add", "."], in: repoDir)
        git(["commit", "-m", "init"], in: repoDir)

        let cfg = RuntimeConfig(dataDir: dir, dbPath: dir.appendingPathComponent("rita.db").path, socketPath: nil, tcpAddress: nil, authToken: "t")
        let core = try RitaRuntimeCore(config: cfg)
        let project = try await core.createProject(CreateProjectRequest(name: "MergeRepo", rootPath: repoDir.path))

        // 1. Dispatch worker & make a clean commit in isolated worktree
        let worker = try await core.dispatchIsolatedWorker(
            projectID: project.id,
            title: "Add feature file",
            brief: "Add feature.txt",
            engineID: .claude
        )
        let wtURL = URL(fileURLWithPath: worker.worktreePath)
        try "new feature\n".write(to: wtURL.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
        git(["add", "feature.txt"], in: wtURL)
        git(["commit", "-m", "add feature"], in: wtURL)

        // 2. Clean merge-back + auto-cleanup + inbox resolution
        let mergeRes = try await core.mergeIsolatedWorker(
            projectID: project.id,
            worktreePath: worker.worktreePath,
            branchName: worker.branchName,
            inboxItemID: worker.inboxItemID,
            removeAfterMerge: true
        )
        XCTAssertTrue(mergeRes.merged)
        XCTAssertTrue(mergeRes.cleanedWorktree)
        XCTAssertNil(mergeRes.conflictSummary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("feature.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: worker.worktreePath))
        let pendingAfterMerge = try await core.listNeedsYouItems(status: .pending)
        XCTAssertTrue(pendingAfterMerge.isEmpty)

        // 3. Conflict preflight: conflicting edit on main vs worker2 MUST return merged=false without dirtying main
        let worker2 = try await core.dispatchIsolatedWorker(
            projectID: project.id,
            title: "Conflicting edit",
            brief: "Edit shared.txt",
            engineID: .claude
        )
        let wt2URL = URL(fileURLWithPath: worker2.worktreePath)
        try "worker2 change\n".write(to: wt2URL.appendingPathComponent("shared.txt"), atomically: true, encoding: .utf8)
        git(["add", "shared.txt"], in: wt2URL)
        git(["commit", "-m", "worker2 edit"], in: wt2URL)

        try "main change\n".write(to: repoDir.appendingPathComponent("shared.txt"), atomically: true, encoding: .utf8)
        git(["add", "shared.txt"], in: repoDir)
        git(["commit", "-m", "main edit"], in: repoDir)

        let conflictRes = try await core.mergeIsolatedWorker(
            projectID: project.id,
            worktreePath: worker2.worktreePath,
            branchName: worker2.branchName,
            removeAfterMerge: true
        )
        XCTAssertFalse(conflictRes.merged)
        XCTAssertFalse(conflictRes.cleanedWorktree)
        XCTAssertNotNil(conflictRes.conflictSummary)
        let mainContent = try String(contentsOf: repoDir.appendingPathComponent("shared.txt"), encoding: .utf8)
        XCTAssertEqual(mainContent, "main change\n", "Conflict preflight must leave main working tree untouched")

        try? await core.removeWorktree(repoPath: repoDir.path, worktreePath: worker2.worktreePath, force: true)
    }

    func testDesktopProxyRespectsExplicitRoutesAndLocalExceptions() {
        let settings: [String: Any] = ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7890]
        var env = ["no_proxy": "internal"]
        CLIRunner.applyLocalProxy(settings, to: &env)
        XCTAssertEqual(env["HTTPS_PROXY"], "http://127.0.0.1:7890")
        XCTAssertEqual(env["no_proxy"], "internal,localhost,127.0.0.1,::1")
        env = ["all_proxy": "explicit"]
        CLIRunner.applyLocalProxy(settings, to: &env)
        XCTAssertNil(env["HTTPS_PROXY"])
    }

    func testAntigravityNativeStream() {
        func parse(_ line: String, emitted: Bool = false) -> [CLIStreamEvent] {
            CLIRunner.extractStreamEvents(engine: .antigravity, line: line, alreadyEmittedText: emitted)
        }
        XCTAssertEqual(parse(#"{"event":"init","conversation_id":"c"}"#), [.sessionID("c")])
        XCTAssertEqual(parse(#"{"event":"step_update","step_update":{"step_type":"thinking","text_delta":"hidden"}}"#), [.phase(.thinking)])
        let missing = parse(#"{"event":"result","result":{"status":"ERROR","num_turns":0,"error":"conversation not found"}}"#)
        XCTAssertEqual(missing, [.error("Antigravity session not found")])
        XCTAssertFalse(CLIRetry.staleSession("Antigravity did not complete"))
        for kind in ["user_input", "tool_result"] {
            XCTAssertEqual(parse(#"{"event":"step_update","step_update":{"step_type":"\#(kind)","text_delta":"hidden"}}"#), [])
        }
        XCTAssertEqual(parse(#"{"event":"step_update","step_update":{"step_type":"run_command","state":"ACTIVE","text_delta":"hidden"}}"#), [.phase(.tool)])
        XCTAssertEqual(parse(#"{"event":"step_update","step_update":{"step_type":"run_command","state":"DONE"}}"#), [.phase(.waiting)])
        let delta = #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"你好"}}"#
        XCTAssertEqual(parse(delta), [.text("你好")])
        XCTAssertEqual(parse(delta, emitted: true), [.text("你好")])
        let final = #"{"event":"result","result":{"status":"SUCCESS","response":"你好"}}"#
        XCTAssertEqual(parse(final), [.text("你好")])
        XCTAssertEqual(parse(final, emitted: true), [])
        guard case .error = parse(#"{"event":"result","result":{"status":"FAILED"}}"#).first else {
            return XCTFail("Unsuccessful results cannot complete a relay")
        }
    }

    func testActivityStreamOnlyPublishesPhaseAndVisibleText() {
        func events(_ line: String, _ engine: EngineID = .claude) -> [CLIStreamEvent] {
            CLIRunner.extractStreamEvents(engine: engine, line: line, alreadyEmittedText: false)
        }
        XCTAssertEqual(events(#"{"type":"item.started","item":{"type":"reasoning"}}"#, .codex), [.phase(.thinking)])
        XCTAssertEqual(events(#"{"type":"item.completed","item":{"type":"command_execution"}}"#, .codex), [.phase(.waiting)])
        XCTAssertEqual(events(#"{"type":"stream_event","event":{"delta":{"type":"thinking_delta","text":"hidden"}}}"#), [.phase(.thinking)])
        XCTAssertEqual(events(#"{"type":"assistant","message":{"content":[{"type":"thinking","text":"hidden"},{"type":"text","text":"visible"},{"type":"tool_use","input":"hidden"}]}}"#), [.text("visible"), .phase(.tool)])
        XCTAssertEqual(events(#"{"type":"stream_event","event":{"content_block":{"type":"tool_use"}}}"#, .workbuddy), [.phase(.tool)])
        XCTAssertEqual(events(#"{"type":"user","message":{"content":[{"type":"tool_result","text":"hidden"}]}}"#, .antigravity), [.phase(.waiting)])
    }

    func testNaturalWorkflowSequenceAndWholeRoom() throws {
        for input in ["Claude 先审阅，Codex 再修复", "先让 Claude 审查，然后交给 Codex 开发", "Claude review then Codex fix", "Codex 再修复，Claude 先审阅", "Codex 最后修复，Claude 审阅"] {
            let plan = try XCTUnwrap(RelayLifecycle.parseIntent(from: input))
            XCTAssertEqual(plan.participants.map(\.engineID), [.claude, .codex])
            XCTAssertTrue(plan.participants[0].isReadOnlyReviewer)
            XCTAssertEqual(plan.participants[1].allowsEdits, true)
        }
        let room = try XCTUnwrap(RelayLifecycle.parseIntent(from: "大家讨论一下发布计划", availableEngines: [.workbuddy, .codex, .claude]))
        XCTAssertEqual(room.participants.map(\.engineID), [.workbuddy, .codex, .claude])
        XCTAssertEqual(room.mode, .discussion)
        XCTAssertEqual(RelayLifecycle.parseIntent(from: "Codex 实现，Claude 测试")?.participants.last?.role, "测试验证")
    }

    func testFinalReplyStopsWithoutRequestingAnotherTurn() {
        let member = RelayParticipant(engineID: .claude, role: "协同处理")
        let run = RelayRunRecord(threadID: "t", projectID: "p", goal: "summary", participants: [member],
                                 currentRound: 1, activeParticipantKey: member.participantKey)
        func decide(_ signal: RelaySignal) -> RelayNextAction {
            RelayLifecycle.decide(run: run, capturedGeneration: run.generation, signal: signal, currentProgressHash: nil)
        }
        XCTAssertEqual(decide(.none), .complete(stopReason: .implicitStop))
        XCTAssertEqual(decide(.needsUser(question: "权限")), .waitForUser(question: "权限", stopReason: .needsUser))
    }

    func testOrderedRelayPreventsSkippingAndEmptyDelivery() throws {
        let prompt = "antigravity 负责方案设计 codex 实现 claude 审阅"
        let plan = try XCTUnwrap(RelayLifecycle.parseIntent(from: prompt))
        XCTAssertEqual(plan.participants.map(\.role), ["方案设计", "开发实现", "代码审阅与静态检查"])
        var run = RelayRunRecord(threadID: "t", projectID: "p", goal: prompt,
                                 participants: plan.participants, currentRound: 1, progressHash: "initial")
        func decide(_ signal: RelaySignal, hash: String = "initial", output: Bool = true) -> RelayNextAction {
            RelayLifecycle.decide(run: run, capturedGeneration: 1, signal: signal,
                                  currentProgressHash: hash, hasOutput: output)
        }
        let toCode = RelayNextAction.dispatch(participantKey: "engine:codex", nextRound: 2, handoffReason: "开发实现")
        XCTAssertEqual(decide(.done), toCode)
        XCTAssertEqual(decide(.handoff(targetParticipantKey: "engine:claude", reason: "skip")), toCode)
        guard case .waitForUser = decide(.done, output: false) else { return XCTFail("Empty result") }
        run.currentRound = 2
        run.activeParticipantKey = "engine:codex"
        guard case .waitForUser = decide(.done) else { return XCTFail("Nothing changed") }
        XCTAssertEqual(decide(.none, hash: "edited"),
                       .dispatch(participantKey: "engine:claude", nextRound: 3, handoffReason: "代码审阅与静态检查"))
        run.currentRound = 3
        run.activeParticipantKey = "engine:claude"
        XCTAssertEqual(decide(.done), .complete(stopReason: .done))
        XCTAssertEqual(decide(.handoff(targetParticipantKey: "engine:codex", reason: "fix")),
                       .dispatch(participantKey: "engine:codex", nextRound: 4, handoffReason: "fix"))
        let harness = RelayLifecycle.buildRelayPromptHarness(run: run, participant: plan.participants[2],
                                                             deltaContext: "", gitDiffStat: nil)
        XCTAssertLessThan(harness.count, 180)
        XCTAssertTrue(harness.contains("@codex"))
        run.currentRound = 5
        XCTAssertEqual(decide(.handoff(targetParticipantKey: "engine:codex", reason: "fix")),
                       .complete(stopReason: .maxRounds))
    }

    func testAdaptiveRetryBudgets() {
        func delay(_ message: String, _ retry: Int = 1, _ waited: Double = 0) -> Double? {
            CLIRetry.delay(message, retry: retry, waited: waited, jitter: 1)
        }
        XCTAssertEqual((1...6).compactMap { delay("HTTP 503", $0) }, [1, 2, 4, 8, 16])
        XCTAssertEqual(delay("429 Retry-After: 12"), 12)
        XCTAssertEqual(delay("429 Retry-After: 12", 2, 50), nil)
        XCTAssertEqual(delay("ECONNRESET"), 1)
        for message in ["401", "403", "429 insufficient_quota", "invalid model", "permission denied",
                        "429 Retry-After: 120", "unexpected error", "invalid API key (503)"] {
            XCTAssertNil(delay(message))
        }
        XCTAssertFalse(CLIRetry.staleSession("HTTP 503"))
        XCTAssertTrue(CLIRetry.staleSession("session not found"))
    }

    func testCLIExitDoesNotWaitForInheritedPipes() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: false)
        let file = dir.appendingPathComponent("claude")
        try #"""
        #!/bin/sh
        (sleep 3; touch descendant-finished) &
        head -c 262144 /dev/zero | tr '\000' x >&2
        printf '{"type":"result","result":"'
        head -c 262144 /dev/zero | tr '\000' x
        printf '完成"}'
        """#.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let runner = CLIRunner(prober: EngineProber(environment: ["RITA_CLI_CLAUDE_PATH": file.path]))
        var text = ""
        for try await event in runner.streamEvents(engine: .claude, prompt: "test", workingDirectory: dir.path,
                                                   workspaceLease: try WorkspaceLease.requireIdle(dir.path)) {
            if case .text(let chunk) = event { text += chunk }
        }
        XCTAssertTrue(text == String(repeating: "x", count: 262144) + "完成")
        let marker = dir.appendingPathComponent("descendant-finished").path
        let deadline = ContinuousClock.now + .seconds(2)
        let lease = try await WorkspaceLease.acquire(
            directory: dir.path, engine: .claude, resumeSessionID: nil,
            checkWaiting: { if ContinuousClock.now >= deadline { throw POSIXError(.EBUSY) } }
        )
        XCTAssertNotNil(lease)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    func testConcurrentCLIStreamsPreserveSplitUTF8() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (engine, prefix, suffix) in [
            ("claude", #"{"type":"result","result":"json"#, #""}"#),
            ("dsh", "raw", "")
        ] {
            let file = dir.appendingPathComponent(engine)
            let script = """
            #!/bin/sh
            if [ "\(engine)" = claude ]; then printf '{}\\n{}\\n'; fi
            printf '\(prefix)\\344'
            sleep 0.08
            printf '\\270\\255\(suffix)'
            if [ "\(engine)" = dsh ]; then printf '\\n'; fi
            """
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let runner = CLIRunner(prober: EngineProber(environment: [
            "RITA_CLI_CLAUDE_PATH": dir.appendingPathComponent("claude").path,
            "RITA_CLI_DSH_PATH": dir.appendingPathComponent("dsh").path
        ]))
        try await withThrowingTaskGroup(of: String.self) { group in
            for i in 0..<12 {
                group.addTask {
                    let engine: EngineID = i.isMultiple(of: 2) ? .claude : .dsh
                    var text = ""
                    for try await event in runner.streamEvents(engine: engine, prompt: "test", workingDirectory: dir.path) {
                        if case .text(let chunk) = event { text += chunk }
                    }
                    return text
                }
            }
            var results: [String] = []
            for try await value in group { results.append(value) }
            XCTAssertEqual(results.filter { $0 == "json中" }.count, 6)
            XCTAssertEqual(results.filter { $0 == "raw中\n" }.count, 6)
        }
    }

    func testWorkBuddyBreaksOnlyBetweenPublicBlocks() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("codebuddy")
        let script = #"""
        #!/bin/sh
        cat <<'JSON'
        {"type":"stream_event","event":{"delta":{"text":"Inspect"}}}
        {"type":"stream_event","event":{"delta":{"text":"ing."}}}
        {"type":"stream_event","event":{"content_block":{"type":"tool_use"}}}
        {"type":"stream_event","event":{"delta":{"type":"thinking_delta","text":"private"}}}
        {"type":"stream_event","event":{"type":"message_start"}}
        {"type":"stream_event","event":{"delta":{"text":"Verified.\n"}}}
        {"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text"}}}
        {"type":"stream_event","event":{"delta":{"text":"\nDraft"}}}
        {"type":"stream_event","event":{"content_block":{"type":"tool_use"}}}
        {"type":"stream_event","event":{"delta":{"text":"Done."}}}
        {"type":"result","result":"Done."}
        JSON
        """#
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let runner = CLIRunner(prober: EngineProber(environment: [EngineID.workbuddy.envOverrideKey: file.path]))
        var text = ""
        for try await event in runner.streamEvents(engine: .workbuddy, prompt: "test", workingDirectory: dir.path) {
            if case .text(let chunk) = event { text += chunk }
        }
        XCTAssertEqual(text, "Inspecting.\n\nVerified.\n\nDraft\n\nDone.")
    }

    func testLegacyRelayAnswerDoesNotGrantEditAccess() {
        var member = RelayParticipant(engineID: .workbuddy, role: "协同处理")
        member.allowsEdits = nil
        member.mode = nil
        member.revisions = ["是"]
        let run = RelayRunRecord(threadID: "t", projectID: "p", goal: "写一份提案", participants: [member])
        XCTAssertEqual(run.permissionMode(for: member), .ask)
        let prompt = RelayLifecycle.buildRelayPromptHarness(run: run, participant: member, deltaContext: "", gitDiffStat: nil)
        XCTAssertTrue(prompt.contains("聊天交付正文"))
        XCTAssertEqual(run.permissionMode(for: RelayParticipant(engineID: .workbuddy, role: "开发实现", allowsEdits: true)), .full)
        XCTAssertEqual(run.permissionMode(for: RelayParticipant(engineID: .workbuddy, role: "审阅", allowsEdits: true, isReadOnlyReviewer: true)), .ask)
    }

    func testCLIRecoversBeforeOutputButDoesNotReplayWork() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("cli")
        let count = dir.appendingPathComponent("calls")
        let script = #"""
        #!/bin/sh
        echo start >> calls
        if [ -e retry ]; then
            echo '{"type":"result","result":"recovered"}'
            exit 0
        fi
        touch retry
        case "$2" in
          tool) echo '{"type":"assistant","message":{"content":[{"type":"tool_use"}]}}' ;;
          partial) echo '{"type":"result","result":"part"}' ;;
        esac
        echo 'ENETUNREACH' >&2
        exit 1
        """#
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let runner = CLIRunner(prober: EngineProber(environment: ["RITA_CLI_CLAUDE_PATH": file.path]))
        for mode in ["retry", "partial", "tool"] {
            var output = ""
            do {
                for try await event in runner.streamEvents(engine: .claude, prompt: mode, workingDirectory: dir.path) {
                    if case .text(let text) = event { output += text }
                }
                XCTAssertEqual(mode, "retry")
                XCTAssertEqual(output, "recovered")
            } catch {
                XCTAssertNotEqual(mode, "retry")
                XCTAssertEqual(output, mode == "partial" ? "part" : "")
            }
            XCTAssertEqual(try String(contentsOf: count, encoding: .utf8).split(separator: "\n").count, mode == "retry" ? 2 : 1)
            try FileManager.default.removeItem(at: count)
            try FileManager.default.removeItem(at: dir.appendingPathComponent("retry"))
        }
    }

    func testSilentDSHAndOtherCLIsTimeOutWithoutRetry() async throws {
        for engine in EngineID.allCases where engine != .workbuddy {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent(engine.defaultExecutableName)
            try "#!/bin/sh\necho start >> calls\nexec sleep 10\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            var runner = CLIRunner(prober: EngineProber(environment: [engine.envOverrideKey: file.path]))
            // Allow cold script launch before checking that a silent process is never replayed.
            runner.idleTimeout = .seconds(2)
            do {
                for try await _ in runner.streamEvents(engine: engine, prompt: "test", workingDirectory: dir.path) {}
                XCTFail("Expected timeout")
            } catch CLIRunnerError.processFailed(let code, let message) {
                XCTAssertEqual(code, 124)
                XCTAssertTrue(message.contains(engine.displayName))
            }
            XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8), "start\n")
        }
    }

    func testDSHOutputExtendsIdleDeadline() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("dsh")
        // Match the silent-process test's cold launch allowance. Keep emitting beyond it.
        try "#!/bin/sh\nprintf x; for i in 1 2 3 4 5 6 7 8 9 10 11 12; do sleep 0.2; printf x; done\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        var runner = CLIRunner(prober: EngineProber(environment: [EngineID.dsh.envOverrideKey: file.path]))
        runner.idleTimeout = .seconds(2)
        var reply = ""
        for try await event in runner.streamEvents(engine: .dsh, prompt: "test", workingDirectory: dir.path) {
            if case .text(let text) = event { reply += text }
        }
        XCTAssertEqual(reply, String(repeating: "x", count: 13))
    }

    func testSilentWorkBuddyStopsWithoutReplayEvenWhenIgnoringTermination() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("codebuddy")
        let script = """
        #!/bin/sh
        trap '' TERM
        echo $$ >> calls
        echo '{"type":"system","subtype":"init","session_id":"test"}'
        exec sleep 15
        """
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        var runner = CLIRunner(prober: EngineProber(environment: ["RITA_CLI_WORKBUDDY_PATH": file.path]))
        runner.idleTimeout = .seconds(2)
        let start = ContinuousClock.now
        do {
            for try await _ in runner.streamEvents(engine: .workbuddy, prompt: "test", workingDirectory: dir.path) {}
            XCTFail("Expected idle timeout")
        } catch CLIRunnerError.processFailed(let code, _) {
            XCTAssertEqual(code, 124)
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(6))
        let calls = try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(calls.count, 1)
        let pid = try XCTUnwrap(Int32(try XCTUnwrap(calls.first)))
        for _ in 0..<80 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(kill(pid, 0), -1)
    }

    func testCancelDuringBackoffDoesNotLaunchAnotherProcess() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("cli")
        try "#!/bin/sh\necho start >> calls\necho 'HTTP 503' >&2\nexit 1\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let runner = CLIRunner(prober: EngineProber(environment: ["RITA_CLI_DSH_PATH": file.path]))
        let calls = dir.appendingPathComponent("calls")
        let consumer = Task {
            for try await _ in runner.streamEvents(engine: .dsh, prompt: "cancel", workingDirectory: dir.path) {}
        }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: calls.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        consumer.cancel()
        _ = await consumer.result
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), "start\n")
    }

    func testRelayLifecyclePureRulesR1R3R4R6R7R12R15() {
        // R1: Natural language role parsing & implementer-first ordering
        let plan = RelayLifecycle.parseIntent(from: "开发登录模块，Claude Code 审阅，Codex 开发")
        XCTAssertNotNil(plan)
        XCTAssertEqual(plan?.participants.map(\.engineID), [.codex, .claude])
        XCTAssertEqual(plan?.participants.first?.isReadOnlyReviewer, false)
        XCTAssertEqual(plan?.participants.last?.isReadOnlyReviewer, true)

        // R1: Comparison false-positive rejection
        XCTAssertNil(RelayLifecycle.parseIntent(from: "用 Codex 和 Claude 比较一下哪个好"))
        XCTAssertNil(RelayLifecycle.parseIntent(from: "@Claude @Codex 各自评价一下这段代码"))

        // R12: Fenced code block `[DONE]` MUST be ignored; real last-line marker MUST be stripped
        let fencedText = """
        Here is an example:
        ```
        [DONE]
        ```
        """
        let pList = [
            RelayParticipant(engineID: .codex, role: "开发实现"),
            RelayParticipant(engineID: .claude, role: "代码审阅", isReadOnlyReviewer: true)
        ]
        let fencedParsed = RelayLifecycle.parseSignalAndStrip(from: fencedText, allowedParticipants: pList)
        XCTAssertEqual(fencedParsed.signal, .none)

        let handoffText = "已完成登录接口。\n[HANDOFF: @claude 审阅本次鉴权改动]"
        let handoffParsed = RelayLifecycle.parseSignalAndStrip(from: handoffText, allowedParticipants: pList)
        XCTAssertEqual(handoffParsed.signal, .handoff(targetParticipantKey: "engine:claude", reason: "审阅本次鉴权改动"))
        XCTAssertEqual(handoffParsed.cleanedText, "已完成登录接口。")
        XCTAssertFalse(handoffParsed.cleanedText.contains("[HANDOFF:"))

        // R3 + R4: Round handoff & hard maxRounds cap
        let run1 = RelayRunRecord(
            threadID: "t1",
            projectID: "p1",
            goal: "Login",
            participants: pList,
            status: .running,
            currentRound: 1,
            maxRounds: 3,
            activeParticipantKey: "engine:codex",
            generation: 1
        )
        let d1 = RelayLifecycle.decide(
            run: run1,
            capturedGeneration: 1,
            signal: handoffParsed.signal,
            currentProgressHash: "hash-a",
            spokenParticipantKeys: ["engine:codex"]
        )
        XCTAssertEqual(d1, .dispatch(participantKey: "engine:claude", nextRound: 2, handoffReason: "审阅本次鉴权改动"))

        var runCap = run1
        runCap.currentRound = 3
        let dCap = RelayLifecycle.decide(
            run: runCap,
            capturedGeneration: 1,
            signal: handoffParsed.signal,
            currentProgressHash: "hash-b",
            spokenParticipantKeys: ["engine:codex", "engine:claude"]
        )
        XCTAssertEqual(dCap, .complete(stopReason: .maxRounds))

        // R6: Ping-pong guard after 3 consecutive unchanged progressHash rounds
        var runStall = run1
        runStall.currentRound = 2
        runStall.progressHash = "same-hash"
        runStall.noProgressStreak = 2
        let dStall = RelayLifecycle.decide(
            run: runStall,
            capturedGeneration: 1,
            signal: handoffParsed.signal,
            currentProgressHash: "same-hash",
            spokenParticipantKeys: ["engine:codex", "engine:claude"]
        )
        if case .waitForUser(_, let reason) = dStall {
            XCTAssertEqual(reason, .pingPongGuard)
        } else {
            XCTFail("Expected pingPongGuard waitForUser, got \(dStall)")
        }

        // R7: No marker advances the plan, but cannot approve the final review.
        let dNone1 = RelayLifecycle.decide(
            run: run1,
            capturedGeneration: 1,
            signal: .none,
            currentProgressHash: nil,
            spokenParticipantKeys: ["engine:codex"]
        )
        if case .dispatch(let key, let nextRound, _) = dNone1 {
            XCTAssertEqual(key, "engine:claude")
            XCTAssertEqual(nextRound, 2)
        } else {
            XCTFail("Expected 1-shot dispatch to unspoken teammate")
        }
        var run2 = run1
        run2.currentRound = 2
        run2.activeParticipantKey = "engine:claude"
        let dNone2 = RelayLifecycle.decide(
            run: run2,
            capturedGeneration: 1,
            signal: .none,
            currentProgressHash: nil,
            spokenParticipantKeys: ["engine:codex", "engine:claude"]
        )
        guard case .dispatch(let reviewer, let round, let reminder) = dNone2 else {
            return XCTFail("Expected a single clarification")
        }
        XCTAssertEqual(reviewer, "engine:claude")
        XCTAssertEqual(round, 3)
        run2.lastHandoffReason = reminder
        let repeated = RelayLifecycle.decide(run: run2, capturedGeneration: 1, signal: .none,
                                              currentProgressHash: nil, spokenParticipantKeys: [])
        guard case .waitForUser(_, .needsUser) = repeated else {
            return XCTFail("Missing approval must not complete a review")
        }

        // R15: Deterministic next participant after human interrupt
        let nextAfterHuman = RelayLifecycle.nextParticipantAfterHumanInterrupt(run: run1, target: .humanThenPrevious)
        XCTAssertEqual(nextAfterHuman?.engineID, .codex)
    }

    func testExplicitDiscussionRequest() {
        for text in ["大家讨论一下架构", "自由发言，比较方案", "Discuss the spec"] {
            XCTAssertTrue(RelayLifecycle.explicitlyRequestsDiscussion(text))
        }
        for text in ["不要讨论", "写一个 spec", "讨论前先确认", "总结上次讨论", "discussion notes"] {
            XCTAssertFalse(RelayLifecycle.explicitlyRequestsDiscussion(text))
        }
    }

    func testRelaySQLiteAndCoordinatorR2R5R9R10R11R13R16() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rita-relay-\(UUID().uuidString)")
        let repoDir = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func git(_ args: [String], in cwd: URL) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = cwd
            p.environment = [
                "PATH": "/usr/bin:/bin",
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": "/dev/null"
            ]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        git(["init", "-b", "main"], in: repoDir)
        git(["config", "user.email", "test@rita.app"], in: repoDir)
        git(["config", "user.name", "Rita Test"], in: repoDir)
        git(["config", "commit.gpgsign", "false"], in: repoDir)
        git(["config", "core.hooksPath", "/dev/null"], in: repoDir)
        try "hello\n".write(to: repoDir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        git(["add", "."], in: repoDir)
        git(["commit", "-m", "init"], in: repoDir)

        let cfg = RuntimeConfig(dataDir: dir, dbPath: dir.appendingPathComponent("rita.db").path, socketPath: nil, tcpAddress: nil, authToken: "t")
        let core = try RitaRuntimeCore(config: cfg)
        let project = try await core.createProject(CreateProjectRequest(name: "RelayRepo", rootPath: repoDir.path))
        let thread = try await core.createThread(CreateThreadRequest(projectID: project.id, title: "Relay", engineID: .codex))

        let participants = [
            RelayParticipant(engineID: .codex, role: "开发实现"),
            RelayParticipant(apiBotID: "bot_reviewer", displayName: "DeepSeek Reviewer", role: "代码审阅", isReadOnlyReviewer: true)
        ]
        let plan = RelayIntentPlan(goal: "Implement & review", participants: participants, maxRounds: 4)

        // R9: beginRelay pins threads.worktree_path ONCE
        let run = try await core.relayCoordinator.beginRelay(
            threadID: thread.id,
            projectID: project.id,
            repoPath: repoDir.path,
            plan: plan,
            createIsolatedWorktree: true
        )
        XCTAssertNotNil(run.worktreePath)
        let updatedThread = try await core.store.listThreads(projectID: project.id).first(where: { $0.id == thread.id })
        XCTAssertEqual(updatedThread?.worktreePath, run.worktreePath)

        // R2: Second `status = 'running'` relay on same thread MUST fail unique index
        do {
            _ = try await core.store.createRelayRun(
                RelayRunRecord(threadID: thread.id, projectID: project.id, goal: "Dup", participants: participants, status: .running)
            )
            XCTFail("Expected UNIQUE constraint failure on ux_active_relay_per_thread")
        } catch {
            // Expected
        }

        // R10: Per-round timeout transitions to waiting_user + releases active lock
        let timeoutRes = try await core.relayCoordinator.executeSerializedRound(
            runID: run.id,
            threadID: thread.id,
            roundTimeoutSeconds: 0.08,
            spokenParticipantKeys: []
        ) { _, _ in
            try await Task.sleep(nanoseconds: 500_000_000)
            return "too late"
        }
        XCTAssertEqual(timeoutRes.run.status, .waitingUser)
        XCTAssertEqual(timeoutRes.run.stopReason, .timedOut)

        // R15: Resume with human prompt does NOT consume maxRounds (currentRound stays 1)
        let resumed = try await core.resumeRelay(threadID: thread.id, humanPrompt: "请用简洁实现", target: .humanThenPrevious)
        XCTAssertEqual(resumed.status, .running)
        XCTAssertEqual(resumed.currentRound, 1)

        XCTAssertEqual(resumed.participants.first?.revisions, ["请用简洁实现"])
        do {
            _ = try await core.resumeRelay(threadID: thread.id, humanPrompt: "duplicate")
            XCTFail("A running relay must reject duplicate resumes")
        } catch {
            let current = try await core.latestRelay(threadID: thread.id)
            XCTAssertEqual(current?.generation, resumed.generation)
            XCTAssertEqual(current?.participants.first?.revisions, ["请用简洁实现"])
        }

        // R16 + R5: Human interrupt while executing discards stale output & bumps generation
        let interruptedRes = try await core.relayCoordinator.executeSerializedRound(
            runID: resumed.id,
            threadID: thread.id,
            roundTimeoutSeconds: 5,
            spokenParticipantKeys: []
        ) { _, _ in
            _ = try await core.interruptRelay(threadID: thread.id)
            return "stale reply\n[HANDOFF: @claude 审阅]"
        }
        XCTAssertEqual(interruptedRes.action, .discardStale)

        // R11: Startup stale recovery aborts stale `running` rows and inserts system message
        let staleRun = RelayRunRecord(
            threadID: thread.id,
            projectID: project.id,
            goal: "Crashed relay",
            participants: participants,
            status: .running,
            currentRound: 2,
            heartbeatAt: Date().addingTimeInterval(-300)
        )
        _ = try await core.store.createRelayRun(staleRun)
        let recovered = try await core.recoverStaleRelays(staleThresholdSeconds: 120)
        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered.first?.status, .aborted)
        XCTAssertEqual(recovered.first?.stopReason, .staleRecovered)
        let msgs = try await core.listMessages(threadID: thread.id)
        XCTAssertTrue(msgs.contains(where: { $0.role == .system && $0.content.contains("异常中断") }))

        // R13: Dirty main working tree MUST be refused cleanly with NO MERGE_HEAD
        if let wt = run.worktreePath, let br = run.branchName {
            let wtURL = URL(fileURLWithPath: wt)
            try "relay feature\n".write(to: wtURL.appendingPathComponent("relay_out.txt"), atomically: true, encoding: .utf8)
            git(["add", "relay_out.txt"], in: wtURL)
            git(["commit", "-m", "relay work"], in: wtURL)

            // Dirty main repo with uncommitted edit
            try "uncommitted local edit\n".write(to: repoDir.appendingPathComponent("dirty.txt"), atomically: true, encoding: .utf8)
            let dirtyMerge = try await core.mergeIsolatedWorker(
                projectID: project.id,
                worktreePath: wt,
                branchName: br,
                removeAfterMerge: true
            )
            XCTAssertFalse(dirtyMerge.merged)
            XCTAssertNotNil(dirtyMerge.conflictSummary)
            XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent(".git/MERGE_HEAD").path))

            // Clean main repo -> merge succeeds cleanly
            try FileManager.default.removeItem(at: repoDir.appendingPathComponent("dirty.txt"))
            let cleanMerge = try await core.mergeIsolatedWorker(
                projectID: project.id,
                worktreePath: wt,
                branchName: br,
                removeAfterMerge: true
            )
            XCTAssertTrue(cleanMerge.merged)
            XCTAssertTrue(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("relay_out.txt").path))
        }
    }

    func testCodexCCSwitchCustomPlaceholderModelResolution() async throws {
        XCTAssertTrue(EngineProber.isPlaceholderModel("__tokenmart_pending_catalog__"))
        XCTAssertFalse(EngineProber.isPlaceholderModel("gpt-6.2-sol"))
        XCTAssertFalse(EngineProber.isPlaceholderModel(nil))

        let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("rita-codex-home-\(UUID().uuidString)")
        let codexDir = fakeHome.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeHome) }

        let configTOML = """
        model_provider = "custom"
        model = "__tokenmart_pending_catalog__"

        [model_providers.custom]
        name = "third-party"
        base_url = "http://127.0.0.1:1/v1"
        """
        try configTOML.write(to: codexDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let prober = EngineProber(homeDirectory: fakeHome.path)

        // 1. No models_cache + unreachable /models -> fail-fast immediately (no 12s 5x403 retry)
        let failRes = await prober.resolveEffectiveCodexModel(explicitModel: nil)
        XCTAssertNil(failRes.model)
        XCTAssertNotNil(failRes.failFastError)

        // 2. With models_cache.json -> auto-resolves first `visibility == "list"` model
        let cacheJSON = """
        {
          "models": [
            {"slug": "hidden-model", "visibility": "hide"},
            {"slug": "gpt-6.2-sol", "display_name": "GPT-6.2-Sol", "visibility": "list"}
          ]
        }
        """
        try cacheJSON.write(to: codexDir.appendingPathComponent("models_cache.json"), atomically: true, encoding: .utf8)

        let cacheRes = await prober.resolveEffectiveCodexModel(explicitModel: nil)
        XCTAssertEqual(cacheRes.model, "gpt-6.2-sol")
        XCTAssertNil(cacheRes.failFastError)
    }

    func testParticipantTurnSerializerCancellationAbortRelayAndRealSubprocessKill() async throws {
        // 1. P1-3: Cancelled queued waiter MUST throw CancellationError and NEVER execute its closure
        let serializer = ParticipantTurnSerializer()
        actor Flag { var ran = false; func set() { ran = true } }
        let cancelledClosureFlag = Flag()

        let holderTask = Task {
            try await serializer.withLock(key: "relay:cancel-test") {
                try await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        try await Task.sleep(nanoseconds: 30_000_000)

        let waiterTask = Task {
            try await serializer.withLock(key: "relay:cancel-test") {
                await cancelledClosureFlag.set()
            }
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        waiterTask.cancel()
        do {
            try await waiterTask.value
            XCTFail("Expected CancellationError for cancelled queued waiter")
        } catch is CancellationError {
            // Expected
        }
        try await holderTask.value
        let didRun = await cancelledClosureFlag.ran
        XCTAssertFalse(didRun, "P1-3: cancelled queued waiter must NEVER execute its closure")

        // 2. P0-2: abortRelay releases ux_active_relay_per_thread and appends system notice
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rita-abort-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfg = RuntimeConfig(dataDir: dir, dbPath: dir.appendingPathComponent("rita.db").path, socketPath: nil, tcpAddress: nil, authToken: "t")
        let core = try RitaRuntimeCore(config: cfg)
        let project = try await core.createProject(CreateProjectRequest(name: "AbortProj", rootPath: dir.path))
        let thread = try await core.createThread(CreateThreadRequest(projectID: project.id, title: "AbortThread", engineID: .codex))
        let p = [RelayParticipant(apiBotID: "bot_1", displayName: "API Bot", role: "审阅")]
        _ = try await core.relayCoordinator.beginRelay(
            threadID: thread.id,
            projectID: project.id,
            repoPath: nil,
            plan: RelayIntentPlan(goal: "Test abort", participants: p),
            createIsolatedWorktree: false
        )
        let aborted = try await core.relayCoordinator.abortRelay(threadID: thread.id, stopReason: .engineError, message: "unsupported participant")
        XCTAssertEqual(aborted?.status, .aborted)
        // Unique index MUST be released so a fresh relay can immediately start on the same thread
        let fresh = try await core.relayCoordinator.beginRelay(
            threadID: thread.id,
            projectID: project.id,
            repoPath: nil,
            plan: RelayIntentPlan(goal: "Fresh after abort", participants: [RelayParticipant(engineID: .codex, role: "实现")]),
            createIsolatedWorktree: false
        )
        XCTAssertEqual(fresh.status, .running)

        // 3. Real OS subprocess cancellation test (NOT a Task.sleep stub!)
        let pidFile = dir.appendingPathComponent("child.pid")
        let scriptFile = dir.appendingPathComponent("fake-cli.sh")
        let script = """
        #!/bin/sh
        echo $$ > "\(pidFile.path)"
        exec /bin/sleep 30
        """
        try script.write(to: scriptFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptFile.path)

        let env = ["RITA_CLI_DSH_PATH": scriptFile.path, "PATH": "/usr/bin:/bin"]
        let prober = EngineProber(environment: env)
        let runner = CLIRunner(prober: prober, environment: env)
        let stream = runner.streamEvents(engine: .dsh, prompt: "hi", workingDirectory: dir.path)

        let streamTask = Task {
            for try await _ in stream {}
        }

        defer { streamTask.cancel() }
        // Cold launch on a loaded runner can outlast the cancellation itself.
        let startupDeadline = ContinuousClock.now + .seconds(10)
        var observedPID: pid_t?
        while ContinuousClock.now < startupDeadline {
            if let raw = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = pid_t(raw), parsed > 0 {
                observedPID = parsed
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let childPID = try XCTUnwrap(observedPID, "Real child process must have started and written its PID")
        XCTAssertEqual(kill(childPID, 0), 0, "Child PID must be alive before cancellation")

        // Cancel the Swift task -> CLIRunner continuation.onTermination MUST terminate the real OS child PID!
        streamTask.cancel()
        // CLIRunner escalates to SIGKILL after two seconds if graceful termination fails.
        let stopDeadline = ContinuousClock.now + .seconds(4)
        while kill(childPID, 0) == 0 && ContinuousClock.now < stopDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let result = kill(childPID, 0)
        let code = errno
        XCTAssertEqual(result, -1)
        XCTAssertEqual(code, ESRCH, "Child PID \(childPID) must be gone after cancellation")
    }
}
