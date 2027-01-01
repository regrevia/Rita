import Foundation
import CryptoKit
import Security
import Observation

struct MobileLine: Codable, Identifiable, Equatable {
    let id: String
    let author: String
    let text: String
    let mine: Bool
}

struct PhonePanel: Codable, Equatable, Identifiable {
    let id: String
    let title: String
}

struct PhoneProject: Codable, Equatable, Identifiable {
    let id: String
    let title: String
    let chats: [PhonePanel]
}

struct MobilePacket: Codable, Equatable {
    var action: String
    var revision: Int? = nil
    var ticket = UUID().uuidString
    var threadID: String?
    var projects: [PhoneProject]?
    var title = ""
    var agents: [String] = []
    var lines: [MobileLine] = []
    var panels: [PhonePanel]? = nil
    var detail: String? = nil
    var busy = false
    var canStop = false
    var prompt = ""
    var engine = ""
    var error = false
}

// Only ciphertext and a random routing identifier leave the two devices.
struct Pairing {
    let data: Data
    init() { data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
    init?(code: String) {
        guard code.hasPrefix("rita-pair:2:"), let decoded = Data(base64Encoded: String(code.dropFirst(12))),
              decoded.count == 32 else { return nil }
        data = decoded
    }
    var code: String { "rita-pair:2:" + data.base64EncodedString() }
    var room: String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    func seal(_ packet: MobilePacket, from side: String) throws -> Data {
        try ChaChaPoly.seal(JSONEncoder().encode(packet), using: SymmetricKey(data: data),
                            authenticating: Data(side.utf8)).combined
    }
    func open(_ bytes: Data, from side: String) throws -> MobilePacket {
        let payload = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: bytes), using: SymmetricKey(data: data),
                                          authenticating: Data(side.utf8))
        return try JSONDecoder().decode(MobilePacket.self, from: payload)
    }
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: "device-link-v1",
         kSecAttrService as String: "app.rita.desktop"]
    }
    static func load() -> Pairing? {
        var q = query
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let bytes = result as? Data, let code = String(data: bytes, encoding: .utf8) else { return nil }
        return Pairing(code: code.replacingOccurrences(of: "rita-pair:1:", with: "rita-pair:2:"))
    }
    static func save(_ key: Pairing?) -> Bool {
        guard let key else {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let attrs: [String: Any] = [kSecValueData as String: Data(key.code.utf8),
                                   kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        // Never replace an existing bond, even if a locked Keychain hid it during startup.
        return SecItemAdd(query.merging(attrs) { _, value in value } as CFDictionary, nil) == errSecSuccess
    }
}

@Observable @MainActor
final class DeviceLink {
    #if os(iOS)
    let side = "phone"
    #else
    let side = "mac"
    #endif
    private(set) var paired = false
    private(set) var pairing = false
    var onUnpair: (() -> Void)?
    private var expiration: Task<Void, Never>?
    private(set) var connected = false
    private(set) var available = false
    private(set) var state: MobilePacket?
    var problem = false
    var handler: ((MobilePacket) async -> Void)?
    private var key: Pairing?
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var ticket = ""
    private var challenge = ""
    private var revision = 0
    private var pendingKey: Pairing?
    private var sentTicket: String?
    private var responding = false

    func restoreFromDisk() async {
        guard key == nil else { restore(); return }
        let saved = await Task.detached(priority: .utility) { Pairing.load() }.value
        guard key == nil, let saved else { return }
        key = saved
        restore()
    }

    func restore() {
        if key == nil { key = Pairing.load() }
        paired = key != nil && !pairing
        if key != nil && reader == nil { connect() }
    }

    // The QR only opens a temporary room. The phone creates the permanent
    // key locally and both endpoints move to a different room before syncing.
    func begin(_ value: Pairing) {
        guard key == nil, !paired, !pairing else { return }
        key = value
        pairing = true
        problem = false
        connect()
        expiration = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            self?.cancelPairing()
        }
    }

    func cancelPairing() {
        guard pairing else { return }
        expiration?.cancel()
        suspend()
        key = nil
        pairing = false
    }

    private func commit(_ permanent: Pairing) {
        guard pairing else { return }
        guard Pairing.save(permanent) else { cancelPairing(); problem = true; return }
        cancelPairing()
        key = permanent
        paired = true
        connect()
    }

    func unpair() async {
        let current = socket
        let old = key?.room
        if connected {
            try? await send(MobilePacket(action: "unlink", ticket: challenge))
        }
        guard key?.room == old else { return }
        current?.cancel()
        forget()
    }

    private func forget() {
        guard Pairing.save(nil) else { problem = true; return }
        suspend()
        paired = false
        key = nil
        problem = false
        onUnpair?()
    }

    func suspend() {
        reader?.cancel()
        reader = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        reset()
    }

    private func reset() {
        connected = false
        available = false
        state = nil
        ticket = ""
        challenge = ""
        revision = 0
        pendingKey = nil
        sentTicket = nil
        responding = false
    }

    private func connect() {
        guard let key else { return }
        reader = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled {
                guard let self else { return }
                var request = URLRequest(url: URL(string: "wss://rita.regrevia.com/link")!)
                request.setValue(key.room, forHTTPHeaderField: "X-Rita-Room")
                request.setValue(side, forHTTPHeaderField: "X-Rita-Side")
                let ws = URLSession.shared.webSocketTask(with: request)
                ws.maximumMessageSize = 524288
                socket = ws
                ws.resume()
                do {
                    while !Task.isCancelled {
                        let frame = try await ws.receive()
                        guard socket === ws else { return }
                        switch frame {
                        case .string("offline"): reset()
                        case .string("ready") where side == "mac":
                            reset()
                            challenge = UUID().uuidString
                            try await send(MobilePacket(action: pairing ? "invite" : "hello", ticket: challenge))
                        case .data(let bytes):
                            let packet = try key.open(bytes, from: side == "mac" ? "phone" : "mac")
                            if pairing {
                                if side == "phone", packet.action == "invite" {
                                    let permanent = Pairing()
                                    pendingKey = permanent
                                    challenge = packet.ticket
                                    try await send(MobilePacket(action: "accept", ticket: packet.ticket, prompt: permanent.code))
                                } else if side == "phone", packet.action == "confirmed",
                                          packet.ticket == challenge, let permanent = pendingKey {
                                    commit(permanent)
                                    return
                                }
                                if side == "mac", packet.action == "accept", !challenge.isEmpty,
                                   packet.ticket == challenge, let permanent = Pairing(code: packet.prompt),
                                   permanent.room != key.room {
                                    try await send(MobilePacket(action: "confirmed", ticket: challenge))
                                    guard socket === ws else { return }
                                    commit(permanent)
                                    return
                                }
                                continue
                            }
                            if connected, packet.action == "unlink", packet.ticket == challenge {
                                forget()
                                return
                            }
                            if side == "phone" {
                                if packet.action == "hello" {
                                    challenge = UUID().uuidString
                                    try await send(MobilePacket(action: "sync", ticket: packet.ticket, prompt: challenge))
                                } else if packet.action == "state", !challenge.isEmpty, packet.prompt == challenge, let next = packet.revision, next > revision {
                                    revision = next
                                    connected = true
                                    state = packet
                                    if packet.ticket != sentTicket {
                                        sentTicket = nil
                                        available = true
                                    }
                                    problem = packet.error
                                }
                            } else if packet.action == "sync", packet.ticket == challenge, !connected, !challenge.isEmpty {
                                challenge = packet.prompt
                                connected = true
                                await handler?(packet)
                            } else if connected, !ticket.isEmpty, packet.ticket == ticket,
                                      ["send", "stop", "refresh", "panel", "select", "create", "browse"].contains(packet.action) {
                                ticket = ""
                                responding = true
                                await handler?(packet)
                                guard socket === ws else { return }
                                responding = false
                            }
                            delay = 1
                        default: break
                        }
                    }
                } catch {
                    guard socket === ws else { return }
                    ws.cancel(with: .goingAway, reason: nil)
                    reset()
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(15, delay * 2)
                }
            }
        }
    }

    private func send(_ packet: MobilePacket) async throws {
        guard let socket, let key else { throw URLError(.notConnectedToInternet) }
        try await socket.send(.data(key.seal(packet, from: side)))
    }

    var processingRequest: Bool { responding }

    func publish(_ snapshot: MobilePacket) async {
        guard connected, side == "mac" else { return }
        var packet = snapshot
        revision += 1
        packet.revision = revision
        packet.prompt = challenge
        if ticket.isEmpty { ticket = UUID().uuidString }
        packet.ticket = ticket
        let current = socket
        do { try await send(packet) } catch { current?.cancel() }
    }

    func request(_ action: String, engine: String = "", text: String = "") async {
        guard connected, available, let state else { return }
        available = false
        sentTicket = state.ticket
        let current = socket
        do { try await send(MobilePacket(action: action, ticket: state.ticket, threadID: state.threadID, prompt: text, engine: engine)) }
        catch { current?.cancel(); problem = true }
    }
}
