import XCTest
import RitaProtocol
@testable import RitaRuntime

final class CLIIdleTests: XCTestCase {
    func testIdleDiagnosticDoesNotLeakStderr() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("claude")
        try "#!/bin/sh\necho 'ECONNREFUSED private-data' >&2\nexec sleep 10\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        var runner = CLIRunner(prober: EngineProber(environment: [EngineID.claude.envOverrideKey: file.path]))
        runner.idleTimeout = .seconds(2)
        do {
            for try await _ in runner.streamEvents(engine: .claude, prompt: "test", workingDirectory: dir.path) {}
            XCTFail("Expected idle timeout")
        } catch CLIRunnerError.processFailed(let code, let message) {
            XCTAssertEqual(code, 124)
            XCTAssertTrue(message.contains("连接被拒绝"))
            XCTAssertFalse(message.contains("private-data"))
        }
    }
}
