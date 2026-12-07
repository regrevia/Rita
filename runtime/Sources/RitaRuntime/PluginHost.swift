import Foundation
import RitaProtocol

public enum PluginHostError: Error, LocalizedError, Sendable, Equatable {
    case pluginNotFound(String)
    case pluginDisabled(String)
    case entrypointNotFound(String)
    case entrypointOutsidePluginDir(String)
    case toolDenied(String)
    case toolApprovalRequired(String)
    case rpcFailed(String)
    case timedOut(String)

    public var errorDescription: String? {
        switch self {
        case .pluginNotFound(let id): return "未找到插件：\(id)"
        case .pluginDisabled(let id): return "插件已禁用：\(id)"
        case .entrypointNotFound(let path): return "插件入口不存在：\(path)"
        case .entrypointOutsidePluginDir(let path): return "安全拦截：插件入口越界：\(path)"
        case .toolDenied(let tool): return "Monotonic Tool Guard 已拒绝工具调用：\(tool)"
        case .toolApprovalRequired(let tool): return "Monotonic Tool Guard 需要用户审批工具调用：\(tool)"
        case .rpcFailed(let msg): return "插件 JSON-RPC 调用失败：\(msg)"
        case .timedOut(let id): return "插件调用超时：\(id)"
        }
    }
}

/// DSH-grade out-of-process JSON-RPC 2.0 plugin host:
/// - Discovers `plugin.json` manifests from `~/.config/rita/plugins/` (trusted user-global)
///   and `<project>/.rita/plugins/` / `<project>/plugins/` (untrusted project-local, **disabled by default** until explicitly enabled!).
/// - Canonicalizes and jails `entrypoint` strictly inside the plugin directory (blocks `../../` traversal).
/// - Drains stdout/stderr concurrently on background threads so large outputs (>64KB) never deadlock the pipe.
/// - Enforces `Monotonic Tool Guard` (`deny > ask > allow`) on every `tool/*` RPC invocation.
public actor PluginHost {
    private let store: SQLiteStore
    private let homeDirectory: String
    private var pluginsByID: [String: DiscoveredPlugin] = [:]

    public init(store: SQLiteStore, homeDirectory: String = NSHomeDirectory()) {
        self.store = store
        self.homeDirectory = homeDirectory
    }

    // MARK: - Discovery & Trust Boundary

    @discardableResult
    public func discover(projectRoot: String? = nil, extraSearchDirs: [String] = []) async -> [DiscoveredPlugin] {
        // (directoryPath, defaultEnabledIfUnseen)
        var searchSpecs: [(dir: String, defaultEnabled: Bool)] = [
            ((homeDirectory as NSString).appendingPathComponent(".config/rita/plugins"), true)
        ]
        if let projectRoot, !projectRoot.isEmpty {
            // Project-local plugins are untrusted on git clone -> disabled by default unless explicitly approved
            searchSpecs.append(((projectRoot as NSString).appendingPathComponent(".rita/plugins"), false))
            searchSpecs.append(((projectRoot as NSString).appendingPathComponent("plugins"), false))
        }
        for extra in extraSearchDirs {
            searchSpecs.append((extra, false))
        }

        let fm = FileManager.default
        let decoder = RitaJSON.makeDecoder()
        var discovered: [String: DiscoveredPlugin] = [:]

        for spec in searchSpecs {
            guard let entries = try? fm.contentsOfDirectory(atPath: spec.dir) else { continue }
            for entry in entries.sorted() {
                let pluginDir = (spec.dir as NSString).appendingPathComponent(entry)
                let manifestPath = (pluginDir as NSString).appendingPathComponent("plugin.json")
                guard fm.fileExists(atPath: manifestPath),
                      let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
                      let manifest = try? decoder.decode(PluginManifest.self, from: data) else {
                    continue
                }

                let saved = try? await store.getPluginState(pluginID: manifest.id)
                let isEnabled = saved?.enabled ?? spec.defaultEnabled
                discovered[manifest.id] = DiscoveredPlugin(
                    manifest: manifest,
                    directoryPath: pluginDir,
                    enabled: isEnabled
                )
            }
        }

        self.pluginsByID = discovered
        return listPlugins()
    }

    public func listPlugins() -> [DiscoveredPlugin] {
        pluginsByID.values.sorted { $0.manifest.id < $1.manifest.id }
    }

    public func setPluginEnabled(id: String, enabled: Bool) async throws -> DiscoveredPlugin {
        guard let existing = pluginsByID[id] else {
            throw PluginHostError.pluginNotFound(id)
        }
        let existingState = try? await store.getPluginState(pluginID: id)
        try await store.upsertPluginState(
            PluginStateRecord(
                pluginID: id,
                enabled: enabled,
                stateJSON: existingState?.stateJSON ?? "{}"
            )
        )
        let updated = DiscoveredPlugin(
            manifest: existing.manifest,
            directoryPath: existing.directoryPath,
            enabled: enabled
        )
        pluginsByID[id] = updated
        return updated
    }

    public func inspectorPanelDeclarations() -> [(pluginID: String, panel: PluginInspectorPanelManifest)] {
        listPlugins()
            .filter(\.enabled)
            .flatMap { plugin in
                plugin.manifest.inspectorPanels.map { (pluginID: plugin.id, panel: $0) }
            }
    }

    // MARK: - Monotonic Tool Guard & Entrypoint Jailing

    public func evaluateToolCall(toolName: String, globalRules: [ToolGuardRule] = []) -> ToolGuardDecision {
        var allRules = globalRules
        for plugin in pluginsByID.values where plugin.enabled {
            allRules.append(contentsOf: plugin.manifest.toolRules)
        }
        return ToolGuardEvaluator.evaluate(toolName: toolName, rules: allRules)
    }

    public static func resolveSafeEntrypoint(pluginDir: String, entrypoint: String) throws -> String {
        let baseURL = URL(fileURLWithPath: pluginDir).standardizedFileURL.resolvingSymlinksInPath()
        let entryURL = baseURL.appendingPathComponent(entrypoint).standardizedFileURL.resolvingSymlinksInPath()
        let basePrefix = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"
        guard entryURL.path.hasPrefix(basePrefix) else {
            throw PluginHostError.entrypointOutsidePluginDir(entrypoint)
        }
        guard FileManager.default.fileExists(atPath: entryURL.path) else {
            throw PluginHostError.entrypointNotFound(entryURL.path)
        }
        return entryURL.path
    }

    // MARK: - JSON-RPC 2.0 Out-of-Process Execution

    public func invokeRPC(
        pluginID: String,
        method: String,
        params: JSONValue = .object([:]),
        globalToolRules: [ToolGuardRule] = [],
        approvedTools: Set<String> = [],
        timeoutSeconds: TimeInterval = 5.0
    ) async throws -> JSONValue {
        guard let plugin = pluginsByID[pluginID] else {
            throw PluginHostError.pluginNotFound(pluginID)
        }
        guard plugin.enabled else {
            throw PluginHostError.pluginDisabled(pluginID)
        }

        // Enforce Monotonic Tool Guard on all `tool/*` invocations
        if method.hasPrefix("tool/") {
            let toolName = String(method.dropFirst("tool/".count))
            let decision = evaluateToolCall(toolName: toolName, globalRules: globalToolRules)
            switch decision {
            case .deny:
                throw PluginHostError.toolDenied(toolName)
            case .ask:
                if !approvedTools.contains(toolName) {
                    throw PluginHostError.toolApprovalRequired(toolName)
                }
            case .allow:
                break
            }
        }

        let entryPath = try Self.resolveSafeEntrypoint(
            pluginDir: plugin.directoryPath,
            entrypoint: plugin.manifest.entrypoint
        )

        let request = JSONRPCRequest(id: 1, method: method, params: params)
        let requestData = try RitaJSON.makeEncoder().encode(request)
        var payloadWithNewline = requestData
        payloadWithNewline.append(0x0A)

        return try await runIsolatedPluginProcess(
            pluginID: pluginID,
            entrypointPath: entryPath,
            workingDirectory: plugin.directoryPath,
            stdinData: payloadWithNewline,
            timeoutSeconds: timeoutSeconds
        )
    }

    public func dispatchHook(
        _ hook: PluginHookName,
        params: JSONValue = .object([:])
    ) async -> [String: JSONValue] {
        var results: [String: JSONValue] = [:]
        for plugin in listPlugins() where plugin.enabled && plugin.manifest.hooks.contains(hook) {
            if let value = try? await invokeRPC(pluginID: plugin.id, method: "hook/\(hook.rawValue)", params: params) {
                results[plugin.id] = value
            }
        }
        return results
    }

    public func renderInspectorPanel(
        pluginID: String,
        panelID: String,
        projectRoot: String?
    ) async throws -> UIElementDescriptor {
        let params: JSONValue = .object([
            "panel_id": .string(panelID),
            "project_root": projectRoot.map(JSONValue.string) ?? .null
        ])
        let result = try await invokeRPC(pluginID: pluginID, method: "ui/renderPanel", params: params)
        let data = try RitaJSON.makeEncoder().encode(result)
        return try RitaJSON.makeDecoder().decode(UIElementDescriptor.self, from: data)
    }

    // MARK: - Subprocess Isolation (Concurrent Pipe Draining — Zero 64KB Deadlock)

    private func runIsolatedPluginProcess(
        pluginID: String,
        entrypointPath: String,
        workingDirectory: String,
        stdinData: Data,
        timeoutSeconds: TimeInterval
    ) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                if entrypointPath.hasSuffix(".py") {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                    process.arguments = [entrypointPath]
                } else {
                    process.executableURL = URL(fileURLWithPath: entrypointPath)
                    process.arguments = []
                }
                process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)

                // Minimal sanitized environment — never leak Keychain or unrelated secrets to plugins
                process.environment = [
                    "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                    "HOME": NSHomeDirectory(),
                    "RITA_PLUGIN_ID": pluginID
                ]

                let inPipe = Pipe()
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardInput = inPipe
                process.standardOutput = outPipe
                process.standardError = errPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: PluginHostError.rpcFailed(error.localizedDescription))
                    return
                }

                // Drain stdout and stderr concurrently BEFORE waiting for exit to prevent 64KB pipe buffer deadlock
                let ioGroup = DispatchGroup()
                final class OutputBox: @unchecked Sendable {
                    var stdout = Data()
                    var stderr = Data()
                }
                let box = OutputBox()

                ioGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    box.stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }

                ioGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    box.stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }

                // Write stdin and close EOF
                inPipe.fileHandleForWriting.write(stdinData)
                try? inPipe.fileHandleForWriting.close()

                let deadline = Date().addingTimeInterval(timeoutSeconds)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }

                if process.isRunning {
                    process.terminate()
                    _ = ioGroup.wait(timeout: .now() + 0.5)
                    continuation.resume(throwing: PluginHostError.timedOut(pluginID))
                    return
                }

                _ = ioGroup.wait(timeout: .now() + 2.0)

                guard process.terminationStatus == 0 else {
                    let errStr = String(data: box.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(throwing: PluginHostError.rpcFailed(
                        errStr.isEmpty ? "exit \(process.terminationStatus)" : errStr
                    ))
                    return
                }

                do {
                    let resp = try RitaJSON.makeDecoder().decode(JSONRPCResponse.self, from: box.stdout)
                    if let err = resp.error {
                        continuation.resume(throwing: PluginHostError.rpcFailed(err.message))
                    } else {
                        continuation.resume(returning: resp.result ?? .object([:]))
                    }
                } catch {
                    continuation.resume(throwing: PluginHostError.rpcFailed("invalid JSON-RPC response"))
                }
            }
        }
    }
}
