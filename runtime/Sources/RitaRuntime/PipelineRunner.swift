import Foundation
import RitaProtocol

public struct PipelineStepResult: Sendable, Equatable {
    public let output: String
    public let sessionID: String?

    public init(output: String, sessionID: String?) {
        self.output = output
        self.sessionID = sessionID
    }
}

public struct PipelineExecutionOutcome: Sendable, Equatable {
    public let record: PipelineRunRecord
    public let finalOutput: String

    public init(record: PipelineRunRecord, finalOutput: String) {
        self.record = record
        self.finalOutput = finalOutput
    }
}

public enum PipelineRunner {
    public static let defaultOutputCapBytes = 1_048_576
    public static let maxSteps = 32

    private static let writeRoleHints = [
        "implement", "build", "fix", "write", "refactor",
        "实现", "开发", "修复", "编写", "重构"
    ]

    public static func sampleConfigJSON(workingDirectory: String) -> String {
        let escapedDir = workingDirectory
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "name": "codex-claude-relay",
          "workingDirectory": "\(escapedDir)",
          "isolation": "worktree",
          "steps": [
            {
              "id": "plan",
              "engine": "claude",
              "role": "design",
              "permission": "read",
              "prompt": "分析当前仓库结构，输出最小改动方案和验收标准。"
            },
            {
              "id": "implement",
              "engine": "codex",
              "role": "implement",
              "permission": "edit",
              "prompt": "按以下方案实现改动并自测：\\n${previous}"
            }
          ],
          "evaluator": {
            "id": "review",
            "engine": "claude",
            "role": "review",
            "permission": "read",
            "prompt": "审阅本次改动，列出风险与必须修复的问题。"
          }
        }
        """
    }

    public static func validate(_ config: PipelineConfig) throws -> PipelineValidationResult {
        guard !config.steps.isEmpty else {
            throw PipelineError.validation("steps 不能为空")
        }
        let all = config.allSteps
        guard all.count <= maxSteps else {
            throw PipelineError.validation("步骤最多 \(maxSteps) 个")
        }
        if let site = config.website {
            guard let url = URL(string: site),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), url.host?.isEmpty == false else {
                throw PipelineError.validation("website 只支持 http 或 https")
            }
        }

        var warnings: [String] = []
        if config.effectiveIsolation == .inPlace {
            warnings.append("isolation 为 in_place：写操作将直接修改主工作区，请确认已提交本地改动")
        }
        for (index, step) in all.enumerated() {
            let label = step.id ?? "step-\(index + 1)"
            guard !step.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PipelineError.validation("步骤 \(label) 的 prompt 不能为空")
            }
            if let timeout = step.timeoutSeconds, !(5...3600).contains(timeout) {
                throw PipelineError.validation("步骤 \(label) 的 timeoutSeconds 必须在 5 到 3600 之间")
            }
            if step.effectivePermission == .read,
               let role = step.role?.lowercased(),
               writeRoleHints.contains(where: { role.contains($0) }) {
                warnings.append("步骤 \(label) 的 role 为「\(step.role ?? "")」，但 permission 为 read（默认只读）；如需修改文件请显式设置 \"permission\": \"edit\"")
            }
        }
        return PipelineValidationResult(warnings: warnings)
    }

    public static func renderPrompt(_ prompt: String, website: String?, previous: String) -> String {
        var value = prompt.replacingOccurrences(of: "${previous}", with: String(previous.suffix(16_000)))
        if let website {
            value += "\n\n目标网站：\(website)"
        }
        return value
    }

    @discardableResult
    public static func execute(
        core: RitaRuntimeCore,
        config: PipelineConfig,
        unlimited: Bool = false,
        outputCapBytes: Int = defaultOutputCapBytes,
        timeoutOverrideSeconds: Double? = nil,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> String {
        let outcome = try await executeWithRecord(
            core: core,
            config: config,
            unlimited: unlimited,
            outputCapBytes: outputCapBytes,
            timeoutOverrideSeconds: timeoutOverrideSeconds,
            onEvent: onEvent
        )
        return outcome.finalOutput
    }

    public static func executeWithRecord(
        core: RitaRuntimeCore,
        config: PipelineConfig,
        unlimited: Bool = false,
        outputCapBytes: Int = defaultOutputCapBytes,
        timeoutOverrideSeconds: Double? = nil,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> PipelineExecutionOutcome {
        _ = try validate(config)

        let threadID = try await ensureThread(core: core, config: config)
        let runID = UUID().uuidString
        let allSteps = config.allSteps
        let specData = try RitaJSON.makeEncoder().encode(config)
        let specJSON = String(data: specData, encoding: .utf8) ?? "{}"

        let repoRoot = config.workingDirectory.flatMap(resolveGitRoot)
        var worktreePath: String?
        var branchName: String?

        if config.effectiveIsolation == .worktree, let repoRoot {
            let short = String(runID.prefix(8)).lowercased()
            let wt = try core.worktreeManager.createWorktree(
                repoPath: repoRoot,
                threadID: threadID,
                branchName: "rita/pipeline-\(short)"
            )
            worktreePath = wt.path
            branchName = wt.branch
        }

        let record = PipelineRunRecord(
            id: runID,
            threadID: threadID,
            repoPath: repoRoot,
            name: config.name ?? "Rita pipeline",
            status: .running,
            currentStepIndex: 0,
            totalSteps: allSteps.count,
            currentStepID: allSteps.first?.id ?? "step-1",
            worktreePath: worktreePath,
            branchName: branchName,
            lastOutput: "",
            specJSON: specJSON
        )
        guard let owner = try WorkspaceLease.pipeline(database: core.config.dbPath, id: runID) else {
            throw PipelineError.validation("管线仍在运行，请稍后重试")
        }
        defer { withExtendedLifetime(owner) {} }
        try await core.store.createPipelineRun(record)

        return try await driveSteps(
            core: core,
            config: config,
            initialRecord: record,
            startIndex: 0,
            unlimited: unlimited,
            outputCapBytes: outputCapBytes,
            timeoutOverrideSeconds: timeoutOverrideSeconds,
            onEvent: onEvent
        )
    }

    public static func resume(
        core: RitaRuntimeCore,
        runID: String,
        unlimited: Bool = false,
        outputCapBytes: Int = defaultOutputCapBytes,
        timeoutOverrideSeconds: Double? = nil,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> PipelineExecutionOutcome {
        guard let owner = try WorkspaceLease.pipeline(database: core.config.dbPath, id: runID) else {
            throw PipelineError.validation("管线仍在运行，请稍后重试")
        }
        defer { withExtendedLifetime(owner) {} }
        guard var record = try await core.store.getPipelineRun(id: runID) else {
            throw PipelineError.notFound(runID)
        }
        guard record.status != .completed else {
            return PipelineExecutionOutcome(record: record, finalOutput: record.lastOutput)
        }
        guard let specData = record.specJSON.data(using: .utf8) else {
            throw PipelineError.validation("无法解析保存的管线配置")
        }
        let config = try RitaJSON.makeDecoder().decode(PipelineConfig.self, from: specData)
        record.status = .running
        record.errorMessage = nil
        record.updatedAt = Date()
        try await core.store.updatePipelineRun(record)

        return try await driveSteps(
            core: core,
            config: config,
            initialRecord: record,
            startIndex: min(record.currentStepIndex, config.allSteps.count),
            unlimited: unlimited,
            outputCapBytes: outputCapBytes,
            timeoutOverrideSeconds: timeoutOverrideSeconds,
            onEvent: onEvent
        )
    }

    @discardableResult
    public static func cancel(core: RitaRuntimeCore, runID: String) async throws -> PipelineRunRecord {
        let changed = try await core.store.cancelPipeline(runID, reason: "用户已取消")
        guard let record = try await core.store.getPipelineRun(id: runID) else {
            throw PipelineError.notFound(runID)
        }
        guard changed else { throw PipelineError.validation("管线未在运行") }
        await publishEvent(core: core, record: record)
        return record
    }

    public static func merge(core: RitaRuntimeCore, runID: String) async throws -> WorktreeMergeResult {
        guard var record = try await core.store.getPipelineRun(id: runID) else {
            throw PipelineError.notFound(runID)
        }
        guard record.status == .completed else { throw PipelineError.validation("只能合回已完成的管线") }
        guard let repoPath = record.repoPath,
              let worktreePath = record.worktreePath,
              let branchName = record.branchName else {
            throw PipelineError.validation("该管线没有可合回的隔离工作树")
        }
        let result = try core.worktreeManager.mergeWorktree(
            repoPath: repoPath,
            worktreePath: worktreePath,
            branchName: branchName,
            removeAfterMerge: true
        )
        if result.merged {
            record.worktreePath = nil
            record.branchName = nil
            record.updatedAt = Date()
            try await core.store.updatePipelineRun(record)
            await publishEvent(core: core, record: record)
        }
        return result
    }

    // MARK: - Execution Driver

    private static func driveSteps(
        core: RitaRuntimeCore,
        config: PipelineConfig,
        initialRecord: PipelineRunRecord,
        startIndex: Int,
        unlimited: Bool,
        outputCapBytes: Int,
        timeoutOverrideSeconds: Double?,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> PipelineExecutionOutcome {
        var record = initialRecord
        let allSteps = config.allSteps
        let execDir = record.worktreePath ?? config.workingDirectory

        // Hold a single WorkspaceLease across the entire run so no external writer can interleave between steps.
        let needsWriteLease = allSteps.dropFirst(startIndex).contains { $0.effectivePermission != .read }
        let runLease: WorkspaceLease?
        if needsWriteLease, let execDir {
            do {
                runLease = try await WorkspaceLease.acquire(
                    directory: execDir,
                    engine: .claude,
                    resumeSessionID: nil,
                    permissionMode: .acceptEdits,
                    checkWaiting: {
                        guard try await core.store.pipelineIsRunning(initialRecord.id) else {
                            throw PipelineError.cancelled
                        }
                    }
                )
            } catch {
                record.status = error is CancellationError || (error as? PipelineError) == .cancelled ? .cancelled : .failed
                record.errorMessage = error.localizedDescription
                record.updatedAt = Date()
                try? await core.store.updatePipelineRun(record, whileRunning: true)
                await publishEvent(core: core, record: record)
                throw error
            }
        } else {
            runLease = nil
        }
        defer { withExtendedLifetime(runLease) {} }

        await publishEvent(core: core, record: record)
        onEvent(PipelineEvent(
            type: "ready",
            runID: record.id,
            text: record.name,
            unlimited: unlimited
        ))
        if let website = config.website {
            onEvent(PipelineEvent(
                type: "context",
                runID: record.id,
                text: "网站: \(website)",
                unlimited: unlimited
            ))
        }

        var previous = record.lastOutput
        for index in startIndex..<allSteps.count {
            let step = allSteps[index]
            let label = step.id ?? "step-\(index + 1)"

            record.currentStepIndex = index
            record.currentStepID = label
            record.updatedAt = Date()
            try await core.store.updatePipelineRun(record, whileRunning: true)
            await publishEvent(core: core, record: record)

            let stepRunID = UUID().uuidString
            _ = try? await core.insertRun(RunRecord(
                id: stepRunID,
                threadID: record.threadID,
                targetKind: "engine",
                targetID: step.engine.rawValue,
                status: .running
            ))

            let prompt = renderPrompt(step.prompt, website: config.website, previous: previous)
            onEvent(PipelineEvent(
                type: "start",
                runID: record.id,
                step: label,
                engine: step.engine.rawValue,
                model: step.model,
                text: step.role,
                unlimited: unlimited
            ))
            do {
                try Task.checkCancellation()
                let result = try await runStep(
                    core: core,
                    runID: record.id,
                    step: step,
                    label: label,
                    prompt: prompt,
                    workingDirectory: execDir,
                    workspaceLease: runLease,
                    unlimited: unlimited,
                    outputCapBytes: outputCapBytes,
                    timeoutOverrideSeconds: timeoutOverrideSeconds,
                    onEvent: onEvent
                )
                previous = result.output
                record.lastOutput = previous
                record.currentStepIndex = index + 1
                record.updatedAt = Date()
                try await core.store.updatePipelineRun(record, whileRunning: true)

                try? await core.finishRun(id: stepRunID, status: .completed, exitCode: 0, errorMessage: nil)

                // Persist step output linked to RunRecord so Desktop & Web restore true authorKey.
                if !previous.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let msg = MessageRecord(
                        threadID: record.threadID,
                        role: .assistant,
                        content: previous,
                        runID: stepRunID,
                        authorKey: "engine:\(step.engine.rawValue)"
                    )
                    _ = try? await core.insertMessage(msg)
                }
            } catch {
                let isCancel = error is CancellationError || (error as? PipelineError) == .cancelled
                try? await core.finishRun(
                    id: stepRunID,
                    status: isCancel ? .cancelled : .failed,
                    exitCode: isCancel ? 130 : 1,
                    errorMessage: error.localizedDescription
                )
                record.status = isCancel ? .cancelled : .failed
                record.errorMessage = error.localizedDescription
                record.updatedAt = Date()
                try? await core.store.updatePipelineRun(record, whileRunning: true)
                await publishEvent(core: core, record: record)
                onEvent(PipelineEvent(
                    type: "error",
                    runID: record.id,
                    step: label,
                    engine: step.engine.rawValue,
                    model: step.model,
                    unlimited: unlimited,
                    error: error.localizedDescription
                ))
                throw isCancel ? PipelineError.cancelled : error
            }

            onEvent(PipelineEvent(
                type: "complete",
                runID: record.id,
                step: label,
                engine: step.engine.rawValue,
                model: step.model,
                text: previous,
                unlimited: unlimited
            ))
        }

        record.status = .completed
        record.currentStepIndex = allSteps.count
        record.updatedAt = Date()
        try await core.store.updatePipelineRun(record, whileRunning: true)
        await publishEvent(core: core, record: record)

        if let branch = record.branchName, let wt = record.worktreePath {
            onEvent(PipelineEvent(
                type: "merge_ready",
                runID: record.id,
                text: "\(branch) (\(wt))",
                unlimited: unlimited
            ))
        }
        onEvent(PipelineEvent(type: "done", runID: record.id, unlimited: unlimited))
        return PipelineExecutionOutcome(record: record, finalOutput: previous)
    }

    private static func runStep(
        core: RitaRuntimeCore,
        runID: String,
        step: PipelineStep,
        label: String,
        prompt: String,
        workingDirectory: String?,
        workspaceLease: WorkspaceLease?,
        unlimited: Bool,
        outputCapBytes: Int,
        timeoutOverrideSeconds: Double?,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> PipelineStepResult {
        let nominalTimeout = step.timeoutSeconds ?? (unlimited ? 1_800 : 180)
        let sleepSeconds = timeoutOverrideSeconds ?? Double(nominalTimeout)
        let permissionMode = step.effectivePermission.botPermissionMode

        return try await withThrowingTaskGroup(of: PipelineStepResult.self) { group in
            group.addTask {
                let stream = await core.streamEngineEvents(
                    engine: step.engine,
                    prompt: prompt,
                    workingDirectory: workingDirectory,
                    resumeSessionID: nil,
                    model: step.model,
                    permissionMode: permissionMode,
                    workspaceLease: workspaceLease
                )
                var output = ""
                var bytes = 0
                var sessionID: String?
                for try await event in stream {
                    try Task.checkCancellation()
                    switch event {
                    case .text(let chunk):
                        bytes += chunk.utf8.count
                        if bytes > outputCapBytes {
                            throw PipelineError.outputCapExceeded(step: label, maxBytes: outputCapBytes)
                        }
                        output.append(chunk)
                        onEvent(PipelineEvent(
                            type: "delta",
                            runID: runID,
                            step: label,
                            engine: step.engine.rawValue,
                            model: step.model,
                            text: chunk
                        ))
                    case .error(let message):
                        throw PipelineError.stepFailed(step: label, message: message)
                    case .sessionID(let sid):
                        sessionID = sid
                    }
                }
                try Task.checkCancellation()
                guard output.contains(where: { !$0.isWhitespace }) else {
                    throw PipelineError.stepNoResult(step: label)
                }
                return PipelineStepResult(output: output, sessionID: sessionID)
            }
            group.addTask {
                while try await core.store.pipelineIsRunning(runID) {
                    try await Task.sleep(for: .milliseconds(500))
                }
                throw PipelineError.cancelled
            }
            group.addTask {
                try await Task.sleep(for: .seconds(sleepSeconds))
                throw PipelineError.stepTimedOut(step: label, timeoutSeconds: nominalTimeout)
            }
            guard let result = try await group.next() else {
                throw PipelineError.stepNoResult(step: label)
            }
            group.cancelAll()
            return result
        }
    }

    private static func ensureThread(core: RitaRuntimeCore, config: PipelineConfig) async throws -> String {
        if let requested = config.threadID,
           try await core.listThreads().contains(where: { $0.id == requested }) {
            return requested
        }
        let dir = config.workingDirectory ?? FileManager.default.currentDirectoryPath
        let projects = try await core.listProjects()
        let project: ProjectRecord
        if let existing = projects.first(where: { $0.rootPath == dir }) {
            project = existing
        } else {
            let name = URL(fileURLWithPath: dir).lastPathComponent
            project = try await core.createProject(
                CreateProjectRequest(name: name.isEmpty ? "Pipeline" : name, rootPath: dir)
            )
        }
        let firstEngine = config.steps.first?.engine
        let members = Array(Set(config.allSteps.map(\.engine)))
        let thread = try await core.createThread(
            CreateThreadRequest(
                projectID: project.id,
                title: config.name ?? "Pipeline",
                engineID: firstEngine
            ),
            members: members
        )
        return thread.id
    }

    private static func resolveGitRoot(_ path: String) -> String? {
        var dir = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        while dir.path != "/" {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
                return dir.path
            }
            dir.deleteLastPathComponent()
        }
        return nil
    }

    private static func publishEvent(core: RitaRuntimeCore, record: PipelineRunRecord) async {
        await core.eventBus.publish(
            topic: .pipelineUpdated,
            threadID: record.threadID,
            payload: .object([
                "run_id": .string(record.id),
                "status": .string(record.status.rawValue),
                "step_index": .int(Int64(record.currentStepIndex)),
                "total_steps": .int(Int64(record.totalSteps))
            ])
        )
    }
}
