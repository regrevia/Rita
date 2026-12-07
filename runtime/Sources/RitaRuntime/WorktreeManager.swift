import Foundation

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

        let repoName = URL(fileURLWithPath: repoPath).lastPathComponent
        let shortID = String(threadID.prefix(8)).lowercased()
        let targetDir = baseDirectory
            .appendingPathComponent(repoName, isDirectory: true)
            .appendingPathComponent(shortID, isDirectory: true)

        try fm.createDirectory(at: targetDir.deletingLastPathComponent(), withIntermediateDirectories: true)

        let branch = branchName ?? "rita/\(shortID)"
        if fm.fileExists(atPath: targetDir.path) {
            return WorktreeInfo(path: targetDir.path, branch: branch, headCommit: nil, isMain: false)
        }

        _ = try runGit(args: ["worktree", "add", "-b", branch, targetDir.path], in: repoPath)
        return WorktreeInfo(path: targetDir.path, branch: branch, headCommit: nil, isMain: false)
    }

    public func removeWorktree(repoPath: String, worktreePath: String, force: Bool = false) throws {
        var args = ["worktree", "remove"]
        if force { args.append("--force") }
        args.append(worktreePath)
        _ = try runGit(args: args, in: repoPath)
    }

    private func runGit(args: [String], in directory: String) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: directory)
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            throw WorktreeError.gitFailed(error.localizedDescription)
        }
        proc.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        if proc.terminationStatus != 0 {
            let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw WorktreeError.gitFailed(errStr.isEmpty ? "exit \(proc.terminationStatus)" : errStr)
        }
        return String(data: outData, encoding: .utf8) ?? ""
    }
}
