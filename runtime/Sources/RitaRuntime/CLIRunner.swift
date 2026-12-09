import Foundation
import RitaProtocol

public enum CLIStreamEvent: Sendable, Equatable {
    case sessionID(String)
    case text(String)
    case error(String)
}

public enum CLIRunnerError: Error, LocalizedError, Sendable {
    case executableNotFound(EngineID)
    case processFailed(exitCode: Int32, stderr: String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let engine):
            return "\(engine.displayName) 未安装或未找到可执行文件"
        case .processFailed(let code, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "进程异常退出（退出码 \(code)）"
            }
            return trimmed
        }
    }
}

/// Real streaming subprocess executor for all 5 local Agent Harnesses with native session
/// capture and resumption (`codex exec resume`, `claude --resume`, `agy --resume`).
public struct CLIRunner: Sendable {
    private let prober: EngineProber
    private let baseEnvironment: [String: String]

    public init(
        prober: EngineProber = EngineProber(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.prober = prober
        self.baseEnvironment = environment
    }

    public func streamEvents(
        engine: EngineID,
        prompt: String,
        workingDirectory: String?,
        resumeSessionID: String? = nil,
        model: String? = nil,
        permissionMode: BotPermissionMode = .ask
    ) -> AsyncThrowingStream<CLIStreamEvent, Error> {
        guard let execPath = prober.resolveExecutable(for: engine) else {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: CLIRunnerError.executableNotFound(engine))
            }
        }

        let args = Self.buildArguments(
            engine: engine,
            prompt: prompt,
            workingDirectory: workingDirectory,
            resumeSessionID: resumeSessionID,
            model: model,
            permissionMode: permissionMode
        )
        let env = Self.sanitizedEnvironment(from: baseEnvironment)
        let usesLineParser = (engine == .codex || engine == .claude || engine == .antigravity)

        return AsyncThrowingStream { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: execPath)
            process.arguments = args
            process.environment = env
            if let workingDirectory, !workingDirectory.isEmpty,
               FileManager.default.fileExists(atPath: workingDirectory) {
                process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
            }

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            process.standardInput = FileHandle.nullDevice

            final class StreamState: @unchecked Sendable {
                let lock = NSLock()
                var lineBuffer = ""
                var stderrBuffer = ""
                var structuredErrors: [String] = []
                var emittedText = false
                var capturedSessionID: String?
                var finished = false
            }
            let state = StreamState()

            let handleParsedLine: @Sendable (String) -> Void = { line in
                let events = Self.extractStreamEvents(
                    engine: engine,
                    line: line,
                    alreadyEmittedText: state.emittedText
                )
                for ev in events {
                    switch ev {
                    case .sessionID(let sid):
                        if state.capturedSessionID != sid {
                            state.capturedSessionID = sid
                            continuation.yield(.sessionID(sid))
                        }
                    case .text(let txt):
                        if !txt.isEmpty {
                            state.emittedText = true
                            continuation.yield(.text(txt))
                        }
                    case .error(let msg):
                        if !msg.isEmpty && !state.structuredErrors.contains(msg) {
                            state.structuredErrors.append(msg)
                        }
                    }
                }
            }

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                guard let chunk = String(data: data, encoding: .utf8), !chunk.isEmpty else { return }

                state.lock.lock()
                if usesLineParser {
                    state.lineBuffer.append(chunk)
                    while let newlineIdx = state.lineBuffer.firstIndex(of: "\n") {
                        let line = String(state.lineBuffer[..<newlineIdx])
                        state.lineBuffer.removeSubrange(...newlineIdx)
                        handleParsedLine(line)
                    }
                } else {
                    state.emittedText = true
                    continuation.yield(.text(chunk))
                }
                state.lock.unlock()
            }

            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                if let text = String(data: data, encoding: .utf8) {
                    state.lock.lock()
                    state.stderrBuffer.append(text)
                    state.lock.unlock()
                }
            }

            process.terminationHandler = { proc in
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil

                let remOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let remErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()

                state.lock.lock()
                if let remStr = String(data: remOut, encoding: .utf8), !remStr.isEmpty {
                    if usesLineParser {
                        state.lineBuffer.append(remStr)
                    } else {
                        state.emittedText = true
                        continuation.yield(.text(remStr))
                    }
                }
                if usesLineParser && !state.lineBuffer.isEmpty {
                    for line in state.lineBuffer.components(separatedBy: .newlines) {
                        handleParsedLine(line)
                    }
                    state.lineBuffer = ""
                }
                if let errStr = String(data: remErr, encoding: .utf8), !errStr.isEmpty {
                    state.stderrBuffer.append(errStr)
                }
                let finalErr = state.stderrBuffer
                let structuredErrs = state.structuredErrors
                let alreadyFinished = state.finished
                state.finished = true
                state.lock.unlock()

                if alreadyFinished { return }

                let combinedError = Self.formatCLIError(
                    structuredErrors: structuredErrs,
                    rawStderr: finalErr
                )

                if proc.terminationStatus == 0 && structuredErrs.isEmpty {
                    continuation.finish()
                } else {
                    continuation.finish(throwing: CLIRunnerError.processFailed(
                        exitCode: proc.terminationStatus,
                        stderr: combinedError
                    ))
                }
            }

            continuation.onTermination = { _ in
                state.lock.lock()
                state.finished = true
                state.lock.unlock()
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                if process.isRunning {
                    process.terminate()
                }
            }

            do {
                try process.run()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    // MARK: - Command Builders & Parsers

    public static func buildArguments(
        engine: EngineID,
        prompt: String,
        workingDirectory: String?,
        resumeSessionID: String? = nil,
        model: String? = nil,
        permissionMode: BotPermissionMode = .ask
    ) -> [String] {
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = (trimmedModel?.isEmpty == false) ? trimmedModel : nil

        switch engine {
        case .codex:
            if let sid = resumeSessionID, !sid.isEmpty {
                var args = ["exec", "resume", "--skip-git-repo-check", "--json"]
                if let m = effectiveModel { args.append(contentsOf: ["-m", m]) }
                args.append(contentsOf: [sid, prompt])
                return args
            }
            var args = ["exec", "--skip-git-repo-check", "--color", "never", "--json"]
            switch permissionMode {
            case .ask:
                args.append(contentsOf: ["--sandbox", "read-only"])
            case .acceptEdits:
                args.append(contentsOf: ["--sandbox", "workspace-write"])
            case .full:
                args.append("--full-auto")
            }
            if let m = effectiveModel { args.append(contentsOf: ["-m", m]) }
            if let dir = workingDirectory, !dir.isEmpty {
                args.append(contentsOf: ["-C", dir])
            }
            args.append(prompt)
            return args

        case .claude:
            var args = ["-p", prompt]
            switch permissionMode {
            case .ask:
                args.append(contentsOf: ["--permission-mode", "default"])
            case .acceptEdits:
                args.append(contentsOf: ["--permission-mode", "acceptEdits"])
            case .full:
                args.append("--dangerously-skip-permissions")
            }
            if let sid = resumeSessionID, !sid.isEmpty {
                args.append(contentsOf: ["--resume", sid])
            }
            if let m = effectiveModel {
                args.append(contentsOf: ["--model", m])
            }
            args.append(contentsOf: [
                "--output-format", "stream-json",
                "--verbose",
                "--include-partial-messages"
            ])
            return args

        case .antigravity:
            var args = ["-p", prompt]
            if let sid = resumeSessionID, !sid.isEmpty {
                args.append(contentsOf: ["--resume", sid])
            }
            if let m = effectiveModel {
                args.append(contentsOf: ["--model", m])
            }
            args.append(contentsOf: ["--output-format", "stream-json"])
            return args

        case .dsh:
            var args = ["-p", prompt]
            if let m = effectiveModel {
                args.append(contentsOf: ["--model", m])
            }
            return args

        case .workbuddy:
            var args = ["-p", prompt]
            if let m = effectiveModel {
                args.append(contentsOf: ["--model", m])
            }
            return args
        }
    }

    /// Parses structured JSONL output from `codex exec --json`, `claude --output-format stream-json`,
    /// and `agy --output-format stream-json`, extracting both native session IDs and streamed text.
    public static func extractStreamEvents(
        engine: EngineID,
        line: String,
        alreadyEmittedText: Bool
    ) -> [CLIStreamEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // Non-JSON plain text fallback for agy
            if engine == .antigravity {
                return [.text(alreadyEmittedText ? "\n" + trimmed : trimmed)]
            }
            return []
        }

        var events: [CLIStreamEvent] = []

        // Capture native upstream session IDs from any event envelope
        if let sid = (obj["session_id"] as? String)
            ?? (obj["thread_id"] as? String)
            ?? (obj["conversation_id"] as? String),
           !sid.isEmpty {
            events.append(.sessionID(sid))
        }

        switch engine {
        case .codex:
            if let type = obj["type"] as? String {
                if type == "item.completed" || type == "item.updated",
                   let item = obj["item"] as? [String: Any],
                   let itemType = item["type"] as? String,
                   itemType == "agent_message" || itemType == "message",
                   let text = item["text"] as? String {
                    events.append(.text(alreadyEmittedText ? "\n" + text : text))
                } else if type == "agent_message.delta", let delta = obj["delta"] as? String {
                    events.append(.text(delta))
                } else if type == "error", let msg = obj["message"] as? String {
                    events.append(.error(msg))
                } else if type == "turn.failed",
                          let errObj = obj["error"] as? [String: Any],
                          let msg = errObj["message"] as? String {
                    events.append(.error(msg))
                }
            }

        case .claude, .antigravity:
            if let type = obj["type"] as? String {
                if type == "stream_event",
                   let event = obj["event"] as? [String: Any],
                   let delta = event["delta"] as? [String: Any],
                   let text = delta["text"] as? String {
                    events.append(.text(text))
                } else if type == "result" {
                    let isError = (obj["is_error"] as? Bool) ?? false
                    if isError, let result = obj["result"] as? String, !result.isEmpty {
                        events.append(.error(result))
                    } else if !alreadyEmittedText, let result = obj["result"] as? String {
                        events.append(.text(result))
                    }
                } else if type == "error" {
                    if let msg = obj["message"] as? String {
                        events.append(.error(msg))
                    } else if let errObj = obj["error"] as? [String: Any], let msg = errObj["message"] as? String {
                        events.append(.error(msg))
                    }
                } else if type == "assistant", !alreadyEmittedText,
                          let msg = obj["message"] as? [String: Any],
                          let content = msg["content"] as? [[String: Any]] {
                    let combined = content.compactMap { $0["text"] as? String }.joined()
                    if !combined.isEmpty {
                        events.append(.text(combined))
                    }
                }
            }

        default:
            events.append(.text(trimmed))
        }

        return events
    }

    public static func formatCLIError(structuredErrors: [String], rawStderr: String) -> String {
        let cleanedStderrLines = rawStderr
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "Reading additional input from stdin..." }

        if !structuredErrors.isEmpty {
            return structuredErrors.joined(separator: "\n")
        }
        if !cleanedStderrLines.isEmpty {
            return cleanedStderrLines.joined(separator: "\n")
        }
        return rawStderr.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func extractStreamText(engine: EngineID, line: String, alreadyEmitted: Bool) -> String? {
        for ev in extractStreamEvents(engine: engine, line: line, alreadyEmittedText: alreadyEmitted) {
            if case .text(let txt) = ev { return txt }
        }
        return nil
    }

    /// Strict allowlist environment builder (enforces `AGENTS.md` Secret Security boundary):
    /// strips `RITA_*` and all provider/cloud API keys so prompt-injected agent subprocesses
    /// can never exfiltrate host credentials via `env`.
    public static func sanitizedEnvironment(from base: [String: String]) -> [String: String] {
        let allowedKeys: Set<String> = [
            "HOME", "USER", "LOGNAME", "SHELL", "TERM",
            "LANG", "LC_ALL", "LC_CTYPE", "TMPDIR", "PATH",
            "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME",
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
            "http_proxy", "https_proxy", "all_proxy", "no_proxy",
            "SSL_CERT_FILE", "SSL_CERT_DIR"
        ]
        var env: [String: String] = [:]
        for (key, value) in base where allowedKeys.contains(key) {
            env[key] = value
        }
        let home = env["HOME"] ?? NSHomeDirectory()
        env["HOME"] = home
        let extraPaths = [
            "\(home)/.local/bin",
            "\(home)/.local/opt/node-current/bin",
            "\(home)/.bun/bin",
            "\(home)/.cargo/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ]
        var existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for p in extraPaths where !existing.contains(p) {
            existing.append(p)
        }
        env["PATH"] = existing.joined(separator: ":")
        env["NO_COLOR"] = "1"
        return env
    }
}
