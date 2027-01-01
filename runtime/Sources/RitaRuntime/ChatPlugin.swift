import Foundation
import RitaProtocol

/// An explicit chat request. Only data crosses the model boundary, never executable source.
public struct ChatPlugin: Sendable {
    public let id: String
    let goal: String

    public static func matches(_ text: String) -> Bool {
        text == "/plugin" || (text.hasPrefix("/plugin") && text.dropFirst(7).first?.isWhitespace == true)
    }

    public init?(_ text: String) throws {
        guard Self.matches(text) else { return nil }
        let fields = text.split(maxSplits: 2, whereSeparator: { $0.isWhitespace })
        guard fields.count == 3, PluginInstaller.isValidPluginID(String(fields[1])) else {
            throw PluginInstallerError.blocked("用法：/plugin hello-panel 描述要生成的静态面板")
        }
        id = String(fields[1])
        goal = String(fields[2])
    }

    func lines(_ response: String) throws -> [String] {
        let invalid = PluginInstallerError.blocked("需要 1 到 16 行非空文本，每行最多 240 个字符")
        var json = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if json.hasPrefix("```"), json.hasSuffix("```"), let newline = json.firstIndex(of: "\n") {
            json = String(json[json.index(after: newline)...].dropLast(3))
        }
        guard let lines = try? JSONDecoder().decode([String].self, from: Data(json.utf8)),
              (1...16).contains(lines.count), lines.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 240 })
        else { throw invalid }
        return lines
    }
}

extension RitaRuntimeCore {
    public func draftPlugin(_ request: ChatPlugin, directory: String, engine: EngineID,
                            bot: APIBotRecord? = nil, model: String?) async throws -> (panel: UIElementDescriptor, message: String) {
        let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("plugins").appendingPathComponent(request.id)
        let existing = await pluginHost.listPlugins()
        guard !FileManager.default.fileExists(atPath: folder.path),
              try await store.getPluginState(pluginID: request.id)?.enabled != true,
              !existing.contains(where: { $0.id == request.id }) else {
            throw PluginInstallerError.alreadyExists(request.id)
        }
        let prompt = "Rita static panel. Return only a JSON array of 1-16 short display strings in the user's language, up to 240 characters each. No tools or code.\n" + request.goal
        var response = ""
        func append(_ chunk: String) throws {
            try Task.checkCancellation()
            guard response.utf8.count + chunk.utf8.count <= 32768 else { throw PluginInstallerError.blocked("生成内容超过 32 KiB") }
            response += chunk
        }
        if let bot {
            let stream = try await streamAPIBot(bot: bot, turns: [ChatTurn(role: "user", content: prompt)], modelOverride: model)
            for try await chunk in stream { try append(chunk) }
        } else {
            guard let path = prober.resolveExecutable(for: engine), CLIRunner.supportsDiscussion(engine, path: path) else {
                throw PluginInstallerError.blocked("请使用支持只读调用的 Agent")
            }
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let stream = await streamEngineEvents(engine: engine, prompt: prompt, workingDirectory: scratch.path,
                                                  model: model, discussion: true)
            for try await event in stream {
                switch event {
                case .text(let chunk): try append(chunk)
                case .error: throw PluginInstallerError.blocked("Agent 未能生成面板")
                case .phase, .plan, .activity, .workBuddyCredits: break
                case .sessionID: break
                }
            }
        }
        try Task.checkCancellation()
        let lines = try request.lines(response)
        let panel = UIElementDescriptor.stack(axis: "vertical", items: lines.map { .label(text: $0) })
        let lease = try await WorkspaceLease.acquire(directory: directory, engine: engine, resumeSessionID: nil, permissionMode: .acceptEdits)
        defer { withExtendedLifetime(lease) {} }
        try Task.checkCancellation()
        guard try await store.getPluginState(pluginID: request.id)?.enabled != true,
              URL(fileURLWithPath: directory).resolvingSymlinksInPath() == root else {
            throw PluginInstallerError.blocked("项目或插件启用状态已改变，请重新检查")
        }
        _ = try PluginInstaller.createProjectPlugin(id: request.id, projectRoot: root.path, panel: panel, existing: existing)
        let preview = lines.joined(separator: "\n").replacingOccurrences(of: "```", with: "`` `")
        return (panel, "已生成 `plugins/\(request.id)`，尚未启用\n\n```text\n\(preview)\n```")
    }
}
