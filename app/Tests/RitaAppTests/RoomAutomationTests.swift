import XCTest
@testable import RitaApp

final class RoomAutomationTests: XCTestCase {
    func testCalendar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let friday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 9)))
        var job = RoomAutomation(start: friday)
        for (frequency, hours): (RoomAutomation.Frequency, Int) in [(.hourly, 1), (.daily, 24), (.weekdays, 72), (.weekly, 168)] {
            job.frequency = frequency
            XCTAssertEqual(job.next(after: friday, calendar: calendar), friday.addingTimeInterval(Double(hours * 3600)))
        }
    }

    @MainActor func testDispatchAndPersistence() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var calls = 0
        let scheduler = RoomAutomations()
        scheduler.start(file: file) { job in
            XCTAssertEqual(job.thread, "room")
            calls += 1
            return .sent
        }
        let time = Date().addingTimeInterval(3600)
        var item = RoomAutomation(name: "test", prompt: "check", project: "project", thread: "room", frequency: .once, start: time)
        XCTAssertTrue(scheduler.save(item))
        let initial = try XCTUnwrap(scheduler.jobs.first)
        item.enabled = false
        XCTAssertTrue(scheduler.save(item))
        await scheduler.run(initial, scheduled: true, now: time)
        XCTAssertEqual(calls, 0)
        item.enabled = true
        XCTAssertTrue(scheduler.save(item))
        await scheduler.run(initial, scheduled: true, now: time)
        await scheduler.run(initial, scheduled: true, now: time)
        XCTAssertEqual(calls, 1)
        let reopened = RoomAutomations()
        reopened.start(file: file) { _ in XCTFail(); return .busy }
        let restored = try XCTUnwrap(reopened.jobs.first)
        XCTAssertFalse(restored.enabled)
        XCTAssertEqual(restored.result, .sent)
        reopened.remove(restored)
        XCTAssertTrue(reopened.jobs.isEmpty)
    }

    @MainActor func testTimerFiresWhilePageClosed() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let scheduler = RoomAutomations()
        scheduler.start(file: file) { _ in .offline }
        let item = RoomAutomation(name: "auto", prompt: "check", project: "project", thread: "room",
                                  frequency: .once, start: Date().addingTimeInterval(0.1))
        XCTAssertTrue(scheduler.save(item))
        for _ in 0..<100 where scheduler.jobs.first?.result != .offline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(scheduler.jobs.first?.result, .offline)
        XCTAssertNil(scheduler.jobs.first?.due)
    }
}
