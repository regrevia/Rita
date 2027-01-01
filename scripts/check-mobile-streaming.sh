#!/bin/bash
# Compare the full snapshot protocol with negotiated tail updates, without network latency.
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
let frames = (1...80).map { n in
    var frame = packet
    frame.revision = n
    frame.lines.append(MobileLine(id: "last", author: "Agent", text: String(repeating: "实时输出这一段文字。", count: n), mine: false))
    return frame
}
@MainActor func measure(_ incremental: Bool) throws -> (Double, Int) {
    var previous: MobilePacket?
    var bytes = 0
    let start = Date.timeIntervalSinceReferenceDate
    for frame in frames {
        let outgoing = incremental ? frame.compacted(after: previous) : frame
        let data = try key.seal(outgoing, from: "mac")
        bytes += data.count
        let received = try key.open(data, from: "mac").expanded(after: previous)
        precondition(received == frame)
        previous = received
    }
    return ((Date.timeIntervalSinceReferenceDate - start) * 1000, bytes)
}
var full = [Double](), tail = [Double]()
for _ in 0..<5 {
    let a = try measure(false), b = try measure(true)
    precondition(b.1 * 2 < a.1)
    full.append(a.0)
    tail.append(b.0)
    if full.count == 5 {
        print("80 frames, 32 lines, median of five. bytes", a.1, b.1, "ms", full.sorted()[2], tail.sorted()[2])
    }
}
SWIFT
swiftc -O -swift-version 6 app/Sources/RitaApp/DeviceLink.swift "$work/main.swift" -o "$work/check"
"$work/check"
