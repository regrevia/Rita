import Foundation
import RitaProtocol

public enum PluginInstallerError: Error, LocalizedError, Sendable, Equatable {
    case invalidSource(String)
    case blocked(String)
    case alreadyExists(String)
    case invalidPluginID(String)
    case manifestMissing(String)
    case gitCloneFailed(String)
    case copyFailed(String)

    public var errorDescription: String? {
        switch self {
        case .blocked(let reason): return reason
        case .alreadyExists(let path): return "目录已存在，未覆盖文件：\(path)"
        case .invalidSource(let s): return "无效的插件来源：\(s)"
        case .invalidPluginID(let id): return "非法插件 ID（仅允许小写字母、数字、._-，禁止路径穿越）：\(id)"
        case .manifestMissing(let s): return "目录中缺少 plugin.json：\(s)"
        case .gitCloneFailed(let s): return "拉取插件仓库失败：\(s)"
        case .copyFailed(let s): return "安装插件文件失败：\(s)"
        }
    }
}

public struct PluginInstallResult: Codable, Sendable, Equatable {
    public let plugin: DiscoveredPlugin
    public let report: PluginPreflightReport
    public let installedPath: String
}

/// Official Rita Plugin Installer & Marketplace Registry loader.
/// - Supports installing from local folders, GitHub `owner/repo`, or Git URLs into `~/.config/rita/plugins/<id>`.
/// - Runs static preflight conflict & safety checks BEFORE enabling (zero plugin code executed during check).
/// - Ships an offline-first curated registry with live refresh from `regrevia/rita-market`.
public actor PluginInstaller {
    private let pluginHost: PluginHost
    private let homeDirectory: String

    public init(pluginHost: PluginHost, homeDirectory: String = NSHomeDirectory()) {
        self.pluginHost = pluginHost
        self.homeDirectory = homeDirectory
    }

    public var userPluginsDir: URL {
        URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".config/rita/plugins", isDirectory: true)
    }

    // MARK: - Curated Official Marketplace Registry

    public static let defaultRegistryEntries: [PluginRegistryEntry] = [
        PluginRegistryEntry(
            id: "workspace-metrics",
            name: "工作区指标",
            version: "0.1.0",
            summary: "原生统计当前工作区的代码文件数、Git 分支与未提交变更，零 WebView 开销。",
            category: "效率",
            author: "Rita Official",
            repoURL: "local://plugins/workspace-metrics",
            systemImage: "chart.bar.doc.horizontal",
            permissions: ["fs.read"],
            slots: ["inspector.pane", "runtime.hooks"]
        ),
        PluginRegistryEntry(
            id: "lite-memory",
            name: "Lite Memory 共享记忆",
            version: "1.0.0",
            summary: "零常驻内存的跨 Agent 共享项目记忆，命中才读取，未命中零开销。",
            category: "记忆与上下文",
            author: "regrevia",
            repoURL: "https://github.com/regrevia/lite-memory",
            systemImage: "brain",
            permissions: ["fs.read", "fs.write"],
            slots: ["agent.tools", "runtime.hooks"]
        ),
        PluginRegistryEntry(
            id: "parallel-agents",
            name: "Parallel Agents 并行协同",
            version: "1.0.0",
            summary: "多 Agent 同仓并行开发：Worktree 隔离、真实三方合并预检与串行落地队列。",
            category: "多智能体",
            author: "regrevia",
            repoURL: "https://github.com/regrevia/parallel-agents",
            systemImage: "arrow.triangle.branch",
            permissions: ["git", "fs.read", "fs.write"],
            slots: ["sidebar.top", "inspector.pane", "agent.tools"]
        ),
        PluginRegistryEntry(
            id: "adb-mobile-use",
            name: "真机画面与 ADB 调试",
            version: "1.0.0",
            summary: "在 Rita 沙箱画布中实时镜像 Android 真机画面，支持圈选标注与界面文本树。",
            category: "设备与预览",
            author: "regrevia",
            repoURL: "https://github.com/regrevia/adb-mobile-use",
            systemImage: "iphone.gen3",
            permissions: ["process.adb", "loopback.web"],
            slots: ["sidebar.top", "inspector.pane (sandbox_web)", "agent.tools"]
        ),
        PluginRegistryEntry(
            id: "envoy-distill",
            name: "Envoy 链接蒸馏",
            version: "1.0.0",
            summary: "把视频、长文与本地文档按时间轴蒸馏为结构化摘要与关键帧。",
            category: "知识处理",
            author: "regrevia",
            repoURL: "https://github.com/regrevia/Envoy",
            systemImage: "doc.text.magnifyingglass",
            permissions: ["network", "fs.read"],
            slots: ["composer.accessory", "agent.tools"]
        )
    ]

    public func fetchMarketplaceRegistry() async -> [PluginRegistryEntry] {
        guard let url = URL(string: "https://raw.githubusercontent.com/regrevia/rita-market/main/registry.json") else {
            return Self.defaultRegistryEntries
        }
        var req = URLRequest(url: url, timeoutInterval: 4.0)
        req.setValue("Rita/0.2.1", forHTTPHeaderField: "User-Agent")
        if let (data, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse,
           http.statusCode == 200,
           let decoded = try? RitaJSON.makeDecoder().decode([PluginRegistryEntry].self, from: data),
           !decoded.isEmpty {
            return decoded
        }
        return Self.defaultRegistryEntries
    }

    /// Create editable project source. Never replace an existing directory or execute its contents.
    public static func createProjectPlugin(id: String, projectRoot: String, panel: UIElementDescriptor? = nil, existing: [DiscoveredPlugin] = []) throws -> URL {
        guard isValidPluginID(id) else { throw PluginInstallerError.invalidPluginID(id) }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: projectRoot).standardizedFileURL.resolvingSymlinksInPath()
        let parent = root.appendingPathComponent("plugins", isDirectory: true)
        guard fm.fileExists(atPath: root.path), parent.resolvingSymlinksInPath() == parent else {
            throw PluginInstallerError.invalidSource(projectRoot)
        }
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let folder = parent.appendingPathComponent(id, isDirectory: true)
        guard !fm.fileExists(atPath: folder.path) else { throw PluginInstallerError.alreadyExists(folder.path) }
        let manifest = PluginManifest(id: id, name: id, version: "0.1.0", entrypoint: "run.py",
                                      inspectorPanels: [PluginInspectorPanelManifest(id: "preview", title: id)])
        let result = panel == nil ? #"{"label": {"text": "Hello from \#(id)", "tone": "neutral"}}"# : #"json.load(open("panel.json", encoding="utf-8"))"#
        let script = """
        import json
        import sys

        request = json.loads(sys.stdin.readline())
        response = {"jsonrpc": "2.0", "id": request["id"]}
        if request["method"] == "ui/renderPanel":
            response["result"] = \(result)
        else:
            response["error"] = {"code": -32601, "message": "Unknown method"}
        print(json.dumps(response, ensure_ascii=False, separators=(",", ":")))

        """
        let staging = parent.appendingPathComponent(".rita-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        try Data(script.utf8).write(to: staging.appendingPathComponent("run.py"))
        try RitaJSON.makeEncoder(prettyPrinted: true).encode(manifest).write(to: staging.appendingPathComponent("plugin.json"))
        if let panel {
            let conflicts = PluginHost.analyzeConflicts(candidate: manifest, candidateDir: staging.path, existing: existing)
            guard !conflicts.contains(where: { $0.severity == "error" }) else {
                throw PluginInstallerError.blocked("面板未通过静态检查")
            }
            let data = try RitaJSON.makeEncoder().encode(panel)
            guard data.count <= 60_000 else { throw PluginHostError.panelTooLarge }
            try data.write(to: staging.appendingPathComponent("panel.json"))
        }
        try Task.checkCancellation()
        try fm.moveItem(at: staging, to: folder)
        return folder
    }

    // MARK: - Static Preflight Check (Zero Execution)

    public func checkLocal(path: String) async throws -> PluginPreflightReport {
        let expanded = (path as NSString).expandingTildeInPath
        let dirURL = URL(fileURLWithPath: expanded, isDirectory: true)
        let manifestURL = dirURL.appendingPathComponent("plugin.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              let data = try? Data(contentsOf: manifestURL) else {
            throw PluginInstallerError.manifestMissing(expanded)
        }
        let manifest = try RitaJSON.makeDecoder().decode(PluginManifest.self, from: data)
        guard Self.isValidPluginID(manifest.id) else { throw PluginInstallerError.invalidPluginID(manifest.id) }
        return await pluginHost.preflightCheck(manifest: manifest, directoryPath: dirURL.path)
    }

    // MARK: - Strict Plugin ID & Path Containment Validation

    public static func isValidPluginID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64, !id.contains("..") else { return false }
        guard let regex = try? NSRegularExpression(pattern: #"^[a-z0-9][a-z0-9._-]{0,63}$"#) else {
            return false
        }
        let range = NSRange(id.startIndex..<id.endIndex, in: id)
        return regex.firstMatch(in: id, range: range)?.range == range
    }

    private func validatedDestinationDir(for pluginID: String) throws -> URL {
        guard Self.isValidPluginID(pluginID) else {
            throw PluginInstallerError.invalidPluginID(pluginID)
        }
        let baseCanonical = userPluginsDir.resolvingSymlinksInPath()
        let dest = baseCanonical.appendingPathComponent(pluginID, isDirectory: true).resolvingSymlinksInPath()
        guard dest.deletingLastPathComponent().path == baseCanonical.path, dest.lastPathComponent == pluginID else {
            throw PluginInstallerError.invalidPluginID(pluginID)
        }
        return dest
    }

    // MARK: - Install & Uninstall

    public func install(source: String, projectRoot: String? = nil) async throws -> PluginInstallResult {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else {
            throw PluginInstallerError.invalidSource(source)
        }

        let fm = FileManager.default
        var tempCloneDir: URL?
        defer {
            if let tempCloneDir {
                try? fm.removeItem(at: tempCloneDir)
            }
        }

        let sourceDir: URL
        if trimmed.hasPrefix("local://") {
            let rel = String(trimmed.dropFirst("local://".count))
            guard !rel.contains("..") else { throw PluginInstallerError.invalidSource(source) }
            let base = projectRoot ?? fm.currentDirectoryPath
            sourceDir = URL(fileURLWithPath: base).appendingPathComponent(rel, isDirectory: true)
        } else if fm.fileExists(atPath: (trimmed as NSString).expandingTildeInPath) {
            sourceDir = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            if trimmed.hasPrefix("file://") || trimmed.hasPrefix("/") {
                throw PluginInstallerError.invalidSource(source)
            }
            let repoURL: String
            if trimmed.hasPrefix("https://") {
                repoURL = trimmed
            } else if trimmed.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil {
                repoURL = "https://github.com/\(trimmed).git"
            } else {
                throw PluginInstallerError.invalidSource(source)
            }
            let staging = URL(fileURLWithPath: "/tmp/rita-plug-\(UUID().uuidString.prefix(8))", isDirectory: true)
            tempCloneDir = staging
            try cloneRepository(url: repoURL, to: staging)
            sourceDir = staging
        }

        let manifestURL = sourceDir.appendingPathComponent("plugin.json")
        guard fm.fileExists(atPath: manifestURL.path),
              let data = try? Data(contentsOf: manifestURL) else {
            throw PluginInstallerError.manifestMissing(sourceDir.path)
        }
        let manifest = try RitaJSON.makeDecoder().decode(PluginManifest.self, from: data)
        try fm.createDirectory(at: userPluginsDir, withIntermediateDirectories: true)
        let destDir = try validatedDestinationDir(for: manifest.id)

        let report = await pluginHost.preflightCheck(manifest: manifest, directoryPath: sourceDir.path)
        if let problem = report.conflicts.first(where: { $0.severity == "error" }) {
            throw PluginInstallerError.blocked(problem.message)
        }
        let source = sourceDir.standardizedFileURL.resolvingSymlinksInPath().path
        guard source != destDir.path, !source.hasPrefix(destDir.path + "/"), !destDir.path.hasPrefix(source + "/") else {
            throw PluginInstallerError.invalidSource(source)
        }
        let staging = userPluginsDir.appendingPathComponent(".install-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.copyItem(at: sourceDir, to: staging)
            let gitDir = staging.appendingPathComponent(".git")
            if fm.fileExists(atPath: gitDir.path) {
                try fm.removeItem(at: gitDir)
            }
            _ = try PluginHost.resolveSafeEntrypoint(pluginDir: staging.path, entrypoint: manifest.entrypoint)
            try await pluginHost.disableForInstallation(id: manifest.id)
            if fm.fileExists(atPath: destDir.path) {
                _ = try fm.replaceItemAt(destDir, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: destDir)
            }
        } catch {
            throw PluginInstallerError.copyFailed(error.localizedDescription)
        }

        // Security P0: newly installed plugins NEVER auto-enable; explicit user opt-in is required.
        _ = await pluginHost.discover(projectRoot: projectRoot)
        let discovered = DiscoveredPlugin(manifest: manifest, directoryPath: destDir.path, enabled: false)

        return PluginInstallResult(plugin: discovered, report: report, installedPath: destDir.path)
    }

    public func uninstall(id: String, projectRoot: String? = nil) async throws {
        try FileManager.default.createDirectory(at: userPluginsDir, withIntermediateDirectories: true)
        let destDir = try validatedDestinationDir(for: id)
        guard FileManager.default.fileExists(atPath: destDir.path) else { throw PluginHostError.pluginNotFound(id) }
        try FileManager.default.removeItem(at: destDir)
        _ = await pluginHost.discover(projectRoot: projectRoot)
    }

    private func cloneRepository(url: String, to destination: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["clone", "--depth", "1", "--", url, destination.path]
        proc.standardInput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit \(proc.terminationStatus)"
            throw PluginInstallerError.gitCloneFailed(errText)
        }
    }
}
