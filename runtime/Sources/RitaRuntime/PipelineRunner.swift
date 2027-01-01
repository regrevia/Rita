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
        if let check = config.verify {
            guard let root = config.workingDirectory, root.hasPrefix("/"),
                  PluginInstaller.isValidPluginID(check.plugin),
                  check.tool.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,95}\z"#, options: .regularExpression) != nil,
                  !check.artifact.isEmpty, check.artifact.utf8.count <= 1024,
                  !check.artifact.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  check.artifact.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ !["", ".", "..", ".git"].contains($0.lowercased()) }) else {
                throw PipelineError.validation("verify 需要绝对 workingDirectory、插件名、工具名及工作区内相对文件路径")
            }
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

    public static func validateVerifier(core: RitaRuntimeCore, config: PipelineConfig) async throws {
        guard let check = config.verify else { return }
        var isDirectory: ObjCBool = false
        guard let dir = config.workingDirectory, FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw PipelineError.validation("验收工作目录不可用")
        }
        if config.effectiveIsolation == .worktree, resolveGitRoot(dir) == nil {
            throw PipelineError.validation("验收流程需要 Git 工作树，直接在原目录执行请指定 --in-place")
        }
        let host = PluginHost(store: core.store)
        await host.discover(projectRoot: config.workingDirectory)
        try await host.checkVerifier(check)
    }

    private static func verifyArtifact(_ check: PipelineVerification, core: RitaRuntimeCore,
                                       config: PipelineConfig, directory: String) async throws {
        let root = URL(fileURLWithPath: directory).standardizedFileURL.resolvingSymlinksInPath()
        let artifact = root.appendingPathComponent(check.artifact)
        guard artifact.path.hasPrefix(root.path + "/"), artifact.resolvingSymlinksInPath().path == artifact.path,
              (try? artifact.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw PipelineError.validation("验收文件不存在或不是工作区内的普通文件")
        }
        let host = PluginHost(store: core.store)
        await host.discover(projectRoot: config.workingDirectory)
        try await host.checkVerifier(check)
        let result: JSONValue
        do {
            result = try await host.invokeRPC(pluginID: check.plugin, method: "tool/" + check.tool,
                                              params: .object(["artifact": .string(artifact.path)]))
        } catch {
            // Do not persist arbitrary plugin stderr or RPC payloads in chat history.
            throw PipelineError.validation("验收插件执行失败，请检查插件和权限")
        }
        guard case .object(let fields) = result, fields["passed"] == .bool(true) else {
            throw PipelineError.validation("交付物未通过验收")
        }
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
        try await validateVerifier(core: core, config: config)

        let (threadID, config) = try await ensureThread(core: core, config: config)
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
                threadID: runID,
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
            totalSteps: allSteps.count + (config.verify == nil ? 0 : 1),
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
        let saved = try RitaJSON.makeDecoder().decode(PipelineConfig.self, from: specData)
        _ = try validate(saved)
        let (_, config) = try await ensureThread(core: core, config: saved, existingID: record.threadID)
        try await validateVerifier(core: core, config: config)
        try await core.store.retirePipelineSteps(runID)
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
        let config = try RitaJSON.makeDecoder().decode(PipelineConfig.self, from: Data(record.specJSON.utf8))
        _ = try validate(config)
        var verified: (head: String, artifact: String)?
        if let check = config.verify {
            let head = try core.worktreeManager.cleanHead(in: worktreePath, branch: branchName, artifact: check.artifact)
            verified = (head, check.artifact)
            try await verifyArtifact(check, core: core, config: config, directory: worktreePath)
            try Task.checkCancellation()
        }
        let result = try core.worktreeManager.mergeWorktree(
            repoPath: repoPath,
            worktreePath: worktreePath,
            branchName: branchName,
            removeAfterMerge: true, verified: verified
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
        let needsWriteLease = config.verify != nil || allSteps.dropFirst(startIndex).contains { $0.effectivePermission != .read }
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

            let stepRunID = record.id + ":" + UUID().uuidString
            let prompt = renderPrompt(step.prompt, website: config.website, previous: previous)
            do {
                try Task.checkCancellation()
                _ = try await core.insertRun(RunRecord(
                    id: stepRunID,
                    threadID: record.threadID,
                    targetKind: "engine",
                    targetID: step.engine.rawValue,
                    status: .running
                ))
                onEvent(PipelineEvent(
                    type: "start",
                    runID: record.id,
                    step: label,
                    engine: step.engine.rawValue,
                    model: step.model,
                    text: step.role,
                    unlimited: unlimited
                ))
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
                try Task.checkCancellation()
                var completed = record
                completed.lastOutput = result.output
                completed.currentStepIndex = index + 1
                completed.updatedAt = Date()
                try await core.store.completePipelineStep(completed, stepRunID: stepRunID)
                record = completed
                previous = result.output
                await core.publishRunCompletion(id: stepRunID, status: .completed)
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
                    runID: record.id, threadID: record.threadID,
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

        if let check = config.verify {
            let tool = "\(check.plugin).\(check.tool)"
            record.currentStepID = tool
            record.updatedAt = Date()
            try await core.store.updatePipelineRun(record, whileRunning: true)
            onEvent(PipelineEvent(type: "verify", runID: record.id, step: tool, text: check.artifact))
            do {
                try Task.checkCancellation()
                guard let execDir else { throw PipelineError.validation("缺少工作目录") }
                try await verifyArtifact(check, core: core, config: config, directory: execDir)
                try Task.checkCancellation()
            } catch {
                let cancelled = error is CancellationError || Task.isCancelled
                record.status = cancelled ? .cancelled : .needsHuman
                record.errorMessage = cancelled ? "已取消验收" : error.localizedDescription
                record.updatedAt = Date()
                let message = "\(tool) 未通过验收（\(check.artifact)）"
                if cancelled {
                    try await core.store.updatePipelineRun(record, whileRunning: true)
                } else {
                    try await core.store.saveVerification(record, message: message)
                }
                await publishEvent(core: core, record: record)
                onEvent(PipelineEvent(type: "error", runID: record.id, threadID: record.threadID, step: tool, error: record.errorMessage))
                throw cancelled ? PipelineError.cancelled : PipelineError.stepFailed(step: tool, message: error.localizedDescription)
            }
        }
        record.status = .completed
        record.currentStepIndex = record.totalSteps
        record.updatedAt = Date()
        if let check = config.verify {
            let message = "\(check.plugin).\(check.tool) 已通过验收（\(check.artifact)）"
            try await core.store.saveVerification(record, message: message)
            onEvent(PipelineEvent(type: "verified", runID: record.id, step: record.currentStepID, text: message))
        } else {
            try await core.store.updatePipelineRun(record, whileRunning: true)
        }
        await publishEvent(core: core, record: record)
        if let branch = record.branchName, let wt = record.worktreePath {
            onEvent(PipelineEvent(
                type: "merge_ready",
                runID: record.id,
                text: "\(branch) (\(wt))",
                unlimited: unlimited
            ))
        }
        onEvent(PipelineEvent(type: "done", runID: record.id, threadID: record.threadID, unlimited: unlimited))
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
                    case .phase, .plan, .activity, .workBuddyCredits: break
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

    private static func ensureThread(core: RitaRuntimeCore, config: PipelineConfig,
                                     existingID: String? = nil) async throws -> (String, PipelineConfig) {
        let projects = try await core.listProjects()
        let requested = existingID ?? config.threadID
        let dir: String
        if let requested {
            guard let thread = try await core.store.listThreads(threadID: requested).first,
                  let project = projects.first(where: { $0.id == thread.projectID }) else {
                throw PipelineError.validation("找不到指定的会话或项目")
            }
            dir = project.rootPath
            if let path = config.workingDirectory,
               URL(fileURLWithPath: path).standardizedFileURL.path != URL(fileURLWithPath: dir).standardizedFileURL.path {
                throw PipelineError.validation("会话不属于当前工作区")
            }
        } else {
            dir = config.workingDirectory ?? FileManager.default.currentDirectoryPath
        }
        let root = URL(fileURLWithPath: dir).standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw PipelineError.validation("工作目录不存在")
        }
        let resolved = PipelineConfig(name: config.name, workingDirectory: root, isolation: config.isolation,
                                      website: config.website, threadID: requested, evaluator: config.evaluator,
                                      verify: config.verify, steps: config.steps)
        if let requested { return (requested, resolved) }
        let project: ProjectRecord
        if let existing = projects.first(where: { $0.rootPath == root }) {
            project = existing
        } else {
            let name = URL(fileURLWithPath: dir).lastPathComponent
            project = try await core.createProject(
                CreateProjectRequest(name: name.isEmpty ? "Pipeline" : name, rootPath: root)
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
        return (thread.id, resolved)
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
