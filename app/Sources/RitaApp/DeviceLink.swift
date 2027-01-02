import Foundation
import CryptoKit
import Security
import LocalAuthentication
import Observation
#if os(iOS)
import UIKit
#endif

struct MobileLine: Codable, Identifiable, Equatable {
    let id: String
    let author: String
    let text: String
    let mine: Bool
    var agent: String? = nil
    var warning: String? = nil

    var bodyText: String {
        guard let warning else { return text }
        if text == warning { return "" }
        let suffix = "\n\n" + warning
        return text.hasSuffix(suffix) ? String(text.dropLast(suffix.count)) : text
    }

    static func preview(_ text: String) -> String {
        guard text.utf8.count > 6000 else { return text }
        let tail = text.utf8.suffix(6000).drop(while: { $0 & 0xC0 == 0x80 })
        return "…" + String(decoding: tail, as: UTF8.self)
    }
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

struct MobileUpload: Codable, Equatable, Identifiable, Sendable {
    static let limit = 10 * 1024 * 1024
    static let maxCount = 5
    var id = UUID()
    let name: String
    let data: Data
}

// A transfer is bound to one authenticated request ticket. Only complete sends are dispatched.
struct MobileTransfer {
    static func encode(_ packet: MobilePacket) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(packet)
    }

    static let chunkSize = 256 * 1024
    private var data = Data()
    private var ticket = ""

    mutating func append(_ frame: MobilePacket) throws -> MobilePacket? {
        guard let part = frame.chunk, !part.isEmpty, part.count <= Self.chunkSize,
              frame.offset == data.count, data.isEmpty || ticket == frame.ticket,
              data.count + part.count <= MobileUpload.limit * 3 / 2 else { throw URLError(.badServerResponse) }
        ticket = frame.ticket
        data.append(part)
        guard frame.final == true else { return nil }
        defer { self = Self() }
        let packet = try JSONDecoder().decode(MobilePacket.self, from: data)
        guard packet.action == "send", packet.ticket == ticket, packet.threadID == frame.threadID,
              packet.uploads?.isEmpty == false else { throw URLError(.badServerResponse) }
        return packet
    }
}

struct MobilePacket: Codable, Equatable {
    var action: String
    var deviceNumber: Int?
    var deviceName: String?
    var revision: Int? = nil
    var ticket = UUID().uuidString
    var threadID: String?
    var projects: [PhoneProject]?
    var projectName: String?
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
    var icons: [String: Data]?
    var tailUpdates: Bool?
    var multiUpdates: Bool?
    var changedIndices: [Int]?
    var baseRevision: Int?
    var acceptsUploads: Bool?
    var acknowledgedRequest: String?
    var acknowledgedUpload: String?
    var uploads: [MobileUpload]?
    var chunk: Data?
    var offset: Int?
    var final: Bool?

    func acceptsAction(from displayed: Self) -> Bool {
        ticket == displayed.ticket && threadID == displayed.threadID
    }

    // Keep the legacy tail encoding for single replies. Parallel replies can change earlier rows.
    func compacted(after base: MobilePacket?, multi: Bool = false) -> Self {
        guard let base, let revision = base.revision, threadID == base.threadID,
              ticket == base.ticket, !lines.isEmpty, lines.count == base.lines.count else { return self }
        var update = self
        update.baseRevision = revision
        if lines.last?.id == base.lines.last?.id, lines.dropLast().elementsEqual(base.lines.dropLast()) {
            update.lines = Array(lines.suffix(1))
            return update
        }
        guard multi, lines.indices.allSatisfy({ lines[$0].id == base.lines[$0].id }) else { return self }
        let changed = lines.indices.filter { lines[$0] != base.lines[$0] }
        guard changed.count < lines.count else { return self }
        update.changedIndices = changed
        update.lines = changed.map { lines[$0] }
        return update
    }

    func expanded(after base: MobilePacket?) throws -> Self {
        guard baseRevision != nil || changedIndices != nil else { return self }
        guard let baseRevision, let base, base.revision == baseRevision, base.threadID == threadID,
              base.ticket == ticket, !lines.isEmpty else { throw URLError(.cannotDecodeContentData) }
        let indices = changedIndices ?? [base.lines.count - 1]
        guard indices.count == lines.count else { throw URLError(.cannotDecodeContentData) }
        var result = self
        result.lines = base.lines
        var previous = -1
        for (index, line) in zip(indices, lines) {
            guard index > previous, base.lines.indices.contains(index), base.lines[index].id == line.id else {
                throw URLError(.cannotDecodeContentData)
            }
            result.lines[index] = line
            previous = index
        }
        result.changedIndices = nil
        result.baseRevision = nil
        return result
    }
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
        try ChaChaPoly.seal(MobileTransfer.encode(packet), using: SymmetricKey(data: data),
                            authenticating: Data(side.utf8)).combined
    }
    func open(_ bytes: Data, from side: String) throws -> MobilePacket {
        let payload = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: bytes), using: SymmetricKey(data: data),
                                          authenticating: Data(side.utf8))
        return try JSONDecoder().decode(MobilePacket.self, from: payload)
    }
    private static func query(_ slot: Int) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: slot == 0 ? "device-link-v1" : "device-link-v1-\(slot)",
         kSecAttrService as String: "app.rita.desktop"]
    }
    static func load(interactive: Bool, slot: Int = 0) -> (key: Pairing?, blocked: Bool) {
        var q = query(slot)
        q[kSecReturnData as String] = true
        #if os(macOS)
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            q[kSecUseAuthenticationContext as String] = context
        }
        #endif
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess,
              let bytes = result as? Data, let code = String(data: bytes, encoding: .utf8) else { return (nil, status != errSecItemNotFound) }
        return (Pairing(code: code.replacingOccurrences(of: "rita-pair:1:", with: "rita-pair:2:")), false)
    }
    static func save(_ key: Pairing?, slot: Int = 0) -> Bool {
        let query = query(slot)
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
    let slot: Int
    let side: String
    private(set) var alias = ""
    private(set) var reportedName = ""
    var deviceName: String { alias.isEmpty ? reportedName : alias }

    func updateName(_ value: String, asAlias: Bool) {
        let clean = String(value.components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        if asAlias { alias = clean } else { reportedName = clean }
        guard persist == nil else { return }
        let key = asAlias ? "rita.mobile.alias.\(slot)" : "rita.mobile.name.\(slot)"
        UserDefaults.standard.set(clean.isEmpty ? nil : clean, forKey: key)
    }

    private func clearNames() {
        updateName("", asAlias: true)
        updateName("", asAlias: false)
    }
    private let endpoint: URL
    private let persist: ((Pairing?) -> Bool)?
    private(set) var session = UUID()

    init(slot: Int = 0, endpoint: URL = URL(string: "wss://rita.regrevia.com/link")!,
         side: String? = nil, persist: ((Pairing?) -> Bool)? = nil) {
        self.slot = slot
        self.endpoint = endpoint
        self.persist = persist
        #if os(iOS)
        self.side = side ?? "phone"
        #else
        self.side = side ?? "mac"
        if persist == nil {
            alias = UserDefaults.standard.string(forKey: "rita.mobile.alias.\(slot)") ?? ""
            reportedName = UserDefaults.standard.string(forKey: "rita.mobile.name.\(slot)") ?? ""
        }
        #endif
    }
    private(set) var paired = false
    private(set) var pairing = false
    var onUnpair: (() -> Void)?
    private var expiration: Task<Void, Never>?
    private(set) var connected = false
    private(set) var available = false
    private(set) var state: MobilePacket?
    private(set) var agentIcons: [String: Data] = [:]
    var problem = false
    var handler: ((MobilePacket) async -> Void)?
    private var key: Pairing?
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var transfer = MobileTransfer()
    private var receivedUpload: String?
    private var outgoing = Data()
    private var sentBytes = 0
    private(set) var uploadProgress: Double?
    private var nextUpload = ContinuousClock.now
    private var ticket = ""
    private var challenge = ""
    private var revision = 0
    private var pendingKey: Pairing?
    private var responseDeadline: Task<Void, Never>?
    private var sentTicket: String? {
        didSet {
            responseDeadline?.cancel()
            guard let sentTicket else { responseDeadline = nil; return }
            // Reconnect for fresh state only. Never replay a possibly executed command.
            responseDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self, self.sentTicket == sentTicket else { return }
                self.socket?.cancel(with: .goingAway, reason: nil)
            }
        }
    }
    private var responding = false
    private var receivedTicket: String?

    private(set) var needsUnlock = false
    #if os(macOS)
    // No password or pairing data in defaults. Legacy installs opt in from the pairing window.
    static let restorePreference = "rita.phone.restoreOnLaunch"
    // A change of signer must not silently prompt on launch. No key material is stored here.
    static func signingRequirement() -> String? {
        var code: SecCode?
        var signed: SecStaticCode?
        var requirement: SecRequirement?
        var value: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &signed) == errSecSuccess, let signed,
              SecCodeCopyDesignatedRequirement(signed, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &value) == errSecSuccess else { return nil }
        return value as String?
    }

    static func mayRestore(_ saved: String?, identity: String?) -> Bool {
        guard let identity, !identity.isEmpty else { return false }
        return saved == identity
    }
    #endif

    func restoreFromDisk(interactive: Bool = false) async {
        guard key == nil else { restore(); return }
        #if os(macOS)
        let identity = Self.signingRequirement()
        guard interactive || Self.mayRestore(UserDefaults.standard.string(forKey: Self.restorePreference), identity: identity) else {
            needsUnlock = true
            return
        }
        #endif
        if persist != nil { return }
        let slot = self.slot
        let saved = await Task.detached(priority: .utility) { Pairing.load(interactive: interactive, slot: slot) }.value
        guard !Task.isCancelled, key == nil else { return }
        #if os(macOS)
        if saved.key != nil { UserDefaults.standard.set(identity, forKey: Self.restorePreference) }
        #endif
        needsUnlock = saved.blocked
        guard let restored = saved.key else { return }
        resumeBond(restored)
    }

    func resumeBond(_ restored: Pairing) {
        guard key == nil else { return }
        key = restored
        restore()
    }

    func restore() {
        guard key != nil else { return }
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
        guard persist?(permanent) ?? Pairing.save(permanent, slot: slot) else { cancelPairing(); problem = true; return }
        cancelPairing()
        #if os(macOS)
        if persist == nil { UserDefaults.standard.set(Self.signingRequirement(), forKey: Self.restorePreference) }
        #endif
        clearNames()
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
        guard persist?(nil) ?? Pairing.save(nil, slot: slot) else { problem = true; return }
        clearNames()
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
        session = UUID()
        connected = false
        available = false
        state = nil
        agentIcons = [:]
        ticket = ""
        challenge = ""
        revision = 0
        sending?.cancel()
        sending = nil
        lastSnapshot = nil
        publishedStream = nil
        supportsTail = false
        supportsMulti = false
        pendingKey = nil
        sentTicket = nil
        responding = false
        receivedTicket = nil
        transfer = MobileTransfer()
        receivedUpload = nil
        outgoing = Data()
        sentBytes = 0
        uploadProgress = nil
    }

    private func connect() {
        guard let key else { return }
        reader = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled {
                guard let self else { return }
                var request = URLRequest(url: endpoint)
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
                            let source = side == "mac" ? "phone" : "mac"
                            let packet = try await Task.detached(priority: .userInitiated) {
                                try key.open(bytes, from: source)
                            }.value
                            guard socket === ws else { return }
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
                                if packet.action == "ack", let sentTicket, packet.ticket == sentTicket,
                                   packet.offset == sentBytes, !outgoing.isEmpty {
                                    self.sentTicket = sentTicket
                                    try await sendPart(ticket: sentTicket, threadID: packet.threadID)
                                } else if packet.action == "hello" {
                                    challenge = UUID().uuidString
                                    var sync = MobilePacket(action: "sync", ticket: packet.ticket, prompt: challenge, tailUpdates: true, multiUpdates: true)
                                    #if os(iOS)
                                    sync.deviceName = UIDevice.current.name
                                    #endif
                                    try await send(sync)
                                } else if packet.action == "state", !challenge.isEmpty, packet.prompt == challenge, let next = packet.revision, next > revision {
                                    revision = next
                                    connected = true
                                    if let icons = packet.icons { agentIcons = icons }
                                    var update = try packet.expanded(after: state)
                                    if let sentTicket, packet.deviceNumber != nil, packet.ticket != sentTicket, packet.acknowledgedRequest != sentTicket {
                                        // Another device changed the chat or stream before our request was accepted.
                                        update.error = true
                                    } else if !outgoing.isEmpty, packet.ticket != sentTicket, packet.acknowledgedUpload != sentTicket {
                                        update.error = true
                                    }
                                    // A stream frame can supersede a catalog frame before SwiftUI redraws.
                                    if update.projects == nil { update.projects = state?.projects }
                                    state = update
                                    if packet.ticket != sentTicket {
                                        outgoing = Data()
                                        uploadProgress = nil
                                        sentTicket = nil
                                        available = true
                                    }
                                    problem = update.error
                                }
                            } else if packet.action == "sync", packet.ticket == challenge, !connected, !challenge.isEmpty {
                                if let name = packet.deviceName { updateName(name, asAlias: false) }
                                supportsTail = packet.tailUpdates == true
                                supportsMulti = packet.multiUpdates == true
                                challenge = packet.prompt
                                connected = true
                                await handler?(packet)
                            } else if connected, !ticket.isEmpty, packet.ticket == ticket,
                                      ["send", "stop", "refresh", "panel", "select", "create", "browse", "upload"].contains(packet.action) {
                                var command = packet
                                if packet.action == "upload" {
                                    guard let complete = try transfer.append(packet) else {
                                        try await send(MobilePacket(action: "ack", ticket: ticket, threadID: packet.threadID,
                                                                    offset: (packet.offset ?? 0) + (packet.chunk?.count ?? 0)))
                                        continue
                                    }
                                    receivedUpload = ticket
                                    command = complete
                                }
                                receivedTicket = ticket
                                ticket = ""
                                responding = true
                                await handler?(command)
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
        let source = side
        let bytes = try await Task.detached(priority: .userInitiated) {
            try key.seal(packet, from: source)
        }.value
        guard socket === self.socket else { throw CancellationError() }
        try await socket.send(.data(bytes))
    }

    var processingRequest: Bool { responding }

    private var supportsTail = false
    private var supportsMulti = false
    private var lastSnapshot: MobilePacket?
    private var sending: Task<Void, Never>?

    private(set) var publishedStream: UUID?

    func publish(_ snapshot: MobilePacket, skipUnchanged: Bool = false, streamID: UUID? = nil) async {
        guard connected, side == "mac" else { return }
        var packet = snapshot
        // Bind even older phones' stop requests to the stream they actually saw.
        if ticket.isEmpty || streamID != publishedStream || snapshot.threadID != lastSnapshot?.threadID {
            ticket = UUID().uuidString
            transfer = MobileTransfer()
        }
        packet.deviceNumber = slot + 1
        packet.deviceName = deviceName.isEmpty ? nil : deviceName
        packet.acknowledgedRequest = receivedTicket
        receivedTicket = nil
        packet.acceptsUploads = true
        packet.acknowledgedUpload = receivedUpload
        receivedUpload = nil
        publishedStream = streamID
        packet.ticket = ticket
        packet.prompt = challenge
        packet.revision = revision
        if skipUnchanged, packet == lastSnapshot { return }
        revision += 1
        packet.revision = revision
        let outbound = supportsTail && skipUnchanged ? packet.compacted(after: lastSnapshot, multi: supportsMulti) : packet
        lastSnapshot = packet
        let current = socket
        // Sealing is asynchronous. Serialize per device so deltas never overtake their base.
        let previous = sending
        let next = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, let current, self.socket === current else { return }
            do { try await self.send(outbound) } catch { current.cancel() }
        }
        sending = next
        await next.value
    }

    private func sendPart(ticket: String, threadID: String?) async throws {
        // Pace encrypted JSON below the relay's 8 MiB per ten seconds, including base64 overhead.
        try await Task.sleep(until: nextUpload, clock: .continuous)
        guard ticket == sentTicket, threadID == state?.threadID, sentBytes < outgoing.count else { return }
        let start = sentBytes
        sentBytes = min(start + MobileTransfer.chunkSize, outgoing.count)
        nextUpload = .now + .milliseconds(490)
        uploadProgress = Double(sentBytes) / Double(outgoing.count)
        try await send(MobilePacket(action: "upload", ticket: ticket, threadID: threadID,
                                    chunk: outgoing.subdata(in: start..<sentBytes), offset: start, final: sentBytes == outgoing.count))
    }

    func request(_ action: String, engine: String = "", text: String = "", uploads: [MobileUpload] = []) async {
        guard connected, available, let state else { return }
        available = false
        sentTicket = state.ticket
        let current = socket
        do {
            let request = MobilePacket(action: action, ticket: state.ticket, threadID: state.threadID, prompt: text,
                                       engine: engine, uploads: uploads.isEmpty ? nil : uploads)
            if uploads.isEmpty { try await send(request); return }
            guard state.acceptsUploads == true else { throw URLError(.unsupportedURL) }
            uploadProgress = 0
            let encoded = try await Task.detached { try MobileTransfer.encode(request) }.value
            guard sentTicket == state.ticket else { return }
            outgoing = encoded
            sentBytes = 0
            try await sendPart(ticket: state.ticket, threadID: state.threadID)
        }
        catch { current?.cancel(); problem = true }
    }
}
