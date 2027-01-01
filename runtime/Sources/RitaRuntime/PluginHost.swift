import Foundation
import CryptoKit
import Synchronization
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
    case quarantined(String)
    case panelUnavailable
    case invalidPanel
    case panelTooLarge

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
        case .panelUnavailable: return "请选择已声明的面板，插件变更后请重新检查"
        case .invalidPanel: return "面板响应格式错误，请检查 UIElementDescriptor"
        case .panelTooLarge: return "面板响应超出 64 KiB"
        case .quarantined(let id): return "插件连续异常已暂时隔离：\(id)"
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
    private var consecutiveFailures: [String: Int] = [:]
    private var quarantineUntil: [String: Date] = [:]
    private static let maxConsecutiveFailures = 3
    private static let quarantineSeconds: TimeInterval = 30

    public init(store: SQLiteStore, homeDirectory: String = NSHomeDirectory()) {
        self.store = store
        self.homeDirectory = homeDirectory
    }

    private var discoveryGeneration = 0
    private final class Revision: Sendable {
        let invalidated = Mutex(false)
    }
    private var revisions: [String: Revision] = [:]
    private struct PanelRead: Hashable {
        let revision: ObjectIdentifier
        let discovery: Int
        let panel: String
        let root: String?
    }
    private var panelReads: [PanelRead: Task<UIElementDescriptor, Error>] = [:]

    private func invalidate(_ id: String) {
        revisions[id]?.invalidated.withLock { $0 = true }
        revisions[id] = Revision()
        consecutiveFailures[id] = nil
        quarantineUntil[id] = nil
    }

    // MARK: - Discovery & Trust Boundary

    @discardableResult
    public func discover(projectRoot: String? = nil, extraSearchDirs: [String] = []) async -> [DiscoveredPlugin] {
        discoveryGeneration &+= 1
        let generation = discoveryGeneration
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

        var discovered: [String: DiscoveredPlugin] = [:]
        for spec in searchSpecs {
            // A project folder may wait on a macOS access prompt. Keep the host available
            // for previously discovered user plugins while filesystem I/O is pending.
            let entries = await Self.scanManifests(in: spec.dir)
            guard generation == discoveryGeneration else { return listPlugins() }
            for (pluginDir, manifest) in entries {
                let saved = try? await store.getPluginState(pluginID: manifest.id)
                let isEnabled: Bool
                let state = saved.flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: Data($0.stateJSON.utf8)) }
                if let source = state?["rita_source"] {
                    isEnabled = saved?.enabled == true && source == .string(Self.canonicalPath(pluginDir))
                } else {
                    isEnabled = spec.defaultEnabled && (saved?.enabled ?? true)
                }
                discovered[manifest.id] = DiscoveredPlugin(
                    manifest: manifest,
                    directoryPath: pluginDir,
                    enabled: isEnabled
                )
            }
        }

        guard generation == discoveryGeneration else { return listPlugins() }
        for (id, plugin) in discovered where plugin != pluginsByID[id] { invalidate(id) }
        for id in pluginsByID.keys where discovered[id] == nil {
            invalidate(id)
            revisions[id] = nil
        }
        self.pluginsByID = discovered
        return listPlugins()
    }

    private static func scanManifests(in directory: String) async -> [(String, PluginManifest)] {
        await withCheckedContinuation { result in
            DispatchQueue.global(qos: .utility).async {
                let decoder = RitaJSON.makeDecoder()
                let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
                let plugins: [(String, PluginManifest)] = names.sorted().compactMap { name in
                    guard !name.hasPrefix(".") else { return nil }
                    let dir = (directory as NSString).appendingPathComponent(name)
                    let url = URL(fileURLWithPath: dir).appendingPathComponent("plugin.json")
                    guard let data = try? Data(contentsOf: url),
                          let manifest = try? decoder.decode(PluginManifest.self, from: data) else { return nil }
                    return (dir, manifest)
                }
                result.resume(returning: plugins)
            }
        }
    }

    public func listPlugins() -> [DiscoveredPlugin] {
        pluginsByID.values.sorted { $0.manifest.id < $1.manifest.id }
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    func disableForInstallation(id: String) async throws {
        let saved = try await store.getPluginState(pluginID: id)
        try await store.upsertPluginState(PluginStateRecord(pluginID: id, enabled: false, stateJSON: saved?.stateJSON ?? "{}"))
    }

    public func setPluginEnabled(id: String, enabled: Bool) async throws -> DiscoveredPlugin {
        guard let existing = pluginsByID[id] else {
            throw PluginHostError.pluginNotFound(id)
        }
        let existingState = try await store.getPluginState(pluginID: id)
        var state = existingState?.stateJSON ?? "{}"
        if enabled {
            let report = preflightCheck(manifest: existing.manifest, directoryPath: existing.directoryPath)
            if let problem = report.conflicts.first(where: { $0.severity == "error" }) {
                throw PluginInstallerError.blocked(problem.message)
            }
            guard case .object(var fields) = try RitaJSON.makeDecoder().decode(JSONValue.self, from: Data(state.utf8)) else {
                throw PluginHostError.rpcFailed("插件状态格式无效")
            }
            fields["rita_source"] = .string(Self.canonicalPath(existing.directoryPath))
            if existing.manifest.tools.contains(where: { $0.pipelineVerifier == true }) {
                fields["rita_verifier"] = .string(try Self.verifierIdentity(existing))
            }
            state = String(decoding: try RitaJSON.makeEncoder().encode(JSONValue.object(fields)), as: UTF8.self)
        }
        try await store.upsertPluginState(
            PluginStateRecord(
                pluginID: id,
                enabled: enabled,
                stateJSON: state
            )
        )
        let updated = DiscoveredPlugin(
            manifest: existing.manifest,
            directoryPath: existing.directoryPath,
            enabled: enabled
        )
        pluginsByID[id] = updated
        invalidate(id)
        return updated
    }

    // An enabled name alone must not authorize code from another checkout.
    private static func verifierIdentity(_ plugin: DiscoveredPlugin) throws -> String {
        let path = try resolveSafeEntrypoint(pluginDir: plugin.directoryPath, entrypoint: plugin.manifest.entrypoint)
        var digest = SHA256()
        digest.update(data: Data(path.utf8))
        digest.update(data: try RitaJSON.makeEncoder().encode(plugin.manifest))
        digest.update(data: try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe))
        return Data(digest.finalize()).base64EncodedString()
    }

    func checkVerifier(_ check: PipelineVerification) async throws {
        guard let plugin = pluginsByID[check.plugin], plugin.enabled,
              let saved = try await store.getPluginState(pluginID: check.plugin), saved.enabled,
              case .object(let fields) = try RitaJSON.makeDecoder().decode(JSONValue.self, from: Data(saved.stateJSON.utf8)),
              fields["rita_verifier"] == .string(try Self.verifierIdentity(plugin)) else {
            throw PipelineError.validation("请核对插件目录与代码并显式启用 \(check.plugin)")
        }
        let tools = plugin.manifest.tools.filter { $0.name == check.tool }
        guard tools.count == 1, tools.first?.pipelineVerifier == true,
              ToolGuardEvaluator.evaluate(toolName: check.tool, rules: plugin.manifest.toolRules) == .allow,
              evaluateToolCall(toolName: check.tool) == .allow else {
            throw PipelineError.validation("未授权的验收工具 \(check.plugin).\(check.tool)")
        }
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
        if let until = quarantineUntil[pluginID], until > Date() {
            throw PluginHostError.quarantined(pluginID)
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

        let revision = revisions[pluginID]
        let request = JSONRPCRequest(id: 1, method: method, params: params)
        let requestData = try RitaJSON.makeEncoder().encode(request)
        var payloadWithNewline = requestData
        payloadWithNewline.append(0x0A)

        do {
            let value = try await runIsolatedPluginProcess(
                pluginID: pluginID,
                entrypointPath: entryPath,
                workingDirectory: plugin.directoryPath,
                stdinData: payloadWithNewline,
                panelRevision: method == "ui/renderPanel" ? revision : nil,
                verifyResponse: plugin.manifest.tools.contains { $0.pipelineVerifier == true && method == "tool/" + $0.name },
                timeoutSeconds: timeoutSeconds
            )
            guard revisions[pluginID] === revision else { throw CancellationError() }
            consecutiveFailures[pluginID] = 0
            quarantineUntil.removeValue(forKey: pluginID)
            return value
        } catch {
            guard revisions[pluginID] === revision else { throw CancellationError() }
            let next = (consecutiveFailures[pluginID] ?? 0) + 1
            consecutiveFailures[pluginID] = next
            if next >= Self.maxConsecutiveFailures {
                quarantineUntil[pluginID] = Date().addingTimeInterval(Self.quarantineSeconds)
            }
            throw error
        }
    }

    public func dispatchHook(
        _ hook: PluginHookName,
        params: JSONValue = .object([:])
    ) async -> [String: JSONValue] {
        let targets = listPlugins().filter { $0.enabled && $0.manifest.hooks.contains(hook) }
        guard !targets.isEmpty else { return [:] }
        var results: [String: JSONValue] = [:]
        await withTaskGroup(of: (String, JSONValue?).self) { group in
            for plugin in targets {
                group.addTask { [self] in
                    let val = try? await self.invokeRPC(
                        pluginID: plugin.id,
                        method: "hook/\(hook.rawValue)",
                        params: params
                    )
                    return (plugin.id, val)
                }
            }
            for await (id, value) in group {
                if let value { results[id] = value }
            }
        }
        return results
    }

    public func validatePanelSource(_ plugin: DiscoveredPlugin) async throws {
        let saved = try await store.getPluginState(pluginID: plugin.id)
        guard plugin.enabled, saved?.enabled != false, pluginsByID[plugin.id] == plugin else {
            throw PluginHostError.pluginDisabled(plugin.id)
        }
        if let saved, let source = try RitaJSON.makeDecoder().decode([String: JSONValue].self, from: Data(saved.stateJSON.utf8))["rita_source"],
           source != .string(Self.canonicalPath(plugin.directoryPath)) {
            throw PluginHostError.pluginDisabled(plugin.id)
        }
        _ = try Self.resolveSafeEntrypoint(pluginDir: plugin.directoryPath, entrypoint: plugin.manifest.entrypoint)
    }

    /// Preview only the approved copy and a declared native panel. Never rediscover or enable on save.
    public func previewPanel(_ plugin: DiscoveredPlugin, panelID: String?, projectRoot: String?) async throws -> UIElementDescriptor {
        try await validatePanelSource(plugin)
        let panels = plugin.manifest.inspectorPanels.filter { $0.renderMode == .declarative }
        let candidates = panels.filter { panelID == nil || $0.id == panelID }
        guard candidates.count == 1, let panel = candidates.first else { throw PluginHostError.panelUnavailable }
        try Task.checkCancellation()
        do {
            return try await renderInspectorPanel(pluginID: plugin.id, panelID: panel.id, projectRoot: projectRoot)
        } catch is DecodingError {
            throw PluginHostError.invalidPanel
        }
    }

    public func renderInspectorPanel(
        pluginID: String,
        panelID: String,
        projectRoot: String?
    ) async throws -> UIElementDescriptor {
        try Task.checkCancellation()
        guard let revision = revisions[pluginID] else { throw PluginHostError.pluginNotFound(pluginID) }
        // An explicit refresh can follow an entrypoint edit with an unchanged manifest.
        let key = PanelRead(revision: ObjectIdentifier(revision), discovery: discoveryGeneration, panel: panelID, root: projectRoot)
        // Only overlapping renders share work. A later refresh must re-read live data.
        let task: Task<UIElementDescriptor, Error>
        if let pending = panelReads[key] {
            task = pending
        } else {
            task = Task {
                defer { panelReads[key] = nil }
                guard revisions[pluginID] === revision else { throw CancellationError() }
                let params: JSONValue = .object([
                    "panel_id": .string(panelID),
                    "project_root": projectRoot.map(JSONValue.string) ?? .null
                ])
                let result = try await invokeRPC(pluginID: pluginID, method: "ui/renderPanel", params: params)
                let data = try RitaJSON.makeEncoder().encode(result)
                return try RitaJSON.makeDecoder().decode(UIElementDescriptor.self, from: data)
            }
            panelReads[key] = task
        }
        let panel = try await task.value
        try Task.checkCancellation()
        guard revisions[pluginID] === revision else { throw CancellationError() }
        return panel
    }

    // MARK: - Subprocess Isolation (Concurrent Pipe Draining — Zero 64KB Deadlock)

    private func runIsolatedPluginProcess(
        pluginID: String,
        entrypointPath: String,
        workingDirectory: String,
        stdinData: Data,
        panelRevision: Revision?,
        verifyResponse: Bool,
        timeoutSeconds: TimeInterval
    ) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [homeDirectory] in
                let panelResponse = panelRevision != nil
                let process = Process()
                if entrypointPath.hasSuffix(".py") {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                    process.arguments = [entrypointPath]
                } else if entrypointPath.hasSuffix(".js") || entrypointPath.hasSuffix(".mjs") {
                    let nodePath = ["/opt/homebrew/bin/node", "/usr/local/bin/node", homeDirectory + "/.local/opt/node-current/bin/node"].first {
                        FileManager.default.isExecutableFile(atPath: $0)
                    }
                    if let nodePath {
                        process.executableURL = URL(fileURLWithPath: nodePath)
                        process.arguments = [entrypointPath]
                    } else {
                        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                        process.arguments = ["node", entrypointPath]
                    }
                } else {
                    process.executableURL = URL(fileURLWithPath: entrypointPath)
                    process.arguments = []
                }
                process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)

                // Minimal sanitized environment — never leak Keychain or unrelated secrets to plugins
                process.environment = [
                    "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                    "HOME": homeDirectory,
                    "RITA_PLUGIN_ID": pluginID
                ]

                let inPipe = Pipe()
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardInput = inPipe
                process.standardOutput = outPipe
                process.standardError = errPipe

                guard panelRevision?.invalidated.withLock({ $0 }) != true else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: PluginHostError.rpcFailed(error.localizedDescription))
                    return
                }

                // Signal a group only when Foundation created a dedicated group for this child.
                let pid = process.processIdentifier
                let ownsGroup = pid > 1 && getpgid(pid) == pid && pid != getpgrp()
                func stopProcess() {
                    if ownsGroup { _ = killpg(pid, SIGTERM) }
                    else if process.isRunning { process.terminate() }
                    let grace = Date().addingTimeInterval(0.2)
                    while Date() < grace && (process.isRunning || (ownsGroup && killpg(pid, 0) == 0)) {
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                    if ownsGroup { _ = killpg(pid, SIGKILL) }
                    else if process.isRunning { _ = kill(pid, SIGKILL) }
                }

                // Drain stdout and stderr concurrently BEFORE waiting for exit to prevent 64KB pipe buffer deadlock
                let ioGroup = DispatchGroup()
                final class OutputBox: @unchecked Sendable {
                    var stdout = Data()
                    var stderr = Data()

                    // Drain excess bytes without retaining unbounded verifier output.
                    func read(_ handle: FileHandle, limited: Bool) -> Data {
                        guard limited else { return handle.readDataToEndOfFile() }
                        var data = Data()
                        while true {
                            let chunk = handle.readData(ofLength: 8192)
                            if chunk.isEmpty { return data }
                            data.append(chunk.prefix(65_537 - data.count))
                        }
                    }
                }
                let box = OutputBox()

                ioGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    box.stdout = box.read(outPipe.fileHandleForReading, limited: verifyResponse || panelResponse)
                    ioGroup.leave()
                }

                ioGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    box.stderr = box.read(errPipe.fileHandleForReading, limited: verifyResponse || panelResponse)
                    ioGroup.leave()
                }

                // Write stdin and close EOF
                inPipe.fileHandleForWriting.write(stdinData)
                try? inPipe.fileHandleForWriting.close()

                let deadline = Date().addingTimeInterval(timeoutSeconds)
                while process.isRunning && Date() < deadline && panelRevision?.invalidated.withLock({ $0 }) != true {
                    Thread.sleep(forTimeInterval: 0.02)
                }

                // Descendants may retain the pipes even after the entrypoint exits.
                let drainDeadline = Date().addingTimeInterval(2)
                while !process.isRunning && Date() < drainDeadline &&
                      panelRevision?.invalidated.withLock({ $0 }) != true {
                    if ioGroup.wait(timeout: .now() + 0.02) == .success { break }
                }
                if process.isRunning || panelRevision?.invalidated.withLock({ $0 }) == true ||
                    ioGroup.wait(timeout: .now()) != .success {
                    stopProcess()
                    _ = ioGroup.wait(timeout: .now() + 0.5)
                    continuation.resume(throwing: PluginHostError.timedOut(pluginID))
                    return
                }

                if (verifyResponse || panelResponse) && box.stdout.count > 65_536 {
                    continuation.resume(throwing: panelResponse ? PluginHostError.panelTooLarge : PluginHostError.rpcFailed("验收响应超出 64 KiB"))
                    return
                }
                guard process.terminationStatus == 0 else {
                    let errStr = String(data: box.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(throwing: PluginHostError.rpcFailed(
                        panelResponse || errStr.isEmpty ? "exit \(process.terminationStatus)" : errStr
                    ))
                    return
                }

                do {
                    let resp = try RitaJSON.makeDecoder().decode(JSONRPCResponse.self, from: box.stdout)
                    if (verifyResponse || panelResponse) && (resp.jsonrpc != "2.0" || resp.id != 1) {
                        throw PluginHostError.rpcFailed("invalid JSON-RPC response")
                    }
                    if let err = resp.error {
                        continuation.resume(throwing: PluginHostError.rpcFailed(panelResponse ? "ui/renderPanel failed" : err.message))
                    } else {
                        continuation.resume(returning: resp.result ?? .object([:]))
                    }
                } catch {
                    continuation.resume(throwing: PluginHostError.rpcFailed("invalid JSON-RPC response"))
                }
            }
        }
    }

    // MARK: - Multi-Plugin Conflict & Compatibility Engine

    public static let hostVersion = "0.2.1"

    /// Statically analyzes a candidate plugin manifest & directory against all currently installed plugins
    /// without executing any plugin code (inspired by `regrevia/dsh-install-check`).
    public func preflightCheck(manifest: PluginManifest, directoryPath: String) -> PluginPreflightReport {
        let existing = Array(pluginsByID.values).filter { $0.id != manifest.id }
        let conflicts = Self.analyzeConflicts(candidate: manifest, candidateDir: directoryPath, existing: existing)
        return PluginPreflightReport(
            pluginID: manifest.id,
            pluginName: manifest.name,
            version: manifest.version,
            conflicts: conflicts
        )
    }

    /// Computes live conflicts across all currently enabled plugins.
    public func activeConflicts() -> [PluginConflict] {
        let enabled = pluginsByID.values.filter(\.enabled).sorted { $0.id < $1.id }
        var seen: [DiscoveredPlugin] = []
        var all: [PluginConflict] = []
        for plugin in enabled {
            let found = Self.analyzeConflicts(
                candidate: plugin.manifest,
                candidateDir: plugin.directoryPath,
                existing: seen
            )
            all.append(contentsOf: found)
            seen.append(plugin)
        }
        return all
    }

    public static func analyzeConflicts(
        candidate: PluginManifest,
        candidateDir: String,
        existing: [DiscoveredPlugin]
    ) -> [PluginConflict] {
        var conflicts: [PluginConflict] = []

        // 1. Entrypoint existence & directory jail check
        let dirURL = URL(fileURLWithPath: candidateDir).resolvingSymlinksInPath()
        let entryURL = dirURL.appendingPathComponent(candidate.entrypoint).resolvingSymlinksInPath()
        let dirPrefix = dirURL.path.hasSuffix("/") ? dirURL.path : (dirURL.path + "/")
        if !entryURL.path.hasPrefix(dirPrefix) {
            conflicts.append(PluginConflict(
                kind: .entrypointInvalid,
                severity: "error",
                pluginID: candidate.id,
                resource: candidate.entrypoint,
                message: "安全拦截：入口文件越界（\(candidate.entrypoint)）",
                resolution: "入口文件必须位于插件目录内部，已禁止启用。"
            ))
        } else if (try? entryURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) != true {
            conflicts.append(PluginConflict(
                kind: .entrypointInvalid,
                severity: "error",
                pluginID: candidate.id,
                resource: candidate.entrypoint,
                message: "缺少入口文件：\(candidate.entrypoint)",
                resolution: "请确认插件包完整后再启用。"
            ))
        }

        // 2. Host version compatibility (`min_rita_version`)
        if let minVer = candidate.minRitaVersion, !minVer.isEmpty,
           compareSemVer(hostVersion, minVer) < 0 {
            conflicts.append(PluginConflict(
                kind: .hostVersionMismatch,
                severity: "error",
                pluginID: candidate.id,
                resource: minVer,
                message: "版本不兼容：该插件需要 Rita \(minVer)+，当前宿主为 \(hostVersion)",
                resolution: "请先升级 Rita 后再启用此插件。"
            ))
        }

        let enabledExisting = existing.filter(\.enabled)

        // 3. Tool name collisions (deterministic namespace fallback: `<plugin_id>.<tool_name>`)
        for tool in candidate.tools {
            if let other = enabledExisting.first(where: { $0.manifest.tools.contains(where: { $0.name == tool.name }) }) {
                conflicts.append(PluginConflict(
                    kind: .toolNameCollision,
                    severity: "warning",
                    pluginID: candidate.id,
                    otherPluginID: other.id,
                    resource: tool.name,
                    message: "工具名冲突：与 \(other.manifest.name) 共用工具名 \(tool.name)",
                    resolution: "已自动降级为命名空间调用 \(candidate.id).\(tool.name)，避免覆盖冲突。"
                ))
            }
        }

        // 4. Shortcut collisions
        let candidateShortcuts = candidate.inspectorPanels.compactMap(\.shortcutHint).filter { !$0.isEmpty }
        for sc in candidateShortcuts {
            if let other = enabledExisting.first(where: {
                $0.manifest.inspectorPanels.contains(where: { $0.shortcutHint == sc })
            }) {
                conflicts.append(PluginConflict(
                    kind: .shortcutCollision,
                    severity: "warning",
                    pluginID: candidate.id,
                    otherPluginID: other.id,
                    resource: sc,
                    message: "快捷键冲突：与 \(other.manifest.name) 争用 \(sc)",
                    resolution: "保留先装插件的快捷键，后装插件仍可通过侧栏/检查器打开。"
                ))
            }
        }

        // 5. Slot ID collisions (auto-namespaced `<plugin_id>:<slot_id>`)
        for item in candidate.sidebarItems {
            if let other = enabledExisting.first(where: {
                $0.manifest.sidebarItems.contains(where: { $0.id == item.id })
            }) {
                conflicts.append(PluginConflict(
                    kind: .slotIDCollision,
                    severity: "warning",
                    pluginID: candidate.id,
                    otherPluginID: other.id,
                    resource: "sidebar.top:\(item.id)",
                    message: "侧栏槽位 ID 重名：与 \(other.manifest.name) 均为 \(item.id)",
                    resolution: "Rita 已自动按命名空间叠加显示，不会互相覆盖。"
                ))
            }
        }

        return conflicts
    }

    private static func compareSemVer(_ lhs: String, _ rhs: String) -> Int {
        let l = lhs.split(separator: ".").compactMap { Int($0) }
        let r = rhs.split(separator: ".").compactMap { Int($0) }
        let count = max(l.count, r.count)
        for i in 0..<count {
            let lv = i < l.count ? l[i] : 0
            let rv = i < r.count ? r[i] : 0
            if lv != rv { return lv < rv ? -1 : 1 }
        }
        return 0
    }

    // MARK: - Registered Agent Tools & Runtime Tool Invocation

    public struct RegisteredPluginTool: Sendable, Equatable {
        public let pluginID: String
        public let pluginName: String
        public let tool: PluginToolManifest
        public let effectiveName: String // short name or `<plugin_id>.<name>` if collided
    }

    /// Returns all active tools registered by enabled plugins with deterministic conflict resolution.
    public func registeredTools() -> [RegisteredPluginTool] {
        let enabled = pluginsByID.values.filter(\.enabled).sorted { $0.id < $1.id }
        var usedNames = Set<String>()
        var results: [RegisteredPluginTool] = []
        for plugin in enabled {
            for tool in plugin.manifest.tools {
                let effective = usedNames.contains(tool.name) ? "\(plugin.id).\(tool.name)" : tool.name
                usedNames.insert(effective)
                results.append(RegisteredPluginTool(
                    pluginID: plugin.id,
                    pluginName: plugin.manifest.name,
                    tool: tool,
                    effectiveName: effective
                ))
            }
        }
        return results
    }

    /// Invokes a registered plugin tool by short name or namespaced `<plugin_id>.<name>`
    /// through Monotonic Tool Guard (`deny > ask > allow`).
    public func invokeRegisteredTool(
        name: String,
        arguments: JSONValue,
        hostRules: [ToolGuardRule] = []
    ) async throws -> JSONValue {
        let tools = registeredTools()
        guard let matched = tools.first(where: { $0.effectiveName == name || "\($0.pluginID).\($0.tool.name)" == name }) else {
            throw PluginHostError.pluginNotFound(name)
        }
        return try await invokeRPC(
            pluginID: matched.pluginID,
            method: "tool/\(matched.tool.name)",
            params: arguments,
            globalToolRules: hostRules,
            timeoutSeconds: 8.0
        )
    }
}
