import Foundation

// MARK: - Typed UI Slot Registry Contracts

/// Predefined native SwiftUI host slots where built-in or external JSON-RPC plugins
/// may mount declarative UI descriptors without breaking Golden Gate / UI-Guard rules.
public enum UISlotID: String, Codable, Sendable, CaseIterable {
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
}

public struct PluginInspectorPanelManifest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let systemImage: String
    public let tint: String?
    public let shortcutHint: String?

    public init(
        id: String,
        title: String,
        systemImage: String = "puzzlepiece.extension",
        tint: String? = "indigo",
        shortcutHint: String? = nil
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.shortcutHint = shortcutHint
    }

    enum CodingKeys: String, CodingKey {
        case id, title, tint
        case systemImage = "system_image"
        case shortcutHint = "shortcut_hint"
    }
}

public struct PluginManifest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let version: String
    public let description: String?
    public let entrypoint: String
    public let hooks: [PluginHookName]
    public let inspectorPanels: [PluginInspectorPanelManifest]
    public let toolRules: [ToolGuardRule]
    public let permissions: [String]

    public init(
        id: String,
        name: String,
        version: String,
        description: String? = nil,
        entrypoint: String,
        hooks: [PluginHookName] = [],
        inspectorPanels: [PluginInspectorPanelManifest] = [],
        toolRules: [ToolGuardRule] = [],
        permissions: [String] = []
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.entrypoint = entrypoint
        self.hooks = hooks
        self.inspectorPanels = inspectorPanels
        self.toolRules = toolRules
        self.permissions = permissions
    }

    enum CodingKeys: String, CodingKey {
        case id, name, version, description, entrypoint, hooks, permissions
        case inspectorPanels = "inspector_panels"
        case toolRules = "tool_rules"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.version = try c.decode(String.self, forKey: .version)
        self.description = try c.decodeIfPresent(String.self, forKey: .description)
        self.entrypoint = try c.decode(String.self, forKey: .entrypoint)
        self.hooks = try c.decodeIfPresent([PluginHookName].self, forKey: .hooks) ?? []
        self.inspectorPanels = try c.decodeIfPresent([PluginInspectorPanelManifest].self, forKey: .inspectorPanels) ?? []
        self.toolRules = try c.decodeIfPresent([ToolGuardRule].self, forKey: .toolRules) ?? []
        self.permissions = try c.decodeIfPresent([String].self, forKey: .permissions) ?? []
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
