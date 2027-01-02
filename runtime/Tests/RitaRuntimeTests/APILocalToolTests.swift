import RitaProtocol
import XCTest
@testable import RitaRuntime

final class APILocalToolTests: XCTestCase {
    func testParallelBotShellSharesTurnLease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var policy = APIToolPolicy()
        policy.mode = .automatic
        let lease = try await WorkspaceLease.acquire(directory: root.path, engine: nil, resumeSessionID: nil)
        defer { withExtendedLifetime(lease) {} }
        let tools = APILocalTools(policy: policy, directory: root.path, authorize: { _,_ in true }, activity: { _ in }).sharing(lease)
        let shell = Task { try await tools.execute(name: "shell", arguments: #"{"command":"printf verified"}"#) }
        let deadline = Task {
            try await Task.sleep(for: .seconds(2))
            shell.cancel()
        }
        defer { deadline.cancel() }
        let output = try await shell.value
        XCTAssertEqual(output, "exit 0\nverified")
        XCTAssertThrowsError(try WorkspaceLease.requireIdle(root.path))
    }

    func testLocalRoundTrip() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ToolProvider.self]
        let runner = APIBotRunner(session: URLSession(configuration: config))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "local-result".write(to: root.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        var policy = APIToolPolicy()
        policy.mode = .automatic
        let tools = APILocalTools(policy: policy, directory: root.path, authorize: { _,_ in true }, activity: { _ in })
        for format in [APIBotProtocol.chatCompletions, .responses] {
            let bot = APIBotRecord(name: "test", baseURL: "https://example.invalid", apiProtocol: format,
                                   defaultModel: "test", keychainAccount: "test")
            for access in [nil, tools] {
                var answer = ""
                for try await part in runner.stream(bot: bot, apiKey: nil, turns: [ChatTurn(role: "user", content: "test")], tools: access) {
                    answer += part
                }
                XCTAssertEqual(answer, access == nil ? "chat" : "verified")
            }
        }
    }

    func testOutputFiltering() {
        XCTAssertEqual(APIBotRunner.toolOutput("a fixture b", apiKey: "fixture"), "a [redacted] b")
        XCTAssertFalse(APIBotRunner.toolOutput("TOKEN=fixture", apiKey: nil).contains("fixture"))
    }

    func testFragmentedCallAndTruncation() throws {
        var round = APIToolRound(chat: true)
        _ = try round.consume(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"shell","arguments":"{\"command\":"}}]}}]}"#)
        XCTAssertThrowsError(try round.finish())
        _ = try round.consume(#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"pwd\"}"}}]},"finish_reason":"tool_calls"}]}"#)
        let calls = try round.finish()
        XCTAssertEqual(calls.first?.arguments, #"{"command":"pwd"}"#)
        XCTAssertEqual(calls.first?.name, "shell")
        XCTAssertEqual(round.replay.count, 1)
    }

    func testResponsesUsesCallIDAndKeepsReasoning() throws {
        var round = APIToolRound(chat: false)
        _ = try round.consume(#"data: {"type":"response.completed","response":{"output":[{"type":"reasoning"},{"type":"function_call","id":"item","call_id":"a","name":"read_file","arguments":"{}"}]}}"#)
        XCTAssertEqual(try round.finish().first?.id, "a")
        XCTAssertEqual(round.replay.count, 2)
    }

    func testReadOnlyAndCancellation() async throws {
        var policy = APIToolPolicy()
        policy.mode = .automatic
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let restricted = APILocalTools(policy: policy, directory: root.path, readOnly: true,
            authorize: { _,_ in true }, activity: { _ in })
        XCTAssertFalse(restricted.enabled.contains(.shell))
        let result = try await restricted.execute(name: "shell", arguments: #"{"command":"touch blocked"}"#)
        XCTAssertTrue(result.contains("unavailable"))
        let tools = APILocalTools(policy: policy, directory: root.path, authorize: { _,_ in true }, activity: { _ in })
        let task = Task { try await tools.execute(name: "shell", arguments: #"{"command":"touch started && sleep 0.6 && touch late"}"#) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: root.appendingPathComponent("started").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancellation") } catch is CancellationError {}
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("late").path))
    }

    func testWorkspaceBoundariesAndDenial() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "hello".write(to: root.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "file")
        var policy = APIToolPolicy()
        XCTAssertTrue(policy.enabled.isEmpty)
        policy.mode = .ask
        let denied = APILocalTools(policy: policy, directory: root.path, authorize: { _,_ in false }, activity: { _ in })
        do {
            _ = try await denied.execute(name: "shell", arguments: #"{"command":"touch denied"}"#)
            XCTFail("denied")
        } catch APIToolError.denied {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("denied").path))
        policy.mode = .automatic
        let tools = APILocalTools(policy: policy, directory: root.path, authorize: { _,_ in true }, activity: { _ in })
        for path in ["link", "../file", "/etc/hosts", ".env"] {
            let result = try await tools.execute(name: "read_file", arguments: #"{"path":"\#(path)"}"#)
            XCTAssertTrue(result.contains("not allowed"))
        }
        let text = try await tools.execute(name: "read_file", arguments: #"{"path":"file"}"#)
        XCTAssertEqual(text, "hello")
    }
}

private final class ToolProvider: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = stream.read(&buf, maxLength: buf.count)
                if count <= 0 { break }
                data.append(contentsOf: buf.prefix(count))
            }
        }
        let body = String(decoding: data, as: UTF8.self)
        let url = request.url!
        let chat = url.path.hasSuffix("completions")
        let event: String
        if !body.contains("\"tools\"") || body.contains("local-result") {
            let answer = body.contains("local-result") && body.contains(chat ? "tool_call_id" : "function_call_output") ? "verified" : "chat"
            event = chat ? #"{"choices":[{"delta":{"content":"\#(answer)"},"finish_reason":"stop"}]}"#
                         : #"{"type":"response.output_text.delta","delta":"\#(answer)"}"#
        } else {
            event = chat ? #"{"choices":[{"delta":{"tool_calls":[{"id":"a","function":{"name":"shell","arguments":"{\"command\":\"cat file\"}"}}]},"finish_reason":"tool_calls"}]}"#
                         : #"{"type":"response.completed","response":{"output":[{"type":"function_call","call_id":"a","name":"read_file","arguments":"{\"path\":\"file\"}"}]}}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type":"text/event-stream"])!, cacheStoragePolicy: .notAllowed)
        let late = chat ? #"{"choices":[{"delta":{"content":"late"}}]}"#
                        : #"{"type":"response.output_text.delta","delta":"late"}"#
        let terminal = chat ? "[DONE]" : #"{"type":"response.completed"}"#
        client?.urlProtocol(self, didLoad: Data("data: \(event)\n\ndata: \(terminal)\n\ndata: \(late)\n\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
