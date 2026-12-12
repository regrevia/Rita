import Foundation
import XCTest
@testable import RitaApp

@MainActor
final class StreamingMessageBatcherTests: XCTestCase {
    func testFirstDeltaPaintsImmediatelyAndFlushPublishesTailExactlyOnce() {
        var rendered: [String] = []
        let batcher = StreamingMessageBatcher { _, text in rendered.append(text) }
        let key = StreamingMessageBatcher.Key(threadID: "thread", messageID: "message")

        batcher.submit("a", for: key)
        XCTAssertEqual(rendered, ["a"])
        batcher.submit("ab", for: key)
        batcher.submit("abc", for: key)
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
        batcher.submit("a", for: key)
        batcher.submit("abc", for: key)
        batcher.submit("abcd", for: key)
        await fulfillment(of: [republished], timeout: 1.0)
        batcher.flush(key)
        XCTAssertEqual(rendered, ["a", "abcd"])
    }

    func testZeroValueFlushDoesNotRenderAfterRunCompletion() {
        var rendered: [String] = []
        let batcher = StreamingMessageBatcher { _, text in rendered.append(text) }
        let key = StreamingMessageBatcher.Key(threadID: "stopped", messageID: "message")
        batcher.submit("final", for: key)
        batcher.flush(key)
        XCTAssertEqual(rendered, ["final"])
    }
}
