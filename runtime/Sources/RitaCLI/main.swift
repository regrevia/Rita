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

        if ["-h", "--help", "help"].contains(command) ||
            (args.count == 2 && ["-h", "--help"].contains(args[1])) {
            printUsage()
            return
        }

        do {
            if command == "browser" {
                let body = try JSONEncoder().encode(Array(args.dropFirst()))
                guard let response = RitaRelayClient.sendUDSRequest(config: .fromEnvironment(), method: "POST", path: "/v1/browser", body: body),
                      response.status == 200,
                      let result = try JSONDecoder().decode([String: String].self, from: Data(response.body.utf8))["result"] else {
                    fputs("请在当前群的侧栏浏览器允许 Agent 操作，检查页面是否就绪。\n", stderr)
                    Darwin.exit(1)
                }
                print(result)
                return
            }
            if command == "relay" {
                try await cmdRelay(Array(args.dropFirst()))
                return
            }
            let core = try RitaRuntimeCore(config: .fromEnvironment())
            try await core.recoverOrphanRuns()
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
            default:
                fputs("未知命令: \(command)\n\n", stderr)
                printUsage()
                Darwin.exit(1)
            }
        } catch let error as PipelineError {
            fputs("错误: \(error.localizedDescription)\n", stderr)
            Darwin.exit(error.exitCode)
        } catch {
            fputs("错误: \(error.localizedDescription)\n", stderr)
            Darwin.exit(1)
        }
    }

    private static func cmdRelay(_ args: [String]) async throws {
        func output(_ value: some Encodable) throws {
            print(String(decoding: try RitaJSON.makeEncoder().encode(value), as: UTF8.self))
        }
        if args == ["threads"] {
            let threads = try await RitaRelayClient().threads()
            return try output(threads.filter { ($0.botID ?? "").isEmpty && $0.worktreePath != "__direct_bot__" }
                .map { ["id": $0.id, "projectID": $0.projectID, "title": $0.title] })
        }
        if args.count == 2, args[0] == "plan" {
            guard let plan = RelayLifecycle.parseIntent(from: args[1]) else { throw RelayClientError.noPlan }
            return try output(plan)
        }
        if args.count == 3, args[0] == "start", !args[1].isEmpty {
            return try output(await RitaRelayClient().start(threadID: args[1], prompt: args[2]))
        }
        guard args.count >= 2, !args[1].isEmpty,
              (args[0] == "status" && args.count == 2) || (args[0] == "next" && args.count == 3) else {
            throw RelayClientError.usage
        }
        let client = RitaRelayClient()
        let snapshot: RelaySelection
        do {
            snapshot = try await client.status(threadID: args[1])
        } catch RelayClientError.conflict where args[0] == "status" {
            guard try await client.threads().contains(where: {
                $0.id == args[1] && ($0.botID ?? "").isEmpty && $0.worktreePath != "__direct_bot__"
            }) else { throw RelayClientError.conflict }
            return try output(["threadID": args[1], "status": "idle"])
        }
        if args[0] == "status" { return try output(snapshot) }
        let target = args[2].lowercased()
        let engine = EngineID(rawValue: target)
        guard target == "cancel" || engine != nil else { throw RelayClientError.usage }
        try output(await client.choose(engine, for: snapshot))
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
        var explicitEngine = false
        var readOnly = false
        var model: String? = nil
        var threadIDArg: String? = nil
        var workdir: String = FileManager.default.currentDirectoryPath
        var promptParts: [String] = []

        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--" {
                promptParts += args.dropFirst(i + 1)
                break
            }
            if promptParts.isEmpty && (arg == "--help" || arg == "-h") {
                printUsage()
                return
            }
            if ["-e", "--engine", "-m", "--model", "-t", "--thread", "-C", "--dir"].contains(arg) {
                guard i + 1 < args.count, !args[i+1].hasPrefix("-"),
                      !args[i+1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw PipelineError.validation("\(arg) 缺少有效参数")
                }
            }
            if promptParts.isEmpty && arg == "--read-only" {
                readOnly = true
                i += 1
            } else if (arg == "-e" || arg == "--engine") && i + 1 < args.count {
                guard let parsed = EngineID(rawValue: args[i + 1].lowercased()) else {
                    throw PipelineError.validation("未知 Agent")
                }
                engine = parsed
                explicitEngine = true
                i += 2
            } else if (arg == "-m" || arg == "--model") && i + 1 < args.count {
                model = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard model != "" else { throw PipelineError.validation("模型不能为空") }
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
            fputs("用法: rita chat [--read-only] [-e codex|claude|antigravity|dsh|workbuddy] [-m model] [-t thread_id] \"<prompt>\"\n", stderr)
            Darwin.exit(1)
        }

        readOnly = readOnly || BotPermissionMode.requiresReadOnly(prompt)
        let draft = try ChatPlugin(prompt)
        if readOnly && draft != nil { throw PipelineError.validation("只读讨论不能创建插件") }
        workdir = URL(fileURLWithPath: (workdir as NSString).expandingTildeInPath).standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workdir, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw PipelineError.validation("工作目录不可用")
        }
        // Resolve or register project & thread in shared SQLite WAL so Rita.app and CLI share history & sessions
        let projects = try await core.listProjects()
        let thread: ThreadRecord
        let found = threadIDArg == nil ? nil : try await core.store.listThreads(threadID: threadIDArg).first
        if let found {
            guard let project = projects.first(where: { $0.id == found.projectID }),
                  project.rootPath == workdir || found.worktreePath == workdir else {
                throw PipelineError.validation("会话不属于当前工作区，请用 -C 指定原项目或工作树")
            }
            thread = found
        } else {
            let project: ProjectRecord
            if let existing = projects.first(where: { $0.rootPath == workdir }) {
                project = existing
            } else {
                let name = URL(fileURLWithPath: workdir).lastPathComponent
                project = try await core.createProject(CreateProjectRequest(name: name, rootPath: workdir))
            }
            thread = try await core.store.createThread(ThreadRecord(id: threadIDArg ?? UUID().uuidString,
                projectID: project.id, title: String(prompt.prefix(32)), engineID: engine))
            if threadIDArg == nil { fputs("[thread: \(thread.id)]\n", stderr) }
        }

        if !explicitEngine {
            if thread.apiBotID != nil { throw PipelineError.validation("此会话使用 API Agent，请显式指定 CLI 引擎") }
            engine = thread.engineID ?? engine
        }
        if let path = thread.worktreePath, !path.isEmpty, path != "__direct_bot__" {
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw PipelineError.validation("会话工作树不可用")
            }
            workdir = path
        }
        let participantKey = "engine:\(engine.rawValue)"
        if model == nil { model = try await core.store.preferredModel(thread: thread, participant: participantKey) }
        if draft != nil { _ = await core.discoverPlugins(projectRoot: workdir) }
        let existingBinding = draft == nil && !readOnly ? try await core.getSessionBinding(threadID: thread.id, participantKey: participantKey)?
            .matching(model: model, directory: workdir) : nil
        let history = draft == nil ? try await core.store.chatHistory(threadID: thread.id, participant: participantKey) : []
        let userMsg = MessageRecord(threadID: thread.id, role: .user, content: prompt)
        let runID = UUID().uuidString
        try await core.store.startTurn(message: userMsg, run: RunRecord(
            id: runID,
            threadID: thread.id,
            targetKind: "engine",
            targetID: engine.rawValue,
            status: .running
        ))

        let config = await core.config
        defer { notifyRunningRuntimeIfPresent(config: config, threadID: thread.id) }
        let assistantMsgID = UUID().uuidString
        var accumulated = ""
        var capturedSessionID: String?
        do {
            if let draft {
                let (panel, message) = try await core.draftPlugin(draft, directory: workdir, engine: engine, model: model)
                accumulated = message
                print(String(decoding: try RitaJSON.makeEncoder().encode(panel), as: UTF8.self))
            } else {
                let stream = await core.chatEvents(threadID: thread.id, engine: engine, prompt: prompt,
                    history: history, binding: existingBinding, directory: workdir, model: model, readOnly: readOnly,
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
                        throw CLIError(msg)
                    case .phase, .plan, .activity, .workBuddyCredits: break
                    case .sessionID(let sid):
                        capturedSessionID = sid
                    }
                }
                print("")
            }

            try RitaRuntimeCore.requireChatReply(accumulated)
            _ = try await core.insertMessage(MessageRecord(
                id: assistantMsgID, threadID: thread.id, role: .assistant, content: accumulated, runID: runID
            ))
            if let sid = capturedSessionID, !sid.isEmpty {
                try? await core.saveSessionBinding(
                    threadID: thread.id,
                    binding: ThreadSessionBinding(
                        participantKey: participantKey,
                        externalSessionID: sid,
                        model: model,
                        lastSyncedMessageID: assistantMsgID,
                        worktreePath: workdir
                    )
                )
            }
            try? await core.finishRun(id: runID, status: .completed, exitCode: 0, errorMessage: nil)

        } catch {
            await core.failChat(threadID: thread.id, runID: runID, messageID: assistantMsgID, partial: accumulated, error: error)
            throw error
        }
    }

    // MARK: - Agent pipeline CLI

    private static func cmdPipeline(core: RitaRuntimeCore, args: [String]) async throws {
        let command = try PipelineCLICommand.parse(arguments: args)
        let runtime = await core.config
        @Sendable func report(_ event: PipelineEvent, json: Bool) {
            emitPipeline(event, json: json)
            if let threadID = event.threadID {
                notifyRunningRuntimeIfPresent(config: runtime, threadID: threadID)
            }
        }
        switch command {
        case .initSample(let outputPath):
            let url = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath)
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw PipelineError.validation("文件已存在：\(url.path)")
            }
            let sample = PipelineRunner.sampleConfigJSON(workingDirectory: FileManager.default.currentDirectoryPath)
            try Data(sample.utf8).write(to: url)
            print("已生成管线配置：\(url.path)")
            print("运行校验：rita run validate --config \(outputPath)")
            print("开始执行：rita run --config \(outputPath) --json")

        case .status(let runID, let json):
            let runs: [PipelineRunRecord]
            if let runID {
                guard let one = try await core.store.getPipelineRun(id: runID) else {
                    throw PipelineError.notFound(runID)
                }
                runs = [one]
            } else {
                runs = try await core.store.listPipelineRuns(limit: 10)
            }
            if json {
                let data = try RitaJSON.makeEncoder().encode(runs)
                if let str = String(data: data, encoding: .utf8) { print(str) }
            } else if runs.isEmpty {
                print("暂无管线运行记录。")
            } else {
                for r in runs {
                    let branch = r.branchName.map { " [\($0)]" } ?? ""
                    print("\(r.id)  \(r.status.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0))  \(r.currentStepIndex)/\(r.totalSteps)  \(r.name)\(branch)")
                    if r.status == .needsHuman {
                        print("  \(r.currentStepID ?? "")  \(r.errorMessage ?? "")")
                        if let path = r.worktreePath { print("  \(path)") }
                        print("  rita run resume \(r.id)")
                    }
                }
            }

        case .cancel(let runID):
            let rec = try await PipelineRunner.cancel(core: core, runID: runID)
            print("已取消管线 \(rec.id)（状态：\(rec.status.rawValue)）")

        case .merge(let runID, let json):
            let res = try await PipelineRunner.merge(core: core, runID: runID)
            if json {
                let data = try RitaJSON.makeEncoder().encode(res)
                if let str = String(data: data, encoding: .utf8) { print(str) }
            } else if res.merged {
                print("已安全合回主分支 \(res.targetBranch) 并清理隔离工作树。")
            } else {
                throw PipelineError.stepFailed(step: "merge", message: res.conflictSummary ?? "合回被拒绝，主分支保持原样。")
            }

        case .validate(let configPath, let json, let websiteOverride, let inPlaceOverride):
            var config = try loadPipelineConfig(path: configPath)
            config = config.overriding(
                website: websiteOverride,
                isolation: inPlaceOverride ? .inPlace : nil
            )
            let validation = try PipelineRunner.validate(config)
            try await PipelineRunner.validateVerifier(core: core, config: config)
            for warning in validation.warnings {
                fputs("[warn] \(warning)\n", stderr)
            }
            emitPipeline(
                PipelineEvent(type: "valid", text: config.name ?? "Rita pipeline", unlimited: false),
                json: json
            )

        case .run(let configPath, let unlimited, let json, let websiteOverride, let inPlaceOverride):
            let loaded = try loadPipelineConfig(path: configPath)
            let finalConfig = loaded.overriding(
                website: websiteOverride,
                isolation: inPlaceOverride ? .inPlace : nil
            )
            let validation = try PipelineRunner.validate(finalConfig)
            for warning in validation.warnings {
                fputs("[warn] \(warning)\n", stderr)
            }
            _ = try await runWithSignalCancellation {
                try await PipelineRunner.executeWithRecord(
                    core: core,
                    config: finalConfig,
                    unlimited: unlimited
                ) { event in
                    report(event, json: json)
                }
            }

        case .resume(let runID, let unlimited, let json):
            _ = try await runWithSignalCancellation {
                try await PipelineRunner.resume(
                    core: core,
                    runID: runID,
                    unlimited: unlimited
                ) { event in
                    report(event, json: json)
                }
            }
        }
    }

    private static func loadPipelineConfig(path: String) throws -> PipelineConfig {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        return try RitaJSON.makeDecoder().decode(PipelineConfig.self, from: Data(contentsOf: url))
    }

    private static func runWithSignalCancellation<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task = Task { try await operation() }
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let queue = DispatchQueue(label: "app.rita.cli.signals")
        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        sigInt.setEventHandler { task.cancel() }
        sigTerm.setEventHandler { task.cancel() }
        sigInt.resume()
        sigTerm.resume()
        defer {
            sigInt.cancel()
            sigTerm.cancel()
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
        }
        return try await task.value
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

    private static func notifyRunningRuntimeIfPresent(config: RuntimeConfig, threadID: String) {
        guard let encoded = threadID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return }
        _ = RitaRelayClient.sendUDSRequest(config: config, method: "POST", path: "/v1/events/notify?thread_id=\(encoded)", body: nil)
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
        case "market":
            for entry in PluginInstaller.defaultRegistryEntries {
                print("\(entry.repoURL)  \(entry.name)  \(entry.summary)")
            }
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
                for panel in p.manifest.inspectorPanels where panel.renderMode == .declarative {
                    print("  preview  \(p.manifest.id) \(panel.id)")
                }
                for tool in p.manifest.tools where tool.pipelineVerifier == true {
                    print("  verify  \(p.manifest.id).\(tool.name)  \(tool.description)")
                }
            }
            if !conflicts.isEmpty {
                print("\n冲突与兼容性提示（\(conflicts.count)）：")
                for c in conflicts {
                    print("  [\(c.severity.uppercased())] \(c.message) -> \(c.resolution)")
                }
            }
        case "preview":
            guard (2...3).contains(args.count) else { throw CLIError("用法: rita plugins preview <plugin_id> [panel_id]") }
            guard let plugin = await core.listPlugins().first(where: { $0.id == args[1] }) else {
                throw PluginHostError.pluginNotFound(args[1])
            }
            let panel = try await core.pluginHost.previewPanel(plugin, panelID: args.count == 3 ? args[2] : nil, projectRoot: cwd)
            print(String(decoding: try RitaJSON.makeEncoder().encode(panel), as: UTF8.self))
        case "init":
            guard args.count == 2 else { throw CLIError("用法: rita plugins init <plugin_id>") }
            let folder = try PluginInstaller.createProjectPlugin(id: args[1], projectRoot: cwd)
            print(folder.path)
            print("rita plugins check plugins/\(args[1])")
        case "check":
            guard args.count >= 2 else {
                fputs("用法: rita plugins check <local_plugin_dir>\n", stderr)
                Darwin.exit(1)
            }
            let report = try await core.pluginInstaller.checkLocal(path: args[1])
            print("静态预检：\(report.pluginName) (\(report.pluginID) v\(report.version))")
            if report.conflicts.isEmpty {
                print("静态预检通过，未运行插件。")
            } else {
                for c in report.conflicts {
                    print("[\(c.severity.uppercased())] \(c.message)")
                    print("  处理建议：\(c.resolution)")
                }
            }
            guard report.isSafeToEnable else { throw CLIError("插件预检未通过") }
        case "install":
            guard args.count >= 2 else {
                fputs("用法: rita plugins install <builtin://id | local_dir | owner/repo | git_url>\n", stderr)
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
            fputs("未知 plugins 子命令: \(sub)（支持 list|market|init|check|preview|install|uninstall|enable|disable）\n", stderr)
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

            if let live = RitaRelayClient.sendUDSRequest(config: config, method: "GET", path: path, body: nil) {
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
            if let live = RitaRelayClient.sendUDSRequest(config: config, method: "POST", path: udsPath, body: rawData) {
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
            if let live = RitaRelayClient.sendUDSRequest(config: config, method: "POST", path: "/v1/state/undo", body: Data()) {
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
            if let live = RitaRelayClient.sendUDSRequest(config: config, method: "POST", path: "/v1/state/delete", body: reqData) {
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
            if let live = RitaRelayClient.sendUDSRequest(config: config, method: "POST", path: "/v1/state/lease", body: reqData) {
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
            if let live = RitaRelayClient.sendUDSRequest(config: config, method: "GET", path: "/v1/state/audit?limit=\(limit)", body: nil) {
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
          rita chat [--read-only] [-e <agent>] [-m <model>] [-t <thread>] [-C <dir>] [--] "…"  流式对话（共享 SQLite WAL）
          rita browser <room> view|open|click|fill|scroll  操作已授权的群浏览器
          rita relay threads                       列出项目会话
          rita relay plan "…"                      预览自然语言分工，不执行
          rita relay start <thread> "…"            在已有群聊中启动明确分工
          rita relay status <thread>               查看当前接力和可选成员
          rita relay next <thread> <agent|cancel>  指定或取消下一棒
          rita run --config <file> [--unlimited] [--json]
                                                   执行多 Agent 流程，逐步传递结果
          rita secret bind --ref <name> [--kind api-key|webhook|token]
                                                   原生隐藏输入框绑定凭据到 Keychain
          rita secret delete --ref <name>          删除 Keychain 凭据
          rita plugins list|market|init|check|preview|install|uninstall|enable|disable
          rita plugins preview <plugin_id> [panel_id]
          rita chat -e claude "/plugin release-list 发布清单"
                                                   管理本地 JSON-RPC 2.0 插件
          rita state schema|dump|patch|undo        权威工作台状态引擎（乐观锁 + 单事务 + 一键撤回）
          rita worktree list|create|remove         管理按需 Git Worktree 隔离分支
          rita serve                               启动本地 UDS / HTTP+SSE 控制面
          rita web [--port 4789]                   启动跨平台 Rita Web 工作台（macOS / Windows / Linux）
        """)
    }
}
