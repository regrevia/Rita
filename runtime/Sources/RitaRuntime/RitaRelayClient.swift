import Darwin
import Foundation
import RitaProtocol

public enum RelayClientError: LocalizedError {
    case noPlan, usage, unavailable, conflict
    public var errorDescription: String? {
        switch self {
        case .noPlan: "未识别到明确分工"
        case .usage: "rita relay threads | plan <text> | start <thread> <text> | status <thread> | next <thread> <agent|cancel>"
        case .unavailable: "无法连接本机 Rita 接力服务"
        case .conflict: "接力已变化、未运行或该成员不可接手，请重新查看状态"
        }
    }
}

/// Connects to the runtime that owns the active turn. Never opens a second writer.
public struct RitaRelayClient: Sendable {
    private let config: RuntimeConfig

    public init(config: RuntimeConfig = .fromEnvironment()) { self.config = config }

    public func threads() async throws -> [ThreadRecord] {
        let response = await Task.detached {
            Self.sendUDSRequest(config: config, method: "GET", path: "/v1/threads", body: nil)
        }.value
        guard let response, response.status == 200 else { throw RelayClientError.unavailable }
        return try RitaJSON.makeDecoder().decode([ThreadRecord].self, from: Data(response.body.utf8))
    }

    public func start(threadID: String, prompt: String) async throws -> RelaySelection {
        try await request("start", body: ["threadID": threadID, "prompt": prompt])
    }

    public func status(threadID: String) async throws -> RelaySelection {
        try await request("status", body: ["threadID": threadID])
    }

    /// Pass nil to clear the choice. A stale snapshot cannot redirect a later turn.
    public func choose(_ engine: EngineID?, for snapshot: RelaySelection) async throws -> RelaySelection {
        try await request("next", body: RelayChoice(snapshot: snapshot, engine: engine))
    }

    private func request(_ action: String, body: some Encodable) async throws -> RelaySelection {
        let data = try RitaJSON.makeEncoder().encode(body)
        try Task.checkCancellation()
        let response = await Task.detached {
            Self.sendUDSRequest(config: config, method: "POST", path: "/v1/relay/" + action, body: data)
        }.value
        if response?.status == 409 { throw RelayClientError.conflict }
        guard let response, response.status == 200 else { throw RelayClientError.unavailable }
        return try RitaJSON.makeDecoder().decode(RelaySelection.self, from: Data(response.body.utf8))
    }

    /// Sends an authenticated HTTP/1.1 request over Rita.app's live UDS 0600 socket when available,
    /// ensuring CLI state patches go through Rita.app's in-process runtime and trigger instant UI refresh.
    package static func sendUDSRequest(
        config: RuntimeConfig,
        method: String,
        path: String,
        body: Data?
    ) -> (status: Int, body: String)? {
        let runtimeFileURL = config.dataDir.appendingPathComponent("runtime.json")
        guard let runtimeData = try? Data(contentsOf: runtimeFileURL),
              let handshake = try? RitaJSON.makeDecoder().decode(RuntimeHandshake.self, from: runtimeData),
              handshake.dbPath == config.dbPath, let socketPath = handshake.socket else {
            return nil
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var noSignal: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        if path == "/v1/browser" || path.hasPrefix("/v1/events/notify?") || path.hasPrefix("/v1/relay/") || path == "/v1/threads" {
            var timeout = timeval(tv_sec: path == "/v1/browser" ? 5 : (path == "/v1/relay/start" ? 30 : 1), tv_usec: 0)
            for option in [SO_SNDTIMEO, SO_RCVTIMEO] {
                _ = setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            }
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: pathBytes.count + 1) { dst in
                for i in 0..<pathBytes.count { dst[i] = pathBytes[i] }
                dst[pathBytes.count] = 0
            }
        }
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else { return nil }

        let bodyData = body ?? Data()
        var header = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(handshake.token)\r\nConnection: close\r\n"
        if !bodyData.isEmpty {
            header += "Content-Type: application/json\r\nContent-Length: \(bodyData.count)\r\n"
        }
        header += "\r\n"

        var payload = Data(header.utf8)
        payload.append(bodyData)
        payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var total = 0
            while total < payload.count {
                let n = Darwin.write(fd, base.advanced(by: total), payload.count - total)
                if n <= 0 { break }
                total += n
            }
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            responseData.append(contentsOf: buf[0..<n])
        }
        guard let rawResp = String(data: responseData, encoding: .utf8),
              let splitRange = rawResp.range(of: "\r\n\r\n") else {
            return nil
        }
        let headerPart = String(rawResp[..<splitRange.lowerBound])
        let bodyPart = String(rawResp[splitRange.upperBound...])
        let firstLine = headerPart.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let status = parts.count >= 2 ? (Int(parts[1]) ?? 500) : 500
        return (status, bodyPart)
    }
}
