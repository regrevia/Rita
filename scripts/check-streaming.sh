#!/bin/bash
# CPU-only streaming workload. Deliberately exclude UI, network and model latency.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat >"$work/main.swift" <<'SWIFT'
import Foundation

@MainActor
func exercise(streams: Int) {
    let chunks = 12_000
    let delta = String(repeating: "文", count: 10)
    let keys = (0..<streams).map { StreamingMessageBatcher.Key(threadID: "test", messageID: String($0)) }
    var frames = 0
    var latest = [StreamingMessageBatcher.Key: String]()
    // A long deadline isolates the byte threshold from machine speed.
    let batcher = StreamingMessageBatcher(interval: .seconds(120)) { key, text in
        frames += 1
        latest[key] = text
    }
    var saved = Array(repeating: "", count: streams)
    let start = ContinuousClock.now
    for _ in 0..<chunks {
        for i in keys.indices {
            saved[i].append(delta)
            batcher.append(delta, for: keys[i])
        }
    }
    for i in keys.indices {
        batcher.flush(keys[i])
        precondition(latest[keys[i]] == saved[i])
    }
    precondition(frames == streams * 12)
    print("\(streams) streams, \(streams * chunks) deltas, \(frames) frames, \(start.duration(to: .now))")
}

exercise(streams: 1)
exercise(streams: 6)
SWIFT
swiftc -swift-version 6 -O app/Sources/RitaApp/State/StreamingMessageBatcher.swift "$work/main.swift" -o "$work/check"
"$work/check"
