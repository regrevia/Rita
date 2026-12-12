import Foundation
import RitaProtocol
import RitaRuntime
import SQLite3
import XCTest
@testable import RitaApp

@MainActor
final class AppStoreHistoryTests: XCTestCase {
    func testOlderPageReadFailureKeepsCursorAndRetryHasNoDuplicates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("fixture.sqlite")
        let core = try makeCore(root: root, databaseURL: databaseURL)
        let project = try await core.createProject(CreateProjectRequest(name: "History", rootPath: root.path))
        let thread = try await core.store.createThread(ThreadRecord(projectID: project.id, title: "History"))
        let timestamp = Date(timeIntervalSince1970: 1_765_000_000)
        for index in 0..<185 {
            _ = try await core.insertMessage(MessageRecord(
                id: String(format: "message-%03d", index),
                threadID: thread.id,
                role: .user,
                content: "fixture \(index)",
                createdAt: timestamp
            ))
        }
        let store = AppStore(runtimeCore: core)
        store.threads = [thread]
        await store.reloadThreadMessages(threadID: thread.id)
        XCTAssertEqual(store.messagesByThread[thread.id]?.count, 160)
        XCTAssertTrue(store.hasOlderMessages(threadID: thread.id))

        XCTAssertEqual(renameMessagesTable(of: databaseURL, to: "messages_unavailable"), SQLITE_OK)
        await store.loadOlderMessages(threadID: thread.id)
        XCTAssertTrue(store.hasOlderMessages(threadID: thread.id), "分页失败不能把重试游标丢掉")
        XCTAssertNotNil(store.lastErrorMessage)
        XCTAssertEqual(store.messagesByThread[thread.id]?.count, 160)

        XCTAssertEqual(renameMessagesTable(of: databaseURL, to: "messages"), SQLITE_OK)
        await store.loadOlderMessages(threadID: thread.id)
        let messages = store.messagesByThread[thread.id] ?? []
        XCTAssertEqual(messages.count, 185)
        XCTAssertEqual(Set(messages.map(\.id)).count, 185)
        XCTAssertEqual(messages.first?.content, "fixture 0")
        XCTAssertEqual(messages.last?.content, "fixture 184")
        XCTAssertFalse(store.hasOlderMessages(threadID: thread.id))
    }

    private func makeCore(root: URL, databaseURL: URL) throws -> RitaRuntimeCore {
        try RitaRuntimeCore(config: RuntimeConfig(
            dataDir: root,
            dbPath: databaseURL.path,
            socketPath: nil,
            tcpAddress: nil,
            authToken: "offline-history-test"
        ))
    }

    private func renameMessagesTable(of databaseURL: URL, to name: String) -> Int32 {
        var database: OpaquePointer?
        let openStatus = sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil)
        guard openStatus == SQLITE_OK else {
            if let database { sqlite3_close(database) }
            return openStatus
        }
        defer { sqlite3_close(database) }
        let currentName = name == "messages" ? "messages_unavailable" : "messages"
        return sqlite3_exec(database, "ALTER TABLE \(currentName) RENAME TO \(name)", nil, nil, nil)
    }
}
