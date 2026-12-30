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
}
