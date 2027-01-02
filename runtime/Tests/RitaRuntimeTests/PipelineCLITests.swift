import XCTest
import Foundation
@testable import RitaProtocol
@testable import RitaRuntime

private final class LockedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PipelineEvent] = []

    func append(_ event: PipelineEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    var all: [PipelineEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class PipelineCLITests: XCTestCase {
    func testExistingResultsDoNotImplyHandoff() {
        let request = "@Claude Code @DeepSeek Harness @Codex @Antigravity @WorkBuddy 新版已实测开关、复用面板、清理标签，已补测同名面板和重启用。根据这些结果，各给出一条后续优先事项，限30字。只读，不调用工具。"
        XCTAssertNil(RelayLifecycle.parseIntent(from: request))
        XCTAssertNil(RelayLifecycle.parseIntent(from: "@Codex @Claude 根据上述测试结果，各给一条建议"))
        XCTAssertTrue(RelayLifecycle.requiresSequence("Claude 根据 Codex 结果复核"))
        XCTAssertTrue(RelayLifecycle.requiresSequence("根据这些结果先修改再验收"))
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rita-pipeline-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeCore(dir: URL, environment: [String: String]) throws -> RitaRuntimeCore {
        let config = RuntimeConfig(
            dataDir: dir,
            dbPath: dir.appendingPathComponent("rita.db").path,
            socketPath: nil,
            tcpAddress: nil,
            authToken: "test-token"
        )
        return try RitaRuntimeCore(
            config: config,
            secretStore: InMemorySecretStore(),
            prober: EngineProber(environment: environment, homeDirectory: dir.path)
        )
    }

    private func writeExecutable(at url: URL, script: String) throws {
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func testPipelineOptionsRejectsUnknownFlagsWithExitCode64() {
        XCTAssertThrowsError(try PipelineCLIOptions.parse(arguments: ["--config", "p.json", "--unlimted"])) { error in
            guard let pipeErr = error as? PipelineError else {
                return XCTFail("Expected PipelineError, got \(error)")
            }
            XCTAssertEqual(pipeErr.exitCode, 64)
            XCTAssertTrue(pipeErr.localizedDescription.contains("--unlimted"))
        }

        XCTAssertThrowsError(try PipelineCLIOptions.parse(arguments: ["--json"])) { error in
            guard let pipeErr = error as? PipelineError else {
                return XCTFail("Expected PipelineError, got \(error)")
            }
            XCTAssertEqual(pipeErr.exitCode, 64)
        }

        let parsed = try? PipelineCLIOptions.parse(arguments: [
            "validate", "--config", "pipe.json", "--unlimited", "--json", "--website", "https://example.com"
        ])
        XCTAssertEqual(parsed, PipelineCLIOptions(
            configPath: "pipe.json",
            unlimited: true,
            json: true,
            validateOnly: true,
            websiteOverride: "https://example.com"
        ))
    }

    func testPipelineValidationRejectsInvalidConfigsAndWarnsOnReadOnlyImplementRole() throws {
        XCTAssertThrowsError(try PipelineRunner.validate(PipelineConfig(steps: []))) { err in
            XCTAssertEqual((err as? PipelineError)?.exitCode, 64)
        }

        let tooMany = (0..<33).map { PipelineStep(id: "s\($0)", engine: .claude, prompt: "ok") }
        XCTAssertThrowsError(try PipelineRunner.validate(PipelineConfig(steps: tooMany)))

        let badSite = PipelineConfig(
            website: "file:///etc/passwd",
            steps: [PipelineStep(id: "s1", engine: .claude, prompt: "check")]
        )
        XCTAssertThrowsError(try PipelineRunner.validate(badSite))

        XCTAssertThrowsError(try PipelineRunner.validate(PipelineConfig(website: "https://", steps: badSite.steps)))
        let emptyPrompt = PipelineConfig(steps: [PipelineStep(id: "s1", engine: .claude, prompt: "   ")])
        XCTAssertThrowsError(try PipelineRunner.validate(emptyPrompt))

        let badTimeout = PipelineConfig(
            steps: [PipelineStep(id: "s1", engine: .claude, prompt: "hi", timeoutSeconds: 4)]
        )
        XCTAssertThrowsError(try PipelineRunner.validate(badTimeout))

        // Role = implement without explicit edit permission defaults to read and produces a warning.
        let warnConfig = PipelineConfig(steps: [
            PipelineStep(id: "design", engine: .claude, role: "design", prompt: "plan"),
            PipelineStep(id: "impl", engine: .claude, role: "implement", prompt: "code")
        ])
        XCTAssertEqual(warnConfig.steps[0].effectivePermission, .read)
        XCTAssertEqual(warnConfig.steps[1].effectivePermission, .read)
        let warnResult = try PipelineRunner.validate(warnConfig)
        XCTAssertEqual(warnResult.warnings.count, 1)
        XCTAssertTrue(warnResult.warnings[0].contains("impl"))

        // Explicit permission = edit clears the warning.
        let cleanConfig = PipelineConfig(steps: [
            PipelineStep(id: "impl", engine: .claude, role: "implement", permission: .edit, prompt: "code")
        ])
        XCTAssertTrue(try PipelineRunner.validate(cleanConfig).warnings.isEmpty)
    }

    func testVerifierRejectsInvalidArtifactsAndSurvivesOverrides() throws {
        for path in ["", "/tmp/result", ".git/config", "a/../result", "a//b", "a\nb", "out/result.json"] {
            let check = PipelineVerification(plugin: "artifact-check", tool: "json_object", artifact: path)
            let config = PipelineConfig(workingDirectory: "/tmp", verify: check,
                                        steps: [PipelineStep(engine: .dsh, prompt: "create")])
            if path == "out/result.json" {
                XCTAssertNoThrow(try PipelineRunner.validate(config))
                XCTAssertEqual(config.overriding(isolation: .inPlace).verify, check)
            } else {
                XCTAssertThrowsError(try PipelineRunner.validate(config))
            }
        }
    }

    func testPipelineExecutionPassesPreviousOutputAndExplicitPermissions() async throws {
        let dir = try makeTempDir()
        let argsLog = dir.appendingPathComponent("claude-args.log")
        let scriptURL = dir.appendingPathComponent("fake-claude")
        try writeExecutable(at: scriptURL, script: """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(argsLog.path)"
        PROMPT="$2"
        case "$PROMPT" in
          *"STEP2:"*)
            printf '{"type":"result","result":"done-after:%s"}\\n' "$(printf '%s' "$PROMPT" | tr '\\n' ' ' | sed 's/"/\\\\"/g')"
            ;;
          *)
            printf '{"type":"result","result":"plan-alpha"}\\n'
            ;;
        esac
        """)

        let core = try makeCore(dir: dir, environment: [
            "RITA_CLI_CLAUDE_PATH": scriptURL.path,
            "PATH": "/usr/bin:/bin"
        ])

        let config = PipelineConfig(
            name: "two-step",
            workingDirectory: dir.path,
            steps: [
                PipelineStep(id: "plan", engine: .claude, role: "design", prompt: "STEP1"),
                PipelineStep(id: "impl", engine: .claude, role: "implement", permission: .edit, prompt: "STEP2:${previous}")
            ]
        )
        let collector = LockedEvents()
        let finalOutput = try await PipelineRunner.execute(core: core, config: config) { event in
            collector.append(event)
        }

        XCTAssertTrue(finalOutput.contains("plan-alpha"), "Expected previous output handoff, got: \(finalOutput)")

        let loggedLines = try String(contentsOf: argsLog, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(loggedLines.count, 2)
        // Step 1 (design, omitted permission) MUST default to read-only (`--permission-mode default`), NOT acceptEdits.
        XCTAssertTrue(loggedLines[0].contains("--permission-mode default"), "Plan step args: \(loggedLines[0])")
        // Step 2 (explicit permission: edit) MUST pass `--permission-mode acceptEdits`.
        XCTAssertTrue(loggedLines[1].contains("--permission-mode acceptEdits"), "Impl step args: \(loggedLines[1])")

        let eventTypes = collector.all.map(\.type)
        XCTAssertEqual(eventTypes.first, "ready")
        XCTAssertEqual(eventTypes.last, "done")
        XCTAssertTrue(eventTypes.contains("start"))
        XCTAssertTrue(eventTypes.contains("delta"))
        XCTAssertTrue(eventTypes.contains("complete"))
    }

    func testLivePipelineSurvivesRecoveryAndHonorsExternalCancel() async throws {
        let dir = try makeTempDir()
        let script = dir.appendingPathComponent("slow-dsh")
        try writeExecutable(at: script, script: "#!/bin/sh\nexec sleep 6\n")
        let core = try makeCore(dir: dir, environment: ["RITA_CLI_DSH_PATH": script.path, "PATH": "/bin"])
        let other = try makeCore(dir: dir, environment: [:])
        let config = PipelineConfig(workingDirectory: dir.path, steps: [
            PipelineStep(engine: .dsh, prompt: "wait")
        ])
        let events = LockedEvents()
        let task = Task {
            try await PipelineRunner.execute(core: core, config: config) { events.append($0) }
        }
        defer { task.cancel() }
        for _ in 0..<100 {
            if events.all.contains(where: { $0.type == "start" }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let id = try XCTUnwrap(events.all.first { $0.type == "start" }?.runID)
        let recovered = try await other.store.recoverStalePipelines()
        XCTAssertEqual(recovered, 0)
        do {
            _ = try await PipelineRunner.resume(core: other, runID: id) { _ in }
            XCTFail("Already owned")
        } catch PipelineError.validation { }
        try await PipelineRunner.cancel(core: other, runID: id)
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch PipelineError.cancelled { }
        let saved = try await other.store.getPipelineRun(id: id)
        XCTAssertEqual(saved?.status, .cancelled)
        var orphan = try XCTUnwrap(saved)
        orphan.status = .running
        try await other.store.updatePipelineRun(orphan)
        let child = RunRecord(id: id + ":" + UUID().uuidString, threadID: orphan.threadID,
                              targetKind: "engine", targetID: "dsh", status: .running)
        let unrelated = RunRecord(threadID: orphan.threadID, targetKind: "engine", targetID: "dsh", status: .running)
        _ = try await core.insertRun(child)
        _ = try await core.insertRun(unrelated)
        let reclaimed = try await core.store.recoverStalePipelines()
        XCTAssertEqual(reclaimed, 1)
        let runs = try await core.listRuns(threadID: orphan.threadID)
        XCTAssertEqual(runs.first { $0.id == child.id }?.status, .cancelled)
        XCTAssertEqual(runs.first { $0.id == unrelated.id }?.status, .running)
    }

    func testPipelineUsesRequestedThreadDirectoryAndRejectsMissingThread() async throws {
        let dir = try makeTempDir()
        let script = dir.appendingPathComponent("dsh")
        try writeExecutable(at: script, script: "#!/bin/sh\npwd -P\n")
        let core = try makeCore(dir: dir, environment: ["RITA_CLI_DSH_PATH": script.path, "PATH": "/bin"])
        let project = try await core.createProject(CreateProjectRequest(name: "test", rootPath: dir.path))
        let thread = try await core.createThread(CreateThreadRequest(projectID: project.id, title: "test", engineID: .dsh))
        let step = PipelineStep(engine: .dsh, prompt: "directory")
        let config = PipelineConfig(isolation: .inPlace, threadID: thread.id, steps: [step])
        let output = try await PipelineRunner.execute(core: core, config: config) { _ in }
        let cwd = URL(fileURLWithPath: output.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(cwd.resolvingSymlinksInPath().path, dir.resolvingSymlinksInPath().path)
        do {
            let missing = PipelineConfig(workingDirectory: dir.path, threadID: "missing", steps: [step])
            _ = try await PipelineRunner.execute(core: core, config: missing) { _ in }
            XCTFail("Must not create a replacement conversation")
        } catch PipelineError.validation { }
        let threads = try await core.store.listThreads()
        XCTAssertEqual(threads.map(\.id), [thread.id])
    }

    func testPipelineTimeoutErrorInterpolatesStepLabelAndSeconds() async throws {
        let dir = try makeTempDir()
        let scriptURL = dir.appendingPathComponent("slow-dsh")
        try writeExecutable(at: scriptURL, script: """
        #!/bin/sh
        sleep 10
        """)

        let core = try makeCore(dir: dir, environment: [
            "RITA_CLI_DSH_PATH": scriptURL.path,
            "PATH": "/usr/bin:/bin"
        ])

        let config = PipelineConfig(
            workingDirectory: dir.path,
            steps: [
                PipelineStep(id: "slow-step", engine: .dsh, prompt: "wait", timeoutSeconds: 42)
            ]
        )
        let collector = LockedEvents()
        do {
            _ = try await PipelineRunner.execute(
                core: core,
                config: config,
                timeoutOverrideSeconds: 0.15
            ) { event in
                collector.append(event)
            }
            XCTFail("Expected timeout error")
        } catch let error as PipelineError {
            XCTAssertEqual(error, .stepTimedOut(step: "slow-step", timeoutSeconds: 42))
            XCTAssertEqual(error.exitCode, 4)
            XCTAssertEqual(error.localizedDescription, "步骤 slow-step 超时（42s）")
        }
        let errEvent = collector.all.first { $0.type == "error" }
        XCTAssertEqual(errEvent?.step, "slow-step")
        XCTAssertEqual(errEvent?.error, "步骤 slow-step 超时（42s）")
    }

    func testPipelineAbortsWhenOutputExceedsCap() async throws {
        let dir = try makeTempDir()
        let scriptURL = dir.appendingPathComponent("chatty-dsh")
        try writeExecutable(at: scriptURL, script: """
        #!/bin/sh
        head -c 2048 /dev/zero | tr '\\0' 'A'
        """)

        let core = try makeCore(dir: dir, environment: [
            "RITA_CLI_DSH_PATH": scriptURL.path,
            "PATH": "/usr/bin:/bin"
        ])

        let config = PipelineConfig(
            workingDirectory: dir.path,
            steps: [PipelineStep(id: "chatty", engine: .dsh, prompt: "spam")]
        )
        let collector = LockedEvents()
        do {
            _ = try await PipelineRunner.execute(
                core: core,
                config: config,
                outputCapBytes: 1024
            ) { event in
                collector.append(event)
            }
            XCTFail("Expected output cap error")
        } catch let error as PipelineError {
            XCTAssertEqual(error, .outputCapExceeded(step: "chatty", maxBytes: 1024))
            XCTAssertEqual(error.exitCode, 3)
        }
        XCTAssertTrue(collector.all.contains { $0.type == "error" && $0.step == "chatty" })
    }

    func testPipelineRenderPromptTruncatesPreviousAndAppendsWebsite() {
        let longPrev = String(repeating: "x", count: 20_000) + "TAIL"
        let rendered = PipelineRunner.renderPrompt(
            "Use: ${previous}",
            website: "https://staging.example.com",
            previous: longPrev
        )
        XCTAssertTrue(rendered.contains("TAIL"))
        XCTAssertTrue(rendered.contains("目标网站：https://staging.example.com"))
        XCTAssertLessThan(rendered.count, 16_200)
    }

    func testPipelineCLICommandParsingCoversSubcommands() throws {
        XCTAssertEqual(try PipelineCLICommand.parse(arguments: ["init"]), .initSample(outputPath: "pipeline.json"))
        XCTAssertEqual(try PipelineCLICommand.parse(arguments: ["init", "custom.json"]), .initSample(outputPath: "custom.json"))
        XCTAssertEqual(try PipelineCLICommand.parse(arguments: ["status", "--json"]), .status(runID: nil, json: true))
        XCTAssertEqual(try PipelineCLICommand.parse(arguments: ["cancel", "run-1"]), .cancel(runID: "run-1"))
        XCTAssertEqual(try PipelineCLICommand.parse(arguments: ["resume", "run-1", "--unlimited", "--json"]), .resume(runID: "run-1", unlimited: true, json: true))
        XCTAssertEqual(try PipelineCLICommand.parse(arguments: ["merge", "run-1", "--json"]), .merge(runID: "run-1", json: true))
        XCTAssertEqual(
            try PipelineCLICommand.parse(arguments: ["--config", "p.json", "--in-place"]),
            .run(configPath: "p.json", unlimited: false, json: false, websiteOverride: nil, inPlaceOverride: true)
        )
    }

    func testPipelinePersistsRunMessagesAndResumesFromFailedStep() async throws {
        let dir = try makeTempDir()
        let callLog = dir.appendingPathComponent("calls.log")
        let failOnceFlag = dir.appendingPathComponent("fail-once")
        try Data("1".utf8).write(to: failOnceFlag)

        let scriptURL = dir.appendingPathComponent("resumable-claude")
        try writeExecutable(at: scriptURL, script: """
        #!/bin/sh
        PROMPT="$2"
        printf '%s\\n' "$PROMPT" >> "\(callLog.path)"
        case "$PROMPT" in
          *"STEP2:"*)
            if [ -f "\(failOnceFlag.path)" ]; then
              rm -f "\(failOnceFlag.path)"
              echo "boom" >&2
              exit 1
            fi
            printf '{"type":"result","result":"resumed:%s"}\\n' "$(printf '%s' "$PROMPT" | tr '\\n' ' ' | sed 's/"/\\\\"/g')"
            ;;
          *)
            printf '{"type":"result","result":"step1-done"}\\n'
            ;;
        esac
        """)

        let core = try makeCore(dir: dir, environment: [
            "RITA_CLI_CLAUDE_PATH": scriptURL.path,
            "PATH": "/usr/bin:/bin"
        ])
        let config = PipelineConfig(
            name: "resume-test",
            workingDirectory: dir.path,
            isolation: .inPlace,
            steps: [
                PipelineStep(id: "s1", engine: .claude, prompt: "STEP1"),
                PipelineStep(id: "s2", engine: .claude, prompt: "STEP2:${previous}")
            ]
        )

        do {
            _ = try await PipelineRunner.executeWithRecord(core: core, config: config) { _ in }
            XCTFail("Expected step 2 to fail on first attempt")
        } catch {}

        let runs = try await core.store.listPipelineRuns(limit: 5)
        XCTAssertEqual(runs.count, 1)
        let failed = try XCTUnwrap(runs.first)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.currentStepIndex, 1)
        XCTAssertEqual(failed.lastOutput, "step1-done")

        let resumed = try await PipelineRunner.resume(core: core, runID: failed.id) { _ in }
        XCTAssertEqual(resumed.record.status, .completed)
        XCTAssertTrue(resumed.finalOutput.contains("step1-done"))

        do {
            _ = try await PipelineRunner.cancel(core: core, runID: failed.id)
            XCTFail("Completed runs cannot be cancelled")
        } catch PipelineError.validation { }
        let finished = try await core.store.getPipelineRun(id: failed.id)
        XCTAssertEqual(finished?.status, .completed)

        // Step 1 must NOT have been re-executed on resume (total calls = 3: s1, s2 fail, s2 ok).
        let calls = try String(contentsOf: callLog, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(calls.count, 3)

        // Messages persisted into the shared thread with real authorKey.
        let messages = try await core.store.listMessages(threadID: failed.threadID)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0].authorKey, "engine:claude")
        XCTAssertEqual(messages[1].authorKey, "engine:claude")
    }

    func testPipelineWorktreeIsolationAndMergeBack() async throws {
        let dir = try makeTempDir()
        let repoDir = dir.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

        func git(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = repoDir
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "git \(args.joined(separator: " ")) failed")
        }

        try git(["init"])
        try git(["config", "core.hooksPath", "/dev/null"])
        try git(["config", "user.email", "test@example.com"])
        try git(["config", "user.name", "Test"])
        try Data("base\n".utf8).write(to: repoDir.appendingPathComponent("README.md"))
        try git(["add", "README.md"])
        try git(["commit", "--no-verify", "-m", "init"])

        let scriptURL = dir.appendingPathComponent("writer-dsh")
        try writeExecutable(at: scriptURL, script: """
        #!/bin/sh
        printf 'from-worktree\\n' > hello.txt
        git add hello.txt
        git commit --no-verify -m "add hello" >/dev/null
        echo "wrote hello.txt"
        """)

        let core = try makeCore(dir: dir, environment: [
            "RITA_CLI_DSH_PATH": scriptURL.path,
            "PATH": "/usr/bin:/bin"
        ])
        let config = PipelineConfig(
            name: "wt-test",
            workingDirectory: repoDir.path,
            isolation: .worktree,
            steps: [
                PipelineStep(id: "write", engine: .dsh, permission: .edit, prompt: "write file")
            ]
        )

        let collector = LockedEvents()
        let outcome = try await PipelineRunner.executeWithRecord(core: core, config: config) { event in
            collector.append(event)
        }
        XCTAssertEqual(outcome.record.status, .completed)
        XCTAssertNotNil(outcome.record.worktreePath)
        XCTAssertTrue(outcome.record.branchName?.hasPrefix("rita/pipeline-") == true)
        XCTAssertTrue(collector.all.contains { $0.type == "merge_ready" })

        // Main checkout must remain untouched before explicit merge.
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("hello.txt").path))

        let merge = try await PipelineRunner.merge(core: core, runID: outcome.record.id)
        XCTAssertTrue(merge.merged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repoDir.appendingPathComponent("hello.txt").path))

        let afterMerge = try await core.store.getPipelineRun(id: outcome.record.id)
        XCTAssertNil(afterMerge?.worktreePath)
    }

    func testDiscussionCapacityBacksOffRecoversAndCancelsWaiters() async throws {
        let slots = DiscussionCapacity(processors: 12)
        for _ in 0..<4 { try await slots.acquire(.codex) }
        let cancelled = Task { try await slots.acquire(.codex) }
        await Task.yield()
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("Cancelled waiter acquired a full slot")
        } catch is CancellationError {}
        var limits: [Int] = []
        for outcome in [DiscussionCapacity.Outcome.transientFailure, .transientFailure, .other, .other] {
            await slots.release(.codex, outcome)
            limits.append(await slots.limit(for: .codex))
        }
        for _ in 0..<6 {
            try await slots.acquire(.codex)
            await slots.release(.codex, .success)
            limits.append(await slots.limit(for: .codex))
        }
        XCTAssertEqual(limits, [2, 1, 1, 1, 2, 2, 3, 3, 3, 4])
    }

    func testThrottledEngineDoesNotBlockOtherDiscussionWaiters() async throws {
        let slots = DiscussionCapacity(processors: 4)
        try await slots.acquire(.codex)
        try await slots.acquire(.codex)
        let blocked = Task { try await slots.acquire(.codex) }
        await Task.yield()
        await slots.release(.codex, .transientFailure)
        let healthy = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { try await slots.acquire(.claude); return true }
            group.addTask { try await Task.sleep(for: .seconds(2)); return false }
            defer { group.cancelAll() }
            return try await group.next()
        }
        XCTAssertEqual(healthy, true)
        if healthy == true { await slots.release(.claude, .success) }
        let reduced = await slots.limit(for: .codex)
        let unaffected = await slots.limit(for: .claude)
        XCTAssertEqual(reduced, 1)
        XCTAssertEqual(unaffected, 2)
        await slots.release(.codex, .success)
        try await blocked.value
        await slots.release(.codex, .other)
    }

    func testReadOnlyChatUsesProjectToolsWithoutResumingWriter() async throws {
        let dir = try makeTempDir()
        let cli = dir.appendingPathComponent("claude")
        try writeExecutable(at: cli, script: #"""
        #!/bin/sh
        echo "$@" > args
        echo '{"type":"result","result":"ok","session_id":"temporary"}'
        """#)
        let core = try makeCore(dir: dir, environment: ["RITA_CLI_CLAUDE_PATH": cli.path])
        let binding = ThreadSessionBinding(participantKey: "engine:claude", externalSessionID: "writer",
                                           model: nil, lastSyncedMessageID: "last", worktreePath: dir.path)
        let events = await core.chatEvents(threadID: "test", engine: .claude, prompt: "review", history: [],
                                           binding: binding, directory: dir.path, model: nil, readOnly: true)
        var reply = ""
        for try await event in events {
            if case .sessionID = event { XCTFail("Discussion must not replace the writer session") }
            if case .text(let text) = event { reply += text }
        }
        XCTAssertEqual(reply, "ok")
        let args = try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.contains("--tools Read,Glob,Grep"))
        XCTAssertFalse(args.contains("--resume"))
    }

    func testDiscussionBoundsRealProcessesWithoutDroppingReplies() async throws {
        let dir = try makeTempDir()
        let cli = dir.appendingPathComponent("claude")
        try writeExecutable(at: cli, script: #"""
        #!/bin/sh
        cd "$(dirname "$0")" || exit 1
        echo start >> events
        sleep 0.15
        echo end >> events
        echo '{"type":"result","result":"ok"}'
        """#)
        let core = try makeCore(dir: dir, environment: ["RITA_CLI_CLAUDE_PATH": cli.path])
        try await withThrowingTaskGroup(of: String.self) { group in
            for i in 0..<12 {
                group.addTask {
                    try await core.readOnlyReply(.claude, model: nil, prompt: "task \(i)", timeout: 10)
                }
            }
            for try await reply in group { XCTAssertEqual(reply, "ok") }
        }
        var active = 0, peak = 0
        let events = try String(contentsOf: dir.appendingPathComponent("events"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(events.count, 24)
        for event in events {
            active += event == "start" ? 1 : -1
            peak = max(peak, active)
        }
        XCTAssertEqual(active, 0)
        let ceiling = DiscussionHardwareProfile.current().initialCeiling
        XCTAssertTrue((min(2, ceiling)...ceiling).contains(peak), "Peak \(peak), ceiling \(ceiling)")
    }

    func testPanelDisableStopsRunningProcessAndSurvivesRestart() async throws {
        let dir = try makeTempDir()
        let folder = try PluginInstaller.createProjectPlugin(id: "slow", projectRoot: dir.path)
        let pidFile = folder.appendingPathComponent("pid")
        try """
        import os, signal, subprocess, sys, time
        sys.stdin.read()
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        child = subprocess.Popen(['/bin/sleep', '8'])
        with open('pid', 'w') as f:
            f.write(str(os.getpid()) + ' ' + str(child.pid))
        time.sleep(8)
        """.write(to: folder.appendingPathComponent("run.py"), atomically: true, encoding: .utf8)
        let path = dir.appendingPathComponent("test.db").path
        let host = PluginHost(store: try SQLiteStore(path: path), homeDirectory: dir.path)
        _ = await host.discover(projectRoot: dir.path)
        let plugin = try await host.setPluginEnabled(id: "slow", enabled: true)
        let pending = Task { try await host.previewPanel(plugin, panelID: nil, projectRoot: dir.path) }
        for _ in 0..<200 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8), text.split(separator: " ").count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let pids = try String(contentsOf: pidFile, encoding: .utf8).split(separator: " ").compactMap { Int32($0) }
        XCTAssertEqual(pids.count, 2)
        let start = ContinuousClock.now
        _ = try await host.setPluginEnabled(id: plugin.id, enabled: false)
        do {
            _ = try await pending.value
            XCTFail("Disabled panel returned stale output")
        } catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        for pid in pids {
            for _ in 0..<50 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
            let result = kill(pid, 0)
            let code = errno
            XCTAssertEqual(result, -1)
            XCTAssertEqual(code, ESRCH)
        }
        let restarted = PluginHost(store: try SQLiteStore(path: path), homeDirectory: dir.path)
        let plugins = await restarted.discover(projectRoot: dir.path)
        XCTAssertEqual(plugins.first { $0.id == plugin.id }?.enabled, false)
    }

    func testPanelReadsShareOnlyConcurrentIdenticalRequests() async throws {
        let dir = try makeTempDir()
        let folder = try PluginInstaller.createProjectPlugin(id: "counter", projectRoot: dir.path)
        let calls = folder.appendingPathComponent("calls")
        try """
        import json, sys, time
        request = json.load(sys.stdin)
        with open('calls', 'a') as f:
            f.write('x')
        time.sleep(0.15)
        value = request['params']['project_root']
        print(json.dumps({'jsonrpc':'2.0','id':1,'result':{'label':{'text':value,'tone':'neutral'}}}))
        """.write(to: folder.appendingPathComponent("run.py"), atomically: true, encoding: .utf8)
        let db = try SQLiteStore(path: dir.appendingPathComponent("test.db").path)
        let host = PluginHost(store: db, homeDirectory: dir.path)
        _ = await host.discover(projectRoot: dir.path)
        let plugin = try await host.setPluginEnabled(id: "counter", enabled: true)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                group.addTask {
                    let root = index.isMultiple(of: 2) ? "/one" : "/two"
                    let result = try await host.previewPanel(plugin, panelID: nil, projectRoot: root)
                    XCTAssertEqual(result, .label(text: root))
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(try Data(contentsOf: calls).count, 2)
        _ = try await host.previewPanel(plugin, panelID: nil, projectRoot: "/one")
        XCTAssertEqual(try Data(contentsOf: calls).count, 3)
        let stale = Task { try await host.previewPanel(plugin, panelID: nil, projectRoot: "/one") }
        for _ in 0..<100 {
            if try Data(contentsOf: calls).count == 4 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = try await host.setPluginEnabled(id: "counter", enabled: false)
        _ = try await host.setPluginEnabled(id: "counter", enabled: true)
        do {
            _ = try await stale.value
            XCTFail("Do not publish pre-toggle output")
        } catch is CancellationError {}

        // Reloading an edited script must not join an old read, even with the same manifest.
        let old = Task { try await host.previewPanel(plugin, panelID: nil, projectRoot: "/one") }
        for _ in 0..<200 {
            if try Data(contentsOf: calls).count == 5 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let script = folder.appendingPathComponent("run.py")
        let source = try String(contentsOf: script, encoding: .utf8)
        try source.replacingOccurrences(of: "'text':value", with: "'text':'updated'")
            .write(to: script, atomically: true, encoding: .utf8)
        _ = await host.discover(projectRoot: dir.path)
        let refreshed = try await host.previewPanel(plugin, panelID: nil, projectRoot: "/one")
        XCTAssertEqual(refreshed, .label(text: "updated"))
        _ = try await old.value
    }

    func testPluginHostQuarantinesAfterThreeConsecutiveFailuresAndResetsOnToggle() async throws {
        let dir = try makeTempDir()
        let store = try SQLiteStore(path: dir.appendingPathComponent("plugins.db").path)
        let pluginDir = dir.appendingPathComponent(".config/rita/plugins/flaky", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)
        let manifest = #"{"id":"flaky","name":"Flaky","version":"0.1.0","entrypoint":"run.sh","hooks":["before_run"],"inspector_panels":[],"tool_rules":[]}"#
        try Data(manifest.utf8).write(to: pluginDir.appendingPathComponent("plugin.json"))
        try writeExecutable(at: pluginDir.appendingPathComponent("run.sh"), script: "#!/bin/sh\nexit 1\n")

        let host = PluginHost(store: store, homeDirectory: dir.path)
        _ = await host.discover()

        for _ in 0..<3 {
            do {
                _ = try await host.invokeRPC(pluginID: "flaky", method: "hook/before_run")
                XCTFail("Expected rpcFailed")
            } catch PluginHostError.rpcFailed {
                // expected
            }
        }

        _ = await host.discover()
        // 4th call must fail fast with .quarantined without spawning.
        do {
            _ = try await host.invokeRPC(pluginID: "flaky", method: "hook/before_run")
            XCTFail("Expected quarantined")
        } catch PluginHostError.quarantined(let id) {
            XCTAssertEqual(id, "flaky")
        }

        // Re-enabling resets quarantine state.
        _ = try await host.setPluginEnabled(id: "flaky", enabled: true)
        do {
            _ = try await host.invokeRPC(pluginID: "flaky", method: "hook/before_run")
            XCTFail("Expected rpcFailed after reset")
        } catch PluginHostError.rpcFailed {
            // expected
        }
    }

    func testDiscussionCoverageRecoveryAndSynthesis() async throws {
        let dir = try makeTempDir()
        let core = try makeCore(dir: dir, environment: [:])
        let project = try await core.createProject(CreateProjectRequest(name: "Demo", rootPath: dir.path))
        let plan = try XCTUnwrap(RelayLifecycle.parseIntent(
            from: "@Codex @Claude Code @Antigravity @WorkBuddy @DeepSeek Harness 你们能聊会天，给一个 Rita 的开发 spec 吗"))
        XCTAssertEqual(plan.mode, .discussion)
        XCTAssertEqual(plan.maxRounds, 8)
        XCTAssertTrue(plan.participants.allSatisfy { $0.allowsEdits == false })
        for extra in [false, true] {
            let thread = try await core.createThread(CreateThreadRequest(projectID: project.id, title: "Test", engineID: .codex))
            var run = try await core.relayCoordinator.beginRelay(threadID: thread.id, projectID: project.id, repoPath: dir.path, plan: plan)
            XCTAssertNil(run.worktreePath)
            var order: [String] = []
            while run.status == .running && order.count < 9 {
                let n = run.currentRound
                order.append(run.activeParticipantKey ?? "")
                if n == 2 {
                    _ = try await core.recoverStaleRelays(staleThresholdSeconds: 0, now: Date().addingTimeInterval(10))
                    let saved = try await core.latestRelay(threadID: thread.id)
                    XCTAssertEqual(saved?.status, .waitingUser)
                    run = try await core.resumeRelay(threadID: thread.id, humanPrompt: "只考虑个人版")
                    XCTAssertEqual(run.currentRound, n)
                }
                if n == (extra ? 8 : 6) {
                    let prompt = RelayLifecycle.buildRelayPromptHarness(run: run, participant: plan.participants[0], deltaContext: "", gitDiffStat: nil)
                    for token in ["反对", "截断", "id-1", "超时", "只考虑个人版"] { XCTAssertTrue(prompt.contains(token)) }
                }
                let result = try await core.relayCoordinator.executeSerializedRound(
                    runID: run.id, threadID: thread.id, roundTimeoutSeconds: n == 3 ? 0.06 : 2,
                    messageID: "id-\(n)", model: "test"
                ) { _, _ in
                    if n == 1 { return "反对" + String(repeating: "长", count: 5000) + "\n[DONE]" }
                    if n == 3 { try await Task.sleep(for: .seconds(1)) }
                    if extra && n == 2 { return "有争议\n[HANDOFF: @codex 成本]" }
                    if extra && n == 4 { return "有争议\n[HANDOFF: @claude 范围]" }
                    return "建议\n[DONE]"
                }
                run = result.run
            }
            XCTAssertEqual(run.status, .done)
            XCTAssertEqual(order, plan.participants.map(\.participantKey) + (extra ? ["engine:codex", "engine:claude"] : []) + ["engine:codex"])
            XCTAssertEqual(run.participants.first?.turns?.first?.model, "test")
        }
    }

    func testOpenFloorForwardsOriginalAndStopsWithoutSynthesis() throws {
        let input = "自由发言，比较一下这两个设计"
        let plan = try XCTUnwrap(RelayLifecycle.parseIntent(from: input, availableEngines: [.claude, .codex, .workbuddy]))
        XCTAssertEqual(plan.maxRounds, 3)
        var run = RelayRunRecord(threadID: "t", projectID: "p", goal: plan.goal, participants: plan.participants,
                                 currentRound: 1, maxRounds: 3, activeParticipantKey: plan.participants[0].participantKey)
        for (i, member) in plan.participants.enumerated() {
            run.currentRound = i + 1
            run.activeParticipantKey = member.participantKey
            let prompt = RelayLifecycle.buildRelayPromptHarness(run: run, participant: member, deltaContext: "", gitDiffStat: nil)
            XCTAssertTrue(prompt.contains(input))
            let action = RelayLifecycle.decide(run: run, capturedGeneration: run.generation, signal: .done, currentProgressHash: nil)
            if i == 2 { XCTAssertEqual(action, .complete(stopReason: .done)) }
            else { XCTAssertEqual(action, .dispatch(participantKey: plan.participants[i+1].participantKey,
                                                     nextRound: i+2, handoffReason: "请回应上一轮观点")) }
        }
    }

    func testDiscussionReadOnlyAndNoEvidence() throws {
        let harness = CLIRunner.buildArguments(engine: .dsh, prompt: "hello", workingDirectory: nil, discussion: true)
        XCTAssertEqual(harness, ["headless", "--permission-mode", "read-only", "--approval-policy", "ask", "--", "hello"])
        for engine in [EngineID.claude, .workbuddy, .codex] {
            let args = CLIRunner.buildArguments(engine: engine, prompt: "hello", workingDirectory: nil, discussion: true)
            XCTAssertFalse(args.contains("acceptEdits"))
            if engine == .codex {
                XCTAssertTrue(args.contains("read-only"))
                XCTAssertTrue(args.contains("--ephemeral"))
                XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "-c")) + 1], "features.omit_skill_descriptions=true")
                let normal = CLIRunner.buildArguments(engine: engine, prompt: "hello", workingDirectory: nil)
                XCTAssertFalse(normal.contains("--ephemeral"))
                XCTAssertFalse(normal.contains("features.omit_skill_descriptions=true"))
            } else {
                XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--tools")) + 1], "")
                XCTAssertTrue(args.contains("--strict-mcp-config"))
            }
        }
        for engine in [EngineID.antigravity, .dsh] {
            XCTAssertFalse(CLIRunner.supportsDiscussion(engine, path: "/tmp/test"))
        }
        XCTAssertNil(RelayLifecycle.parseIntent(from: "给一个 spec", allowImplicitDiscussion: false))
        XCTAssertEqual(RelayLifecycle.parseIntent(from: "先讨论再开发，Codex 实现，Claude 审阅")?.mode, .discussion)
        let plan = try XCTUnwrap(RelayLifecycle.parseIntent(from: "Codex Claude 给一份开发方案"))
        XCTAssertEqual(plan.mode, .discussion)
        let run = RelayRunRecord(threadID: "t", projectID: "p", goal: plan.goal, participants: plan.participants,
                                 currentRound: 2, activeParticipantKey: "engine:claude")
        guard case .waitForUser = RelayLifecycle.decide(run: run, capturedGeneration: 1, signal: .done,
            currentProgressHash: nil, hasOutput: false) else { return XCTFail("No evidence") }
    }

    func testRelayProgressExtendsOnlyActiveTurnsAndKeepsHardLimit() async throws {
        let dir = try makeTempDir()
        let core = try makeCore(dir: dir, environment: [:])
        let project = try await core.createProject(CreateProjectRequest(name: "Progress", rootPath: dir.path))
        let plan = RelayIntentPlan(goal: "Review", participants: [RelayParticipant(engineID: .antigravity, role: "分析")])
        for mode in ["active", "idle", "limit"] {
            let thread = try await core.createThread(CreateThreadRequest(projectID: project.id, title: mode))
            let run = try await core.relayCoordinator.beginRelay(threadID: thread.id, projectID: project.id, repoPath: nil, plan: plan)
            let result = try await core.relayCoordinator.executeSerializedRound(
                runID: run.id, threadID: thread.id, roundTimeoutSeconds: 0.25
            ) { _, _, progress in
                for n in 1...(mode == "limit" ? 14 : 5) {
                    try await Task.sleep(for: .milliseconds(80))
                    if mode == "idle" {
                        progress.record(.phase(.waiting))
                        progress.record(.phase(.thinking))
                        progress.record(.text("  "))
                    } else {
                        progress.record(n % 2 == 0 ? .phase(.tool) : .text("part"))
                    }
                }
                return "reviewed\n[DONE]"
            }
            XCTAssertNil(result.run.roundDeadlineAt)
            if mode == "active" {
                XCTAssertEqual(result.run.status, .done)
                XCTAssertEqual(result.cleanedOutput, "reviewed")
            } else {
                guard case .waitForUser(let reason, .timedOut) = result.action else { return XCTFail("Timeout expected") }
                XCTAssertTrue(reason.contains(mode == "idle" ? "没有新输出" : "时间上限"))
                XCTAssertEqual(result.run.stopReason, .timedOut)
                XCTAssertEqual(result.run.status, .waitingUser)
                XCTAssertEqual(result.cleanedOutput, "")
            }
        }
    }

    func testRoundTableModeratorAndComplementaryScopes() throws {
        let plan = try XCTUnwrap(RelayLifecycle.parseIntent(from: "@所有人 讨论性能，由 Claude Code 主持", availableEngines: [.codex, .claude, .dsh]))
        XCTAssertEqual(plan.participants.first?.moderatorKey, "engine:claude")
        XCTAssertEqual(plan.participants.count, 3)
        XCTAssertEqual(Set((0..<5).map { RelayLifecycle.focus(for: "评估方案", index: $0) }).count, 5)
        XCTAssertEqual(RelayLifecycle.focus(for: "各自独立复核", index: 1), "")
        XCTAssertEqual(RelayLifecycle.focus(for: "Claude 负责测试", index: 0), "")
        let brief = DiscussionTurn.brief("结论" + String(repeating: "x", count: 4000) + "待决定")
        XCTAssertTrue(brief.hasPrefix("结论") && brief.hasSuffix("待决定"))
    }

    func testRoundTableDiscussionIntentAutoSelectsReadyEnginesAndPingPongsCleanly() {
        // Unnamed discussion prompt picks first 2 ready engines in order (coordinator first).
        let plan = RelayLifecycle.parseIntent(
            from: "你们俩直接讨论一下下一步架构",
            availableEngines: [.codex, .claude, .workbuddy]
        )
        XCTAssertNotNil(plan)
        XCTAssertEqual(plan?.participants.map(\.engineID), [.codex, .claude])
        XCTAssertEqual(plan?.participants.map(\.role), ["圆桌讨论", "圆桌讨论"])
        XCTAssertEqual(plan?.maxRounds, 5)

        // Multi-turn ping-pong: round 1 (codex) -> round 2 (claude) -> round 3 (codex) -> [DONE] completes.
        guard let plan else { return }
        var run = RelayRunRecord(
            threadID: "t1",
            projectID: "p1",
            goal: plan.goal,
            participants: plan.participants,
            status: .running,
            currentRound: 1,
            maxRounds: plan.maxRounds,
            activeParticipantKey: plan.participants[0].participantKey
        )
        let r2 = RelayLifecycle.decide(run: run, capturedGeneration: run.generation, signal: .none, currentProgressHash: nil)
        XCTAssertEqual(r2, .dispatch(participantKey: "engine:claude", nextRound: 2, handoffReason: "请回应上一轮观点"))

        run.currentRound = 2
        run.activeParticipantKey = "engine:claude"
        let r3 = RelayLifecycle.decide(run: run, capturedGeneration: run.generation, signal: .none, currentProgressHash: nil)
        XCTAssertEqual(r3, .dispatch(participantKey: "engine:codex", nextRound: 3, handoffReason: "主持人综合"))

        run.currentRound = 3
        run.activeParticipantKey = "engine:codex"
        let done = RelayLifecycle.decide(run: run, capturedGeneration: run.generation, signal: .done, currentProgressHash: nil)
        XCTAssertEqual(done, .complete(stopReason: .done))
    }

    func testModelAliasLightweightWorkflowParsesCodexDevAndOpusCopywriting() {
        let plan = RelayLifecycle.parseIntent(
            from: "codex 开发 opus 写文案",
            availableEngines: [.codex, .claude]
        )
        XCTAssertNotNil(plan)
        XCTAssertEqual(plan?.participants.count, 2)
        XCTAssertEqual(plan?.participants[0].engineID, .codex)
        XCTAssertEqual(plan?.participants[0].role, "开发实现")
        XCTAssertNil(plan?.participants[0].modelHint)
        XCTAssertEqual(plan?.participants[1].engineID, .claude)
        XCTAssertEqual(plan?.participants[1].role, "文案与文档")
        XCTAssertEqual(plan?.participants[1].modelHint, "opus")
    }

    func testWorkBuddyStreamingArgumentsAndDeltaParsing() {
        let args = CLIRunner.buildArguments(
            engine: .workbuddy,
            prompt: "hello",
            workingDirectory: nil,
            resumeSessionID: "sess-wb-1",
            model: "hy4.1-flash",
            permissionMode: .acceptEdits
        )
        XCTAssertTrue(args.contains("--output-format"))
        XCTAssertTrue(args.contains("stream-json"))
        XCTAssertTrue(args.contains("--include-partial-messages"))
        XCTAssertTrue(args.contains("--resume"))
        XCTAssertTrue(args.contains("sess-wb-1"))
        XCTAssertTrue(args.contains("--permission-mode"))
        XCTAssertTrue(args.contains("acceptEdits"))

        let line = #"{"type":"stream_event","session_id":"sess-wb-1","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"你好"}}}"#
        let events = CLIRunner.extractStreamEvents(engine: .workbuddy, line: line, alreadyEmittedText: false)
        XCTAssertEqual(events, [.sessionID("sess-wb-1"), .text("你好")])
    }

    func testMentionAllAndCasualDiscussionIntentWithDevTopic() {
        let engines: [EngineID] = [.codex, .claude, .workbuddy]
        XCTAssertEqual(
            RitaRuntimeCore.parseMentionedEngines(in: "@所有人 评价一下架构", availableEngines: engines),
            engines
        )

        let plan = RelayLifecycle.parseIntent(
            from: "@所有人 你们能聊会天 给一个 rita 的开发 spec 吗",
            availableEngines: engines
        )
        XCTAssertNotNil(plan)
        XCTAssertEqual(plan?.participants.compactMap(\.engineID), engines)
        XCTAssertEqual(plan?.participants.map(\.role), ["圆桌讨论", "圆桌讨论", "圆桌讨论"])
        XCTAssertTrue(plan?.participants.allSatisfy(\.isReadOnlyReviewer) == true)
    }
}
