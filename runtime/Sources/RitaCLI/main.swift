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
            case "secret":
                try await cmdSecret(core: core, args: Array(args.dropFirst()))
            case "plugins":
                try await cmdPlugins(core: core, args: Array(args.dropFirst()))
            case "worktree":
                try await cmdWorktree(core: core, args: Array(args.dropFirst()))
            case "serve":
                try await cmdServe(core: core)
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
                model: model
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
            if !accumulated.isEmpty {
                _ = try await core.insertMessage(MessageRecord(
                    id: assistantMsgID,
                    threadID: thread.id,
                    role: .assistant,
                    content: accumulated,
                    runID: runID
                ))
            }
            if let sid = capturedSessionID, !sid.isEmpty {
                try? await core.saveSessionBinding(
                    threadID: thread.id,
                    binding: ThreadSessionBinding(
                        participantKey: participantKey,
                        externalSessionID: sid,
                        lastSyncedMessageID: assistantMsgID,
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
            if plugins.isEmpty {
                print("未发现已安装插件（扫描 ~/.config/rita/plugins 与当前项目 plugins/）")
                return
            }
            for p in plugins {
                let status = p.enabled ? "启用" : "禁用"
                print("[\(status)] \(p.manifest.id) (\(p.manifest.name) v\(p.manifest.version))")
            }
        case "enable", "disable":
            guard args.count >= 2 else {
                fputs("用法: rita plugins \(sub) <plugin_id>\n", stderr)
                Darwin.exit(1)
            }
            let updated = try await core.setPluginEnabled(id: args[1], enabled: sub == "enable")
            print("已\(updated.enabled ? "启用" : "禁用")插件: \(updated.id)")
        default:
            fputs("未知 plugins 子命令: \(sub)\n", stderr)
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

    private static func printUsage() {
        print("""
        Rita CLI — 原生 macOS 本地多 Agent 工作台命令行

        用法:
          rita agents                              探测并查看 5 大本地 Agent 状态
          rita quota                               查看实时额度与重置倒计时
          rita chat [-e <agent>] [-m <model>] "…"  流式对话（共享 SQLite WAL）
          rita secret bind --ref <name> [--kind api-key|webhook|token]
                                                   原生隐藏输入框绑定凭据到 Keychain
          rita secret delete --ref <name>          删除 Keychain 凭据
          rita plugins list|enable|disable         管理本地 JSON-RPC 2.0 插件
          rita worktree list|create|remove         管理按需 Git Worktree 隔离分支
          rita serve                               启动本地 UDS / HTTP+SSE 控制面
        """)
    }
}
