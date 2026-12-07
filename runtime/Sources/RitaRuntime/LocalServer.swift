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

    private var udsFD: Int32 = -1
    private var tcpFD: Int32 = -1
    private let acceptQueue = DispatchQueue(label: "app.rita.runtime.accept", attributes: .concurrent)
    private let lock = NSLock()
    private var isStopped = false

    public private(set) var boundSocketPath: String?
    public private(set) var boundTCPAddress: String?
    public private(set) var runtimeFilePath: String?

    public init(core: RitaRuntimeCore, config: RuntimeConfig) {
        self.core = core
        self.authToken = config.authToken
        self.dataDir = config.dataDir
        self.socketPath = config.socketPath
        self.tcpAddress = config.tcpAddress
    }

    public func start() throws -> RuntimeHandshake {
        if let socketPath {
            let fd = try bindUnixSocket(path: socketPath)
            self.udsFD = fd
            self.boundSocketPath = socketPath
            startAcceptLoop(listenFD: fd)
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

    private func startAcceptLoop(listenFD: Int32) {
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
                Task.detached { [weak self] in
                    await self?.handleClient(fd: clientFD)
                }
            }
        }
    }

    private func checkStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped
    }

    private func handleClient(fd: Int32) async {
        guard let request = readHTTPRequest(fd: fd) else {
            Darwin.close(fd)
            return
        }

        // Verify bearer token
        let expectedAuth = "Bearer \(authToken)"
        guard request.headers["authorization"] == expectedAuth else {
            sendJSON(fd: fd, status: 401, statusText: "Unauthorized", payload: ["error": "unauthorized"])
            Darwin.close(fd)
            return
        }

        if request.method == "GET" && request.path == "/v1/events" {
            await handleSSE(fd: fd, request: request)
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

            case ("GET", "/v1/api-bots"):
                let bots = try await core.listAPIBots()
                sendEncodable(fd: fd, status: 200, statusText: "OK", value: bots)

            case ("POST", "/v1/api-bots"):
                let req = try RitaJSON.makeDecoder().decode(CreateAPIBotRequest.self, from: request.body)
                let bot = try await core.createAPIBot(req)
                sendEncodable(fd: fd, status: 201, statusText: "Created", value: bot)

            case ("POST", "/v1/events/notify"):
                let threadID = request.queryItems["thread_id"]
                await core.eventBus.publish(
                    topic: .runCompleted,
                    threadID: threadID,
                    payload: .object(["source": .string("cli")])
                )
                sendJSON(fd: fd, status: 200, statusText: "OK", payload: ["ok": "true"])

            default:
                sendJSON(fd: fd, status: 404, statusText: "Not Found", payload: ["error": "not_found"])
            }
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

    private func readHTTPRequest(fd: Int32) -> ParsedHTTPRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let headerDelimiter = Data([13, 10, 13, 10]) // \r\n\r\n

        var headerEndRange: Range<Data.Index>?
        while headerEndRange == nil {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count <= 0 { return nil }
            buffer.append(chunk, count: count)
            if buffer.count > 1_048_576 { return nil }
            headerEndRange = buffer.range(of: headerDelimiter)
        }

        guard let delimiterRange = headerEndRange else { return nil }
        let headerData = buffer[..<delimiterRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else { return nil }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }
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
        var body = Data(buffer[delimiterRange.upperBound...])
        while body.count < contentLength {
            let remaining = min(4096, contentLength - body.count)
            let count = Darwin.read(fd, &chunk, remaining)
            if count <= 0 { break }
            body.append(chunk, count: count)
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

        return ParsedHTTPRequest(
            method: method,
            path: path,
            queryItems: queryItems,
            headers: headers,
            body: body
        )
    }

    private func sendEncodable<T: Encodable>(fd: Int32, status: Int, statusText: String, value: T) {
        let data = (try? RitaJSON.makeEncoder().encode(value)) ?? Data("{}".utf8)
        sendRawResponse(fd: fd, status: status, statusText: statusText, body: data)
    }

    private func sendJSON(fd: Int32, status: Int, statusText: String, payload: [String: String]) {
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        sendRawResponse(fd: fd, status: status, statusText: statusText, body: data)
    }

    private func sendRawResponse(fd: Int32, status: Int, statusText: String, body: Data) {
        let header = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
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
