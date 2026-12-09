import Foundation
import RitaProtocol

/// Lightweight isolated Worktree worker dispatcher (Phase D):
/// Spawns an isolated Git Worktree child thread for a coding brief, records its boundary in SQLite,
/// and optionally creates a zero-token `NeedsYouItem` in the inbox for human review/merge.
public actor WorkerDispatcher {
    private let store: SQLiteStore
    private let worktreeManager: WorktreeManager

    public init(store: SQLiteStore, worktreeManager: WorktreeManager) {
        self.store = store
        self.worktreeManager = worktreeManager
    }

    public func dispatchIsolatedWorker(
        projectID: String,
        repoPath: String,
        title: String,
        brief: String,
        engineID: EngineID,
        parentThreadID: String? = nil,
        botID: String? = nil,
        createReviewInboxItem: Bool = true
    ) async throws -> WorkerDispatchResult {
        let workerThreadID = UUID().uuidString
        let wtInfo = try worktreeManager.createWorktree(
            repoPath: repoPath,
            threadID: workerThreadID,
            branchName: nil
        )
        let thread = ThreadRecord(
            id: workerThreadID,
            projectID: projectID,
            title: title,
            engineID: engineID,
            worktreePath: wtInfo.path
        )
        _ = try await store.createThread(thread, actor: botID ?? "agent")
        _ = try await store.insertMessage(MessageRecord(
            threadID: workerThreadID,
            role: .user,
            content: brief
        ))

        var inboxID: String? = nil
        if createReviewInboxItem {
            let item = NeedsYouItem(
                botID: botID,
                threadID: workerThreadID,
                title: "审阅隔离分支：\(title)",
                question: "已在独立 Worktree（\(wtInfo.branch ?? "detached")）创建并行任务，完成后请确认是否合并回主分支。"
            )
            _ = try await store.createNeedsYouItem(item)
            inboxID = item.id
        }

        return WorkerDispatchResult(
            workerThreadID: workerThreadID,
            parentThreadID: parentThreadID,
            worktreePath: wtInfo.path,
            branchName: wtInfo.branch ?? "detached",
            inboxItemID: inboxID
        )
    }
}
