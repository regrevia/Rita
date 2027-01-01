import Foundation
import XCTest
@testable import RitaApp

@MainActor
final class StreamingMessageBatcherTests: XCTestCase {
    func testFirstDeltaPaintsImmediatelyAndFlushPublishesTailExactlyOnce() {
        var rendered: [String] = []
        let batcher = StreamingMessageBatcher { _, text in rendered.append(text) }
        let key = StreamingMessageBatcher.Key(threadID: "thread", messageID: "message")

        batcher.append("a", for: key)
        XCTAssertEqual(rendered, ["a"])
        batcher.append("b", for: key)
        batcher.append("c", for: key)
        XCTAssertEqual(rendered, ["a"], "Dense deltas within the same frame must be coalesced")
        batcher.flush(key)
        batcher.flush(key)
        XCTAssertEqual(rendered, ["a", "abc"])
    }

    func testDeadlinePublishesLatestTextNotAnIntermediateDelta() async {
        let republished = expectation(description: "Latest text rendered after a frame")
        var rendered: [String] = []
        let batcher = StreamingMessageBatcher(interval: .milliseconds(8)) { _, text in
            rendered.append(text)
            if text == "abcd" { republished.fulfill() }
        }
        let key = StreamingMessageBatcher.Key(threadID: "thread", messageID: "message")
        batcher.append("a", for: key)
        batcher.append("bc", for: key)
        batcher.append("d", for: key)
        await fulfillment(of: [republished], timeout: 1.0)
        batcher.flush(key)
        XCTAssertEqual(rendered, ["a", "abcd"])
    }

    func testZeroValueFlushDoesNotRenderAfterRunCompletion() {
        var rendered: [String] = []
        let batcher = StreamingMessageBatcher { _, text in rendered.append(text) }
        let key = StreamingMessageBatcher.Key(threadID: "stopped", messageID: "message")
        batcher.append("final", for: key)
        batcher.flush(key)
        XCTAssertEqual(rendered, ["final"])
    }

    func testInterleavedUTF8AndCancelledDeadlineDoNotReplay() async throws {
        var frames: [String] = []
        let batcher = StreamingMessageBatcher(interval: .milliseconds(40), maximumBufferedBytes: 6) { _, text in
            frames.append(text)
        }
        let a = StreamingMessageBatcher.Key(threadID: "group", messageID: "one")
        let b = StreamingMessageBatcher.Key(threadID: "group", messageID: "two")
        batcher.append("", for: a)
        batcher.append("A", for: a)
        batcher.append("B", for: b)
        batcher.append("你", for: a)
        batcher.append("!", for: b)
        batcher.append("好", for: a)
        XCTAssertEqual(frames, ["A", "B", "A你好"])
        batcher.flush(b)
        batcher.flush(a)
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(frames, ["A", "B", "A你好", "B!"])
    }
}
