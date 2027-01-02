import Foundation
import RitaProtocol

/// Coordinate Rita writers across desktop, server and CLI without adding files to a checkout.
public final class WorkspaceLease: Sendable {
    private let descriptor: Int32
    private let root: URL

    private init(root: URL, descriptor: Int32) {
        self.root = root
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    private static func checkout(_ path: String?) throws -> URL? {
        var directory = URL(fileURLWithPath: path ?? FileManager.default.currentDirectoryPath)
            .standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw POSIXError(.ENOENT) }
        while directory.path != "/" {
            // Linked worktrees and submodules have a .git file instead of a directory.
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) {
                return directory
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    // A run can span worktrees or be read-only. Its owner lock must be independent of the checkout.
    static func pipeline(database: String, id: String) throws -> WorkspaceLease? {
        guard UUID(uuidString: id) != nil else { throw PipelineError.validation("无效管线 ID") }
        let root = URL(fileURLWithPath: database + ".runs")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try attempt(root.appendingPathComponent(id), flags: O_RDWR | O_CREAT | O_NOFOLLOW)
    }

    private static func attempt(_ root: URL, flags: Int32 = O_RDONLY | O_DIRECTORY) throws -> WorkspaceLease? {
        let fd = open(root.path, flags | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return WorkspaceLease(root: root, descriptor: fd) }
        let code = errno
        close(fd)
        if code == EWOULDBLOCK { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    static func requireIdle(_ path: String) throws -> WorkspaceLease? {
        guard let root = try checkout(path) else { return nil }
        guard let lease = try attempt(root) else { throw POSIXError(.EBUSY) }
        return lease
    }

    public static func acquire(
        directory: String?, engine: EngineID?, resumeSessionID: String?,
        permissionMode: BotPermissionMode = .ask, existing: WorkspaceLease? = nil,
        checkWaiting: @Sendable () async throws -> Void = {},
        waiting: @Sendable (Bool) async -> Void = { _ in }
    ) async throws -> WorkspaceLease? {
        try Task.checkCancellation()
        // Only a fresh Codex ask invocation explicitly sets --sandbox read-only.
        if engine == .codex, permissionMode == .ask, resumeSessionID?.isEmpty != false { return nil }
        guard let root = try checkout(directory) else { return nil }
        if let existing, existing.root.path == root.path { return existing }
        if let lease = try attempt(root) { return lease }
        await waiting(true)
        do {
            var delay = 40
            while true {
                try await Task.sleep(for: .milliseconds(delay))
                try await checkWaiting()
                if let lease = try attempt(root) {
                    await waiting(false)
                    return lease
                }
                delay = min(500, delay * 2)
            }
        } catch {
            await waiting(false)
            throw error
        }
    }
}
