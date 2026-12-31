import Foundation

// MARK: - Typed UI Slot Registry Contracts

/// Predefined native SwiftUI host slots where built-in or external JSON-RPC plugins
/// may mount declarative UI descriptors without breaking Golden Gate / UI-Guard rules.
public enum UISlotID: String, Codable, Sendable, CaseIterable {
    case sidebarTop = "sidebar.top"
    case sidebarFooter = "sidebar.footer"
    case toolbarTrailing = "toolbar.trailing"
    case composerAccessory = "composer.accessory"
    case messageInline = "message.inline"
    case inspectorPane = "inspector.pane"
}

public enum SemanticTone: String, Codable, Sendable {
    case neutral
    case positive
    case warning
    case error
}

/// Declarative, serializable UI DSL rendered exclusively by the native SwiftUI host.
/// Plugins never render raw HTML/WebView or bypass UI-Guard constraints.
public indirect enum UIElementDescriptor: Codable, Sendable, Equatable {
    case label(text: String, tone: SemanticTone = .neutral)
    case monospacedMetric(label: String, value: String, hoverDetail: String? = nil)
    case ringGauge(label: String, ratio: Double, valueText: String, hoverDetail: String? = nil, tone: SemanticTone = .neutral)
    case actionButton(actionID: String, title: String, systemImage: String? = nil, tone: SemanticTone = .neutral)
    case stack(axis: String, items: [UIElementDescriptor])
}

public struct SlotContribution: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let pluginID: String
    public let slot: UISlotID
    public let priority: Int
    public let element: UIElementDescriptor

    public init(
        id: String,
        pluginID: String,
        slot: UISlotID,
        priority: Int = 0,
        element: UIElementDescriptor
    ) {
        self.id = id
        self.pluginID = pluginID
        self.slot = slot
        self.priority = priority
        self.element = element
    }

    enum CodingKeys: String, CodingKey {
        case id, slot, priority, element
        case pluginID = "plugin_id"
    }
}

// MARK: - Monotonic Tool Guard (deny > ask > allow)

public enum ToolGuardDecision: String, Codable, Sendable, Comparable {
    case allow
    case ask
    case deny

    private var precedence: Int {
        switch self {
        case .allow: return 0
        case .ask: return 1
        case .deny: return 2
        }
    }

    public static func < (lhs: ToolGuardDecision, rhs: ToolGuardDecision) -> Bool {
        lhs.precedence < rhs.precedence
    }
}

public struct ToolGuardRule: Codable, Sendable, Equatable {
    public let toolPattern: String
    public let decision: ToolGuardDecision
    public let reason: String?

    public init(toolPattern: String, decision: ToolGuardDecision, reason: String? = nil) {
        self.toolPattern = toolPattern
        self.decision = decision
        self.reason = reason
    }

    enum CodingKeys: String, CodingKey {
        case decision, reason
        case toolPattern = "tool_pattern"
    }
}

public enum ToolGuardEvaluator {
    /// Evaluates matching rules monotonically: `deny` always overrides `ask`,
    /// and `ask` always overrides `allow`. If no rule matches, defaults to `.ask`.
    public static func evaluate(toolName: String, rules: [ToolGuardRule]) -> ToolGuardDecision {
        var matchedDecision: ToolGuardDecision?
        for rule in rules where matches(pattern: rule.toolPattern, value: toolName) {
            if let current = matchedDecision {
                matchedDecision = max(current, rule.decision)
            } else {
                matchedDecision = rule.decision
            }
            if matchedDecision == .deny {
                return .deny
            }
        }
        return matchedDecision ?? .ask
    }

    private static func matches(pattern: String, value: String) -> Bool {
        if pattern == "*" { return true }
        if pattern.hasSuffix("*") {
            let prefix = String(pattern.dropLast())
            return value.hasPrefix(prefix)
        }
        return pattern == value
    }
}

// MARK: - DSH-Grade Plugin Manifest & JSON-RPC 2.0 Contracts

public enum PluginHookName: String, Codable, Sendable, CaseIterable {
    case beforeRun = "before_run"
    case afterRun = "after_run"
    case beforeToolCall = "before_tool_call"
    case afterToolCall = "after_tool_call"
    case onMessage = "on_message"
    case quota
}

public enum PluginRenderMode: String, Codable, Sendable {
    /// 90% of plugins: zero-WebView native SwiftUI declarative Slot nodes.
    case declarative = "declarative"
    /// 10% heavy interactive plugins (e.g. device screen mirror / canvas):
    /// sandboxed WKWebView restricted strictly to loopback URLs (`127.0.0.1` / `localhost`).
    case sandboxWeb = "sandbox_web"
}

public struct PluginSidebarItemManifest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let systemImage: String
    public let priority: Int
    public let renderMode: PluginRenderMode
    public let panelID: String?

    public init(
        id: String,
        title: String,
        systemImage: String = "puzzlepiece.extension",
        priority: Int = 0,
        renderMode: PluginRenderMode = .declarative,
        panelID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.priority = priority
        self.renderMode = renderMode
        self.panelID = panelID
    }

    enum CodingKeys: String, CodingKey {
        case id, title, priority
        case systemImage = "system_image"
        case renderMode = "render_mode"
        case panelID = "panel_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.systemImage = try c.decodeIfPresent(String.self, forKey: .systemImage) ?? "puzzlepiece.extension"
        self.priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 0
        self.renderMode = try c.decodeIfPresent(PluginRenderMode.self, forKey: .renderMode) ?? .declarative
        self.panelID = try c.decodeIfPresent(String.self, forKey: .panelID)
    }
}

public struct PluginToolManifest: Codable, Sendable, Equatable, Identifiable {
    public let name: String
    public let description: String
    public let inputSchema: JSONValue?
    public let pipelineVerifier: Bool?

    public var id: String { name }

    public init(name: String, description: String, inputSchema: JSONValue? = nil, pipelineVerifier: Bool? = nil) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.pipelineVerifier = pipelineVerifier
    }

    enum CodingKeys: String, CodingKey {
        case name, description
        case inputSchema = "input_schema"
        case pipelineVerifier = "pipeline_verifier"
    }
}

public struct PluginComposerActionManifest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let systemImage: String
    public let priority: Int

    public init(id: String, title: String, systemImage: String = "wand.and.stars", priority: Int = 0) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.priority = priority
    }

    enum CodingKeys: String, CodingKey {
        case id, title, priority
        case systemImage = "system_image"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.systemImage = try c.decodeIfPresent(String.self, forKey: .systemImage) ?? "wand.and.stars"
        self.priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 0
    }
}

public struct PluginInspectorPanelManifest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let systemImage: String
    public let tint: String?
    public let shortcutHint: String?
    public let renderMode: PluginRenderMode
    public let priority: Int

    public init(
        id: String,
        title: String,
        systemImage: String = "puzzlepiece.extension",
        tint: String? = "indigo",
        shortcutHint: String? = nil,
        renderMode: PluginRenderMode = .declarative,
        priority: Int = 0
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.shortcutHint = shortcutHint
        self.renderMode = renderMode
        self.priority = priority
    }

    enum CodingKeys: String, CodingKey {
        case id, title, tint, priority
        case systemImage = "system_image"
        case shortcutHint = "shortcut_hint"
        case renderMode = "render_mode"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.systemImage = try c.decodeIfPresent(String.self, forKey: .systemImage) ?? "puzzlepiece.extension"
        self.tint = try c.decodeIfPresent(String.self, forKey: .tint)
        self.shortcutHint = try c.decodeIfPresent(String.self, forKey: .shortcutHint)
        self.renderMode = try c.decodeIfPresent(PluginRenderMode.self, forKey: .renderMode) ?? .declarative
        self.priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 0
    }
}

public struct PluginManifest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let version: String
    public let description: String?
    public let category: String?
    public let minRitaVersion: String?
    public let entrypoint: String
    public let hooks: [PluginHookName]
    public let sidebarItems: [PluginSidebarItemManifest]
    public let inspectorPanels: [PluginInspectorPanelManifest]
    public let composerActions: [PluginComposerActionManifest]
    public let tools: [PluginToolManifest]
    public let toolRules: [ToolGuardRule]
    public let permissions: [String]
    public let dependencies: [String]

    public init(
        id: String,
        name: String,
        version: String,
        description: String? = nil,
        category: String? = nil,
        minRitaVersion: String? = nil,
        entrypoint: String,
        hooks: [PluginHookName] = [],
        sidebarItems: [PluginSidebarItemManifest] = [],
        inspectorPanels: [PluginInspectorPanelManifest] = [],
        composerActions: [PluginComposerActionManifest] = [],
        tools: [PluginToolManifest] = [],
        toolRules: [ToolGuardRule] = [],
        permissions: [String] = [],
        dependencies: [String] = []
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.category = category
        self.minRitaVersion = minRitaVersion
        self.entrypoint = entrypoint
        self.hooks = hooks
        self.sidebarItems = sidebarItems
        self.inspectorPanels = inspectorPanels
        self.composerActions = composerActions
        self.tools = tools
        self.toolRules = toolRules
        self.permissions = permissions
        self.dependencies = dependencies
    }

    enum CodingKeys: String, CodingKey {
        case id, name, version, description, category, entrypoint, hooks, tools, permissions, dependencies
        case minRitaVersion = "min_rita_version"
        case sidebarItems = "sidebar_items"
        case inspectorPanels = "inspector_panels"
        case composerActions = "composer_actions"
        case toolRules = "tool_rules"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.version = try c.decode(String.self, forKey: .version)
        self.description = try c.decodeIfPresent(String.self, forKey: .description)
        self.category = try c.decodeIfPresent(String.self, forKey: .category)
        self.minRitaVersion = try c.decodeIfPresent(String.self, forKey: .minRitaVersion)
        self.entrypoint = try c.decode(String.self, forKey: .entrypoint)
        self.hooks = try c.decodeIfPresent([PluginHookName].self, forKey: .hooks) ?? []
        self.sidebarItems = try c.decodeIfPresent([PluginSidebarItemManifest].self, forKey: .sidebarItems) ?? []
        self.inspectorPanels = try c.decodeIfPresent([PluginInspectorPanelManifest].self, forKey: .inspectorPanels) ?? []
        self.composerActions = try c.decodeIfPresent([PluginComposerActionManifest].self, forKey: .composerActions) ?? []
        self.tools = try c.decodeIfPresent([PluginToolManifest].self, forKey: .tools) ?? []
        self.toolRules = try c.decodeIfPresent([ToolGuardRule].self, forKey: .toolRules) ?? []
        self.permissions = try c.decodeIfPresent([String].self, forKey: .permissions) ?? []
        self.dependencies = try c.decodeIfPresent([String].self, forKey: .dependencies) ?? []
    }
}

// MARK: - Plugin Kernel v3: Dependency Graph & Enforced Capability Permissions

public struct PluginDependencyGraphResult: Codable, Sendable, Equatable {
    public let loadOrder: [String]
    public let missingDependencies: [String: [String]]
    public let cyclicPluginIDs: [String]

    public var isHealthy: Bool {
        missingDependencies.isEmpty && cyclicPluginIDs.isEmpty
    }

    public init(loadOrder: [String], missingDependencies: [String: [String]], cyclicPluginIDs: [String]) {
        self.loadOrder = loadOrder
        self.missingDependencies = missingDependencies
        self.cyclicPluginIDs = cyclicPluginIDs
    }

    enum CodingKeys: String, CodingKey {
        case loadOrder = "load_order"
        case missingDependencies = "missing_dependencies"
        case cyclicPluginIDs = "cyclic_plugin_ids"
    }
}

/// Deterministic topological dependency resolver (Kahn's algorithm) with missing-dep and cycle detection.
public enum PluginDependencyResolver {
    public static func resolve(manifests: [PluginManifest]) -> PluginDependencyGraphResult {
        let byID = Dictionary(uniqueKeysWithValues: manifests.map { ($0.id, $0) })
        let allIDs = Set(byID.keys)

        var missing: [String: [String]] = [:]
        var inDegree: [String: Int] = [:]
        var dependents: [String: [String]] = [:]

        for m in manifests {
            inDegree[m.id] = 0
        }

        for m in manifests {
            let uniqueDeps = Array(Set(m.dependencies)).sorted()
            var missingForThis: [String] = []
            for dep in uniqueDeps {
                if !allIDs.contains(dep) {
                    missingForThis.append(dep)
                } else {
                    inDegree[m.id, default: 0] += 1
                    dependents[dep, default: []].append(m.id)
                }
            }
            if !missingForThis.isEmpty {
                missing[m.id] = missingForThis
            }
        }

        var queue = inDegree.filter { $0.value == 0 }.map(\.key).sorted()
        var order: [String] = []
        while !queue.isEmpty {
            let node = queue.removeFirst()
            order.append(node)
            for next in (dependents[node] ?? []).sorted() {
                inDegree[next, default: 0] -= 1
                if inDegree[next] == 0 {
                    queue.append(next)
                    queue.sort()
                }
            }
        }

        let orderedSet = Set(order)
        let cyclic = allIDs.subtracting(orderedSet).sorted()
        return PluginDependencyGraphResult(
            loadOrder: order,
            missingDependencies: missing,
            cyclicPluginIDs: cyclic
        )
    }
}

public enum PluginPermissionError: Error, LocalizedError, Sendable, Equatable {
    case permissionDenied(pluginID: String, required: String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let pid, let perm):
            return "插件 \(pid) 未声明所需权限：\(perm)"
        }
    }
}

/// Runtime-enforced capability guard for out-of-process JSON-RPC plugins.
public enum PluginPermissionGuard {
    public static func assertAllowed(permission: String, manifest: PluginManifest) throws {
        let declared = Set(manifest.permissions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let req = permission.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard declared.contains(req) || declared.contains("*") else {
            throw PluginPermissionError.permissionDenied(pluginID: manifest.id, required: permission)
        }
    }
}

// MARK: - Multi-Plugin Conflict & Marketplace Contracts

public enum PluginConflictKind: String, Codable, Sendable {
    case toolNameCollision = "tool_name_collision"
    case shortcutCollision = "shortcut_collision"
    case slotIDCollision = "slot_id_collision"
    case hostVersionMismatch = "host_version_mismatch"
    case missingRuntime = "missing_runtime"
    case entrypointInvalid = "entrypoint_invalid"
}

public struct PluginConflict: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: PluginConflictKind
    public let severity: String // "warning" | "error"
    public let pluginID: String
    public let otherPluginID: String?
    public let resource: String
    public let message: String
    public let resolution: String

    public init(
        kind: PluginConflictKind,
        severity: String = "warning",
        pluginID: String,
        otherPluginID: String? = nil,
        resource: String,
        message: String,
        resolution: String
    ) {
        self.id = "\(kind.rawValue):\(pluginID):\(resource)"
        self.kind = kind
        self.severity = severity
        self.pluginID = pluginID
        self.otherPluginID = otherPluginID
        self.resource = resource
        self.message = message
        self.resolution = resolution
    }
}

public struct PluginPreflightReport: Codable, Sendable, Equatable {
    public let pluginID: String
    public let pluginName: String
    public let version: String
    public let conflicts: [PluginConflict]
    public let isSafeToEnable: Bool

    public init(
        pluginID: String,
        pluginName: String,
        version: String,
        conflicts: [PluginConflict]
    ) {
        self.pluginID = pluginID
        self.pluginName = pluginName
        self.version = version
        self.conflicts = conflicts
        self.isSafeToEnable = !conflicts.contains(where: { $0.severity == "error" })
    }
}

public struct PluginRegistryEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let version: String
    public let summary: String
    public let category: String
    public let author: String
    public let repoURL: String
    public let systemImage: String
    public let permissions: [String]
    public let slots: [String]

    public init(
        id: String,
        name: String,
        version: String,
        summary: String,
        category: String,
        author: String,
        repoURL: String,
        systemImage: String = "puzzlepiece.extension",
        permissions: [String] = [],
        slots: [String] = []
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.summary = summary
        self.category = category
        self.author = author
        self.repoURL = repoURL
        self.systemImage = systemImage
        self.permissions = permissions
        self.slots = slots
    }

    enum CodingKeys: String, CodingKey {
        case id, name, version, summary, category, author, permissions, slots
        case repoURL = "repo_url"
        case systemImage = "system_image"
    }
}

public struct DiscoveredPlugin: Codable, Sendable, Equatable, Identifiable {
    public let manifest: PluginManifest
    public let directoryPath: String
    public let enabled: Bool

    public var id: String { manifest.id }

    public init(manifest: PluginManifest, directoryPath: String, enabled: Bool = true) {
        self.manifest = manifest
        self.directoryPath = directoryPath
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case manifest, enabled
        case directoryPath = "directory_path"
    }
}

public struct JSONRPCRequest: Codable, Sendable {
    public let jsonrpc: String
    public let id: Int
    public let method: String
    public let params: JSONValue

    public init(id: Int = 1, method: String, params: JSONValue = .object([:])) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct JSONRPCErrorObject: Codable, Sendable, Equatable {
    public let code: Int
    public let message: String
}

public struct JSONRPCResponse: Codable, Sendable {
    public let jsonrpc: String?
    public let id: Int?
    public let result: JSONValue?
    public let error: JSONRPCErrorObject?
}
