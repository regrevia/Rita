import Foundation
import CryptoKit
import Synchronization
import RitaProtocol

public struct WorktreeInfo: Codable, Sendable, Equatable, Identifiable {
    public let path: String
    public let branch: String?
    public let headCommit: String?
    public let isMain: Bool

    public var id: String { path }

    public init(path: String, branch: String?, headCommit: String?, isMain: Bool) {
        self.path = path
        self.branch = branch
        self.headCommit = headCommit
        self.isMain = isMain
    }
}

public enum WorktreeError: Error, LocalizedError, Sendable {
    case notAGitRepository(String)
    case gitFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notAGitRepository(let path):
            return "目录不是有效的 Git 仓库：\(path)"
        case .gitFailed(let msg):
            return "Git Worktree 操作失败：\(msg)"
        }
    }
}

/// On-demand Git Worktree manager for safe multi-Agent concurrent editing.
/// Creates isolated branch checkouts under `<dataDir>/worktrees/<repoName>/<threadShortID>/`.
public struct WorktreeManager: Sendable {
    private let baseDirectory: URL

    public init(dataDir: URL) {
        self.baseDirectory = dataDir.appendingPathComponent("worktrees", isDirectory: true)
    }

    public func listWorktrees(repoPath: String) throws -> [WorktreeInfo] {
        let output = try runGit(args: ["worktree", "list", "--porcelain"], in: repoPath)
        var results: [WorktreeInfo] = []
        var currentPath: String?
        var currentHead: String?
        var currentBranch: String?

        func flush() {
            if let p = currentPath {
                results.append(WorktreeInfo(
                    path: p,
                    branch: currentBranch,
                    headCommit: currentHead,
                    isMain: results.isEmpty
                ))
            }
            currentPath = nil
            currentHead = nil
            currentBranch = nil
        }

        for line in output.components(separatedBy: .newlines) {
            if line.isEmpty {
                flush()
                continue
            }
            if line.hasPrefix("worktree ") {
                currentPath = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("HEAD ") {
                currentHead = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let raw = String(line.dropFirst("branch ".count))
                currentBranch = raw.replacingOccurrences(of: "refs/heads/", with: "")
            }
        }
        flush()
        return results
    }

    public func createWorktree(
        repoPath: String,
        threadID: String,
        branchName: String? = nil
    ) throws -> WorktreeInfo {
        let fm = FileManager.default
        guard fm.fileExists(atPath: (repoPath as NSString).appendingPathComponent(".git")) else {
            throw WorktreeError.notAGitRepository(repoPath)
        }

        let rawRepoName = URL(fileURLWithPath: repoPath).lastPathComponent
        let safeRepoName = Self.safeSlug(rawRepoName, fallback: "repo")
        // Deterministic 64-bit SHA-256 hex digest prevents path traversal (`../`) and 32-bit prefix collisions
        let digest = SHA256.hash(data: Data(threadID.utf8))
        let threadHash = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let targetDir = baseDirectory
            .appendingPathComponent(safeRepoName, isDirectory: true)
            .appendingPathComponent("wt-\(threadHash)", isDirectory: true)

        try fm.createDirectory(at: targetDir.deletingLastPathComponent(), withIntermediateDirectories: true)

        let branch = branchName.map { Self.safeBranchName($0) } ?? "rita/\(threadHash)"
        if fm.fileExists(atPath: targetDir.path) {
            // Inspect actual checked-out branch rather than reporting a fabricated branch name
            let actualBranch = try? runGit(args: ["rev-parse", "--abbrev-ref", "HEAD"], in: targetDir.path)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return WorktreeInfo(path: targetDir.path, branch: actualBranch ?? branch, headCommit: nil, isMain: false)
        }

        _ = try runGit(args: ["worktree", "add", "-b", branch, targetDir.path], in: repoPath)
        return WorktreeInfo(path: targetDir.path, branch: branch, headCommit: nil, isMain: false)
    }

    private static func safeSlug(_ raw: String, fallback: String) -> String {
        let cleaned = raw.lowercased().map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")) ? ch : "-"
        }
        let s = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s.isEmpty ? fallback : String(s.prefix(40))
    }

    private static func safeBranchName(_ raw: String) -> String {
        let cleaned = raw.map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == "/")) ? ch : "-"
        }
        let s = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-/"))
        return s.isEmpty ? "rita/worktree" : s
    }

    public func removeWorktree(repoPath: String, worktreePath: String, force: Bool = false) throws {
        let lease = try WorkspaceLease.requireIdle(worktreePath)
        defer { withExtendedLifetime(lease) {} }
        try removeIdleWorktree(repoPath: repoPath, worktreePath: worktreePath, force: force)
    }

    private func removeIdleWorktree(repoPath: String, worktreePath: String, force: Bool) throws {
        var args = ["worktree", "remove"]
        if force { args.append("--force") }
        args.append(worktreePath)
        _ = try runGit(args: args, in: repoPath)
    }

    // MARK: - Lightweight Turn Checkpoints & Diff Summary

    public struct TurnGitSummary: Sendable, Equatable {
        public let filesChanged: Int
        public let insertions: Int
        public let deletions: Int
        public let checkpointRef: String?

        public init(filesChanged: Int, insertions: Int, deletions: Int, checkpointRef: String?) {
            self.filesChanged = filesChanged
            self.insertions = insertions
            self.deletions = deletions
            self.checkpointRef = checkpointRef
        }
    }

    // Optional turn metadata must never hold the workspace lease indefinitely.
    // Drain even after reaching the context budget, and bound both output and exit waits.
    static func turnGit(_ args: [String], in directory: String, deadline: ContinuousClock.Instant,
                        previewLimit: Int? = nil) -> String? {
        guard !Task.isCancelled, ContinuousClock.now < deadline, (previewLimit ?? 4096) > 0 else { return nil }
        let capacity = previewLimit.map { min($0, Int.max - 1) + 1 } ?? 4096
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.arguments = args
        var environment = CLIRunner.sanitizedEnvironment(from: ProcessInfo.processInfo.environment)
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let handle = pipe.fileHandleForReading
        do { try process.run() } catch { return nil }
        defer {
            if process.isRunning { process.terminate() }
            try? handle.close()
        }
        var fd = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while !Task.isCancelled && ContinuousClock.now < deadline {
            let ready = poll(&fd, 1, 50)
            if ready < 0 && errno != EINTR { return nil }
            guard ready > 0 else { continue }
            let count = read(fd.fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 {
                while process.isRunning && !Task.isCancelled && ContinuousClock.now < deadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }
                guard !process.isRunning, process.terminationStatus == 0 else { return nil }
                return String(decoding: data, as: UTF8.self)
            }
            data.append(contentsOf: buffer.prefix(min(count, capacity - data.count)))
            // Only read-only previews may stop early. Checkpoints must wait for a successful exit.
            if let previewLimit, data.count > previewLimit {
                return String(decoding: previewPrefix(data, limit: previewLimit), as: UTF8.self)
            }
        }
        return nil
    }

    // Look one byte past the limit and exclude any split UTF-8 scalar.
    static func previewPrefix(_ data: Data, limit: Int) -> Data {
        guard data.count > limit else { return data }
        var end = data.startIndex + limit
        while end > data.startIndex + max(0, limit - 3) && data[end] & 0xc0 == 0x80 { end -= 1 }
        return data.prefix(upTo: end)
    }

    // A linked worktree may be readable while its parent repository is protected
    // by macOS. Bound Git discovery before agy tries to open that repository.
    static func checkLinkedRepository(in directory: String) throws {
        let marker = URL(fileURLWithPath: directory).appendingPathComponent(".git")
        guard (try? marker.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return }
        let result = turnGit(["rev-parse", "--is-inside-work-tree"], in: directory,
                             deadline: .now.advanced(by: .seconds(4)))
        try Task.checkCancellation()
        guard result?.trimmingCharacters(in: .whitespacesAndNewlines) == "true" else {
            throw CLIRunnerError.processFailed(exitCode: 1, stderr:
                "无法读取工作树关联的 Git 仓库。请检查原项目路径和 macOS「隐私与安全性」中的文件访问权限。")
        }
    }

    /// Captures a non-intrusive Git snapshot SHA before an Agent turn (zero commits, zero stash list entries).
    public func captureCheckpoint(repoPath: String) -> String? {
        guard FileManager.default.fileExists(atPath: (repoPath as NSString).appendingPathComponent(".git")) else {
            return nil
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        // Only a successful empty stash means HEAD is a safe baseline for tracked files.
        guard let stash = Self.turnGit(["stash", "create"], in: repoPath, deadline: deadline) else { return nil }
        let sha = stash.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sha.isEmpty { return sha }
        return Self.turnGit(["rev-parse", "--verify", "HEAD"], in: repoPath, deadline: deadline)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Computes exact `(filesChanged, insertions, deletions)` since a pre-turn checkpoint SHA.
    public func diffSummary(repoPath: String, since checkpoint: String?) -> TurnGitSummary? {
        guard FileManager.default.fileExists(atPath: (repoPath as NSString).appendingPathComponent(".git")) else {
            return nil
        }
        let args = checkpoint.map { ["diff", "--shortstat", $0] } ?? ["diff", "--shortstat"]
        guard let raw = Self.turnGit(args, in: repoPath, deadline: .now.advanced(by: .seconds(3)))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let files = Self.extractInt(matching: #"(\d+)\s+file"#, in: raw)
        let ins = Self.extractInt(matching: #"(\d+)\s+insertion"#, in: raw)
        let del = Self.extractInt(matching: #"(\d+)\s+deletion"#, in: raw)
        guard files > 0 || ins > 0 || del > 0 else { return nil }
        return TurnGitSummary(filesChanged: files, insertions: ins, deletions: del, checkpointRef: checkpoint)
    }

    /// Returns a bounded unified diff since `checkpoint` for cross-Agent Code Review handoff.
    public func diffPatch(repoPath: String, since checkpoint: String?, maxChars: Int = 12_000) -> String? {
        let args = checkpoint.map { ["diff", $0] } ?? ["diff"]
        guard let raw = try? runGit(args: args, in: repoPath), !raw.isEmpty else { return nil }
        return raw.count > maxChars ? String(raw.prefix(maxChars)) + "\n…（已截断）" : raw
    }

    /// Restores tracked files in `repoPath` back to the exact pre-turn checkpoint SHA.
    public func restoreCheckpoint(repoPath: String, checkpoint: String) throws {
        let lease = try WorkspaceLease.requireIdle(repoPath)
        defer { withExtendedLifetime(lease) {} }
        _ = try runGit(args: ["checkout", checkpoint, "--", "."], in: repoPath)
    }

    func cleanHead(in directory: String, branch: String, artifact: String) throws -> String {
        guard isWorkingTreeClean(in: directory),
              try runGit(args: ["branch", "--show-current"], in: directory).trimmingCharacters(in: .newlines) == branch else {
            throw PipelineError.validation("请先在对应工作树提交验收改动")
        }
        guard runGitRaw(args: ["--literal-pathspecs", "ls-files", "--error-unmatch", "--", artifact], in: directory).status == 0 else {
            throw PipelineError.validation("验收文件未纳入 Git，无法合回")
        }
        return try runGit(args: ["rev-parse", "HEAD"], in: directory).trimmingCharacters(in: .newlines)
    }

    /// Non-destructive 3-way merge preflight (`git merge-tree --write-tree`) + dirty main-tree refusal
    /// + automatic `git merge --abort` rollback on merge failure so the main repository is never left
    /// in a half-merged state.
    public func mergeWorktree(
        repoPath: String,
        worktreePath: String,
        branchName: String,
        removeAfterMerge: Bool = true,
        verified: (head: String, artifact: String)? = nil
    ) throws -> WorktreeMergeResult {
        let leases = try [repoPath, worktreePath].map(WorkspaceLease.requireIdle)
        defer { withExtendedLifetime(leases) {} }
        if let verified, try cleanHead(in: worktreePath, branch: branchName, artifact: verified.artifact) != verified.head {
            throw PipelineError.validation("验收期间工作树已变更，请重新合回")
        }
        let source = verified?.head ?? branchName
        let targetBranch = (try? runGit(args: ["rev-parse", "--abbrev-ref", "HEAD"], in: repoPath))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "HEAD"

        // 0. Refuse if main working tree is dirty (prevents MERGE_HEAD / index pollution — R13)
        let dirtyCheck = runGitRaw(args: ["status", "--porcelain"], in: repoPath)
        if dirtyCheck.status == 0,
           !dirtyCheck.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return WorktreeMergeResult(
                merged: false,
                branchName: branchName,
                targetBranch: targetBranch,
                cleanedWorktree: false,
                conflictSummary: "主工作区存在未提交改动，已拒绝合回以保护主分支。请先 commit 或 stash 后重试。"
            )
        }

        // 1. Non-destructive conflict preflight (leaves main working tree 100% untouched on conflict)
        let preflight = runGitRaw(args: ["merge-tree", "--write-tree", "HEAD", source], in: repoPath)
        if preflight.status != 0 {
            let detail = preflight.stdout.isEmpty ? preflight.stderr : preflight.stdout
            let summary = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return WorktreeMergeResult(
                merged: false,
                branchName: branchName,
                targetBranch: targetBranch,
                cleanedWorktree: false,
                conflictSummary: summary.isEmpty ? "检测到合并冲突，已中止合并并保持主分支干净。" : summary
            )
        }

        // 2. Clean merge into current main branch with automatic `git merge --abort` recovery (R14)
        let mergeRun = runGitRaw(
            args: ["merge", "--no-ff", source, "-m", "Merge worker branch \(branchName)"],
            in: repoPath
        )
        if mergeRun.status != 0 {
            // Always abort any partial merge state so MERGE_HEAD / index never lingers
            _ = runGitRaw(args: ["merge", "--abort"], in: repoPath)
            let detail = mergeRun.stderr.isEmpty ? mergeRun.stdout : mergeRun.stderr
            let summary = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return WorktreeMergeResult(
                merged: false,
                branchName: branchName,
                targetBranch: targetBranch,
                cleanedWorktree: false,
                conflictSummary: summary.isEmpty
                    ? "合并失败，已自动执行 git merge --abort 恢复主分支。"
                    : "合并失败（已自动 abort 恢复）：\(summary)"
            )
        }

        var cleaned = false
        if removeAfterMerge, (try? removeIdleWorktree(repoPath: repoPath, worktreePath: worktreePath, force: true)) != nil {
            _ = try? runGit(args: ["branch", "-d", branchName], in: repoPath)
            cleaned = true
        }

        return WorktreeMergeResult(
            merged: true,
            branchName: branchName,
            targetBranch: targetBranch,
            cleanedWorktree: cleaned,
            conflictSummary: nil
        )
    }

    /// Computes a deterministic SHA-256 progress fingerprint over uncommitted changes and diff stats vs HEAD.
    /// Used by `RelayCoordinator` to detect real ping-pong stalls (R6).
    public func computeProgressHash(in directory: String) -> String {
        let status = runGitRaw(args: ["status", "--porcelain"], in: directory).stdout
        let diffStat = runGitRaw(args: ["diff", "--stat", "HEAD"], in: directory).stdout
        let head = runGitRaw(args: ["rev-parse", "HEAD"], in: directory).stdout
        let combined = "\(head)\n---\n\(status)\n---\n\(diffStat)"
        let digest = SHA256.hash(data: Data(combined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Returns true if the repository/worktree has no uncommitted changes (`git status --porcelain` is empty).
    public func isWorkingTreeClean(in directory: String) -> Bool {
        let res = runGitRaw(args: ["status", "--porcelain"], in: directory)
        return res.status == 0 && res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func runGitRaw(args: [String], in directory: String) -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: directory)
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        proc.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return (1, "", error.localizedDescription)
        }
        // Git can fill either pipe while the other stays open.
        let errors = Mutex(Data())
        let drained = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: drained) {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            errors.withLock { $0 = data }
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        drained.wait()
        let errData = errors.withLock { $0 }
        return (
            proc.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }

    private static func extractInt(matching pattern: String, in text: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return 0
        }
        return Int(text[range]) ?? 0
    }

    private func runGit(args: [String], in directory: String) throws -> String {
        let result = runGitRaw(args: args, in: directory)
        guard result.status == 0 else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorktreeError.gitFailed(detail.isEmpty ? "exit \(result.status)" : detail)
        }
        return result.stdout
    }
}
