import Foundation
import Darwin
import RitaProtocol

public struct CodexConfigInspection: Sendable, Equatable {
    public let channelMode: CodexChannelMode
    public let modelProvider: String?
    public let providerBaseURL: String?
    public let hasAuthJSON: Bool
    public let officialQuotaSupported: Bool

    public func toMetadataJSON() -> String {
        let payload: [String: JSONValue] = [
            "channel_mode": .string(channelMode.rawValue),
            "model_provider": modelProvider.map(JSONValue.string) ?? .null,
            "provider_base_url": providerBaseURL.map(JSONValue.string) ?? .null,
            "has_auth_json": .bool(hasAuthJSON),
            "official_quota_supported": .bool(officialQuotaSupported)
        ]
        if let data = try? RitaJSON.makeEncoder().encode(JSONValue.object(payload)),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return "{}"
    }
}

/// Concurrent local CLI discovery and health prober for Rita's 5 supported engines:
/// Codex, Claude Code, Antigravity (`agy`), DeepSeek Harness (`dsh`), and WorkBuddy (standalone `codebuddy` or `workbuddy`).
public struct EngineProber: Sendable {
    private let environment: [String: String]
    private let homeDirectory: String
    private let versionTimeoutSeconds: TimeInterval

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        versionTimeoutSeconds: TimeInterval = 6.0
    ) {
        self.environment = environment
        self.homeDirectory = homeDirectory
        self.versionTimeoutSeconds = versionTimeoutSeconds
    }

    public func probeAll() async -> [EngineRecord] {
        await withTaskGroup(of: EngineRecord.self) { group in
            for engine in EngineID.allCases {
                group.addTask {
                    await self.probe(engine)
                }
            }
            var records: [EngineRecord] = []
            for await record in group {
                records.append(record)
            }
            return records.sorted { $0.id.rawValue < $1.id.rawValue }
        }
    }

    public func probe(_ engine: EngineID) async -> EngineRecord {
        let now = Date()
        let codexInspection: CodexConfigInspection? = (engine == .codex) ? inspectCodexConfig() : nil
        let metadataJSON = buildEngineMetadataJSON(for: engine, codexInspection: codexInspection)

        guard let execPath = resolveExecutable(for: engine) else {
            return EngineRecord(
                id: engine,
                displayName: engine.displayName,
                status: .notInstalled,
                executablePath: nil,
                version: nil,
                codexChannelMode: codexInspection?.channelMode,
                quotaMetadataJSON: metadataJSON,
                lastError: nil,
                probedAt: now
            )
        }

        let versionResult = await runProbe(engine: engine, executablePath: execPath, arguments: ["--version"])
        switch versionResult {
        case .success(let version):
            return EngineRecord(
                id: engine,
                displayName: engine.displayName,
                status: .ready,
                executablePath: execPath,
                version: version.components(separatedBy: .newlines).first,
                codexChannelMode: codexInspection?.channelMode,
                quotaMetadataJSON: metadataJSON,
                lastError: nil,
                probedAt: now
            )
        case .failure(let error):
            return EngineRecord(
                id: engine,
                displayName: engine.displayName,
                status: .degraded,
                executablePath: execPath,
                version: nil,
                codexChannelMode: codexInspection?.channelMode,
                quotaMetadataJSON: metadataJSON,
                lastError: error.localizedDescription,
                probedAt: now
            )
        }
    }

    // MARK: - Local Engine Configured Model Discovery (Zero Secret Read)

    private func buildEngineMetadataJSON(for engine: EngineID, codexInspection: CodexConfigInspection?) -> String? {
        var dict: [String: Any] = [:]
        if let codex = codexInspection {
            dict["channel_mode"] = codex.channelMode.rawValue
            if let mp = codex.modelProvider { dict["model_provider"] = mp }
            if let url = codex.providerBaseURL { dict["provider_base_url"] = url }
            dict["has_auth_json"] = codex.hasAuthJSON
            dict["official_quota_supported"] = codex.officialQuotaSupported
        }

        let (defaultModel, models) = discoverConfiguredModels(for: engine)
        if let defaultModel, !defaultModel.isEmpty {
            dict["default_model"] = defaultModel
        }
        if !models.isEmpty {
            dict["configured_models"] = models.map { m -> [String: Any] in
                var entry: [String: Any] = ["id": m.id]
                if let name = m.displayName, !name.isEmpty { entry["name"] = name }
                if !m.reasoningEfforts.isEmpty { entry["reasoning_efforts"] = m.reasoningEfforts }
                return entry
            }
        }

        guard !dict.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return codexInspection?.toMetadataJSON()
        }
        return str
    }

    /// Reads only non-secret model IDs / display names from each engine's local config files.
    public func discoverConfiguredModels(for engine: EngineID) -> (defaultModel: String?, models: [DiscoveredEngineModel]) {
        switch engine {
        case .dsh:
            return discoverDSHConfiguredModels()
        case .codex:
            return discoverCodexConfiguredModels()
        case .claude:
            return discoverClaudeConfiguredModels()
        case .antigravity, .workbuddy:
            return (nil, [])
        }
    }

    private func discoverDSHConfiguredModels() -> (String?, [DiscoveredEngineModel]) {
        let candidates = [
            (homeDirectory as NSString).appendingPathComponent(".dsh/profiles/headless/cordis.patch.yml"),
            (homeDirectory as NSString).appendingPathComponent(".dsh/profiles/desktop/cordis.patch.yml"),
            (homeDirectory as NSString).appendingPathComponent(".dsh/settings.yaml.imported")
        ]

        var defaultModel: String? = nil
        var models: [DiscoveredEngineModel] = []
        var seenIDs: Set<String> = []

        for path in candidates {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            let lines = text.components(separatedBy: .newlines)

            var section: String = ""
            var inModelsBlock = false
            var modelsIndent = 0
            var currentModelID: String? = nil
            var currentModelName: String? = nil
            var currentEfforts: [String] = []
            var inReasoningEfforts = false
            var reasoningIndent = 0

            func flushCurrentModel() {
                if let id = currentModelID, !id.isEmpty, !seenIDs.contains(id) {
                    seenIDs.insert(id)
                    models.append(DiscoveredEngineModel(
                        id: id,
                        displayName: currentModelName,
                        reasoningEfforts: currentEfforts
                    ))
                }
                currentModelID = nil
                currentModelName = nil
                currentEfforts = []
                inReasoningEfforts = false
            }

            for rawLine in lines {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                let indent = rawLine.prefix { $0 == " " }.count

                // Detect plugin section transitions
                if trimmed.contains("dsh-agent-default-model") || trimmed == "agent-default-model:" {
                    flushCurrentModel()
                    inModelsBlock = false
                    section = "default-model"
                    continue
                }
                if trimmed.contains("dsh-llm-pi-ai") {
                    flushCurrentModel()
                    inModelsBlock = false
                    section = "llm"
                    continue
                }
                if indent <= 2 && trimmed.hasPrefix("- id:") && !trimmed.contains("dsh-llm") {
                    flushCurrentModel()
                    inModelsBlock = false
                    section = ""
                    continue
                }

                // Extract default model
                if section == "default-model" && trimmed.hasPrefix("model:") {
                    let val = stripYAMLQuotes(String(trimmed.dropFirst("model:".count)))
                    if defaultModel == nil, !val.isEmpty {
                        defaultModel = val
                    }
                    continue
                }

                // Enter/exit `models:` block (works in both cordis.patch.yml and settings.yaml.imported)
                if trimmed == "models:" {
                    flushCurrentModel()
                    inModelsBlock = true
                    modelsIndent = indent
                    continue
                }

                if inModelsBlock {
                    if indent < modelsIndent || (indent == modelsIndent && !trimmed.hasPrefix("- id:")) {
                        flushCurrentModel()
                        inModelsBlock = false
                        continue
                    }

                    if trimmed.hasPrefix("- id:") {
                        flushCurrentModel()
                        currentModelID = stripYAMLQuotes(String(trimmed.dropFirst("- id:".count)))
                        continue
                    }

                    if currentModelID != nil {
                        if inReasoningEfforts {
                            if indent <= reasoningIndent {
                                inReasoningEfforts = false
                            } else if let colon = trimmed.firstIndex(of: ":") {
                                let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
                                let val = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                                if !key.isEmpty && val != "null" {
                                    currentEfforts.append(key)
                                }
                                continue
                            }
                        }

                        if trimmed.hasPrefix("name:") {
                            currentModelName = stripYAMLQuotes(String(trimmed.dropFirst("name:".count)))
                        } else if trimmed == "reasoningEfforts:" {
                            inReasoningEfforts = true
                            reasoningIndent = indent
                        }
                    }
                }
            }
            flushCurrentModel()
            if !models.isEmpty { break }
        }

        // Ensure defaultModel appears first if discovered
        if let def = defaultModel, !seenIDs.contains(def) {
            models.insert(DiscoveredEngineModel(id: def), at: 0)
        } else if let def = defaultModel, let idx = models.firstIndex(where: { $0.id == def }), idx > 0 {
            let item = models.remove(at: idx)
            models.insert(item, at: 0)
        }

        return (defaultModel, models)
    }

    public static func isPlaceholderModel(_ model: String?) -> Bool {
        guard let m = model?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty else { return false }
        return m.hasPrefix("__") && m.hasSuffix("__") && m.count > 4
    }

    public struct CodexCustomProviderConfig: Sendable {
        public let defaultModel: String?
        public let providerID: String?
        public let baseURL: String?
        public let bearerToken: String?
    }

    public func readCodexProviderConfig() -> CodexCustomProviderConfig {
        let configPath = (homeDirectory as NSString).appendingPathComponent(".codex/config.toml")
        guard let text = try? String(contentsOfFile: configPath, encoding: .utf8) else {
            return CodexCustomProviderConfig(defaultModel: nil, providerID: nil, baseURL: nil, bearerToken: nil)
        }
        var defaultModel: String? = nil
        var providerID: String? = nil
        var currentSection: String = ""
        var providerBaseURLs: [String: String] = [:]
        var providerTokens: [String: String] = [:]

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let eqIdx = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let val = stripYAMLQuotes(String(line[line.index(after: eqIdx)...]))

            if currentSection.isEmpty {
                if key == "model", defaultModel == nil, !val.isEmpty {
                    defaultModel = val
                } else if key == "model_provider", providerID == nil, !val.isEmpty {
                    providerID = val
                }
            } else if currentSection.hasPrefix("model_providers.") {
                let prov = String(currentSection.dropFirst("model_providers.".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if key == "base_url", !val.isEmpty {
                    providerBaseURLs[prov] = val
                } else if key == "experimental_bearer_token", !val.isEmpty {
                    providerTokens[prov] = val
                }
            }
        }

        let activeProv = providerID
        let baseURL = activeProv.flatMap { providerBaseURLs[$0] }
        var token = activeProv.flatMap { providerTokens[$0] }
        if token == nil {
            let authPath = (homeDirectory as NSString).appendingPathComponent(".codex/auth.json")
            if let data = try? Data(contentsOf: URL(fileURLWithPath: authPath)),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let apiKey = obj["OPENAI_API_KEY"] as? String,
               !apiKey.isEmpty {
                token = apiKey
            }
        }
        return CodexCustomProviderConfig(
            defaultModel: defaultModel,
            providerID: activeProv,
            baseURL: baseURL,
            bearerToken: token
        )
    }

    /// Resolves a real executable model for `codex exec` when CC-Switch / third-party `custom` providers
    /// leave a pending-catalog placeholder (such as `__tokenmart_pending_catalog__`) in `~/.codex/config.toml`.
    /// Resolution order:
    /// 1. Explicit non-placeholder model
    /// 2. Live `GET <base_url>/models` against the active custom provider (2.5s timeout, token never logged)
    /// 3. First `visibility == "list"` model in `~/.codex/models_cache.json`
    /// 4. Immediate fail-fast error (avoids 12s 5x403 retry loop)
    public func resolveEffectiveCodexModel(explicitModel: String?) async -> (model: String?, failFastError: String?) {
        let trimmedExplicit = explicitModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = trimmedExplicit, !m.isEmpty, !Self.isPlaceholderModel(m) {
            return (m, nil)
        }

        let cfg = readCodexProviderConfig()
        // Normal real model in config.toml -> let codex CLI use it directly
        if let def = cfg.defaultModel, !def.isEmpty, !Self.isPlaceholderModel(def) {
            return (nil, nil)
        }
        // Only intervene when config.toml contains a placeholder like `__tokenmart_pending_catalog__`
        guard let placeholder = cfg.defaultModel, Self.isPlaceholderModel(placeholder) else {
            return (nil, nil)
        }

        // Step A: Query `<base_url>/models` live for third-party API keys with model allowlists
        if let baseURL = cfg.baseURL, !baseURL.isEmpty {
            let normalizedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
            if let url = URL(string: "\(normalizedBase)/models") {
                var req = URLRequest(url: url)
                req.timeoutInterval = 2.5
                if let token = cfg.bearerToken, !token.isEmpty {
                    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                }
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let list = obj["data"] as? [[String: Any]] {
                    let ids = list.compactMap { $0["id"] as? String }.filter { !$0.isEmpty && !Self.isPlaceholderModel($0) }
                    if let firstAllowed = ids.first {
                        return (firstAllowed, nil)
                    }
                }
            }
        }

        // Step B: Fallback to `~/.codex/models_cache.json` (same cache Codex Desktop uses)
        let cachedModels = readCodexModelsCache()
        if let firstCached = cachedModels.first {
            return (firstCached.id, nil)
        }

        // Step C: Fail fast instead of letting Codex CLI retry 5x403 for 12+ seconds
        return (
            nil,
            "当前 Codex 第三方渠道配置为待同步占位模型（\(placeholder)），且未能从渠道 /models 或本地 models_cache.json 解析出可用模型。请在 CC-Switch 切换有效模型后重试。"
        )
    }

    private func readCodexModelsCache() -> [DiscoveredEngineModel] {
        let cachePath = (homeDirectory as NSString).appendingPathComponent(".codex/models_cache.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: cachePath)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["models"] as? [[String: Any]] else {
            return []
        }
        var visible: [DiscoveredEngineModel] = []
        var hidden: [DiscoveredEngineModel] = []
        for item in list {
            guard let id = (item["slug"] as? String) ?? (item["id"] as? String),
                  !id.isEmpty,
                  !Self.isPlaceholderModel(id) else { continue }
            let display = item["display_name"] as? String
            let model = DiscoveredEngineModel(id: id, displayName: display)
            if (item["visibility"] as? String) == "list" {
                visible.append(model)
            } else {
                hidden.append(model)
            }
        }
        return visible.isEmpty ? hidden : visible
    }

    private func discoverCodexConfiguredModels() -> (String?, [DiscoveredEngineModel]) {
        let cfg = readCodexProviderConfig()
        let cached = readCodexModelsCache()
        if let def = cfg.defaultModel, !def.isEmpty, !Self.isPlaceholderModel(def) {
            var all = cached
            if !all.contains(where: { $0.id == def }) {
                all.insert(DiscoveredEngineModel(id: def), at: 0)
            }
            return (def, all)
        }
        // Placeholder in config.toml: expose real models from models_cache.json instead of `__*__`
        if let first = cached.first {
            return (first.id, cached)
        }
        return (nil, [])
    }

    private func discoverClaudeConfiguredModels() -> (String?, [DiscoveredEngineModel]) {
        let settingsPath = (homeDirectory as NSString).appendingPathComponent(".claude/settings.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, []) }
        let env = obj["env"] as? [String: Any]
        let model = (obj["model"] as? String) ?? (env?["ANTHROPIC_MODEL"] as? String)
        let aliases = ["ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL"]
        let configured = (obj["availableModels"] as? [String]) ?? aliases.compactMap { env?[$0] as? String }
        var seen = Set<String>()
        let ids = ([model].compactMap { $0 } + configured).filter {
            !$0.isEmpty && !Self.isPlaceholderModel($0) && seen.insert($0).inserted
        }
        return (model, ids.map { DiscoveredEngineModel(id: $0) })
    }

    private func stripYAMLQuotes(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hashIdx = s.firstIndex(of: "#"), !s.hasPrefix("\""), !s.hasPrefix("'") {
            s = String(s[..<hashIdx]).trimmingCharacters(in: .whitespaces)
        }
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            s = String(s.dropFirst().dropLast())
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Executable Resolution

    // Some unpacked DSH distributions retain a launcher pointing at the missing app.asar.
    // Keep version checks and real runs on the same entry point.
    static func configure(_ process: Process, engine: EngineID, path: String, arguments: [String],
                          environment: [String: String]) {
        let launcher = URL(fileURLWithPath: path)
        process.executableURL = launcher
        process.arguments = arguments
        process.environment = environment
        guard engine == .dsh else { return }
        let resolved = launcher.resolvingSymlinksInPath()
        let suffix = "/Contents/Resources/runtime/cli/bin/dsh"
        guard resolved.path.hasSuffix(".app" + suffix) else { return }
        let contents = URL(fileURLWithPath: String(resolved.path.dropLast(suffix.count))).appendingPathComponent("Contents")
        let binary = contents.appendingPathComponent("MacOS/DeepSeek Harness")
        let entry = contents.appendingPathComponent("Resources/app/dsh/node_modules/@deepseek-ai/dsh-desktop-host/lib/cli.js")
        let fm = FileManager.default
        guard !fm.fileExists(atPath: contents.appendingPathComponent("Resources/app.asar").path),
              fm.isExecutableFile(atPath: binary.path), fm.isReadableFile(atPath: entry.path),
              (try? String(contentsOf: resolved, encoding: .utf8))?.contains("app.asar/dsh/") == true else { return }
        process.executableURL = binary
        process.arguments = ["--expose-internals", entry.path] + arguments
        process.environment?["ELECTRON_RUN_AS_NODE"] = "1"
    }

    public func resolveExecutable(for engine: EngineID) -> String? {
        let fm = FileManager.default

        // 1. Explicit RITA_CLI_<ENGINE>_PATH override
        if let overridePath = environment[engine.envOverrideKey], !overridePath.isEmpty {
            let expanded = (overridePath as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }

        let names = engine == .workbuddy ? ["codebuddy", "workbuddy"] : [engine.defaultExecutableName]
        var searchDirs: [String] = []

        // 2. PATH entries
        if let pathEnv = environment["PATH"] {
            searchDirs.append(contentsOf: pathEnv.split(separator: ":").map(String.init))
        }

        // 3. Common macOS developer bin paths (even when launched from Finder without login shell PATH)
        let extraDirs = [
            "\(homeDirectory)/.local/bin",
            "\(homeDirectory)/.local/opt/node-current/bin",
            "\(homeDirectory)/.bun/bin",
            "\(homeDirectory)/.cargo/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin"
        ]
        for dir in extraDirs where !searchDirs.contains(dir) {
            searchDirs.append(dir)
        }

        for name in names {
            for dir in searchDirs where !dir.isEmpty {
                let candidate = (dir as NSString).appendingPathComponent(name)
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }

        // 4. DSH ships a CLI in its macOS app. WorkBuddy uses the standalone CLI only.
        let appDirs = [
            "/Applications",
            "\(homeDirectory)/Applications"
        ]
        switch engine {
        case .dsh:
            for appDir in appDirs {
                guard let entries = try? fm.contentsOfDirectory(atPath: appDir) else { continue }
                let dshApps = entries
                    .filter { $0.hasSuffix(".app") && ($0.hasPrefix("DSH") || $0.localizedCaseInsensitiveContains("DeepSeek")) }
                    .filter { !$0.localizedCaseInsensitiveContains("backup") }
                    .sorted(by: >)
                for app in dshApps {
                    let cliPath = "\(appDir)/\(app)/Contents/Resources/runtime/cli/bin/dsh"
                    if fm.isExecutableFile(atPath: cliPath) {
                        return cliPath
                    }
                }
            }
        default:
            break
        }

        return nil
    }

    // MARK: - Codex `ccswitch` Config Inspector

    /// Inspects `~/.codex/config.toml` and `~/.codex/auth.json`.
    /// Recognizes `ccswitch` setups where `model_provider = "custom"` still routes to
    /// official `chatgpt.com` endpoints, marking `officialQuotaSupported = true`.
    public func inspectCodexConfig(codexDir: String? = nil) -> CodexConfigInspection {
        let baseDir = codexDir ?? (homeDirectory as NSString).appendingPathComponent(".codex")
        let configPath = (baseDir as NSString).appendingPathComponent("config.toml")
        let authPath = (baseDir as NSString).appendingPathComponent("auth.json")
        let hasAuthJSON = FileManager.default.fileExists(atPath: authPath)

        guard let content = try? String(contentsOfFile: configPath, encoding: .utf8) else {
            return CodexConfigInspection(
                channelMode: hasAuthJSON ? .officialDefault : .unknown,
                modelProvider: nil,
                providerBaseURL: nil,
                hasAuthJSON: hasAuthJSON,
                officialQuotaSupported: hasAuthJSON
            )
        }

        return Self.parseCodexConfigTOML(content, hasAuthJSON: hasAuthJSON)
    }

    public static func parseCodexConfigTOML(_ content: String, hasAuthJSON: Bool) -> CodexConfigInspection {
        var currentSection: String = ""
        var topLevelProvider: String?
        var providerBaseURLs: [String: String] = [:]
        var providerDisplayNames: [String: String] = [:]

        for rawLine in content.components(separatedBy: .newlines) {
            let stripped = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            if stripped.isEmpty { continue }

            if stripped.hasPrefix("[") && stripped.hasSuffix("]") {
                currentSection = String(stripped.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
                continue
            }

            guard let eqIndex = stripped.firstIndex(of: "=") else { continue }
            let key = stripped[..<eqIndex].trimmingCharacters(in: .whitespaces)
            let rawVal = stripped[stripped.index(after: eqIndex)...]
                .trimmingCharacters(in: .whitespaces)
            let value = unquoteTOMLString(rawVal)

            if currentSection.isEmpty && key == "model_provider" {
                topLevelProvider = value
            } else if currentSection.hasPrefix("model_providers.") {
                let providerName = String(currentSection.dropFirst("model_providers.".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if key == "base_url" {
                    providerBaseURLs[providerName] = value
                } else if key == "name" {
                    providerDisplayNames[providerName] = value
                }
            }
        }

        guard let provider = topLevelProvider, !provider.isEmpty else {
            return CodexConfigInspection(
                channelMode: .officialDefault,
                modelProvider: nil,
                providerBaseURL: nil,
                hasAuthJSON: hasAuthJSON,
                officialQuotaSupported: hasAuthJSON
            )
        }

        if provider.lowercased() == "openai" {
            return CodexConfigInspection(
                channelMode: .officialDefault,
                modelProvider: provider,
                providerBaseURL: providerBaseURLs[provider],
                hasAuthJSON: hasAuthJSON,
                officialQuotaSupported: hasAuthJSON
            )
        }

        let baseURL = providerBaseURLs[provider]
        let displayName = providerDisplayNames[provider]?.lowercased()
        let isImplicitOfficial = (baseURL == nil || baseURL?.isEmpty == true)
            && (displayName == "openai" || displayName == "chatgpt" || hasAuthJSON)

        if (baseURL.map(isOfficialChatGPTHost) ?? false) || isImplicitOfficial {
            return CodexConfigInspection(
                channelMode: .officialChatGPTViaCustom,
                modelProvider: provider,
                providerBaseURL: baseURL,
                hasAuthJSON: hasAuthJSON,
                officialQuotaSupported: hasAuthJSON
            )
        }

        return CodexConfigInspection(
            channelMode: .customRelay,
            modelProvider: provider,
            providerBaseURL: baseURL,
            hasAuthJSON: hasAuthJSON,
            officialQuotaSupported: false
        )
    }

    private static func isOfficialChatGPTHost(_ rawURL: String) -> Bool {
        guard let url = URL(string: rawURL), let host = url.host?.lowercased() else {
            return false
        }
        return host == "chatgpt.com" || host.hasSuffix(".chatgpt.com")
    }

    private static func stripTOMLComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var escaped = false
        for (idx, ch) in line.enumerated() {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && inDouble {
                escaped = true
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "#" && !inSingle && !inDouble {
                let end = line.index(line.startIndex, offsetBy: idx)
                return String(line[..<end])
            }
        }
        return line
    }

    private static func unquoteTOMLString(_ raw: String) -> String {
        if (raw.hasPrefix("\"") && raw.hasSuffix("\"")) || (raw.hasPrefix("'") && raw.hasSuffix("'")) {
            guard raw.count >= 2 else { return "" }
            return String(raw.dropFirst().dropLast())
        }
        return raw
    }

    // MARK: - Subprocess Version Execution

    private enum ProbeExecError: Error, LocalizedError {
        case launchFailed(String)
        case timedOut
        case nonZeroExit(Int32)

        var errorDescription: String? {
            switch self {
            case .launchFailed(let msg): return "Launch failed: \(msg)"
            case .timedOut: return "Version probe timed out"
            case .nonZeroExit(let code): return "Exited with status \(code)"
            }
        }
    }

    public func availableModelIDs(for engine: EngineID) async -> [String] {
        guard engine == .antigravity || engine == .workbuddy,
              let path = resolveExecutable(for: engine),
              case .success(let output) = await runProbe(engine: engine, executablePath: path,
                  arguments: engine == .antigravity ? ["models"] : ["--help"], timeout: 12) else { return [] }
        let lines = output.components(separatedBy: .newlines)
        if engine == .antigravity {
            return lines.filter { $0.contains("\t") }.compactMap { $0.split(separator: "\t").first.map(String.init) }
        }
        guard let line = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("--model ") }),
              let start = line.range(of: "supported: ("), let end = line.lastIndex(of: ")"), start.upperBound < end else { return [] }
        return line[start.upperBound..<end].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private func runProbe(engine: EngineID, executablePath: String, arguments: [String], timeout: TimeInterval? = nil) async -> Result<String, Error> {
        let timeout = timeout ?? versionTimeoutSeconds
        // Finder lacks the login shell PATH. Probe with the same runtime paths as chat.
        let env = CLIRunner.sanitizedEnvironment(from: environment)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                Self.configure(process, engine: engine, path: executablePath, arguments: arguments, environment: env)
                process.standardInput = FileHandle.nullDevice
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: .failure(ProbeExecError.launchFailed(error.localizedDescription)))
                    return
                }

                // Drain both streams while the child is alive. Keep stdout preferred over diagnostics.
                let handles = [outPipe.fileHandleForReading, errPipe.fileHandleForReading]
                let descriptors = handles.map(\.fileDescriptor)
                for fd in descriptors { _ = fcntl(fd, F_SETFL, O_NONBLOCK) }
                var data = [Data(), Data()]
                var buffer = [UInt8](repeating: 0, count: 16_384)
                let deadline = ContinuousClock.now + .seconds(timeout)
                while true {
                    var drained = false
                    for (index, fd) in descriptors.enumerated() {
                        let count = read(fd, &buffer, buffer.count)
                        if count > 0 {
                            data[index].append(contentsOf: buffer.prefix(min(count, 524_288 - data[index].count)))
                            drained = true
                        }
                    }
                    if !process.isRunning && !drained { break }
                    if ContinuousClock.now >= deadline {
                        if process.isRunning { process.terminate() }
                        continuation.resume(returning: .failure(ProbeExecError.timedOut))
                        return
                    }
                    if !drained { Thread.sleep(forTimeInterval: 0.02) }
                }
                let outData = data[0]
                let errData = data[1]
                let outStr = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                if process.terminationStatus == 0 {
                    continuation.resume(returning: .success(outStr.isEmpty ? errStr : outStr))
                } else {
                    continuation.resume(returning: .failure(ProbeExecError.nonZeroExit(process.terminationStatus)))
                }
            }
        }
    }
}
