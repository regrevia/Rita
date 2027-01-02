#!/bin/bash
# Compare legacy tail updates with negotiated multi-row updates, without network latency.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat >"$work/main.swift" <<'SWIFT'
import Foundation

let key = Pairing()
var packet = MobilePacket(action: "state", threadID: "room")
packet.lines = (0..<31).map {
    MobileLine(id: String($0), author: "Agent", text: String(repeating: "文档与代码", count: 320), mine: false)
}
let single = (1...80).map { n in
    var frame = packet
    frame.revision = n
    frame.lines.append(MobileLine(id: "last", author: "Agent", text: String(repeating: "实时输出这一段文字。", count: n), mine: false))
    return frame
}
let parallel = single.enumerated().map { index, frame in
    var group = frame
    for member in 0..<5 {
        group.lines[27 + member] = MobileLine(id: "agent-\(member)", author: "Agent",
            text: String(repeating: "并行输出", count: 1 + index), mine: false)
    }
    return group
}
@MainActor func measure(_ frames: [MobilePacket], multi: Bool) throws -> (Double, Int) {
    var previous: MobilePacket?
    var bytes = 0
    let start = Date.timeIntervalSinceReferenceDate
    for frame in frames {
        let outgoing = frame.compacted(after: previous, multi: multi)
        let data = try key.seal(outgoing, from: "mac")
        bytes += data.count
        let received = try key.open(data, from: "mac").expanded(after: previous)
        precondition(received == frame)
        previous = received
    }
    return ((Date.timeIntervalSinceReferenceDate - start) * 1000, bytes)
}
for concurrent in [false, true] {
    let frames = concurrent ? parallel : single
    var before = [Double](), after = [Double]()
    for _ in 0..<5 {
        let a = try measure(frames, multi: false), b = try measure(frames, multi: true)
        if concurrent { precondition(b.1 * 2 < a.1) }
        else { precondition(b.1 == a.1 && b.1 < 500_000) }
        before.append(a.0)
        after.append(b.0)
        if before.count == 5 {
            print("80 frames, 32 lines, agents", concurrent ? 5 : 1, "median of five. bytes", a.1, b.1, "ms", before.sorted()[2], after.sorted()[2])
        }
    }
}
SWIFT
swiftc -O -swift-version 6 app/Sources/RitaApp/DeviceLink.swift "$work/main.swift" -o "$work/check"
"$work/check"
