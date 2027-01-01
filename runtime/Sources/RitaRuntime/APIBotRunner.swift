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
    public init() {}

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
        turns: [ChatTurn]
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

                    let bodyObject: [String: Any]
                    switch bot.apiProtocol {
                    case .chatCompletions:
                        bodyObject = [
                            "model": model,
                            "stream": true,
                            "messages": turns.map { ["role": $0.role, "content": $0.content] }
                        ]
                    case .responses:
                        bodyObject = [
                            "model": model,
                            "stream": true,
                            "input": turns.map { ["role": $0.role, "content": $0.content] }
                        ]
                    }
                    request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject)

                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw APIBotRunnerError.httpError(statusCode: 0, body: "无效响应")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        bytes.task.cancel()
                        throw APIBotRunnerError.httpError(statusCode: http.statusCode, body: "")
                    }

                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        let delta: String?
                        switch bot.apiProtocol {
                        case .chatCompletions:
                            delta = Self.parseChatCompletionsSSELine(line)
                        case .responses:
                            delta = Self.parseResponsesSSELine(line)
                        }
                        if let delta, !delta.isEmpty {
                            continuation.yield(delta)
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
