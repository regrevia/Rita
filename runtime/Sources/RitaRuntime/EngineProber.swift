import Foundation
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
/// Codex, Claude Code, Antigravity (`agy`), DeepSeek Harness (`dsh`), and WorkBuddy (`workbuddy`).
public struct EngineProber: Sendable {
    private let environment: [String: String]
    private let homeDirectory: String
    private let versionTimeoutSeconds: TimeInterval

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        versionTimeoutSeconds: TimeInterval = 3.0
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

        guard let execPath = resolveExecutable(for: engine) else {
            return EngineRecord(
                id: engine,
                displayName: engine.displayName,
                status: .notInstalled,
                executablePath: nil,
                version: nil,
                codexChannelMode: codexInspection?.channelMode,
                quotaMetadataJSON: codexInspection?.toMetadataJSON(),
                lastError: nil,
                probedAt: now
            )
        }

        let versionResult = await runVersionCommand(executablePath: execPath)
        switch versionResult {
        case .success(let version):
            return EngineRecord(
                id: engine,
                displayName: engine.displayName,
                status: .ready,
                executablePath: execPath,
                version: version,
                codexChannelMode: codexInspection?.channelMode,
                quotaMetadataJSON: codexInspection?.toMetadataJSON(),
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
                quotaMetadataJSON: codexInspection?.toMetadataJSON(),
                lastError: error.localizedDescription,
                probedAt: now
            )
        }
    }

    // MARK: - Executable Resolution

    public func resolveExecutable(for engine: EngineID) -> String? {
        let fm = FileManager.default

        // 1. Explicit RITA_CLI_<ENGINE>_PATH override
        if let overridePath = environment[engine.envOverrideKey], !overridePath.isEmpty {
            let expanded = (overridePath as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }

        let name = engine.defaultExecutableName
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

        for dir in searchDirs where !dir.isEmpty {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }

        // 4. App-bundle embedded CLIs on macOS (e.g. DSH-*.app and WorkBuddy.app)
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
                    .sorted(by: >)
                for app in dshApps {
                    let cliPath = "\(appDir)/\(app)/Contents/Resources/runtime/cli/bin/dsh"
                    if fm.isExecutableFile(atPath: cliPath) {
                        return cliPath
                    }
                }
            }
        case .workbuddy:
            // Also check `codebuddy` in PATH or inside WorkBuddy.app
            for dir in searchDirs where !dir.isEmpty {
                let cb = (dir as NSString).appendingPathComponent("codebuddy")
                if fm.isExecutableFile(atPath: cb) {
                    return cb
                }
            }
            for appDir in appDirs {
                let wbCLI = "\(appDir)/WorkBuddy.app/Contents/Resources/app.asar.unpacked/cli/bin/codebuddy"
                if fm.isExecutableFile(atPath: wbCLI) {
                    return wbCLI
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

    private func runVersionCommand(executablePath: String) async -> Result<String, Error> {
        let timeout = versionTimeoutSeconds
        let env = environment
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = ["--version"]
                process.environment = env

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

                let deadline = Date().addingTimeInterval(timeout)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.03)
                }

                if process.isRunning {
                    process.terminate()
                    continuation.resume(returning: .failure(ProbeExecError.timedOut))
                    return
                }

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let outStr = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                if process.terminationStatus == 0 {
                    let firstLine = (outStr.isEmpty ? errStr : outStr)
                        .components(separatedBy: .newlines)
                        .first?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
                    continuation.resume(returning: .success(firstLine))
                } else {
                    continuation.resume(returning: .failure(ProbeExecError.nonZeroExit(process.terminationStatus)))
                }
            }
        }
    }
}
