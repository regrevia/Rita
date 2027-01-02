import Foundation
import Observation

/// One independent pairing, upload buffer, request ticket and stream cursor per device.
@Observable @MainActor
final class MobileDevices {
    static let limit = 5
    let links: [DeviceLink]
    private(set) var restoring = false
    private(set) var ready = false
    var needsUnlock: Bool { !ready || links.contains(where: \.needsUnlock) }
    var paired: Bool { links.contains(where: \.paired) }
    var pairing: Bool { links.contains(where: \.pairing) }
    var connected: Bool { links.contains(where: \.connected) }
    var problem: Bool { links.contains(where: \.problem) }
    var devices: [DeviceLink] { links.filter(\.paired) }
    var canAdd: Bool { !restoring && !needsUnlock && !pairing && devices.count < Self.limit }

    init(makeLink: (Int) -> DeviceLink = { DeviceLink(slot: $0) }) {
        links = (0..<Self.limit).map(makeLink)
    }

    func restoreFromDisk(interactive: Bool = false) async {
        guard !restoring else { return }
        restoring = true
        defer { restoring = false }
        for link in links {
            await link.restoreFromDisk(interactive: interactive)
            if Task.isCancelled { return }
            if link.needsUnlock { break }
        }
        ready = !links.contains(where: \.needsUnlock)
    }

    func begin() -> Pairing? {
        guard canAdd, let link = links.first(where: { !$0.paired }) else { return nil }
        let key = Pairing()
        link.begin(key)
        return link.pairing ? key : nil
    }

    func cancelPairing() { for link in links { link.cancelPairing() } }
    func suspend() { for link in links { link.suspend() } }

    func publish(_ snapshot: MobilePacket, skipUnchanged: Bool, streamID: UUID? = nil,
                 source: DeviceLink? = nil, broadcast: Bool = true) async {
        // Acknowledgements and errors belong only to the caller. Other devices see shared state.
        await withTaskGroup(of: Void.self) { group in
            for link in links where link.connected && (broadcast || link === source) {
                guard link === source || !link.processingRequest else { continue }
                var packet = snapshot
                if link !== source {
                    packet.error = false
                    packet.detail = nil
                    packet.icons = nil
                }
                let state = packet
                group.addTask { await link.publish(state, skipUnchanged: skipUnchanged, streamID: streamID) }
            }
        }
    }
}
