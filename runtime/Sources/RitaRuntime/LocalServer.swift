import Foundation
import Darwin
import RitaProtocol

public enum LocalServerError: Error, LocalizedError, Sendable {
    case socketCreationFailed(Int32)
    case bindFailed(String, Int32)
    case listenFailed(Int32)
    case invalidTCPAddress(String)
    case socketPathTooLong(String)

    public var errorDescription: String? {
        switch self {
        case .socketCreationFailed(let err):
            return "Socket creation failed (errno \(err))"
        case .bindFailed(let target, let err):
            return "Bind failed for \(target) (errno \(err))"
        case .listenFailed(let err):
            return "Listen failed (errno \(err))"
        case .invalidTCPAddress(let addr):
            return "Invalid TCP address: \(addr)"
        case .socketPathTooLong(let path):
            return "Unix socket path exceeds sun_path limit: \(path)"
        }
    }
}

private struct ParsedHTTPRequest: Sendable {
    let method: String
    let path: String
    let queryItems: [String: String]
    let headers: [String: String]
    let body: Data
}

/// Zero-dependency local HTTP/1.1 + SSE server over Unix Domain Socket (`0600`)
/// and optional `127.0.0.1` loopback TCP for CLI/external debugging.
public final class LocalServer: @unchecked Sendable {
    private let core: RitaRuntimeCore
    private let authToken: String
    private let dataDir: URL
    private let socketPath: String?
    private let tcpAddress: String?
    private let webDir: URL?
    private let brandDir: URL?

    private var udsFD: Int32 = -1
    private var tcpFD: Int32 = -1
    private let acceptQueue = DispatchQueue(label: "app.rita.runtime.accept", attributes: .concurrent)
    private let lock = NSLock()
    private var isStopped = false

    public private(set) var boundSocketPath: String?
    public private(set) var boundTCPAddress: String?
    public private(set) var runtimeFilePath: String?

    public enum RelayCommand: Sendable {
        case status
        case next(RelayChoice)
        case start(String)
    }
    public typealias RelayControl = @MainActor @Sendable (String, RelayCommand) async -> RelaySelection?
    public typealias BrowserControl = @MainActor @Sendable ([String]) async -> String?
    private let browserControl: BrowserControl?
    private let relayControl: RelayControl?

    public init(core: RitaRuntimeCore, config: RuntimeConfig, webDir: URL? = nil, relayControl: RelayControl? = nil, browserControl: BrowserControl? = nil) {
        self.browserControl = browserControl
        self.relayControl = relayControl
        self.core = core
        self.authToken = config.authToken
        self.dataDir = config.dataDir
        self.socketPath = config.socketPath
        self.tcpAddress = config.tcpAddress
        let resolvedWeb = webDir ?? Self.resolveWebDir()
        self.webDir = resolvedWeb
        self.brandDir = resolvedWeb?.deletingLastPathComponent().appendingPathComponent("brand")
    }

    private static func resolveWebDir() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let envDir = ProcessInfo.processInfo.environment["RITA_WEB_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: envDir, isDirectory: true))
        }
        if Bundle.main.bundleIdentifier == "app.rita.desktop", let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("web", isDirectory: true))
        }
        if let executable = Bundle.main.executableURL {
            let bin = executable.resolvingSymlinksInPath().deletingLastPathComponent()
            candidates.append(bin.appendingPathComponent("web", isDirectory: true))
            let home = fm.homeDirectoryForCurrentUser
            if bin.path == home.appendingPathComponent(".local/bin").path {
                candidates.append(home.appendingPathComponent("Applications/Rita.app/Contents/Resources/web"))
            }
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent("web", isDirectory: true))
        if let execPath = CommandLine.arguments.first {
            let execURL = URL(fileURLWithPath: execPath).standardizedFileURL
            var dir = execURL.deletingLastPathComponent()
            for _ in 0..<5 {
                candidates.append(dir.appendingPathComponent("web", isDirectory: true))
                dir = dir.deletingLastPathComponent()
            }
        }
        for url in candidates {
            let index = url.appendingPathComponent("index.html")
            if fm.fileExists(atPath: index.path) {
                return url.standardizedFileURL
            }
        }
        return nil
    }

    public func start() throws -> RuntimeHandshake {
        if let socketPath {
            let fd = try bindUnixSocket(path: socketPath)
            self.udsFD = fd
            self.boundSocketPath = socketPath
            startAcceptLoop(listenFD: fd, localSocket: true)
        }

        if let tcpAddress {
            let (fd, resolved) = try bindTCPSocket(address: tcpAddress)
            self.tcpFD = fd
            self.boundTCPAddress = resolved
            startAcceptLoop(listenFD: fd)
        }

        let handshake = RuntimeHandshake(
            protocolVersion: "1",
            pid: ProcessInfo.processInfo.processIdentifier,
            socket: boundSocketPath,
            addr: boundTCPAddress,
            token: authToken,
            dbPath: core.config.dbPath
        )

        // Atomically write `runtime.json` (0600) so `rita` CLI can discover and attach to a live runtime
        writeRuntimeDiscoveryFile(handshake)
        return handshake
    }

    public static func discoverRunningRuntime(dataDir: URL) -> RuntimeHandshake? {
        let fileURL = dataDir.appendingPathComponent("runtime.json")
        guard let data = try? Data(contentsOf: fileURL),
              let handshake = try? RitaJSON.makeDecoder().decode(RuntimeHandshake.self, from: data) else {
            return nil
        }
        guard handshake.pid > 0, Darwin.kill(handshake.pid, 0) == 0 else {
            return nil
        }
        return handshake
    }

    private func writeRuntimeDiscoveryFile(_ handshake: RuntimeHandshake) {
        do {
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            let target = dataDir.appendingPathComponent("runtime.json")
            let tmp = dataDir.appendingPathComponent(".runtime.json.\(ProcessInfo.processInfo.processIdentifier)")
            let data = try RitaJSON.makeEncoder().encode(handshake)
            try data.write(to: tmp, options: [.atomic])
            _ = chmod(tmp.path, 0o600)
            _ = Darwin.rename(tmp.path, target.path)
            _ = chmod(target.path, 0o600)
            self.runtimeFilePath = target.path
        } catch {
            // Best-effort discovery file
        }
    }

    public func stop() {
        lock.lock()
        if isStopped {
            lock.unlock()
            return
        }
        isStopped = true
        let ufd = udsFD
        let tfd = tcpFD
        udsFD = -1
        tcpFD = -1
        lock.unlock()

        if ufd >= 0 {
            Darwin.shutdown(ufd, SHUT_RDWR)
            Darwin.close(ufd)
        }
        if tfd >= 0 {
            Darwin.shutdown(tfd, SHUT_RDWR)
            Darwin.close(tfd)
        }
        if let path = boundSocketPath {
            unlink(path)
        }
        if let rpath = runtimeFilePath {
            unlink(rpath)
        }
    }

    deinit {
        stop()
    }

    // MARK: - Socket Setup

    private func bindUnixSocket(path: String) throws -> Int32 {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        unlink(path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalServerError.socketCreationFailed(errno) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw LocalServerError.socketPathTooLong(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, byte) in pathBytes.enumerated() {
                buf[i] = UInt8(bitPattern: byte)
            }
        }

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw LocalServerError.bindFailed(path, err)
        }

        // Restrict socket permissions strictly to owner (0600)
        _ = chmod(path, 0o600)

        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            unlink(path)
            throw LocalServerError.listenFailed(err)
        }
        return fd
    }

    private func bindTCPSocket(address: String) throws -> (Int32, String) {
        let parts = address.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let port = UInt16(parts[1]) else {
            throw LocalServerError.invalidTCPAddress(address)
        }
        let host = parts[0]

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalServerError.socketCreationFailed(errno) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            throw LocalServerError.invalidTCPAddress(address)
        }

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw LocalServerError.bindFailed(address, err)
        }

        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw LocalServerError.listenFailed(err)
        }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actualAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &actualLen)
            }
        }
        let actualPort = UInt16(bigEndian: actualAddr.sin_port)
        return (fd, "\(host):\(actualPort)")
    }

    // MARK: - Accept & Connection Handling

    private func startAcceptLoop(listenFD: Int32, localSocket: Bool = false) {
        acceptQueue.async { [weak self] in
            guard let self else { return }
            while true {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 {
                    if self.checkStopped() { break }
                    if errno == EINTR { continue }
                    break
                }
                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                // D4: Enforce 5s read timeout so a stalled local client cannot tie up a connection forever
                var rcvTimeout = timeval(tv_sec: 5, tv_usec: 0)
                setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))
                Task.detached { [weak self] in
                    await self?.handleClient(fd: clientFD, localSocket: localSocket)
                }
            }
        }
    }

    private func checkStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped
    }

    private enum HTTPReadOutcome {
        case parsed(ParsedHTTPRequest)
        case payloadTooLarge
        case failed
    }

    /// Constant-time UTF-8 comparison to prevent timing side-channels on bearer token auth (D4).
    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var diff: UInt8 = UInt8(truncatingIfNeeded: a.count ^ b.count)
        let len = max(a.count, b.count)
        for i in 0..<len {
            let av: UInt8 = i < a.count ? a[i] : 0
            let bv: UInt8 = i < b.count ? b[i] : 0
            diff |= (av ^ bv)
        }
        return diff == 0 && a.count == b.count
    }

    /// Validates Host header against localhost / loopback to block DNS rebinding attacks (D4).
    public static func isAllowedHostHeader(_ host: String?) -> Bool {
        guard let raw = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return true // UDS requests without Host header are local-only
        }
        let hostOnly: String
        if raw.hasPrefix("[") {
            hostOnly = raw.components(separatedBy: "]").first.map { $0 + "]" } ?? raw
        } else {
            hostOnly = raw.components(separatedBy: ":").first ?? raw
        }
        return hostOnly == "localhost" || hostOnly == "127.0.0.1" || hostOnly == "[::1]"
    }

    private func handleClient(fd: Int32, localSocket: Bool) async {
        let request: ParsedHTTPRequest
        switch readHTTPRequest(fd: fd) {
        case .parsed(let req):
            request = req
        case .payloadTooLarge:
            sendJSON(fd: fd, status: 413, statusText: "Payload Too Large", payload: ["error": "payload_too_large"])
            Darwin.close(fd)
            return
        case .failed:
            Darwin.close(fd)
            return
        }

        // D4: Block DNS rebinding via foreign Host header
        guard Self.isAllowedHostHeader(request.headers["host"]) else {
            sendJSON(fd: fd, status: 403, statusText: "Forbidden", payload: ["error": "forbidden_host"])
            Darwin.close(fd)
            return
        }

        // Static Web UI routes (served only after Host check; index.html injects ephemeral session token via <meta>)
        if request.method == "GET" && serveStaticWebAssetIfMatched(fd: fd, path: request.path) {
            Darwin.close(fd)
            return
        }

        // D4: Constant-time bearer token verification
        let expectedAuth = "Bearer \(authToken)"
        guard let providedAuth = request.headers["authorization"],
              Self.constantTimeEqual(providedAuth, expectedAuth) else {
            sendJSON(fd: fd, status: 401, statusText: "Unauthorized", payload: ["error": "unauthorized"])
            Darwin.close(fd)
            return
        }

        if request.method == "GET" && request.path == "/v1/events" {
            await handleSSE(fd: fd, request: request)
            Darwin.close(fd)
            return
        }

        if request.method == "POST" && request.path == "/v1/chat" {
            await handleChatSSE(fd: fd, request: request)
            Darwin.close(fd)
            return
        }

        defer { Darwin.close(fd) }

        do {
            switch (request.method, request.path) {
            case ("GET", "/v1/health"):
                let health = try await core.health()
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: health)

            case ("GET", "/v1/engines"):
                let engines = try await core.listEngines()
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: engines)

            case ("POST", "/v1/engines/probe"):
                let engines = try await core.probeEngines()
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: engines)

            case ("GET", "/v1/projects"):
                let projects = try await core.listProjects()
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: projects)

            case ("POST", "/v1/projects"):
                let req = try RitaJSON.makeDecoder().decode(CreateProjectRequest.self, from: request.body)
                let project = try await core.createProject(req)
                sendEncodable(fd: fd, status: 201, statusText: "Created", value: project)

            case ("GET", "/v1/threads"):
                let threads = try await core.listThreads(projectID: request.queryItems["project_id"])
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: threads)

            case ("POST", "/v1/threads"):
                let req = try RitaJSON.makeDecoder().decode(CreateThreadRequest.self, from: request.body)
                let thread = try await core.createThread(req)
                sendEncodable(fd: fd, status: 201, statusText: "Created", value: thread)

            case ("GET", "/v1/bots"):
                let bots = try await core.listBots()
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: bots)

            case ("POST", "/v1/bots"):
                let req = try RitaJSON.makeDecoder().decode(CreateBotRequest.self, from: request.body)
                let bot = try await core.createBot(req)
                sendEncodable(fd: fd, status: 201, statusText: "Created", value: bot)

            case ("POST", "/v1/bots/memory"):
                struct BotMemReq: Decodable {
                    let botID: String
                    let addLines: [String]?
                    let removeLines: [String]?
                    let writer: String?
                    enum CodingKeys: String, CodingKey {
                        case botID = "bot_id"
                        case addLines = "add_lines"
                        case removeLines = "remove_lines"
                        case writer
                    }
                }
                let req = try RitaJSON.makeDecoder().decode(BotMemReq.self, from: request.body)
                let merged = try await core.applyBotMemoryChange(
                    botID: req.botID,
                    change: BotMemoryChange(
                        addLines: req.addLines ?? [],
                        removeLines: req.removeLines ?? [],
                        writer: req.writer ?? "human"
                    )
                )
                sendJSON(fd: fd, status: 200, statusText: "OK", payload: ["memory": merged])

            case ("GET", "/v1/bots/files"):
                guard let botID = request.queryItems["bot_id"], !botID.isEmpty else {
                    sendJSON(fd: fd, status: 400, statusText: "Bad Request", payload: ["error": "missing_bot_id"])
                    return
                }
                let files = try await core.readBotHomeFiles(botID: botID)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: files)

            case ("POST", "/v1/bots/soul"):
                struct SoulReq: Decodable {
                    let botID: String
                    let soulMarkdown: String
                    enum CodingKeys: String, CodingKey {
                        case botID = "bot_id"
                        case soulMarkdown = "soul_markdown"
                    }
                }
                let req = try RitaJSON.makeDecoder().decode(SoulReq.self, from: request.body)
                try await core.updateBotSoul(botID: req.botID, soulMarkdown: req.soulMarkdown)
                sendJSON(fd: fd, status: 200, statusText: "OK", payload: ["ok": "true"])

            case ("GET", "/v1/inbox"):
                let statusFilter = request.queryItems["status"].flatMap(NeedsYouStatus.init(rawValue:))
                let items = try await core.listNeedsYouItems(status: statusFilter)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: items)

            case ("POST", "/v1/inbox/resolve"):
                struct ResolveReq: Decodable {
                    let id: String
                    let status: NeedsYouStatus?
                    let resolution: String?
                }
                let req = try RitaJSON.makeDecoder().decode(ResolveReq.self, from: request.body)
                try await core.resolveNeedsYouItem(id: req.id, status: req.status ?? .resolved, resolution: req.resolution)
                sendJSON(fd: fd, status: 200, statusText: "OK", payload: ["ok": "true"])

            case ("GET", "/v1/schedules"):
                let schedules = try await core.listBotSchedules()
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: schedules)

            case ("POST", "/v1/schedules"):
                let req = try RitaJSON.makeDecoder().decode(BotScheduleRecord.self, from: request.body)
                let saved = try await core.createBotSchedule(req)
                sendEncodable(fd: fd, status: 201, statusText: "Created", value: saved)

            case ("POST", "/v1/workers/dispatch"):
                struct DispatchReq: Decodable {
                    let projectID: String
                    let title: String
                    let brief: String
                    let engineID: EngineID?
                    let parentThreadID: String?
                    let botID: String?
                    enum CodingKeys: String, CodingKey {
                        case title, brief
                        case projectID = "project_id"
                        case engineID = "engine_id"
                        case parentThreadID = "parent_thread_id"
                        case botID = "bot_id"
                    }
                }
                let req = try RitaJSON.makeDecoder().decode(DispatchReq.self, from: request.body)
                let result = try await core.dispatchIsolatedWorker(
                    projectID: req.projectID,
                    title: req.title,
                    brief: req.brief,
                    engineID: req.engineID ?? .claude,
                    parentThreadID: req.parentThreadID,
                    botID: req.botID
                )
                sendEncodable(fd: fd, status: 201, statusText: "Created", value: result)

            case ("POST", "/v1/workers/merge"):
                struct MergeReq: Decodable {
                    let projectID: String
                    let worktreePath: String
                    let branchName: String
                    let inboxItemID: String?
                    let removeAfterMerge: Bool?
                    enum CodingKeys: String, CodingKey {
                        case projectID = "project_id"
                        case worktreePath = "worktree_path"
                        case branchName = "branch_name"
                        case inboxItemID = "inbox_item_id"
                        case removeAfterMerge = "remove_after_merge"
                    }
                }
                let req = try RitaJSON.makeDecoder().decode(MergeReq.self, from: request.body)
                let res = try await core.mergeIsolatedWorker(
                    projectID: req.projectID,
                    worktreePath: req.worktreePath,
                    branchName: req.branchName,
                    inboxItemID: req.inboxItemID,
                    removeAfterMerge: req.removeAfterMerge ?? true
                )
                sendEncodable(fd: fd, status: res.merged ? 200 : 409, statusText: res.merged ? "OK" : "Conflict", value: res)

            case ("GET", "/v1/relay"):
                guard let threadID = request.queryItems["thread_id"], !threadID.isEmpty else {
                    sendJSON(fd: fd, status: 400, statusText: "Bad Request", payload: ["error": "missing_thread_id"])
                    return
                }
                if let rec = try await core.latestRelay(threadID: threadID) {
                    sendEncodable(fd: fd, status: 200, statusText: "OK", value: rec)
                } else {
                    sendRawResponse(fd: fd, status: 200, statusText: "OK", body: Data("null".utf8))
                }

            case ("POST", "/v1/browser"):
                guard localSocket, request.body.count <= 8192,
                      let args = try? JSONDecoder().decode([String].self, from: request.body),
                      let result = await browserControl?(args) else {
                    sendJSON(fd: fd, status: 403, statusText: "Forbidden", payload: ["error": "browser_unavailable"])
                    return
                }
                sendJSON(fd: fd, status: 200, statusText: "OK", payload: ["result": result])

            case ("POST", "/v1/relay/status"), ("POST", "/v1/relay/next"), ("POST", "/v1/relay/start"):
                guard localSocket else {
                    sendJSON(fd: fd, status: 403, statusText: "Forbidden", payload: ["error": "local_socket_required"])
                    return
                }
                struct Request: Decodable { let threadID: String }
                struct Start: Decodable { let threadID: String; let prompt: String }
                let decoder = RitaJSON.makeDecoder()
                let id: String
                let command: RelayCommand
                switch request.path {
                case "/v1/relay/next":
                    let choice = try decoder.decode(RelayChoice.self, from: request.body)
                    id = choice.snapshot.threadID
                    command = .next(choice)
                case "/v1/relay/start":
                    let start = try decoder.decode(Start.self, from: request.body)
                    id = start.threadID
                    command = .start(start.prompt)
                default:
                    id = try decoder.decode(Request.self, from: request.body).threadID
                    command = .status
                }
                guard let state = await relayControl?(id, command) else {
                    sendJSON(fd: fd, status: 409, statusText: "Conflict", payload: ["error": "relay_unavailable"])
                    return
                }
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: state)

            case ("POST", "/v1/relay/pause"):
                struct PauseReq: Decodable {
                    let threadID: String
                    enum CodingKeys: String, CodingKey { case threadID = "thread_id" }
                }
                let req = try RitaJSON.makeDecoder().decode(PauseReq.self, from: request.body)
                if let paused = try await core.interruptRelay(threadID: req.threadID) {
                    sendEncodable(fd: fd, status: 200, statusText: "OK", value: paused)
                } else {
                    sendJSON(fd: fd, status: 200, statusText: "OK", payload: ["paused": "false"])
                }

            case ("POST", "/v1/relay/resume"):
                struct ResumeReq: Decodable {
                    let threadID: String
                    let prompt: String?
                    let targetEngineID: EngineID?
                    enum CodingKeys: String, CodingKey {
                        case threadID = "thread_id"
                        case prompt
                        case targetEngineID = "target_engine_id"
                    }
                }
                let req = try RitaJSON.makeDecoder().decode(ResumeReq.self, from: request.body)
                let target: RelayResumeTarget = req.targetEngineID.map { .specific($0) } ?? .humanThenPrevious
                let resumed = try await core.resumeRelay(threadID: req.threadID, humanPrompt: req.prompt, target: target)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: resumed)

            case ("GET", "/v1/session-info"):
                guard let threadID = request.queryItems["thread_id"], !threadID.isEmpty,
                      let participantKey = request.queryItems["participant_key"], !participantKey.isEmpty else {
                    sendJSON(fd: fd, status: 400, statusText: "Bad Request", payload: ["error": "missing_params"])
                    return
                }
                let rec = try await core.activeSessionInfo(threadID: threadID, participantKey: participantKey)
                if let rec {
                    sendEncodable(fd: fd, status: 200, statusText: "OK", value: rec)
                } else {
                    sendJSON(fd: fd, status: 200, statusText: "OK", payload: ["state": "none"])
                }

            case ("POST", "/v1/session/reset"):
                struct ResetReq: Decodable {
                    let threadID: String
                    let participantKey: String
                    enum CodingKeys: String, CodingKey {
                        case threadID = "thread_id"
                        case participantKey = "participant_key"
                    }
                }
                let req = try RitaJSON.makeDecoder().decode(ResetReq.self, from: request.body)
                try await core.clearSessionBinding(threadID: req.threadID, participantKey: req.participantKey)
                sendJSON(fd: fd, status: 200, statusText: "OK", payload: ["ok": "true"])

            case ("GET", "/v1/api-bots"):
                let bots = try await core.listAPIBots()
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: bots)

            case ("POST", "/v1/api-bots"):
                let req = try RitaJSON.makeDecoder().decode(CreateAPIBotRequest.self, from: request.body)
                let bot = try await core.createAPIBot(req)
                sendEncodable(fd: fd, status: 201, statusText: "Created", value: bot)

            case ("GET", "/v1/state"):
                let fields: Set<String>? = request.queryItems["fields"].map { raw in
                    Set(raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                }
                let sinceRev = request.queryItems["since_revision"].flatMap(Int64.init)
                if fields != nil || sinceRev != nil {
                    let scoped = try await core.dumpWorkspaceStateScoped(fields: fields, sinceRevision: sinceRev)
                    sendEncodable(fd: fd, status: 200, statusText: "OK", value: scoped)
                } else {
                    let state = try await core.dumpWorkspaceState()
                    sendEncodable(fd: fd, status: 200, statusText: "OK", value: state)
                }

            case ("POST", "/v1/state/patch"):
                let dryRun = request.queryItems["dry_run"] == "1" || request.queryItems["dry_run"] == "true"
                let actor = request.queryItems["actor"] ?? "agent"
                let result = try await core.applyWorkspaceStatePatch(rawPatchJSON: request.body, dryRun: dryRun, actor: actor)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: result)

            case ("POST", "/v1/state/undo"):
                let actor = request.queryItems["actor"] ?? "agent"
                let result = try await core.undoWorkspaceState(actor: actor)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: result)

            case ("POST", "/v1/state/delete"):
                let req = try RitaJSON.makeDecoder().decode(WorkspaceDeleteRequest.self, from: request.body)
                let result = try await core.deleteWorkspaceEntity(
                    kind: req.kind,
                    id: req.id,
                    confirmed: req.confirmed,
                    actor: req.actor ?? "agent"
                )
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: result)

            case ("POST", "/v1/state/lease"):
                let req = try RitaJSON.makeDecoder().decode(WorkspaceLeaseRequest.self, from: request.body)
                let lease = try await core.acquireStateLease(holder: req.holder, ttlSeconds: req.ttlSeconds ?? 60)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: lease)

            case ("DELETE", "/v1/state/lease"):
                try await core.releaseStateLease(holder: request.queryItems["holder"])
                sendJSON(fd: fd, status: 200, statusText: "OK", payload: ["ok": "true"])

            case ("GET", "/v1/state/audit"):
                let limit = request.queryItems["limit"].flatMap(Int.init) ?? 20
                let entries = try await core.listStateAudit(limit: limit)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: entries)

            case ("POST", "/v1/events/notify"):
                let threadID = request.queryItems["thread_id"]
                await core.eventBus.publish(
                    topic: .runCompleted,
                    threadID: threadID,
                    payload: .object(["source": .string("cli")])
                )
                sendJSON(fd: fd, status: 200, statusText: "OK", payload: ["ok": "true"])

            case ("GET", "/v1/quotas"):
                let quotas = try await core.fetchLiveQuotas()
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: quotas)

            case ("GET", "/v1/messages"):
                guard let threadID = request.queryItems["thread_id"], !threadID.isEmpty else {
                    sendJSON(fd: fd, status: 400, statusText: "Bad Request", payload: ["error": "missing_thread_id"])
                    return
                }
                let messages = try await core.listMessages(threadID: threadID)
                let runs = (try? await core.listRuns(threadID: threadID)) ?? []
                let bots = (try? await core.listAPIBots()) ?? []
                let runsByID = Dictionary(uniqueKeysWithValues: runs.map { ($0.id, $0) })
                let botsByID = Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0) })
                let enriched = messages.map { msg -> WebMessageRecord in
                    let run = msg.runID.flatMap { runsByID[$0] }
                    var authorID: String? = nil
                    var authorName: String? = nil
                    if msg.role == .assistant, let run {
                        authorID = run.targetID
                        if run.targetKind == "api_bot" {
                            authorName = botsByID[run.targetID]?.name ?? "API Agent"
                        } else if let eng = EngineID(rawValue: run.targetID) {
                            authorName = eng.displayName
                        }
                    }
                    return WebMessageRecord(
                        id: msg.id,
                        threadID: msg.threadID,
                        role: msg.role,
                        content: msg.content,
                        runID: msg.runID,
                        authorID: authorID,
                        authorName: authorName,
                        failed: msg.runError != nil,
                        createdAt: msg.createdAt
                    )
                }
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: enriched)

            case ("GET", "/v1/plugins/diagnostics"):
                let projectRoot = request.queryItems["project_root"]
                let plugins = await core.discoverPlugins(projectRoot: projectRoot)
                let graph = PluginDependencyResolver.resolve(manifests: plugins.map(\.manifest))
                let diag = WebPluginDiagnostics(
                    pluginCount: plugins.count,
                    enabledCount: plugins.filter(\.enabled).count,
                    dependencyGraph: graph
                )
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: diag)

            case ("GET", "/v1/plugins"):
                let projectRoot = request.queryItems["project_root"]
                let plugins = await core.discoverPlugins(projectRoot: projectRoot)
                let response = WebPluginsResponse(
                    plugins: plugins,
                    marketplace: PluginInstaller.defaultRegistryEntries
                )
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: response)

            case ("POST", "/v1/plugins/toggle"):
                struct ToggleReq: Decodable { let id: String; let enabled: Bool }
                let req = try RitaJSON.makeDecoder().decode(ToggleReq.self, from: request.body)
                let updated = try await core.setPluginEnabled(id: req.id, enabled: req.enabled)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: updated)

            case ("GET", "/v1/files"):
                guard let projectID = request.queryItems["project_id"], !projectID.isEmpty else {
                    sendJSON(fd: fd, status: 400, statusText: "Bad Request", payload: ["error": "missing_project_id"])
                    return
                }
                let subpath = request.queryItems["subpath"] ?? ""
                let listing = try await listProjectFiles(projectID: projectID, subpath: subpath)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: listing)

            case ("GET", "/v1/file"):
                guard let projectID = request.queryItems["project_id"], !projectID.isEmpty,
                      let relPath = request.queryItems["path"], !relPath.isEmpty else {
                    sendJSON(fd: fd, status: 400, statusText: "Bad Request", payload: ["error": "missing_params"])
                    return
                }
                let filePayload = try await readProjectFile(projectID: projectID, relPath: relPath)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: filePayload)

            case ("GET", "/v1/git/diff"):
                guard let projectID = request.queryItems["project_id"], !projectID.isEmpty else {
                    sendJSON(fd: fd, status: 400, statusText: "Bad Request", payload: ["error": "missing_project_id"])
                    return
                }
                let diffPayload = try await readProjectGitDiff(projectID: projectID)
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: diffPayload)

            default:
                sendJSON(fd: fd, status: 404, statusText: "Not Found", payload: ["error": "not_found"])
            }
        } catch let stateErr as WorkspaceStateError {
            let status = stateErr.httpStatusCode
            let statusText: String
            switch status {
            case 404: statusText = "Not Found"
            case 409: statusText = "Conflict"
            default: statusText = "Unprocessable Entity"
            }
            sendEncodable(fd: fd, status: status, statusText: statusText, value: stateErr.structuredPayload())
        } catch {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", payload: ["error": error.localizedDescription])
        }
    }

    // MARK: - SSE Stream

    private func handleSSE(fd: Int32, request: ParsedHTTPRequest) async {
        var topics: Set<EventTopic>? = nil
        if let rawTopics = request.queryItems["topics"], !rawTopics.isEmpty {
            let parsed = rawTopics
                .split(separator: ",")
                .compactMap { EventTopic(rawValue: String($0).trimmingCharacters(in: .whitespaces)) }
            if !parsed.isEmpty {
                topics = Set(parsed)
            }
        }
        let threadID = request.queryItems["thread_id"]

        let header = """
        HTTP/1.1 200 OK\r
        Content-Type: text/event-stream\r
        Cache-Control: no-cache\r
        Connection: keep-alive\r
        \r
        : connected\n\n
        """
        guard writeAll(fd: fd, data: Data(header.utf8)) else { return }

        let stream = await core.eventBus.subscribe(topics: topics, threadID: threadID)
        let encoder = RitaJSON.makeEncoder()
        for await event in stream {
            if checkStopped() { break }
            guard let jsonData = try? encoder.encode(event),
                  let jsonStr = String(data: jsonData, encoding: .utf8) else {
                continue
            }
            let frame = "id: \(event.id)\nevent: \(event.topic.rawValue)\ndata: \(jsonStr)\n\n"
            if !writeAll(fd: fd, data: Data(frame.utf8)) {
                break
            }
        }
    }

    // MARK: - Minimal HTTP/1.1 Parser & Writer

    private static let maxBodyBytes: Int = 1_048_576 // 1 MB hard cap (D4)

    private func readHTTPRequest(fd: Int32) -> HTTPReadOutcome {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let headerDelimiter = Data([13, 10, 13, 10]) // \r\n\r\n

        var headerEndRange: Range<Data.Index>?
        while headerEndRange == nil {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count <= 0 { return .failed }
            buffer.append(chunk, count: count)
            if buffer.count > 65_536 { return .payloadTooLarge }
            headerEndRange = buffer.range(of: headerDelimiter)
        }

        guard let delimiterRange = headerEndRange else { return .failed }
        let headerData = buffer[..<delimiterRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else { return .failed }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .failed }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return .failed }
        let method = String(parts[0])
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
        if contentLength < 0 || contentLength > Self.maxBodyBytes {
            return .payloadTooLarge
        }
        var body = Data(buffer[delimiterRange.upperBound...])
        if body.count > Self.maxBodyBytes {
            return .payloadTooLarge
        }
        while body.count < contentLength {
            let remaining = min(4096, contentLength - body.count)
            let count = Darwin.read(fd, &chunk, remaining)
            if count <= 0 { break }
            body.append(chunk, count: count)
            if body.count > Self.maxBodyBytes {
                return .payloadTooLarge
            }
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }

        let components = URLComponents(string: "http://localhost\(rawTarget)")
        let path = components?.path ?? rawTarget
        var queryItems: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            queryItems[item.name] = item.value ?? ""
        }

        return .parsed(ParsedHTTPRequest(
            method: method,
            path: path,
            queryItems: queryItems,
            headers: headers,
            body: body
        ))
    }

    private func sendEncodable<T: Encodable>(fd: Int32, status: Int, statusText: String, value: T) {
        let data = (try? RitaJSON.makeEncoder().encode(value)) ?? Data("{}".utf8)
        sendRawResponse(fd: fd, status: status, statusText: statusText, body: data)
    }

    private func sendJSON(fd: Int32, status: Int, statusText: String, payload: [String: String]) {
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        sendRawResponse(fd: fd, status: status, statusText: statusText, body: data)
    }

    // MARK: - Static Web UI Serving & Web Inspector Helpers

    private struct WebPluginDiagnostics: Encodable {
        let pluginCount: Int
        let enabledCount: Int
        let dependencyGraph: PluginDependencyGraphResult

        enum CodingKeys: String, CodingKey {
            case pluginCount = "plugin_count"
            case enabledCount = "enabled_count"
            case dependencyGraph = "dependency_graph"
        }
    }

    private struct WebPluginsResponse: Encodable {
        let plugins: [DiscoveredPlugin]
        let marketplace: [PluginRegistryEntry]
    }

    private struct WebFileEntry: Encodable {
        let name: String
        let path: String
        let isDirectory: Bool
    }

    private struct WebFileContentResponse: Encodable {
        let path: String
        let content: String
        let truncated: Bool
    }

    private struct WebGitDiffResponse: Encodable {
        let branch: String
        let status: String
        let diff: String
    }

    private struct WebMessageRecord: Encodable {
        let id: String
        let threadID: String
        let role: MessageRole
        let content: String
        let runID: String?
        let authorID: String?
        let authorName: String?
        let failed: Bool
        let createdAt: Date

        enum CodingKeys: String, CodingKey {
            case id, role, content
            case threadID = "thread_id"
            case runID = "run_id"
            case authorID = "author_id"
            case authorName = "author_name"
            case failed
            case createdAt = "created_at"
        }
    }

    private struct WebChatTarget: Decodable, Sendable {
        let engineID: String?
        let apiBotID: String?
        let model: String?

        enum CodingKeys: String, CodingKey {
            case engineID = "engine_id"
            case apiBotID = "api_bot_id"
            case model
        }
    }

    private struct WebChatRequest: Decodable, Sendable {
        let requestID: UUID?
        let threadID: String
        let prompt: String
        let engineID: String?
        let apiBotID: String?
        let model: String?
        let targets: [WebChatTarget]?
        let includeGitContext: Bool?
        let contextPolicy: ContextPolicy?
        let botID: String?

        enum CodingKeys: String, CodingKey {
            case requestID = "request_id"
            case threadID = "thread_id"
            case prompt
            case engineID = "engine_id"
            case apiBotID = "api_bot_id"
            case model
            case targets
            case includeGitContext = "include_git_context"
            case contextPolicy = "context_policy"
            case botID = "bot_id"
        }
    }

    private func serveStaticWebAssetIfMatched(fd: Int32, path: String) -> Bool {
        guard let webDir else { return false }
        let fm = FileManager.default

        switch path {
        case "/", "/index.html":
            let fileURL = webDir.appendingPathComponent("index.html")
            guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
                sendRawResponse(fd: fd, status: 404, statusText: "Not Found", body: Data("{\"error\":\"web_index_missing\"}".utf8))
                return true
            }
            let metaTag = "<meta name=\"rita-token\" content=\"\(authToken)\">"
            let html: String
            if raw.contains("<!-- RITA_TOKEN_META -->") {
                html = raw.replacingOccurrences(of: "<!-- RITA_TOKEN_META -->", with: metaTag)
            } else {
                html = raw.replacingOccurrences(of: "</head>", with: "  \(metaTag)\n</head>")
            }
            sendBinaryResponse(fd: fd, status: 200, statusText: "OK", contentType: "text/html; charset=utf-8", body: Data(html.utf8))
            return true

        case "/styles.css":
            let fileURL = webDir.appendingPathComponent("styles.css")
            guard let data = try? Data(contentsOf: fileURL) else { return false }
            sendBinaryResponse(fd: fd, status: 200, statusText: "OK", contentType: "text/css; charset=utf-8", body: data)
            return true

        case "/app.js":
            let fileURL = webDir.appendingPathComponent("app.js")
            guard let data = try? Data(contentsOf: fileURL) else { return false }
            sendBinaryResponse(fd: fd, status: 200, statusText: "OK", contentType: "application/javascript; charset=utf-8", body: data)
            return true

        case "/brand/rita-icon.png", "/favicon.png":
            let candidates: [URL] = [
                brandDir?.appendingPathComponent("rita-icon-clean.png"),
                brandDir?.appendingPathComponent("rita-icon.png")
            ].compactMap { $0 }
            for url in candidates where fm.fileExists(atPath: url.path) {
                if let data = try? Data(contentsOf: url) {
                    sendBinaryResponse(fd: fd, status: 200, statusText: "OK", contentType: "image/png", body: data)
                    return true
                }
            }
            return false

        default:
            return false
        }
    }

    private func buildCompactGitGroundTruth(workdir: String) -> String? {
        RitaRuntimeCore.buildCompactGitGroundTruth(workdir: workdir)
    }

    private func handleChatSSE(fd: Int32, request: ParsedHTTPRequest) async {
        guard let req = try? RitaJSON.makeDecoder().decode(WebChatRequest.self, from: request.body) else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", payload: ["error": "invalid_chat_request"])
            return
        }
        let prompt = req.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            sendJSON(fd: fd, status: 400, statusText: "Bad Request", payload: ["error": "empty_prompt"])
            return
        }

        let header = """
        HTTP/1.1 200 OK\r
        Content-Type: text/event-stream\r
        Cache-Control: no-cache\r
        Connection: close\r
        \r
        """
        guard writeAll(fd: fd, data: Data(header.utf8)) else { return }

        let sseLock = NSLock()
        @Sendable func emitSSE(_ obj: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                  let str = String(data: data, encoding: .utf8) else { return }
            sseLock.lock()
            _ = self.writeAll(fd: fd, data: Data("data: \(str)\n\n".utf8))
            sseLock.unlock()
        }

        do {
            guard let thread = try await core.store.listThreads(threadID: req.threadID).first else {
                emitSSE(["type": "error", "message": "未找到会话"])
                return
            }
            let projects = try await core.listProjects()
            let projectRoot = projects.first(where: { $0.id == thread.projectID })?.rootPath
            let workdir = RitaRuntimeCore.effectiveWorkingDirectory(
                projectRoot: projectRoot,
                threadWorktreePath: thread.worktreePath
            ) ?? FileManager.default.currentDirectoryPath
            let sessionPolicy: SessionPolicy = (thread.worktreePath == "__direct_bot__") ? .directBot : .project

            let rawTargets: [WebChatTarget]
            if let list = req.targets, !list.isEmpty {
                rawTargets = list
            } else {
                rawTargets = [WebChatTarget(engineID: req.engineID, apiBotID: req.apiBotID ?? (req.engineID == nil ? thread.apiBotID : nil), model: req.model)]
            }

            for target in rawTargets {
                if let id = target.engineID, EngineID(rawValue: id) == nil {
                    emitSSE(["type": "error", "message": "未知 Agent"])
                    return
                }
            }
            let runs = rawTargets.map { target -> RunRecord in
                if let id = target.apiBotID, !id.isEmpty {
                    return RunRecord(threadID: thread.id, targetKind: "api_bot", targetID: id, status: .running)
                }
                let id = target.engineID ?? thread.engineID?.rawValue ?? EngineID.claude.rawValue
                return RunRecord(threadID: thread.id, targetKind: "engine", targetID: id, status: .running)
            }
            let keys = Set(runs.map { ($0.targetKind == "api_bot" ? "api:" : "engine:") + $0.targetID })
            guard keys.count == runs.count else {
                emitSSE(["type": "error", "message": "请勿重复指定同一成员"])
                return
            }
            let scopedHistory = req.contextPolicy == .off ? [:]
                : try await core.store.chatHistories(threadID: thread.id, participants: Array(keys))
            let userMsg = MessageRecord(id: (req.requestID ?? UUID()).uuidString, threadID: thread.id, role: .user, content: prompt)
            try await core.store.startTurn(message: userMsg, runs: runs)
            emitSSE(["type": "user_saved", "message_id": userMsg.id])

            let gitGroundTruth: String? = req.includeGitContext == true
                ? buildCompactGitGroundTruth(workdir: workdir)
                : nil

            let workspaceFP = req.contextPolicy != .off && runs.contains(where: { $0.targetKind == "engine" })
                ? RitaRuntimeCore.resolveWorkspaceFingerprint(repoRoot: projectRoot, worktreePath: thread.worktreePath)
                : WorkspaceFingerprint(repoRoot: "", branch: "", worktreePath: "")
            let apiBots = runs.contains(where: { $0.targetKind == "api_bot" }) ? (try? await core.listAPIBots()) ?? [] : []
            // Run 1 or N @mentioned agents in parallel while sharing one timeline + incremental watermark
            await withTaskGroup(of: Void.self) { group in
                for (target, run) in zip(rawTargets, runs) {
                    group.addTask {
                        let runID = run.id
                        let isAPIBot = run.targetKind == "api_bot"
                        let resolvedEngine = EngineID(rawValue: run.targetID) ?? .claude
                        let targetID = run.targetID
                        let authorName: String = isAPIBot
                            ? (apiBots.first(where: { $0.id == targetID })?.name ?? "API Agent")
                            : resolvedEngine.displayName

                        emitSSE([
                            "type": "agent_start",
                            "run_id": runID,
                            "target_id": targetID,
                            "author_name": authorName
                        ])

                        let assistantID = UUID().uuidString
                        var accumulated = ""
                        do {
                            let key = (isAPIBot ? "api:" : "engine:") + targetID
                            let priorMessages = scopedHistory[key] ?? []
                            let model: String?
                            if let explicit = target.model?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                                model = explicit
                            } else {
                                model = try await self.core.store.preferredModel(thread: thread, participant: key)
                            }
                            if isAPIBot {
                                guard let bot = apiBots.first(where: { $0.id == targetID }) else {
                                    throw PipelineError.validation("API Agent 不可用")
                                }
                                var turns = priorMessages.filter { !$0.content.isEmpty }.map { ChatTurn(role: $0.role.rawValue, content: $0.content) }
                                let effectiveUserPrompt = gitGroundTruth.map { "\($0)\n\n\(prompt)" } ?? prompt
                                turns.append(ChatTurn(role: "user", content: effectiveUserPrompt))
                                let stream = try await self.core.streamAPIBot(bot: bot, turns: turns, modelOverride: model)
                                for try await chunk in stream {
                                    accumulated.append(chunk)
                                    emitSSE(["type": "delta", "run_id": runID, "target_id": targetID, "author_name": authorName, "text": chunk])
                                }
                            } else {
                                let participantKey = "engine:\(resolvedEngine.rawValue)"
                                let serializerKey = "\(thread.id):\(participantKey)"
                                let contextPolicy = req.contextPolicy ?? .onDemand

                                // P0 #3: Serialize concurrent turns targeting the same (thread, participant)
                                try await self.core.turnSerializer.withLock(key: serializerKey) {
                                    var turnAccumulated = ""
                                    // P0 #1 & #2: If a first-class Bot is active, enforce RULES.md SHA-256 + receipt + permissionMode
                                    var effectivePermissionMode: BotPermissionMode = .ask
                                    var botPreamble: String? = nil
                                    if let activeBotID = req.botID, !activeBotID.isEmpty,
                                       let bot = try await self.core.listBots().first(where: { $0.id == activeBotID }) {
                                        let receipt = try await self.core.botHomeManager.assemblePromptWithReceipt(
                                            for: bot,
                                            contextPolicy: contextPolicy
                                        )
                                        effectivePermissionMode = bot.permissionMode
                                        botPreamble = receipt.promptPreamble
                                        emitSSE([
                                            "type": "bot_receipt",
                                            "run_id": runID,
                                            "bot_id": receipt.botID,
                                            "rules_verified": receipt.rulesVerified,
                                            "injected_memory_line_count": receipt.injectedMemoryLineCount
                                        ])
                                    }

                                    let (activeSession, decision) = contextPolicy == .off
                                        ? (nil, SessionDecision(action: .startFresh, resumeSessionID: nil, nextEpoch: 1, retireReason: nil, needsDeterministicHandoff: false))
                                        : try await self.core.decideSession(
                                        threadID: thread.id,
                                        participantKey: participantKey,
                                        policy: sessionPolicy,
                                        workspace: workspaceFP
                                    )

                                    let binding = try await self.core.getSessionBinding(threadID: thread.id, participantKey: participantKey)
                                    let matching = binding?.matching(model: model, directory: workdir)
                                    let resume = contextPolicy != .off && matching?.externalSessionID == decision.resumeSessionID
                                        ? decision.resumeSessionID : nil
                                    let preamble = botPreamble.flatMap { $0.isEmpty ? nil : $0 + "\n\n" } ?? ""
                                    let git = gitGroundTruth.map { $0 + "\n\n" } ?? ""
                                    let fresh = preamble + git + RitaRuntimeCore.chatPrompt(prompt, history: priorMessages, binding: nil)
                                    let basePrompt: String
                                    if contextPolicy != .off, decision.needsDeterministicHandoff, let reason = decision.retireReason {
                                        let handoff = SessionHandoff.buildDeterministic(
                                            reason: reason,
                                            previousEpoch: activeSession?.epoch ?? max(1, decision.nextEpoch - 1),
                                            recentMessages: priorMessages.map { ($0.role, $0.author, $0.content) },
                                            gitGroundTruth: gitGroundTruth
                                        )
                                        basePrompt = preamble + handoff.promptBlock + "\n\n当前请求：\n" + prompt
                                    } else {
                                        basePrompt = resume == nil ? fresh : preamble + git + RitaRuntimeCore.chatPrompt(
                                            prompt, history: priorMessages, binding: matching)
                                    }
                                    var capturedSessionID: String?
                                    let stream = await self.core.streamEngineEvents(
                                        engine: resolvedEngine, prompt: basePrompt, workingDirectory: workdir,
                                        resumeSessionID: resume, model: model, permissionMode: effectivePermissionMode,
                                        freshPrompt: resume == nil ? nil : fresh,
                                        onStale: {
                                            if let matching {
                                                try await self.core.store.removeSessionBinding(threadID: thread.id, participantKey: participantKey, expected: matching)
                                            }
                                            try await self.core.retireActiveSession(threadID: thread.id, participantKey: participantKey, reason: .resumeFailed)
                                        },
                                        waiting: { waiting in
                                            emitSSE(["type": "workspace_wait", "run_id": runID, "waiting": waiting])
                                        }
                                    )
                                    do {
                                        for try await event in stream {
                                            switch event {
                                            case .text(let chunk):
                                                turnAccumulated.append(chunk)
                                                emitSSE(["type": "delta", "run_id": runID, "target_id": targetID, "author_name": authorName, "text": chunk])
                                            case .error(let msg):
                                                throw CLIRunnerError.processFailed(exitCode: 1, stderr: msg)
                                            case .phase, .plan, .activity, .workBuddyCredits: break
                                            case .sessionID(let sid):
                                                capturedSessionID = sid
                                            }
                                        }
                                        try Task.checkCancellation()
                                        try RitaRuntimeCore.requireChatReply(turnAccumulated)
                                        _ = try await self.core.insertMessage(MessageRecord(
                                            id: assistantID, threadID: thread.id, role: .assistant,
                                            content: turnAccumulated, runID: runID
                                        ))
                                    } catch {
                                        await self.core.failChat(threadID: thread.id, runID: runID, messageID: assistantID,
                                                                 partial: turnAccumulated, error: error)
                                        emitSSE(["type": "error", "run_id": runID, "target_id": targetID, "author_name": authorName, "message": error.localizedDescription])
                                        return
                                    }
                                    if contextPolicy != .off, let sid = capturedSessionID, !sid.isEmpty {
                                        let replaced = decision.resumeSessionID != nil && (resume == nil || sid != resume)
                                        let effectiveEpoch = replaced ? decision.nextEpoch + 1 : decision.nextEpoch
                                        try? await self.core.recordSessionTurn(
                                            threadID: thread.id,
                                            participantKey: participantKey,
                                            epoch: effectiveEpoch,
                                            sessionID: sid,
                                            workspaceFingerprint: workspaceFP.rawValue,
                                            lastSyncedMessageID: assistantID,
                                            retirePreviousReason: replaced ? .resumeFailed : decision.retireReason
                                        )
                                        try? await self.core.saveSessionBinding(
                                            threadID: thread.id,
                                            binding: ThreadSessionBinding(
                                                participantKey: participantKey,
                                                externalSessionID: sid,
                                                model: model,
                                                lastSyncedMessageID: assistantID,
                                                worktreePath: workdir
                                            )
                                        )
                                    }
                                    try? await self.core.finishRun(id: runID, status: .completed, exitCode: 0, errorMessage: nil)
                                    emitSSE(["type": "done", "run_id": runID, "target_id": targetID, "author_name": authorName, "message_id": assistantID])
                                }
                                return
                            }

                            try RitaRuntimeCore.requireChatReply(accumulated)
                            _ = try await self.core.insertMessage(MessageRecord(
                                id: assistantID, threadID: thread.id, role: .assistant, content: accumulated, runID: runID
                            ))
                            try? await self.core.finishRun(id: runID, status: .completed, exitCode: 0, errorMessage: nil)
                            emitSSE(["type": "done", "run_id": runID, "target_id": targetID, "author_name": authorName, "message_id": assistantID])
                        } catch {
                            await self.core.failChat(threadID: thread.id, runID: runID, messageID: assistantID, partial: accumulated, error: error)
                            emitSSE(["type": "error", "run_id": runID, "target_id": targetID, "author_name": authorName, "message": error.localizedDescription])
                        }
                    }
                }
            }
            await core.eventBus.publish(topic: .runCompleted, threadID: thread.id, payload: .object(["source": .string("web")]))
        } catch {
            emitSSE(["type": "error", "message": error.localizedDescription])
        }
    }

    private func resolveJailedProjectPath(projectID: String, relative: String) async throws -> (root: URL, target: URL) {
        let projects = try await core.listProjects()
        guard let project = projects.first(where: { $0.id == projectID }) else {
            throw NSError(domain: "RitaWeb", code: 404, userInfo: [NSLocalizedDescriptionKey: "项目不存在"])
        }
        let rootURL = URL(fileURLWithPath: project.rootPath).standardizedFileURL.resolvingSymlinksInPath()
        let cleanRel = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetURL = cleanRel.isEmpty
            ? rootURL
            : rootURL.appendingPathComponent(cleanRel).standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard targetURL.path == rootURL.path || targetURL.path.hasPrefix(rootPrefix) else {
            throw NSError(domain: "RitaWeb", code: 403, userInfo: [NSLocalizedDescriptionKey: "路径越界被拒绝"])
        }
        return (rootURL, targetURL)
    }

    private func listProjectFiles(projectID: String, subpath: String) async throws -> [WebFileEntry] {
        let (rootURL, targetURL) = try await resolveJailedProjectPath(projectID: projectID, relative: subpath)
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(at: targetURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        let ignored: Set<String> = [".git", ".build", "node_modules", ".swiftpm", "DerivedData"]
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"

        var entries: [WebFileEntry] = []
        for url in items {
            let name = url.lastPathComponent
            if ignored.contains(name) { continue }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let rel = url.standardizedFileURL.path.replacingOccurrences(of: rootPrefix, with: "")
            entries.append(WebFileEntry(name: name, path: rel, isDirectory: isDir))
        }
        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private func readProjectFile(projectID: String, relPath: String) async throws -> WebFileContentResponse {
        let (_, targetURL) = try await resolveJailedProjectPath(projectID: projectID, relative: relPath)
        let fd = open(targetURL.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnsupportedScheme) }
        let maxBytes = 131_072
        let data = try file.read(upToCount: maxBytes + 1) ?? Data()
        let truncated = data.count > maxBytes
        var end = min(data.count, maxBytes)
        // The first excluded byte tells us whether the cap splits a UTF-8 scalar.
        if truncated {
            while end > maxBytes - 3 && data[end] & 0xc0 == 0x80 { end -= 1 }
        }
        let content = String(data: data.prefix(end), encoding: .utf8) ?? "(二进制文件，暂不支持文本预览)"
        return WebFileContentResponse(path: relPath, content: content, truncated: truncated)
    }

    private func readProjectGitDiff(projectID: String) async throws -> WebGitDiffResponse {
        let (rootURL, _) = try await resolveJailedProjectPath(projectID: projectID, relative: "")
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = ContinuousClock.now + .seconds(5)
                func runGit(_ args: [String]) -> String {
                    WorktreeManager.turnGit(args, in: rootURL.path, deadline: deadline, previewLimit: 131_072) ?? ""
                }
                let branch = runGit(["rev-parse", "--abbrev-ref", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
                let status = runGit(["status", "--short"])
                let diff = runGit(["diff", "--no-color", "--no-ext-diff"])
                guard ContinuousClock.now < deadline else {
                    continuation.resume(throwing: URLError(.timedOut))
                    return
                }
                continuation.resume(returning: WebGitDiffResponse(branch: branch.isEmpty ? "HEAD" : branch, status: status, diff: diff))
            }
        }
    }

    private func sendBinaryResponse(fd: Int32, status: Int, statusText: String, contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        _ = writeAll(fd: fd, data: Data(header.utf8))
        _ = writeAll(fd: fd, data: body)
    }

    private func sendRawResponse(fd: Int32, status: Int, statusText: String, body: Data) {
        let header = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store, no-cache\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        _ = writeAll(fd: fd, data: Data(header.utf8))
        _ = writeAll(fd: fd, data: body)
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        return data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var totalSent = 0
            while totalSent < data.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                if sent <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                totalSent += sent
            }
            return true
        }
    }
}
