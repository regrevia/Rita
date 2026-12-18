import Foundation
import Darwin
import RitaProtocol
import RitaRuntime

@main
struct RitaCLIMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            return
        }

        do {
            let core = try RitaRuntimeCore(config: .fromEnvironment())
            switch command {
            case "agents", "engines":
                try await cmdAgents(core: core)
            case "quota":
                try await cmdQuota(core: core)
            case "chat":
                try await cmdChat(core: core, args: Array(args.dropFirst()))
            case "run", "pipeline":
                try await cmdPipeline(core: core, args: Array(args.dropFirst()))
            case "secret":
                try await cmdSecret(core: core, args: Array(args.dropFirst()))
            case "plugins":
                try await cmdPlugins(core: core, args: Array(args.dropFirst()))
            case "state":
                try await cmdState(core: core, args: Array(args.dropFirst()))
            case "worktree":
                try await cmdWorktree(core: core, args: Array(args.dropFirst()))
            case "serve":
                try await cmdServe(core: core)
            case "web":
                try await cmdWeb(core: core, args: Array(args.dropFirst()))
            case "-h", "--help", "help":
                printUsage()
            default:
                fputs("未知命令: \(command)\n\n", stderr)
                printUsage()
                Darwin.exit(1)
            }
        } catch {
            fputs("错误: \(error.localizedDescription)\n", stderr)
            Darwin.exit(1)
        }
    }

    // MARK: - Subcommands

    private static func cmdAgents(core: RitaRuntimeCore) async throws {
        let records = try await core.probeEngines()
        for rec in records {
            let dot = (rec.status == .ready) ? "●" : "○"
            let ver = rec.version ?? rec.status.rawValue
            let mode = (rec.id == .codex && rec.codexChannelMode == .officialChatGPTViaCustom) ? " [ccswitch]" : ""
            print("\(dot) \(rec.displayName.padding(toLength: 18, withPad: " ", startingAt: 0)) \(ver)\(mode)")
        }
    }

    private static func cmdQuota(core: RitaRuntimeCore) async throws {
        let quotas = try await core.fetchLiveQuotas()
        if quotas.isEmpty {
            print("暂无可读取的实时额度")
            return
        }
        for q in quotas {
            let pct = Int((q.remainingRatio * 100).rounded())
            let account = q.accountLabel.map { " (\($0))" } ?? ""
            let reset = q.formattedResetCountdown.map { " · \($0)" } ?? ""
            print("\(q.engineID.displayName)\(account): \(pct)%\(reset)")
        }
    }

    private static func cmdChat(core: RitaRuntimeCore, args: [String]) async throws {
        var engine: EngineID = .claude
        var model: String? = nil
        var threadIDArg: String? = nil
        var workdir: String = FileManager.default.currentDirectoryPath
        var promptParts: [String] = []

        var i = 0
        while i < args.count {
            let arg = args[i]
            if (arg == "-e" || arg == "--engine") && i + 1 < args.count {
                if let parsed = EngineID(rawValue: args[i + 1].lowercased()) {
                    engine = parsed
                }
                i += 2
            } else if (arg == "-m" || arg == "--model") && i + 1 < args.count {
                model = args[i + 1]
                i += 2
            } else if (arg == "-t" || arg == "--thread") && i + 1 < args.count {
                threadIDArg = args[i + 1]
                i += 2
            } else if (arg == "-C" || arg == "--dir") && i + 1 < args.count {
                workdir = args[i + 1]
                i += 2
            } else {
                promptParts.append(arg)
                i += 1
            }
        }

        let prompt = promptParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            fputs("用法: rita chat [-e codex|claude|antigravity|dsh|workbuddy] [-m model] [-t thread_id] \"<prompt>\"\n", stderr)
            Darwin.exit(1)
        }

        // Resolve or register project & thread in shared SQLite WAL so Rita.app and CLI share history & sessions
        let projects = try await core.listProjects()
        let project: ProjectRecord
        if let existing = projects.first(where: { $0.rootPath == workdir }) {
            project = existing
        } else {
            let name = URL(fileURLWithPath: workdir).lastPathComponent
            project = try await core.createProject(CreateProjectRequest(name: name, rootPath: workdir))
        }

        let allThreads = try await core.listThreads(projectID: project.id)
        let thread: ThreadRecord
        if let requestedID = threadIDArg, let found = allThreads.first(where: { $0.id == requestedID }) {
            thread = found
        } else if let requestedID = threadIDArg {
            thread = try await core.store.createThread(
                ThreadRecord(id: requestedID, projectID: project.id, title: String(prompt.prefix(32)), engineID: engine)
            )
        } else {
            thread = try await core.createThread(
                CreateThreadRequest(projectID: project.id, title: String(prompt.prefix(32)), engineID: engine)
            )
            fputs("[thread: \(thread.id)]\n", stderr)
        }

        let priorMessages = try await core.listMessages(threadID: thread.id)
            .map { (id: $0.id, author: $0.role == .user ? "你" : engine.displayName, content: $0.content) }

        let userMsg = MessageRecord(threadID: thread.id, role: .user, content: prompt)
        _ = try await core.insertMessage(userMsg)

        let runID = UUID().uuidString
        _ = try await core.insertRun(RunRecord(
            id: runID,
            threadID: thread.id,
            targetKind: "engine",
            targetID: engine.rawValue,
            status: .running
        ))

        let participantKey = "engine:\(engine.rawValue)"
        let existingBinding = try? await core.getSessionBinding(threadID: thread.id, participantKey: participantKey)
        let effectivePrompt = RitaRuntimeCore.buildDeltaPrompt(
            prompt: prompt,
            priorMessages: priorMessages,
            lastSyncedMessageID: existingBinding?.lastSyncedMessageID
        )

        var accumulated = ""
        var capturedSessionID = existingBinding?.externalSessionID

        do {
            let stream = await core.streamEngineEvents(
                engine: engine,
                prompt: effectivePrompt,
                workingDirectory: workdir,
                resumeSessionID: existingBinding?.externalSessionID,
                model: model,
                waiting: { waiting in
                    if waiting { FileHandle.standardError.write(Data("等待工作区空闲…\n".utf8)) }
                }
            )
            for try await event in stream {
                switch event {
                case .text(let chunk):
                    accumulated.append(chunk)
                    FileHandle.standardOutput.write(Data(chunk.utf8))
                    fflush(stdout)
                case .error(let msg):
                    try? await core.finishRun(id: runID, status: .failed, exitCode: 1, errorMessage: msg)
                    fputs("\n错误: \(msg)\n", stderr)
                    Darwin.exit(1)
                case .sessionID(let sid):
                    capturedSessionID = sid
                }
            }
            print("")

            let assistantMsgID = UUID().uuidString
            var persistedAssistantID: String? = nil
            if !accumulated.isEmpty {
                _ = try await core.insertMessage(MessageRecord(
                    id: assistantMsgID,
                    threadID: thread.id,
                    role: .assistant,
                    content: accumulated,
                    runID: runID
                ))
                persistedAssistantID = assistantMsgID
            }
            // Ghost Watermark Fix: only record an actually persisted message ID
            let realSyncedID = persistedAssistantID ?? userMsg.id
            if let sid = capturedSessionID, !sid.isEmpty {
                try? await core.saveSessionBinding(
                    threadID: thread.id,
                    binding: ThreadSessionBinding(
                        participantKey: participantKey,
                        externalSessionID: sid,
                        lastSyncedMessageID: realSyncedID,
                        worktreePath: workdir
                    )
                )
            }
            try? await core.finishRun(id: runID, status: .completed, exitCode: 0, errorMessage: nil)

            // If Rita.app is running, notify its local UDS server so the desktop UI refreshes immediately
            notifyRunningRuntimeIfPresent(dataDir: await core.config.dataDir, threadID: thread.id)
        } catch {
            try? await core.finishRun(id: runID, status: .failed, exitCode: 1, errorMessage: error.localizedDescription)
            throw error
        }
    }

    // MARK: - Agent pipeline CLI

    private struct PipelineStep: Codable, Sendable {
        let id: String?
        let engine: EngineID
        let model: String?
        let role: String?
        let prompt: String
        let timeoutSeconds: Int?
    }

    private struct PipelineConfig: Codable, Sendable {
        let name: String?
        let workingDirectory: String?
        let website: String?
        let threadID: String?
        let evaluator: PipelineStep?
        let steps: [PipelineStep]
    }

    private struct PipelineStepResult: Sendable {
        let output: String
        let sessionID: String?
    }

    private struct PipelineEvent: Encodable {
        let type: String
        let step: String?
        let engine: String?
        let model: String?
        let text: String?
        let unlimited: Bool?
        let error: String?
    }

    private static func cmdPipeline(core: RitaRuntimeCore, args: [String]) async throws {
        var configPath: String?
        var unlimited = false
        var json = false
        var validateOnly = false
        var websiteOverride: String?
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--config", "-f":
                guard i + 1 < args.count else { throw CLIError("缺少 --config 文件") }
                configPath = args[i + 1]; i += 2
            case "--unlimited": unlimited = true; i += 1
            case "--json": json = true; i += 1
            case "--website":
                guard i + 1 < args.count else { throw CLIError("缺少 --website 地址") }
                websiteOverride = args[i + 1]; i += 2
            case "validate": validateOnly = true; i += 1
            default: i += 1
            }
        }
        guard let configPath else { throw CLIError("用法: rita run --config pipeline.json [--unlimited] [--json]") }
        let url = URL(fileURLWithPath: (configPath as NSString).expandingTildeInPath)
        var config = try RitaJSON.makeDecoder().decode(PipelineConfig.self, from: Data(contentsOf: url))
        if let websiteOverride {
            config = PipelineConfig(name: config.name, workingDirectory: config.workingDirectory,
                                    website: websiteOverride, threadID: config.threadID,
                                    evaluator: config.evaluator, steps: config.steps)
        }
        try validatePipeline(config)
        if validateOnly {
            emitPipeline(PipelineEvent(type: "valid", step: nil, engine: nil, model: nil,
                                       text: config.name ?? "Rita pipeline", unlimited: unlimited, error: nil), json: json)
            return
        }
        emitPipeline(PipelineEvent(type: "ready", step: nil, engine: nil, model: nil,
                                   text: config.name ?? "Rita pipeline", unlimited: unlimited, error: nil), json: json)
        if let website = config.website {
            emitPipeline(PipelineEvent(type: "context", step: nil, engine: nil, model: nil,
                                       text: "网站: \(website)", unlimited: unlimited, error: nil), json: json)
        }

        var previous = ""
        for (index, step) in (config.steps + (config.evaluator.map { [$0] } ?? [])).enumerated() {
            let label = step.id ?? "step-\(index + 1)"
            let prompt = renderPipelinePrompt(step.prompt, website: config.website, previous: previous)
            emitPipeline(PipelineEvent(type: "start", step: label, engine: step.engine.rawValue,
                                       model: step.model, text: step.role, unlimited: unlimited, error: nil), json: json)
            do {
                let result = try await runPipelineStep(core: core, step: step, label: label, prompt: prompt,
                                                       workingDirectory: config.workingDirectory, unlimited: unlimited, json: json)
                previous = result.output
            } catch {
                emitPipeline(PipelineEvent(type: "error", step: label, engine: step.engine.rawValue,
                                           model: step.model, text: nil, unlimited: unlimited,
                                           error: error.localizedDescription), json: json)
                throw error
            }
            emitPipeline(PipelineEvent(type: "complete", step: label, engine: step.engine.rawValue,
                                       model: step.model, text: previous, unlimited: unlimited, error: nil), json: json)
        }
        emitPipeline(PipelineEvent(type: "done", step: nil, engine: nil, model: nil,
                                   text: nil, unlimited: unlimited, error: nil), json: json)
    }

    private static func runPipelineStep(
        core: RitaRuntimeCore,
        step: PipelineStep,
        label: String,
        prompt: String,
        workingDirectory: String?,
        unlimited: Bool,
        json: Bool
    ) async throws -> PipelineStepResult {
        let timeout = step.timeoutSeconds ?? (unlimited ? 1_800 : 180)
        return try await withThrowingTaskGroup(of: PipelineStepResult.self) { group in
            group.addTask {
                let stream = await core.streamEngineEvents(
                    engine: step.engine,
                    prompt: prompt,
                    workingDirectory: workingDirectory,
                    resumeSessionID: nil,
                    model: step.model,
                    permissionMode: step.role?.lowercased().contains("review") == true ? .ask : .acceptEdits
                )
                var output = ""
                var sessionID: String?
                for try await event in stream {
                    try Task.checkCancellation()
                    switch event {
                    case .text(let chunk):
                        output.append(chunk)
                        if output.utf8.count > 1_048_576 { throw CLIError("步骤输出超过 1 MiB") }
                        emitPipeline(PipelineEvent(type: "delta", step: label, engine: step.engine.rawValue,
                                                   model: step.model, text: chunk, unlimited: nil, error: nil), json: json)
                    case .error(let message): throw CLIError(message)
                    case .sessionID(let sid): sessionID = sid
                    }
                }
                return PipelineStepResult(output: output, sessionID: sessionID)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw CLIError("步骤 (label) 超时（(timeout)s）")
            }
            guard let result = try await group.next() else { throw CLIError("步骤 (label) 未产生结果") }
            group.cancelAll()
            return result
        }
    }

    private static func validatePipeline(_ config: PipelineConfig) throws {
        guard !config.steps.isEmpty else { throw CLIError("steps 不能为空") }
        guard config.steps.count + (config.evaluator == nil ? 0 : 1) <= 32 else {
            throw CLIError("步骤最多 32 个")
        }
        if let site = config.website, let url = URL(string: site), ["http", "https"].contains(url.scheme?.lowercased()) == false {
            throw CLIError("website 只支持 http 或 https")
        }
        for step in config.steps + (config.evaluator.map { [$0] } ?? []) {
            guard !step.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CLIError("步骤 prompt 不能为空") }
            if let timeout = step.timeoutSeconds, !(5...3600).contains(timeout) { throw CLIError("timeoutSeconds 必须在 5 到 3600 之间") }
        }
    }

    private static func renderPipelinePrompt(_ prompt: String, website: String?, previous: String) -> String {
        var value = prompt.replacingOccurrences(of: "${previous}", with: String(previous.suffix(16_000)))
        if let website { value += "\n\n目标网站：\(website)" }
        return value
    }

    private static func emitPipeline(_ event: PipelineEvent, json: Bool) {
        if json, let data = try? RitaJSON.makeEncoder().encode(event), let line = String(data: data, encoding: .utf8) {
            print(line); fflush(stdout)
        } else if event.type == "delta", let text = event.text {
            FileHandle.standardOutput.write(Data(text.utf8)); fflush(stdout)
        } else if let text = event.text {
            print("[\(event.type)] \(text)")
        } else if let error = event.error {
            fputs("[error] \(error)\n", stderr)
        }
    }

    private struct CLIError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static func notifyRunningRuntimeIfPresent(dataDir: URL, threadID: String) {
        guard let hs = LocalServer.discoverRunningRuntime(dataDir: dataDir),
              let sock = hs.socket else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        proc.arguments = [
            "-sS", "-m", "1", "-X", "POST",
            "--unix-socket", sock,
            "-H", "Authorization: Bearer \(hs.token)",
            "http://localhost/v1/events/notify?thread_id=\(threadID)"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    private static func cmdSecret(core: RitaRuntimeCore, args: [String]) async throws {
        guard let sub = args.first else {
            fputs("用法: rita secret bind --ref <name> [--kind api-key|webhook|token]\n", stderr)
            fputs("      rita secret delete --ref <name>\n", stderr)
            Darwin.exit(1)
        }

        let rest = Array(args.dropFirst())
        var ref: String? = nil
        var kindStr = "api-key"
        var i = 0
        while i < rest.count {
            if rest[i] == "--ref" && i + 1 < rest.count {
                ref = rest[i + 1]
                i += 2
            } else if rest[i] == "--kind" && i + 1 < rest.count {
                kindStr = rest[i + 1]
                i += 2
            } else {
                i += 1
            }
        }

        guard let ref, !ref.isEmpty else {
            fputs("缺少 --ref 参数（严禁在命令行中传入密钥原文）\n", stderr)
            Darwin.exit(1)
        }

        switch sub {
        case "bind":
            let kind: SecretBroker.SecretPromptKind
            switch kindStr {
            case "webhook": kind = .webhookURL
            case "token": kind = .accessToken
            default: kind = .apiKey
            }
            let receipt = try await core.secretBroker.bindFromHiddenPrompt(reference: ref, kind: kind)
            let data = try RitaJSON.makeEncoder(prettyPrinted: true).encode(receipt)
            if let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        case "delete":
            try await core.secretBroker.deleteSecret(reference: ref)
            print("{\"ok\":true,\"deleted\":\"\(ref)\"}")
        default:
            fputs("未知 secret 子命令: \(sub)\n", stderr)
            Darwin.exit(1)
        }
    }

    private static func cmdPlugins(core: RitaRuntimeCore, args: [String]) async throws {
        let sub = args.first ?? "list"
        let cwd = FileManager.default.currentDirectoryPath
        _ = await core.discoverPlugins(projectRoot: cwd)

        switch sub {
        case "list":
            let plugins = await core.listPlugins()
            let conflicts = await core.pluginHost.activeConflicts()
            if plugins.isEmpty {
                print("未发现已安装插件（扫描 ~/.config/rita/plugins 与当前项目 plugins/）")
                return
            }
            for p in plugins {
                let status = p.enabled ? "启用" : "禁用"
                let slots = [
                    p.manifest.sidebarItems.isEmpty ? nil : "sidebar(\(p.manifest.sidebarItems.count))",
                    p.manifest.inspectorPanels.isEmpty ? nil : "inspector(\(p.manifest.inspectorPanels.count))",
                    p.manifest.tools.isEmpty ? nil : "tools(\(p.manifest.tools.count))",
                    p.manifest.hooks.isEmpty ? nil : "hooks(\(p.manifest.hooks.count))"
                ].compactMap { $0 }.joined(separator: ", ")
                print("[\(status)] \(p.manifest.id) (\(p.manifest.name) v\(p.manifest.version))\(slots.isEmpty ? "" : "  [\(slots)]")")
            }
            if !conflicts.isEmpty {
                print("\n冲突与兼容性提示（\(conflicts.count)）：")
                for c in conflicts {
                    print("  [\(c.severity.uppercased())] \(c.message) -> \(c.resolution)")
                }
            }
        case "check":
            guard args.count >= 2 else {
                fputs("用法: rita plugins check <local_plugin_dir>\n", stderr)
                Darwin.exit(1)
            }
            let report = try await core.pluginInstaller.checkLocal(path: args[1])
            print("静态预检：\(report.pluginName) (\(report.pluginID) v\(report.version))")
            if report.conflicts.isEmpty {
                print("✅ 未发现冲突或兼容性问题，可安全安装。")
            } else {
                for c in report.conflicts {
                    print("[\(c.severity.uppercased())] \(c.message)")
                    print("  处理建议：\(c.resolution)")
                }
            }
        case "install":
            guard args.count >= 2 else {
                fputs("用法: rita plugins install <local_dir | owner/repo | git_url>\n", stderr)
                Darwin.exit(1)
            }
            let result = try await core.pluginInstaller.install(source: args[1], projectRoot: cwd)
            print("✅ 已安装插件：\(result.plugin.manifest.name) (\(result.plugin.id) v\(result.plugin.manifest.version))")
            print("   路径：\(result.installedPath)")
            for c in result.report.conflicts {
                print("   [\(c.severity.uppercased())] \(c.message) -> \(c.resolution)")
            }
        case "uninstall":
            guard args.count >= 2 else {
                fputs("用法: rita plugins uninstall <plugin_id>\n", stderr)
                Darwin.exit(1)
            }
            try await core.pluginInstaller.uninstall(id: args[1], projectRoot: cwd)
            print("已卸载插件：\(args[1])")
        case "enable", "disable":
            guard args.count >= 2 else {
                fputs("用法: rita plugins \(sub) <plugin_id>\n", stderr)
                Darwin.exit(1)
            }
            let updated = try await core.setPluginEnabled(id: args[1], enabled: sub == "enable")
            print("已\(updated.enabled ? "启用" : "禁用")插件: \(updated.id)")
        default:
            fputs("未知 plugins 子命令: \(sub)（支持 list|check|install|uninstall|enable|disable）\n", stderr)
            Darwin.exit(1)
        }
    }

    private static func cmdState(core: RitaRuntimeCore, args: [String]) async throws {
        let sub = args.first ?? "dump"
        let config = await core.config

        switch sub {
        case "schema":
            // N9: Machine-readable capability map with paths, writability, reject codes, and minimal valid patch
            print("""
            {
              "schema_version": 1,
              "contract": "patch-only; never deletes projects, threads, or messages",
              "endpoints": {
                "dump": "GET /v1/state?fields=...&since_revision=N",
                "patch": "POST /v1/state/patch?dry_run=1",
                "undo": "POST /v1/state/undo",
                "delete": "POST /v1/state/delete (requires confirmed: true)",
                "lease": "POST /v1/state/lease | DELETE /v1/state/lease",
                "audit": "GET /v1/state/audit?limit=20"
              },
              "fields": [
                {"path": "schema_version", "writable": "required_in_patch", "reject_code": 409, "note": "must equal 1"},
                {"path": "base_revision", "writable": "required_in_patch", "reject_code": 409, "note": "optimistic lock"},
                {"path": "add_projects", "writable": true, "reject_code": 422, "note": "existing dir; never / or ~"},
                {"path": "update_threads", "writable": true, "reject_code": 422, "note": "title & pinned (single truth)"},
                {"path": "collapsed_project_ids", "writable": true, "reject_code": 422},
                {"path": "project_models", "writable": true, "reject_code": 422, "note": "JSON merge patch"},
                {"path": "bot_aliases", "writable": true, "reject_code": 422, "note": "JSON merge patch"},
                {"path": "agent_avatars", "writable": true, "reject_code": 422, "note": "JSON merge patch"},
                {"path": "disable_plugins", "writable": true, "reject_code": 422, "note": "disable-only"},
                {"path": "extra", "writable": true, "reject_code": 422, "note": "plugin extension namespace"},
                {"path": "pinned_thread_ids", "writable": false, "reject_code": 422, "note": "derived; use update_threads[].pinned"},
                {"path": "api_bots", "writable": false, "reject_code": 422, "note": "read-only security boundary"},
                {"path": "enable_plugins", "writable": false, "reject_code": 422, "note": "human opt-in required"},
                {"path": "delete_projects", "writable": false, "reject_code": 422, "note": "use POST /v1/state/delete"}
              ],
              "minimal_valid_patch": {
                "schema_version": 1,
                "base_revision": 1,
                "project_models": {"<project_id>::engine:codex": "gpt-5.4"}
              }
            }
            """)

        case "dump":
            let rest = Array(args.dropFirst())
            var fieldsParam: String?
            var sinceParam: Int64?
            var idx = 0
            while idx < rest.count {
                if rest[idx] == "--fields" && idx + 1 < rest.count {
                    fieldsParam = rest[idx + 1]; idx += 2
                } else if rest[idx] == "--since-revision" && idx + 1 < rest.count {
                    sinceParam = Int64(rest[idx + 1]); idx += 2
                } else {
                    idx += 1
                }
            }
            var qs: [String] = []
            if let f = fieldsParam { qs.append("fields=\(f)") }
            if let s = sinceParam { qs.append("since_revision=\(s)") }
            let path = qs.isEmpty ? "/v1/state" : "/v1/state?\(qs.joined(separator: "&"))"

            if let live = sendUDSRequest(config: config, method: "GET", path: path, body: nil) {
                if live.status >= 400 {
                    fputs("状态读取失败 (HTTP \(live.status)): \(live.body)\n", stderr)
                    Darwin.exit(1)
                }
                print(live.body)
                return
            }
            if fieldsParam != nil || sinceParam != nil {
                let fieldSet = fieldsParam.map { Set($0.split(separator: ",").map(String.init)) }
                let scoped = try await core.dumpWorkspaceStateScoped(fields: fieldSet, sinceRevision: sinceParam)
                let data = try RitaJSON.makeEncoder(prettyPrinted: true).encode(scoped)
                if let text = String(data: data, encoding: .utf8) { print(text) }
            } else {
                let state = try await core.dumpWorkspaceState()
                let data = try RitaJSON.makeEncoder(prettyPrinted: true).encode(state)
                if let text = String(data: data, encoding: .utf8) { print(text) }
            }

        case "patch":
            let rest = Array(args.dropFirst())
            let dryRun = rest.contains("--dry-run")
            let fileArg = rest.first { !$0.hasPrefix("-") || $0 == "-" }
            let rawData: Data
            if let fileArg, fileArg != "-" {
                rawData = try Data(contentsOf: URL(fileURLWithPath: (fileArg as NSString).expandingTildeInPath))
            } else {
                rawData = FileHandle.standardInput.readDataToEndOfFile()
            }

            let udsPath = dryRun ? "/v1/state/patch?dry_run=1" : "/v1/state/patch"
            if let live = sendUDSRequest(config: config, method: "POST", path: udsPath, body: rawData) {
                if live.status >= 400 {
                    fputs("状态提交被拒绝 (HTTP \(live.status)): \(live.body)\n", stderr)
                    Darwin.exit(1)
                }
                print(live.body)
                return
            }

            let result = try await core.applyWorkspaceStatePatch(rawPatchJSON: rawData, dryRun: dryRun, actor: "cli")
            let data = try RitaJSON.makeEncoder(prettyPrinted: true).encode(result)
            if let text = String(data: data, encoding: .utf8) { print(text) }

        case "undo":
            if let live = sendUDSRequest(config: config, method: "POST", path: "/v1/state/undo", body: Data()) {
                if live.status >= 400 {
                    fputs("撤回失败 (HTTP \(live.status)): \(live.body)\n", stderr)
                    Darwin.exit(1)
                }
                print(live.body)
                return
            }
            let result = try await core.undoWorkspaceState(actor: "cli")
            let data = try RitaJSON.makeEncoder(prettyPrinted: true).encode(result)
            if let text = String(data: data, encoding: .utf8) { print(text) }

        case "delete":
            let rest = Array(args.dropFirst())
            var kind = ""
            var targetID = ""
            let confirmed = rest.contains("--confirm")
            var idx = 0
            while idx < rest.count {
                if rest[idx] == "--kind" && idx + 1 < rest.count { kind = rest[idx + 1]; idx += 2 }
                else if rest[idx] == "--id" && idx + 1 < rest.count { targetID = rest[idx + 1]; idx += 2 }
                else { idx += 1 }
            }
            let req = WorkspaceDeleteRequest(kind: kind, id: targetID, confirmed: confirmed, actor: "cli")
            let reqData = try RitaJSON.makeEncoder().encode(req)
            if let live = sendUDSRequest(config: config, method: "POST", path: "/v1/state/delete", body: reqData) {
                if live.status >= 400 {
                    fputs("删除被拒绝 (HTTP \(live.status)): \(live.body)\n", stderr)
                    Darwin.exit(1)
                }
                print(live.body)
                return
            }
            let result = try await core.deleteWorkspaceEntity(kind: kind, id: targetID, confirmed: confirmed, actor: "cli")
            let data = try RitaJSON.makeEncoder(prettyPrinted: true).encode(result)
            if let text = String(data: data, encoding: .utf8) { print(text) }

        case "lease":
            let rest = Array(args.dropFirst())
            var holder = "agent"
            var ttl = 60
            var idx = 0
            while idx < rest.count {
                if rest[idx] == "--holder" && idx + 1 < rest.count { holder = rest[idx + 1]; idx += 2 }
                else if rest[idx] == "--ttl" && idx + 1 < rest.count { ttl = Int(rest[idx + 1]) ?? 60; idx += 2 }
                else { idx += 1 }
            }
            let reqData = try RitaJSON.makeEncoder().encode(WorkspaceLeaseRequest(holder: holder, ttlSeconds: ttl))
            if let live = sendUDSRequest(config: config, method: "POST", path: "/v1/state/lease", body: reqData) {
                print(live.body)
                return
            }
            let lease = try await core.acquireStateLease(holder: holder, ttlSeconds: ttl)
            let data = try RitaJSON.makeEncoder(prettyPrinted: true).encode(lease)
            if let text = String(data: data, encoding: .utf8) { print(text) }

        case "audit":
            let rest = Array(args.dropFirst())
            var limit = 20
            if let i = rest.firstIndex(of: "--limit"), i + 1 < rest.count {
                limit = Int(rest[i + 1]) ?? 20
            }
            if let live = sendUDSRequest(config: config, method: "GET", path: "/v1/state/audit?limit=\(limit)", body: nil) {
                print(live.body)
                return
            }
            let entries = try await core.listStateAudit(limit: limit)
            let data = try RitaJSON.makeEncoder(prettyPrinted: true).encode(entries)
            if let text = String(data: data, encoding: .utf8) { print(text) }

        default:
            fputs("未知 state 子命令: \(sub)（支持 schema|dump|patch|undo|delete|lease|audit）\n", stderr)
            Darwin.exit(1)
        }
    }

    /// Sends an authenticated HTTP/1.1 request over Rita.app's live UDS 0600 socket when available,
    /// ensuring CLI state patches go through Rita.app's in-process runtime and trigger instant UI refresh.
    private static func sendUDSRequest(
        config: RuntimeConfig,
        method: String,
        path: String,
        body: Data?
    ) -> (status: Int, body: String)? {
        let runtimeFileURL = config.dataDir.appendingPathComponent("runtime.json")
        guard let runtimeData = try? Data(contentsOf: runtimeFileURL),
              let handshake = try? RitaJSON.makeDecoder().decode(RuntimeHandshake.self, from: runtimeData),
              let socketPath = handshake.socket else {
            return nil
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: pathBytes.count + 1) { dst in
                for i in 0..<pathBytes.count { dst[i] = pathBytes[i] }
                dst[pathBytes.count] = 0
            }
        }
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else { return nil }

        let bodyData = body ?? Data()
        var header = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(handshake.token)\r\nConnection: close\r\n"
        if !bodyData.isEmpty {
            header += "Content-Type: application/json\r\nContent-Length: \(bodyData.count)\r\n"
        }
        header += "\r\n"

        var payload = Data(header.utf8)
        payload.append(bodyData)
        payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var total = 0
            while total < payload.count {
                let n = Darwin.write(fd, base.advanced(by: total), payload.count - total)
                if n <= 0 { break }
                total += n
            }
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            responseData.append(contentsOf: buf[0..<n])
        }
        guard let rawResp = String(data: responseData, encoding: .utf8),
              let splitRange = rawResp.range(of: "\r\n\r\n") else {
            return nil
        }
        let headerPart = String(rawResp[..<splitRange.lowerBound])
        let bodyPart = String(rawResp[splitRange.upperBound...])
        let firstLine = headerPart.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let status = parts.count >= 2 ? (Int(parts[1]) ?? 500) : 500
        return (status, bodyPart)
    }

    private static func cmdWorktree(core: RitaRuntimeCore, args: [String]) async throws {
        let sub = args.first ?? "list"
        let cwd = FileManager.default.currentDirectoryPath

        switch sub {
        case "list":
            let items = try await core.listWorktrees(repoPath: cwd)
            for item in items {
                let tag = item.isMain ? "[主仓库]" : "[隔离]"
                print("\(tag) \(item.branch ?? "detached")  \(item.path)")
            }
        case "create":
            let threadID = args.count >= 2 ? args[1] : UUID().uuidString
            let info = try await core.createWorktree(repoPath: cwd, threadID: threadID)
            print("已创建隔离 Worktree: \(info.branch ?? "") -> \(info.path)")
        case "remove":
            let force = args.contains("--force")
            let target = args.dropFirst().first { !$0.hasPrefix("-") }
            guard let worktreePath = target else {
                fputs("用法: rita worktree remove <worktree_path> [--force]\n", stderr)
                Darwin.exit(1)
            }
            try await core.removeWorktree(repoPath: cwd, worktreePath: worktreePath, force: force)
            print("已清理 Worktree: \(worktreePath)")
        default:
            fputs("未知 worktree 子命令: \(sub)\n", stderr)
            Darwin.exit(1)
        }
    }

    private static func cmdServe(core: RitaRuntimeCore) async throws {
        _ = try await core.probeEngines()
        let server = LocalServer(core: core, config: await core.config)
        let handshake = try server.start()
        let data = try RitaJSON.makeEncoder().encode(handshake)
        if let line = String(data: data, encoding: .utf8) {
            print(line)
            fflush(stdout)
        }
        try await Task.sleep(for: .seconds(60 * 60 * 24 * 365))
    }

    private static func cmdWeb(core: RitaRuntimeCore, args: [String]) async throws {
        var port = 4789
        var host = "127.0.0.1"
        var i = 0
        while i < args.count {
            if (args[i] == "--port" || args[i] == "-p") && i + 1 < args.count {
                port = Int(args[i + 1]) ?? 4789
                i += 2
            } else if args[i] == "--host" && i + 1 < args.count {
                let candidate = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate == "127.0.0.1" || candidate == "localhost" {
                    host = "127.0.0.1"
                } else {
                    fputs("安全限制：rita web 仅允许绑定本机回环地址 127.0.0.1\n", stderr)
                    Darwin.exit(1)
                }
                i += 2
            } else {
                i += 1
            }
        }

        _ = try? await core.probeEngines()
        let baseConfig = await core.config
        let webConfig = RuntimeConfig(
            dataDir: baseConfig.dataDir,
            dbPath: baseConfig.dbPath,
            socketPath: nil, // Keep Rita.app's UDS socket untouched so Desktop + Web coexist cleanly
            tcpAddress: "\(host):\(port)",
            authToken: baseConfig.authToken,
            keychainService: baseConfig.keychainService
        )
        let server = LocalServer(core: core, config: webConfig)
        let handshake = try server.start()
        let addr = handshake.addr ?? "\(host):\(port)"
        print("Rita Web 已启动: http://\(addr)")
        fflush(stdout)
        try await Task.sleep(for: .seconds(60 * 60 * 24 * 365))
    }

    private static func printUsage() {
        print("""
        Rita CLI — 原生 macOS / 跨平台本地多 Agent 工作台命令行

        用法:
          rita agents                              探测并查看 5 大本地 Agent 状态
          rita quota                               查看实时额度与重置倒计时
          rita chat [-e <agent>] [-m <model>] "…"  流式对话（共享 SQLite WAL）
          rita run --config <file> [--unlimited] [--json]
                                                   执行多 Agent 流程，逐步传递结果
          rita secret bind --ref <name> [--kind api-key|webhook|token]
                                                   原生隐藏输入框绑定凭据到 Keychain
          rita secret delete --ref <name>          删除 Keychain 凭据
          rita plugins list|check|install|uninstall|enable|disable
                                                   管理本地 JSON-RPC 2.0 插件
          rita state schema|dump|patch|undo        权威工作台状态引擎（乐观锁 + 单事务 + 一键撤回）
          rita worktree list|create|remove         管理按需 Git Worktree 隔离分支
          rita serve                               启动本地 UDS / HTTP+SSE 控制面
          rita web [--port 4789]                   启动跨平台 Rita Web 工作台（macOS / Windows / Linux）
        """)
    }
}
