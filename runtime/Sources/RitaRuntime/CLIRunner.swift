import Foundation
import Darwin
import CFNetwork
import Network
import RitaProtocol

public enum AgentPhase: Sendable, Equatable {
    case thinking, tool, waiting, replying
}

public enum CLIStreamEvent: Sendable, Equatable {
    case workBuddyCredits(Double)
    case phase(AgentPhase)
    case plan([AgentStep])
    case activity(ToolActivity)
    case sessionID(String)
    case text(String)
    case error(String)
}

public enum CLIRunnerError: Error, LocalizedError, Sendable {
    case executableNotFound(EngineID)
    case replyTimeout(EngineID)
    case processFailed(exitCode: Int32, stderr: String)

    public var isStaleSession: Bool {
        guard case .processFailed(_, let message) = self else { return false }
        return CLIRetry.staleSession(message)
    }

    public var errorDescription: String? {
        switch self {
        case .replyTimeout(let engine):
            return "\(engine.displayName) 超时"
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

/// Only retry transient failures before any observed work. One budget per CLI call.
enum CLIRetry {
    static func connectionHint(_ text: String) -> String? {
        if text.contains("proxy") && text.contains("502") { return "代理返回 502，请检查代理和内网连接。" }
        if ["enotfound", "eai_again", "could not resolve host", "getaddrinfo failed"].contains(where: text.contains) {
            return "无法解析供应商地址，请检查 DNS 和 VPN。"
        }
        if ["connection refused", "econnrefused"].contains(where: text.contains) {
            return "连接被拒绝，请检查供应商服务和代理设置。"
        }
        if ["timed out", "etimedout", "request timeout"].contains(where: text.contains) {
            return "请求超时，请检查供应商连接。使用内网服务时请确认 VPN 已连接。"
        }
        if ["network is unreachable", "enetunreach", "no route to host", "internet connection appears to be offline",
            "econnreset", "connection reset"].contains(where: text.contains) {
            return "网络连接中断，请检查网络和 VPN。"
        }
        return nil
    }

    // A path change can wake a pending retry. Only the next CLI response proves reachability.
    static func backoff(_ seconds: Double, message: String) async throws {
        let text = message.lowercased()
        guard connectionHint(text) != nil, !text.contains("retry-after"),
              !["429", "rate_limit", "rate limit", "too many requests", "限流"].contains(where: text.contains)
        else { return try await Task.sleep(for: .seconds(seconds)) }
        let monitor = NWPathMonitor()
        let (paths, sink) = AsyncStream.makeStream(of: NWPath.Status.self)
        monitor.pathUpdateHandler = { sink.yield($0.status) }
        monitor.start(queue: .global(qos: .utility))
        defer { monitor.cancel(); sink.finish() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await Task.sleep(for: .seconds(seconds)) }
            group.addTask {
                for await status in paths.dropFirst() where status == .satisfied { break }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
        try Task.checkCancellation()
    }

    static func delay(_ message: String, retry: Int, waited: Double, jitter: Double) -> Double? {
        guard (1...5).contains(retry) else { return nil }
        let text = message.lowercased()
        let permanent = ["unauthorized", "forbidden", "authentication", "invalid api key", "permission denied",
                         "insufficient_quota", "quota exceeded", "quota exhausted", "usage limit", "credit balance", "billing", "insufficient credits",
                         "context length", "context_length", "invalid model", "model not found", "额度不足", "额度已用完", "余额不足"]
        guard !permanent.contains(where: text.contains),
              text.range(of: #"\b(400|401|402|403|404|413|422)\b"#, options: .regularExpression) == nil else { return nil }
        let limited = text.contains("rate_limit") || text.contains("rate limit") || text.contains("too many requests") || text.contains("限流")
        let transient = ["econnreset", "etimedout", "eai_again", "connection reset", "connection timed out",
                         "request timeout", "temporarily unavailable", "overloaded", "bad gateway", "网络超时",
                         "connection refused", "econnrefused", "network is unreachable", "upstream timed out"]
        guard limited || connectionHint(text) != nil || transient.contains(where: text.contains)
                || text.range(of: #"\b(408|429|500|502|503|504|529)\b"#, options: .regularExpression) != nil else { return nil }
        var delay = Double(1 << (retry - 1)) * jitter
        if limited || text.contains("429") { delay = max(delay, 3) }
        if let range = text.range(of: #"retry-after\s*[:=]\s*"#, options: .regularExpression) {
            // A date or an unparseable unit is not permission to retry immediately.
            let value = text[range.upperBound...].prefix { $0.isNumber || $0 == "." }
            guard let seconds = Double(value), seconds.isFinite else { return nil }
            let unit = text[value.endIndex...].prefix(while: { $0.isLetter })
            guard unit.isEmpty || unit == "s" || unit == "ms" else { return nil }
            delay = max(delay, unit == "ms" ? seconds / 1000 : seconds)
        }
        return waited + delay <= 60 ? delay : nil
    }

    static func staleSession(_ message: String) -> Bool {
        let text = message.lowercased()
        return ["session not found", "session expired", "unknown session", "no conversation found",
                "no rollout found", "invalid session id", "会话不存在", "会话已过期"].contains(where: text.contains)
    }
}

/// Real streaming subprocess executor for all 5 local Agent Harnesses with native session
/// capture and resumption (`codex exec resume`, `claude --resume`, `agy --resume`).
public struct CLIRunner: Sendable {
    var idleTimeout: Duration = .seconds(120)
    let claudeUsage = ClaudeUsage()
    private let capacity = DiscussionCapacity()
    private let prober: EngineProber
    private let baseEnvironment: [String: String]

    public init(
        prober: EngineProber = EngineProber(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.prober = prober
        self.baseEnvironment = environment
    }

    static func usesDesktopProfile(_ path: String) -> Bool {
        let launcher = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard launcher.path.hasSuffix(".app/Contents/Resources/runtime/cli/bin/dsh") else { return false }
        let bundle = launcher.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("app/dsh/node_modules/@deepseek-ai")
        let file = bundle.appendingPathComponent("dsh-headless/cordis.patch.yml")
        return (try? String(contentsOf: file, encoding: .utf8))?.contains("- id: credentials\n  disabled: true") == true
    }

    static func applyLocalProxy(_ settings: [String: Any], to env: inout [String: String]) {
        guard !env.keys.contains(where: { ["https_proxy","http_proxy","all_proxy"].contains($0.lowercased()) }),
              settings["HTTPSEnable"] as? Int == 1,
              let host = settings["HTTPSProxy"] as? String, ["127.0.0.1", "localhost"].contains(host),
              let port = settings["HTTPSPort"] as? Int, (1...65535).contains(port) else { return }
        env["HTTPS_PROXY"] = "http://\(host):\(port)"
        let bypass = (settings["ExceptionsList"] as? [String] ?? []) + ["localhost", "127.0.0.1", "::1"]
        let key = env["no_proxy"] != nil ? "no_proxy" : "NO_PROXY"
        env[key] = ([env[key]].compactMap { $0 } + bypass).joined(separator: ",")
    }

    public func streamEvents(
        engine: EngineID,
        prompt: String,
        workingDirectory: String?,
        resumeSessionID: String? = nil,
        model: String? = nil,
        permissionMode: BotPermissionMode = .ask,
        discussion: Bool = false,
        projectDiscussion: Bool = false,
        workspaceLease: WorkspaceLease? = nil,
        freshPrompt: String? = nil,
        onStale: @escaping @Sendable () async throws -> Void = {}
    ) -> AsyncThrowingStream<CLIStreamEvent, Error> {
        guard let execPath = prober.resolveExecutable(for: engine) else {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: CLIRunnerError.executableNotFound(engine))
            }
        }

        if engine == .dsh, let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return AsyncThrowingStream { $0.finish(throwing: CLIRunnerError.processFailed(
                exitCode: 2, stderr: "DSH headless 不支持指定模型，请使用默认模型。")) }
        }
        if discussion && (permissionMode != .ask || resumeSessionID != nil || !Self.supportsDiscussion(engine, path: execPath)) {
            return AsyncThrowingStream { $0.finish(throwing: CLIRunnerError.processFailed(
                exitCode: 2, stderr: "当前引擎不支持只读圆桌")) }
        }
        let args = Self.buildArguments(
            engine: engine,
            prompt: prompt,
            workingDirectory: workingDirectory,
            resumeSessionID: resumeSessionID,
            model: model,
            permissionMode: permissionMode, discussion: discussion, projectDiscussion: projectDiscussion
        )
        var environment = Self.sanitizedEnvironment(from: baseEnvironment)
        if let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
            Self.applyLocalProxy(settings, to: &environment)
        }
        let env = environment
        return AsyncThrowingStream { continuation in
            let task = Task {
                var arguments = args
                // DSH Desktop ships a headless bundle that disables its own credential
                // resolver. Restore just that plugin for this invocation, never export keys.
                var overlay: URL?
                defer { if let overlay { try? FileManager.default.removeItem(at: overlay.deletingLastPathComponent()) } }
                if engine == .dsh, Self.usesDesktopProfile(execPath) {
                    do {
                        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                                attributes: [.posixPermissions: 0o700])
                        let file = dir.appendingPathComponent("rita.yml")
                        overlay = file
                        let lib = URL(fileURLWithPath: execPath).resolvingSymlinksInPath().deletingLastPathComponent()
                            .appendingPathComponent("../../../app/dsh/node_modules/@deepseek-ai/dsh-headless/lib")
                        if (try? FileManager.default.contentsOfDirectory(atPath: lib.standardizedFileURL.path))?.contains(where: { $0.hasPrefix("json-stream") }) == true {
                            arguments.insert("--json", at: 1)
                        }
                        try "- id: credentials\n  disabled: false\n".write(to: file, atomically: true, encoding: .utf8)
                        arguments.insert(contentsOf: ["--patch", file.path], at: 1)
                    } catch { continuation.finish(throwing: error); return }
                }
                var resumed = resumeSessionID
                var waited = 0.0
                var retry = 0
                do {
                    if engine == .antigravity, let workingDirectory {
                        try Task.checkCancellation()
                        try WorktreeManager.checkLinkedRepository(in: workingDirectory)
                    }
                    while true {
                        try Task.checkCancellation()
                        if discussion { try await capacity.acquire(engine) }
                        do {
                            try Task.checkCancellation()
                            // Deliver deltas directly. Only process completion crosses the retry loop.
                            let isolated = discussion && engine == .antigravity
                            let launchArgs = isolated ? Self.readOnlyAgy(execPath, arguments) : arguments
                            let completion = attempt(engine, isolated ? "/usr/bin/sandbox-exec" : execPath, launchArgs, env, workingDirectory, resumed: resumed, workspaceLease: workspaceLease, output: continuation)
                            for try await _ in completion {}
                            try Task.checkCancellation()
                            if discussion { await capacity.release(engine, .success) }
                            continuation.finish()
                            return
                        } catch let failure as BeforeWork {
                            if failure.error.isStaleSession {
                                if discussion { await capacity.release(engine, .other) }
                                guard resumed != nil, let freshPrompt else { throw failure.error }
                                try Task.checkCancellation()
                                try await onStale()
                                resumed = nil
                                arguments = Self.buildArguments(engine: engine, prompt: freshPrompt,
                                    workingDirectory: workingDirectory, resumeSessionID: nil, model: model,
                                    permissionMode: permissionMode, discussion: discussion)
                                continue
                            }
                            retry += 1
                            let delay = CLIRetry.delay(failure.detail, retry: retry,
                                                       waited: waited, jitter: .random(in: 0.85...1.15))
                            if discussion { await capacity.release(engine, delay == nil ? .other : .transientFailure) }
                            guard let delay else { throw failure.error }
                            waited += delay
                            try await CLIRetry.backoff(delay, message: failure.detail)
                        } catch {
                            if discussion { await capacity.release(engine, .other) }
                            throw error
                        }
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private struct BeforeWork: Error {
        let error: CLIRunnerError
        let detail: String
    }

    private func attempt(_ engine: EngineID, _ execPath: String, _ args: [String],
                         _ env: [String: String], _ workingDirectory: String?,
                         resumed: String?, workspaceLease: WorkspaceLease?,
                         output: AsyncThrowingStream<CLIStreamEvent, Error>.Continuation) -> AsyncThrowingStream<Void, Error> {
        let usesLineParser = (engine == .dsh && args.prefix(while: { $0 != "--" }).contains("--json")) || (engine == .codex || engine == .claude || engine == .antigravity || engine == .workbuddy)

        return AsyncThrowingStream { continuation in
            let process = Process()
            EngineProber.configure(process, engine: engine, path: execPath, arguments: args, environment: env)
            if let workingDirectory, !workingDirectory.isEmpty {
                process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
            }

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            process.standardInput = FileHandle.nullDevice

            final class StreamState: @unchecked Sendable {
                let lock = NSLock()
                // Serialize each read through delivery with the final drain. A handler
                // may already own the last bytes when termination removes it.
                let pipeLock = NSLock()
                var drained = false
                var pending = Data()
                var scanOffset = 0
                var stderrBuffer = Data()
                func appendDiagnostic(_ data: Data) {
                    stderrBuffer.append(data.suffix(65536))
                    if stderrBuffer.count > 65536 { stderrBuffer.removeFirst(stderrBuffer.count - 65536) }
                }
                var structuredErrors: [String] = []
                var phase: AgentPhase?
                var workBuddy = WorkBuddyReply()
                var bufferedText = false
                var emittedText = false
                var pendingParagraph = false
                var trailingBreaks = 0
                var workBuddyCredits: Double?
                var observedActivity = false
                var capturedSessionID: String?
                var finished = false
                var lastProgress = SuspendingClock.now
                var watchdog: Task<Void, Never>?
            }
            let state = StreamState()
            state.capturedSessionID = resumed

            let handleParsedLine: @Sendable (String) -> Void = { line in
                if engine == .claude && line.contains("rate_limit_event") {
                    Task { await claudeUsage.record(line) }
                }
                let events = Self.extractStreamEvents(
                    engine: engine,
                    line: line,
                    alreadyEmittedText: state.emittedText || state.bufferedText,
                    onBlockStart: { state.pendingParagraph = state.emittedText || state.bufferedText },
                    onActivity: { state.observedActivity = true }
                )
                for ev in events {
                    switch ev {
                    case .workBuddyCredits(let amount):
                        state.workBuddyCredits = amount
                    case .plan, .activity:
                        state.lastProgress = .now
                        output.yield(ev)
                    case .phase(let phase):
                        if phase != .waiting { state.lastProgress = .now }
                        if state.phase != phase {
                            state.phase = phase
                            output.yield(ev)
                        }
                    case .sessionID(let sid):
                        if state.capturedSessionID != sid {
                            state.capturedSessionID = sid
                            if state.emittedText { output.yield(.sessionID(sid)) }
                        }
                    case .text(let txt):
                        if !txt.isEmpty {
                            state.lastProgress = .now
                            state.phase = .replying
                            state.bufferedText = true
                            var chunk = txt
                            if state.pendingParagraph {
                                let leading = txt.prefix(2).prefix(while: \.isNewline).count
                                chunk = String(repeating: "\n", count: max(0, 2 - state.trailingBreaks - leading)) + txt
                                state.pendingParagraph = false
                            }
                            if chunk.last?.isNewline == true {
                                state.trailingBreaks = chunk.count == 1 ? min(2, state.trailingBreaks + 1)
                                    : chunk.suffix(2).reversed().prefix(while: \.isNewline).count
                            } else {
                                state.trailingBreaks = 0
                            }
                            if engine == .workbuddy { chunk = state.workBuddy.consume(chunk) }
                            if !chunk.isEmpty {
                                if !state.emittedText, let sid = state.capturedSessionID { output.yield(.sessionID(sid)) }
                                state.emittedText = true
                                output.yield(.text(chunk))
                            }
                        }
                    case .error(let msg):
                        if !msg.isEmpty && !state.structuredErrors.contains(msg) {
                            state.structuredErrors.append(msg)
                        }
                    }
                }
            }

            // Pipe boundaries need not coincide with UTF-8 scalars or JSON records.
            // Called under state.lock. Scan each byte once, even for long JSON lines.
            let consume: @Sendable (Data, Bool) -> Void = { data, final in
                state.pending.append(data)
                if usesLineParser {
                    var start = 0
                    state.pending.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                        guard let base = bytes.baseAddress else { return }
                        var scan = state.scanOffset
                        while scan < bytes.count, let newline = memchr(base + scan, 10, bytes.count - scan) {
                            let end = UnsafeRawPointer(newline) - base
                            handleParsedLine(String(decoding: bytes[start..<end], as: UTF8.self))
                            start = end + 1
                            scan = start
                        }
                        if final && start < bytes.count {
                            handleParsedLine(String(decoding: bytes[start...], as: UTF8.self))
                            start = bytes.count
                        }
                    }
                    state.pending.removeFirst(start)
                    state.scanOffset = state.pending.count
                } else {
                    var end = state.pending.endIndex
                    if !final {
                        // Retain at most three bytes of an incomplete scalar.
                        for i in state.pending.indices.suffix(3).reversed() {
                            let byte = state.pending[i]
                            if byte & 0xc0 == 0x80 { continue }
                            let length = byte < 0xc0 ? 1 : byte < 0xe0 ? 2 : byte < 0xf0 ? 3 : 4
                            if end - i < length { end = i }
                            break
                        }
                    }
                    if end > state.pending.startIndex {
                        state.lastProgress = .now
                        state.emittedText = true
                        output.yield(.text(String(decoding: state.pending[..<end], as: UTF8.self)))
                        state.pending.removeSubrange(..<end)
                    }
                }
            }

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let eof = state.pipeLock.withLock {
                    guard !state.drained else { return true }
                    let data = handle.availableData
                    guard !data.isEmpty else { return true }
                    state.lock.withLock {
                        if !state.finished { consume(data, false) }
                    }
                    return false
                }
                if eof { handle.readabilityHandler = nil }
            }

            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let eof = state.pipeLock.withLock {
                    guard !state.drained else { return true }
                    let data = handle.availableData
                    guard !data.isEmpty else { return true }
                    state.lock.withLock {
                        state.appendDiagnostic(data)
                    }
                    return false
                }
                if eof { handle.readabilityHandler = nil }
            }

            process.terminationHandler = { proc in
                // A cancelled consumer may exit before the writer responds to termination.
                defer { withExtendedLifetime(workspaceLease) {} }
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil

                state.pipeLock.withLock { state.drained = true }
                // A descendant may still own the write ends. Collect the CLI's buffered
                // tail without waiting for EOF or following an unrelated writer forever.
                func tail(_ pipe: Pipe) -> Data {
                    let handle = pipe.fileHandleForReading
                    // Darwin reports the unread pipe bytes in st_size. All other
                    // readers have stopped under pipeLock, so this count cannot shrink.
                    var info = stat()
                    guard fstat(handle.fileDescriptor, &info) == 0, info.st_size > 0 else { return Data() }
                    return handle.readData(ofLength: Int(info.st_size))
                }
                let remOut = tail(stdoutPipe)
                let remErr = tail(stderrPipe)

                state.lock.lock()
                if !state.finished { consume(remOut, true) }
                state.appendDiagnostic(remErr)
                let finalErr = String(decoding: state.stderrBuffer, as: UTF8.self)
                if engine == .workbuddy, !state.finished {
                    let tail = state.workBuddy.consume("", final: true)
                    if !tail.isEmpty {
                        if !state.emittedText, let sid = state.capturedSessionID { output.yield(.sessionID(sid)) }
                        state.emittedText = true
                        output.yield(.text(tail))
                    }
                    if state.workBuddy.rejected { state.structuredErrors.append(WorkBuddyReply.invalid) }
                }
                if engine == .antigravity, !state.emittedText, finalErr.contains("auto-denied") {
                    state.structuredErrors.append("Antigravity 后台调用未获工具授权，请检查 agy 的工具权限。")
                }
                let structuredErrs = state.structuredErrors
                let credits = state.workBuddyCredits
                let pendingSession = state.emittedText ? nil : state.capturedSessionID
                let beforeWork = !state.emittedText && !state.bufferedText && !state.observedActivity
                let alreadyFinished = state.finished
                state.finished = true
                state.lock.unlock()

                if alreadyFinished { return }

                let combinedError = Self.formatCLIError(
                    structuredErrors: structuredErrs,
                    rawStderr: finalErr, engine: engine
                )

                if proc.terminationStatus == 0 && structuredErrs.isEmpty {
                    if let credits { output.yield(.workBuddyCredits(credits)) }
                    if let pendingSession { output.yield(.sessionID(pendingSession)) }
                    continuation.finish()
                } else {
                    let error = CLIRunnerError.processFailed(exitCode: proc.terminationStatus, stderr: combinedError)
                    if beforeWork && proc.terminationReason == .exit {
                        continuation.finish(throwing: BeforeWork(error: error,
                            detail: structuredErrs.isEmpty ? finalErr : structuredErrs.joined(separator: "\n")))
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }

            continuation.onTermination = { _ in
                state.lock.lock()
                state.finished = true
                state.watchdog?.cancel()
                state.watchdog = nil
                state.lock.unlock()
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                if process.isRunning {
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                    }
                }
            }

            do {
                try process.run()
                state.lock.withLock {
                    guard !state.finished else { return }
                    // Process launch can block on cold startup. Count idle time only once running.
                    state.lastProgress = .now
                    state.watchdog = Task {
                        var deadline = SuspendingClock.now + idleTimeout
                        while !Task.isCancelled {
                            do { try await Task.sleep(until: deadline, clock: .suspending) }
                            catch { return }
                            let expired = state.lock.withLock { () -> String? in
                                let limit = state.phase == .tool ? max(idleTimeout, .seconds(300)) : idleTimeout
                                let expiry = state.lastProgress + limit
                                deadline = min(expiry, .now + idleTimeout)
                                guard !state.finished, expiry <= .now else { return nil }
                                state.finished = true
                                let diagnostic = String(decoding: state.stderrBuffer, as: UTF8.self) + state.structuredErrors.joined()
                                if let hint = CLIRetry.connectionHint(diagnostic.lowercased()) { return hint }
                                if state.phase == .tool { return "工具调用长时间无进展，已停止。请检查工具授权。" }
                                if state.emittedText { return "回复中断，已保留收到的内容。请检查连接。" }
                                return "等待回复超时，已停止。请检查 CLI 登录状态和网络连接。"
                            }
                            if let expired {
                                // A silent CLI may already have changed files. Never replay it.
                                continuation.finish(throwing: CLIRunnerError.processFailed(
                                    exitCode: 124, stderr: "\(engine.displayName) \(expired)"))
                                return
                            }
                        }
                    }
                }
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    // MARK: - Command Builders & Parsers

    // The embedded server inherits the write boundary. Do not attach to an unrestricted daemon.
    private static func readOnlyAgy(_ executable: String, _ arguments: [String]) -> [String] {
        let profile = """
        (version 1)
        (allow default)
        (deny file-write*)
        (allow file-write* (subpath (param "STATE")) (literal "/dev/null") (literal "/dev/ptmx") (regex #"^/dev/ttys[0-9]+$"))
        """
        let state = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli")
        return ["-D", "STATE=" + state.path, "-p", profile, executable] + arguments
    }

    // agy cannot approve a command interactively. Grant exact public GitHub reads only.
    static func publicReads(_ prompt: String) -> [String] {
        var commands: [String] = []
        for raw in prompt.split(whereSeparator: { $0.isWhitespace || "，。！？、：；（）「」`".contains($0) }) {
            guard !raw.contains("..") else { continue }
            let url: String
            if raw.wholeMatch(of: #/https://(?:raw\.githubusercontent\.com|github\.com)/[a-zA-Z0-9_./-]{1,300}/#) != nil {
                url = String(raw)
            } else if raw.contains(where: { $0.isLetter }),
                      raw.wholeMatch(of: #/[a-zA-Z0-9-]{1,39}/[a-zA-Z0-9_.-]{1,100}/#) != nil {
                url = "https://raw.githubusercontent.com/\(raw)/HEAD/README.md"
            } else { continue }
            let command = "curl -fsSL " + url
            if !commands.contains(command) { commands.append(command) }
            if commands.count == 4 { break }
        }
        return commands
    }

    public static func supportsDiscussion(_ engine: EngineID, path: String) -> Bool {
        switch engine {
        case .codex, .claude: return true
        case .workbuddy: return URL(fileURLWithPath: path).lastPathComponent == "codebuddy"
        case .antigravity: return URL(fileURLWithPath: path).lastPathComponent == "agy" && FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec")
        case .dsh: return URL(fileURLWithPath: path).lastPathComponent == "dsh"
        }
    }

    public static func buildArguments(
        engine: EngineID,
        prompt: String,
        workingDirectory: String?,
        resumeSessionID: String? = nil,
        model: String? = nil,
        permissionMode: BotPermissionMode = .ask,
        discussion: Bool = false,
        projectDiscussion: Bool = false
    ) -> [String] {
        let discussionTools: [String] = {
            let tools = ["Read", "Glob", "Grep", "WebFetch", "WebSearch"]
            return projectDiscussion
                ? ["--strict-mcp-config", "--tools", tools.joined(separator: ","), "--allowedTools"] + tools
                : ["--tools", "", "--strict-mcp-config"]
        }()
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = (trimmedModel?.isEmpty == false) ? trimmedModel : nil

        switch engine {
        case .codex:
            if let sid = resumeSessionID, !sid.isEmpty {
                var args = ["exec", "resume", "--skip-git-repo-check", "--json"]
                if permissionMode == .full { args.append("--dangerously-bypass-approvals-and-sandbox") }
                if let m = effectiveModel { args.append(contentsOf: ["-m", m]) }
                args.append(contentsOf: [sid, prompt])
                return args
            }
            var args = ["exec", "--skip-git-repo-check", "--color", "never", "--json"]
            if discussion {
                // One-shot turns never resume. Keep skill discovery without preloading descriptions.
                args += ["--ephemeral", "-c", "features.omit_skill_descriptions=true"]
                if projectDiscussion { args += ["-c", "web_search=\"live\""] }
            }
            switch permissionMode {
            case .ask:
                args.append(contentsOf: ["--sandbox", "read-only"])
            case .acceptEdits:
                args.append(contentsOf: ["--sandbox", "workspace-write"])
            case .full:
                args.append("--dangerously-bypass-approvals-and-sandbox")
            }
            if let m = effectiveModel { args.append(contentsOf: ["-m", m]) }
            if let dir = workingDirectory, !dir.isEmpty {
                args.append(contentsOf: ["-C", dir])
            }
            args.append(prompt)
            return args

        case .claude:
            var args = ["-p", prompt]
            if discussion { args += discussionTools }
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
            var args = ["-p", prompt, "--no-server"]
            if permissionMode == .full { args.append("--dangerously-skip-permissions") }
            if discussion { args += ["--mode", "plan", "--disable-slash-commands"] }
            if projectDiscussion {
                let commands = Self.publicReads(prompt)
                args[1] = "本地源码用 read_file，搜索用 search_web。指定网址按下列命令原样读取，不加管道。\n" + commands.joined(separator: "\n") + "\n" + prompt
                if !commands.isEmpty {
                    let rules = ["permissions": ["allow": commands.map { "command(\($0))" }]]
                    if let data = try? JSONEncoder().encode(rules) {
                        args += ["--settings", String(decoding: data, as: UTF8.self)]
                    }
                }
            }
            if let sid = resumeSessionID, !sid.isEmpty {
                args.append(contentsOf: ["--resume", sid])
            }
            if let m = effectiveModel {
                args.append(contentsOf: ["--model", m])
            }
            args.append(contentsOf: ["--output-format", "stream-json"])
            return args

        case .dsh:
            if discussion { return ["headless", "--permission-mode", "read-only", "--approval-policy", "ask", "--", prompt] }
            if permissionMode == .full { return ["headless", "--permission-mode", "danger-full-access", "--approval-policy", "never", "--", prompt] }
            return ["headless", "--", prompt]

        case .workbuddy:
            var args = ["-p", prompt]
            if discussion { args += discussionTools }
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
                "--include-partial-messages"
            ])
            return args
        }
    }

    /// Parses structured JSONL output from `codex exec --json`, `claude --output-format stream-json`,
    /// and `agy --output-format stream-json`, extracting both native session IDs and streamed text.
    public static func extractStreamEvents(
        engine: EngineID,
        line: String,
        alreadyEmittedText: Bool,
        onBlockStart: () -> Void = {},
        onActivity: () -> Void = {}
    ) -> [CLIStreamEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            onActivity()
            // Non-JSON plain text fallback for agy
            if engine == .antigravity {
                return [.text(alreadyEmittedText ? "\n" + trimmed : trimmed)]
            }
            return []
        }

        // agy reports an expired binding as a zero-turn result, without a text delta.
        if engine == .antigravity, obj["event"] as? String == "result",
           let result = obj["result"] as? [String: Any], result["status"] as? String == "ERROR",
           result["num_turns"] as? Int == 0, let error = result["error"] as? String,
           error.localizedCaseInsensitiveContains("conversation"), error.localizedCaseInsensitiveContains("not found") {
            return [.error("Antigravity session not found")]
        }
        // Inspect the envelope already parsed above. Unknown records may represent tool calls.
        switch obj["type"] as? String {
        case "thread.started", "turn.started", "error", "turn.failed": break
        case "system" where obj["subtype"] as? String == "init": break
        case "result" where obj["is_error"] as? Bool == true: break
        default: onActivity()
        }
        var events: [CLIStreamEvent] = []

        if engine == .dsh {
            switch obj["type"] as? String {
            case "tool_call": return [.phase(.tool)] + ToolActivity.extract(engine, obj).map(CLIStreamEvent.activity)
            case "tool_result": return ToolActivity.extract(engine, obj).map(CLIStreamEvent.activity) + [.phase(.waiting)]
            case "status" where obj["phase"] as? String == "step_start": return [.phase(.thinking)]
            case "final":
                guard let text = obj["text"] as? String, !text.isEmpty else { return [] }
                return [.text(text)]
            case "error": return [.error("DeepSeek Harness 执行失败，请检查供应商配置与连接。")]
            default: return []
            }
        }

        // Capture native upstream session IDs from any event envelope
        if let sid = (obj["session_id"] as? String)
            ?? (obj["thread_id"] as? String)
            ?? (obj["conversation_id"] as? String),
           !sid.isEmpty {
            events.append(.sessionID(sid))
        }

        // agy 1.6 emits event envelopes. Only agent_response contains public deltas.
        if engine == .antigravity, let event = obj["event"] as? String {
            if event == "step_update", let step = obj[event] as? [String: Any],
               let kind = step["step_type"] as? String {
                if kind == "agent_response", let delta = step["text_delta"] as? String, !delta.isEmpty {
                    events.append(.text(delta))
                } else if ["thinking", "reasoning"].contains(kind) {
                    events.append(.phase(step["state"] as? String == "DONE" ? .waiting : .thinking))
                } else if ["tool", "tool_call", "tool_use", "run_command"].contains(kind) {
                    events.append(.phase(step["state"] as? String == "DONE" ? .waiting : .tool))
                }
            } else if event == "result", let result = obj[event] as? [String: Any] {
                if let status = result["status"] as? String, status != "SUCCESS" {
                    events.append(.error("Antigravity did not complete"))
                } else if !alreadyEmittedText, let text = result["response"] as? String, !text.isEmpty {
                    events.append(.text(text))
                }
            }
            return events
        }

        events += ToolActivity.extract(engine, obj).map(CLIStreamEvent.activity)
        if let plan = AgentStep.snapshot(engine: engine, envelope: obj) {
            events.append(.plan(plan))
        }
        // Only publish lifecycle signals, never reasoning text, arguments or tool results.
        let type = obj["type"] as? String
        if engine == .codex, let item = obj["item"] as? [String: Any],
           let kind = item["type"] as? String,
           ["reasoning", "command_execution", "file_change", "mcp_tool_call", "web_search"].contains(kind) {
            if type == "item.started" || type == "item.updated" {
                events.append(.phase(kind == "reasoning" ? .thinking : .tool))
            } else if type == "item.completed" { events.append(.phase(.waiting)) }
        }
        if engine == .claude || engine == .antigravity || engine == .workbuddy {
            let event = obj["event"] as? [String: Any] ?? obj
            let block = event["content_block"] as? [String: Any] ?? event["delta"] as? [String: Any]
            // Adjacent deltas are tokens. Separate only independent assistant blocks or tool turns.
            if type == "stream_event", let eventType = event["type"] as? String,
               eventType == "message_start" || eventType == "content_block_start" {
                onBlockStart()
            }
            let message = obj["message"] as? [String: Any]
            let last = (message?["content"] as? [[String: Any]])?.last
            let kind = block?["type"] as? String ?? last?["type"] as? String ?? type
            switch kind {
            case "thinking", "thinking_delta", "reasoning": events.append(.phase(.thinking))
            case "tool_use", "tool_call", "input_json_delta": onBlockStart(); events.append(.phase(.tool))
            case "tool_result": onBlockStart(); events.append(.phase(.waiting))
            default: break
            }
            if type != "assistant", let kind,
               ["thinking", "thinking_delta", "reasoning", "input_json_delta", "tool_use", "tool_result"].contains(kind) {
                return events
            }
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

        case .claude, .antigravity, .workbuddy:
            if let type = obj["type"] as? String {
                if type == "stream_event",
                   let event = obj["event"] as? [String: Any],
                   let delta = event["delta"] as? [String: Any],
                   let text = delta["text"] as? String {
                    events.append(.text(text))
                } else if type == "result" {
                    let isError = (obj["is_error"] as? Bool) ?? false
                    if engine == .workbuddy, !isError,
                       let meta = obj["_meta"] as? [String: Any],
                       let usage = meta["codebuddy.ai/turnUsage"] as? [String: Any],
                       usage["scope"] as? String == "turn",
                       let total = usage["total"] as? [String: Any],
                       total["creditStatus"] as? String == "known",
                       let value = total["credits"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                       value.doubleValue.isFinite, value.doubleValue >= 0 {
                        events.append(.workBuddyCredits(value.doubleValue))
                    }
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
                    let combined = content.filter { $0["type"] == nil || $0["type"] as? String == "text" }
                        .compactMap { $0["text"] as? String }.joined(separator: "\n\n")
                    if !combined.isEmpty {
                        if case .phase = events.last {
                            events.insert(.text(combined), at: events.count - 1)
                        } else {
                            events.append(.text(combined))
                        }
                    }
                }
            }

        default:
            events.append(.text(trimmed))
        }

        return events
    }

    public static func formatCLIError(structuredErrors: [String], rawStderr: String, engine: EngineID? = nil) -> String {
        if engine == .dsh, rawStderr.localizedCaseInsensitiveContains("token"),
           rawStderr.localizedCaseInsensitiveContains("not set"),
           rawStderr.localizedCaseInsensitiveContains("provider") {
            return "DSH headless 未配置供应商凭据，请检查 DSH 的 headless 配置后重试。"
        }
        let detail = structuredErrors.isEmpty ? rawStderr : structuredErrors.joined(separator: "\n")
        if let engine, let hint = CLIRetry.connectionHint(detail.lowercased()) {
            return "\(engine.displayName) \(hint)"
        }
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
