import Foundation
import RitaProtocol

public enum APIBotRunnerError: Error, LocalizedError, Sendable {
    case invalidURL(String)
    case missingModel
    case httpError(statusCode: Int, body: String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "请检查 API 地址"
        case .missingModel:
            return "请先配置默认模型或点击探测模型"
        case .httpError(let code, _):
            switch code {
            case 401, 403: return "供应商拒绝访问，请检查授权（HTTP \(code)）"
            case 429: return "请检查供应商额度和请求频率（HTTP 429）"
            case 502...504: return "供应商网关不可用，请检查服务和代理（HTTP \(code)）"
            default: return "API 请求失败（HTTP \(code)）"
            }
        }
    }
}

public struct ChatTurn: Sendable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

/// Native `URLSession` OpenAI-compatible API runner supporting `/models` discovery
/// and dual-protocol SSE streaming (`chat/completions` and `responses`).
public struct APIBotRunner: Sendable {
    private let session: URLSession
    // Keepalive comments reset the idle timeout even if a provider stops producing events.
    private static let streamingSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config)
    }()
    public init() { session = Self.streamingSession }
    init(session: URLSession) { self.session = session }

    // Only model discovery waits for connectivity. Never replay a submitted generation.
    private static let discoverySession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    public func probeModels(baseURL: String, apiKey: String?) async throws -> [String] {
        let normalized = Self.normalizeBaseURL(baseURL)
        guard let url = URL(string: "\(normalized)/models") else {
            throw APIBotRunnerError.invalidURL("")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await Self.discoverySession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIBotRunnerError.httpError(statusCode: 0, body: "无效响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIBotRunnerError.httpError(statusCode: http.statusCode, body: "")
        }

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = json["data"] as? [[String: Any]] {
            return list.compactMap { $0["id"] as? String }.sorted()
        }
        return []
    }

    public func stream(
        bot: APIBotRecord,
        apiKey: String?,
        turns: [ChatTurn],
        tools: APILocalTools? = nil
    ) -> AsyncThrowingStream<String, Error> {
        let normalized = Self.normalizeBaseURL(bot.baseURL)
        let model = bot.defaultModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard !model.isEmpty else {
                        throw APIBotRunnerError.missingModel
                    }

                    let endpointPath = (bot.apiProtocol == .responses) ? "/responses" : "/chat/completions"
                    guard let url = URL(string: normalized + endpointPath) else {
                        throw APIBotRunnerError.invalidURL("")
                    }

                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.timeoutInterval = 120
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    if let apiKey, !apiKey.isEmpty {
                        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                    }

                    var history: [[String: Any]] = turns.map { ["role": $0.role, "content": $0.content] }
                    let chat = bot.apiProtocol == .chatCompletions
                    let enabled = tools?.enabled ?? []
                    var seen = Set<String>()
                    while true {
                        try Task.checkCancellation()
                        var body: [String: Any] = ["model": model, "stream": true, chat ? "messages" : "input": history]
                        if !enabled.isEmpty {
                            body["tools"] = APITool.allCases.filter(enabled.contains).map { $0.schema(bot.apiProtocol) }
                        }
                        request.httpBody = try JSONSerialization.data(withJSONObject: body)
                        let (bytes, response) = try await session.bytes(for: request)
                        defer { bytes.task.cancel() }
                        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                            throw APIBotRunnerError.httpError(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0, body: "")
                        }
                        var round = APIToolRound(chat: chat)
                        for try await line in bytes.lines {
                            try Task.checkCancellation()
                            // A terminal SSE frame can arrive well before HTTP EOF, even in chat-only mode.
                            if let delta = try round.consume(line), !delta.isEmpty { continuation.yield(delta) }
                            if round.done { break }
                        }
                        guard let tools, !enabled.isEmpty else { break }
                        let calls = try round.finish()
                        guard !calls.isEmpty else { break }
                        guard seen.count + calls.count <= 32 else { throw APIToolError.limit }
                        for call in calls {
                            guard seen.insert(call.id).inserted else { throw APIToolError.invalidResponse }
                        }
                        history += round.replay
                        for call in calls {
                            try Task.checkCancellation()
                            let output = try await tools.execute(name: call.name, arguments: call.arguments)
                            let clean = Self.toolOutput(output, apiKey: apiKey)
                            history.append(chat ? ["role": "tool", "tool_call_id": call.id, "content": clean]
                                                : ["type": "function_call_output", "call_id": call.id, "output": clean])
                        }
                    }
                    continuation.finish()
                } catch {
                    if !Task.isCancelled {
                        continuation.finish(throwing: error)
                    } else {
                        continuation.finish()
                    }
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    static func toolOutput(_ text: String, apiKey: String?) -> String {
        let filtered = (apiKey?.isEmpty == false) ? text.replacingOccurrences(of: apiKey ?? "", with: "[redacted]") : text
        let sensitive = #"(?i)-----BEGIN .*PRIVATE KEY-----|(?:api[_-]?key|password|secret|token|authorization|webhook)\s*["']?\s*[:=]|bearer\s+|sk-[a-z0-9_-]{12,}|gh[pousr]_[a-z0-9]{15,}"#
        if filtered.range(of: sensitive, options: .regularExpression) != nil {
            return "Tool output withheld because it may contain credentials."
        }
        return filtered
    }

    // MARK: - SSE Parsers

    public static func normalizeBaseURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    public static func parseChatCompletionsSSELine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return nil }
        let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if payload.isEmpty || payload == "[DONE]" { return nil }

        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let delta = first["delta"] as? [String: Any] else {
            return nil
        }

        if let content = delta["content"] as? String, !content.isEmpty {
            return content
        }
        return nil
    }

    public static func parseResponsesSSELine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return nil }
        let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if payload.isEmpty || payload == "[DONE]" { return nil }

        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let type = json["type"] as? String {
            if type == "response.output_text.delta", let delta = json["delta"] as? String {
                return delta
            }
        }
        return nil
    }
}

// Execute only completed provider calls. Never interpret model prose as commands.
struct APIToolRound {
    struct Call {
        var id = ""
        var name = ""
        var arguments = ""
    }
    let chat: Bool
    private(set) var done = false
    private(set) var replay: [[String: Any]] = []
    private var pending: [Int: Call] = [:]
    private var text = ""
    private var finishedCalls = false

    init(chat: Bool) { self.chat = chat }

    mutating func consume(_ line: String) throws -> String? {
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { done = true; return nil }
        guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
            if payload.isEmpty { return nil }
            throw APIToolError.invalidResponse
        }
        guard json["error"] == nil || json["error"] is NSNull else { throw APIToolError.invalidResponse }
        if chat {
            guard let choice = (json["choices"] as? [[String: Any]])?.first else { return nil }
            let delta = choice["delta"] as? [String: Any] ?? [:]
            for part in delta["tool_calls"] as? [[String: Any]] ?? [] {
                let index = part["index"] as? Int ?? 0
                let fn = part["function"] as? [String: Any]
                if let id = part["id"] as? String { pending[index, default: Call()].id = id }
                if let name = fn?["name"] as? String { pending[index, default: Call()].name += name }
                pending[index, default: Call()].arguments += fn?["arguments"] as? String ?? ""
                guard pending.count <= 32, (pending[index]?.arguments.utf8.count ?? 0) <= 65536 else { throw APIToolError.limit }
            }
            if let reason = choice["finish_reason"] as? String {
                finishedCalls = reason == "tool_calls"
                done = true
            }
            let content = delta["content"] as? String
            text += content ?? ""
            return content
        }
        switch json["type"] as? String {
        case "response.output_text.delta":
            let delta = json["delta"] as? String
            text += delta ?? ""
            return delta
        case "response.completed":
            done = true
            finishedCalls = true
            let response = json["response"] as? [String: Any]
            replay = response?["output"] as? [[String: Any]] ?? []
            for (i, item) in replay.enumerated() where item["type"] as? String == "function_call" {
                pending[i] = Call(id: item["call_id"] as? String ?? "", name: item["name"] as? String ?? "",
                                  arguments: item["arguments"] as? String ?? "")
            }
        case "response.failed", "response.incomplete", "error": throw APIToolError.invalidResponse
        default: break
        }
        return nil
    }

    mutating func finish() throws -> [Call] {
        let calls = pending.keys.sorted().compactMap { pending[$0] }
        if calls.isEmpty {
            guard !text.isEmpty, !finishedCalls || !chat else { throw APIToolError.invalidResponse }
            return []
        }
        guard finishedCalls, calls.allSatisfy({ !$0.id.isEmpty && !$0.name.isEmpty && !$0.arguments.isEmpty }) else {
            throw APIToolError.invalidResponse
        }
        if chat {
            let items: [[String: Any]] = calls.map { ["id": $0.id, "type": "function",
                "function": ["name": $0.name, "arguments": $0.arguments]] }
            replay = [["role": "assistant", "content": text, "tool_calls": items]]
        }
        return calls
    }
}
