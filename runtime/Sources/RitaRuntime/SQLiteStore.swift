import Foundation
import SQLite3
import RitaProtocol

public enum SQLiteStoreError: Error, LocalizedError, Sendable {
    case openFailed(String)
    case executeFailed(String)
    case prepareFailed(String)
    case stepFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "SQLite open failed: \(msg)"
        case .executeFailed(let msg): return "SQLite execute failed: \(msg)"
        case .prepareFailed(let msg): return "SQLite prepare failed: \(msg)"
        case .stepFailed(let msg): return "SQLite step failed: \(msg)"
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class SQLiteHandle: @unchecked Sendable {
    let raw: OpaquePointer

    init(_ raw: OpaquePointer) {
        self.raw = raw
    }

    deinit {
        sqlite3_close(raw)
    }
}

/// Clean-room SQLite WAL persistence engine managing Rita's 8 core tables:
/// `projects`, `threads`, `messages`, `agents`, `api_bots`, `runs`, `attachments`, `plugin_state`.
public actor SQLiteStore {
    private let handle: SQLiteHandle
    private var db: OpaquePointer? { handle.raw }
    public let path: String

    private let isoFormatStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private let fallbackISOFormatStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public init(path: String) throws {
        self.path = path
        if path != ":memory:" {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }

        var rawHandle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &rawHandle, flags, nil)
        guard rc == SQLITE_OK, let opened = rawHandle else {
            let err = rawHandle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if let rawHandle { sqlite3_close(rawHandle) }
            throw SQLiteStoreError.openFailed(err)
        }
        self.handle = SQLiteHandle(opened)

        try Self.configurePragmas(opened)
        try Self.migrateSchema(opened)
    }

    // MARK: - Pragmas & 8-Table Schema

    private static func configurePragmas(_ db: OpaquePointer) throws {
        let pragmas = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA foreign_keys = ON;
        PRAGMA busy_timeout = 5000;
        """
        try exec(db, sql: pragmas)
    }

    private static func migrateSchema(_ db: OpaquePointer) throws {
        let schemaSQL = """
        CREATE TABLE IF NOT EXISTS projects (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            root_path TEXT NOT NULL UNIQUE,
            default_branch TEXT,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS agents (
            id TEXT PRIMARY KEY,
            display_name TEXT NOT NULL,
            status TEXT NOT NULL,
            executable_path TEXT,
            version TEXT,
            codex_channel_mode TEXT,
            quota_metadata_json TEXT,
            last_error TEXT,
            probed_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS api_bots (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            base_url TEXT NOT NULL,
            api_protocol TEXT NOT NULL DEFAULT 'chat_completions',
            default_model TEXT,
            keychain_account TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS threads (
            id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
            title TEXT NOT NULL,
            engine_id TEXT REFERENCES agents(id) ON DELETE SET NULL,
            api_bot_id TEXT REFERENCES api_bots(id) ON DELETE SET NULL,
            worktree_path TEXT,
            session_bindings_json TEXT NOT NULL DEFAULT '{}',
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS runs (
            id TEXT PRIMARY KEY,
            thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
            target_kind TEXT NOT NULL,
            target_id TEXT NOT NULL,
            status TEXT NOT NULL,
            exit_code INTEGER,
            error_message TEXT,
            started_at TEXT NOT NULL,
            finished_at TEXT
        );

        CREATE TABLE IF NOT EXISTS messages (
            id TEXT PRIMARY KEY,
            thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
            role TEXT NOT NULL,
            content TEXT NOT NULL,
            reply_to_id TEXT REFERENCES messages(id) ON DELETE SET NULL,
            run_id TEXT REFERENCES runs(id) ON DELETE SET NULL,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS attachments (
            id TEXT PRIMARY KEY,
            message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
            file_name TEXT NOT NULL,
            file_path TEXT NOT NULL,
            mime_type TEXT NOT NULL,
            byte_size INTEGER NOT NULL,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS plugin_state (
            plugin_id TEXT PRIMARY KEY,
            enabled INTEGER NOT NULL DEFAULT 1,
            state_json TEXT NOT NULL DEFAULT '{}',
            updated_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_threads_project_id ON threads(project_id, updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_messages_thread_id ON messages(thread_id, created_at ASC);
        CREATE INDEX IF NOT EXISTS idx_runs_thread_id ON runs(thread_id, started_at DESC);
        CREATE INDEX IF NOT EXISTS idx_attachments_message_id ON attachments(message_id);
        PRAGMA user_version = 2;
        """
        try exec(db, sql: schemaSQL)

        // Idempotent column migration for existing v1 databases
        var errMsg: UnsafeMutablePointer<CChar>?
        _ = sqlite3_exec(
            db,
            "ALTER TABLE threads ADD COLUMN session_bindings_json TEXT NOT NULL DEFAULT '{}';",
            nil,
            nil,
            &errMsg
        )
        if let errMsg { sqlite3_free(errMsg) }
    }

    // MARK: - Introspection

    public func journalMode() throws -> String {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA journal_mode;", -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
            return String(cString: cStr)
        }
        return "unknown"
    }

    public func tableNames() throws -> [String] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name ASC;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var names: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 0) {
                names.append(String(cString: cStr))
            }
        }
        return names
    }

    // MARK: - Agents (5 Local CLI Engines)

    public func upsertEngine(_ record: EngineRecord) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO agents (
            id, display_name, status, executable_path, version,
            codex_channel_mode, quota_metadata_json, last_error, probed_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            display_name = excluded.display_name,
            status = excluded.status,
            executable_path = excluded.executable_path,
            version = excluded.version,
            codex_channel_mode = excluded.codex_channel_mode,
            quota_metadata_json = excluded.quota_metadata_json,
            last_error = excluded.last_error,
            probed_at = excluded.probed_at;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, record.id.rawValue)
        bindText(stmt, 2, record.displayName)
        bindText(stmt, 3, record.status.rawValue)
        bindOptionalText(stmt, 4, record.executablePath)
        bindOptionalText(stmt, 5, record.version)
        bindOptionalText(stmt, 6, record.codexChannelMode?.rawValue)
        bindOptionalText(stmt, 7, record.quotaMetadataJSON)
        bindOptionalText(stmt, 8, record.lastError)
        bindText(stmt, 9, formatDate(record.probedAt))

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    public func listEngines() throws -> [EngineRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, display_name, status, executable_path, version,
               codex_channel_mode, quota_metadata_json, last_error, probed_at
        FROM agents
        ORDER BY id ASC;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var results: [EngineRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let rawID = columnText(stmt, 0),
                let engineID = EngineID(rawValue: rawID),
                let displayName = columnText(stmt, 1),
                let rawStatus = columnText(stmt, 2),
                let status = EngineHealthStatus(rawValue: rawStatus),
                let rawDate = columnText(stmt, 8)
            else { continue }

            let channelMode = columnText(stmt, 5).flatMap(CodexChannelMode.init(rawValue:))
            results.append(EngineRecord(
                id: engineID,
                displayName: displayName,
                status: status,
                executablePath: columnText(stmt, 3),
                version: columnText(stmt, 4),
                codexChannelMode: channelMode,
                quotaMetadataJSON: columnText(stmt, 6),
                lastError: columnText(stmt, 7),
                probedAt: parseDate(rawDate)
            ))
        }
        return results
    }

    // MARK: - Projects

    public func createProject(_ project: ProjectRecord) throws -> ProjectRecord {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO projects (id, name, root_path, default_branch, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(root_path) DO UPDATE SET
            name = excluded.name,
            default_branch = excluded.default_branch,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, project.id)
        bindText(stmt, 2, project.name)
        bindText(stmt, 3, project.rootPath)
        bindOptionalText(stmt, 4, project.defaultBranch)
        bindText(stmt, 5, formatDate(project.createdAt))
        bindText(stmt, 6, formatDate(project.updatedAt))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        return project
    }

    public func listProjects() throws -> [ProjectRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "SELECT id, name, root_path, default_branch, created_at, updated_at FROM projects ORDER BY updated_at DESC;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var items: [ProjectRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let id = columnText(stmt, 0),
                let name = columnText(stmt, 1),
                let rootPath = columnText(stmt, 2),
                let createdAt = columnText(stmt, 4),
                let updatedAt = columnText(stmt, 5)
            else { continue }
            items.append(ProjectRecord(
                id: id,
                name: name,
                rootPath: rootPath,
                defaultBranch: columnText(stmt, 3),
                createdAt: parseDate(createdAt),
                updatedAt: parseDate(updatedAt)
            ))
        }
        return items
    }

    // MARK: - Threads

    public func createThread(_ thread: ThreadRecord) throws -> ThreadRecord {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO threads (id, project_id, title, engine_id, api_bot_id, worktree_path, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, thread.id)
        bindText(stmt, 2, thread.projectID)
        bindText(stmt, 3, thread.title)
        bindOptionalText(stmt, 4, thread.engineID?.rawValue)
        bindOptionalText(stmt, 5, thread.apiBotID)
        bindOptionalText(stmt, 6, thread.worktreePath)
        bindText(stmt, 7, formatDate(thread.createdAt))
        bindText(stmt, 8, formatDate(thread.updatedAt))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        return thread
    }

    public func listThreads(projectID: String? = nil) throws -> [ThreadRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql: String
        if projectID != nil {
            sql = """
            SELECT id, project_id, title, engine_id, api_bot_id, worktree_path, created_at, updated_at
            FROM threads WHERE project_id = ? ORDER BY updated_at DESC;
            """
        } else {
            sql = """
            SELECT id, project_id, title, engine_id, api_bot_id, worktree_path, created_at, updated_at
            FROM threads ORDER BY updated_at DESC;
            """
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        if let projectID {
            bindText(stmt, 1, projectID)
        }
        var items: [ThreadRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let id = columnText(stmt, 0),
                let pid = columnText(stmt, 1),
                let title = columnText(stmt, 2),
                let createdAt = columnText(stmt, 6),
                let updatedAt = columnText(stmt, 7)
            else { continue }
            items.append(ThreadRecord(
                id: id,
                projectID: pid,
                title: title,
                engineID: columnText(stmt, 3).flatMap(EngineID.init(rawValue:)),
                apiBotID: columnText(stmt, 4),
                worktreePath: columnText(stmt, 5),
                createdAt: parseDate(createdAt),
                updatedAt: parseDate(updatedAt)
            ))
        }
        return items
    }

    public func renameThread(id: String, title: String) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "UPDATE threads SET title = ?, updated_at = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, title)
        bindText(stmt, 2, formatDate(Date()))
        bindText(stmt, 3, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    public func deleteThread(id: String) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "DELETE FROM threads WHERE id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    public func clearMessages(threadID: String) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "DELETE FROM messages WHERE thread_id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        try saveSessionBindings(threadID: threadID, bindings: [:])
    }

    // MARK: - Thread-Scoped Native Session Bindings

    public func getSessionBindings(threadID: String) throws -> [String: ThreadSessionBinding] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "SELECT session_bindings_json FROM threads WHERE id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        if sqlite3_step(stmt) == SQLITE_ROW, let raw = columnText(stmt, 0), let data = raw.data(using: .utf8) {
            return (try? RitaJSON.makeDecoder().decode([String: ThreadSessionBinding].self, from: data)) ?? [:]
        }
        return [:]
    }

    public func upsertSessionBinding(threadID: String, binding: ThreadSessionBinding) throws {
        var map = try getSessionBindings(threadID: threadID)
        map[binding.participantKey] = binding
        try saveSessionBindings(threadID: threadID, bindings: map)
    }

    public func removeSessionBinding(threadID: String, participantKey: String) throws {
        var map = try getSessionBindings(threadID: threadID)
        map.removeValue(forKey: participantKey)
        try saveSessionBindings(threadID: threadID, bindings: map)
    }

    private func saveSessionBindings(threadID: String, bindings: [String: ThreadSessionBinding]) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let data = try RitaJSON.makeEncoder().encode(bindings)
        let jsonStr = String(data: data, encoding: .utf8) ?? "{}"
        let sql = "UPDATE threads SET session_bindings_json = ?, updated_at = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, jsonStr)
        bindText(stmt, 2, formatDate(Date()))
        bindText(stmt, 3, threadID)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    // MARK: - Messages & Runs

    public func insertMessage(_ message: MessageRecord) throws -> MessageRecord {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO messages (id, thread_id, role, content, reply_to_id, run_id, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, message.id)
        bindText(stmt, 2, message.threadID)
        bindText(stmt, 3, message.role.rawValue)
        bindText(stmt, 4, message.content)
        bindOptionalText(stmt, 5, message.replyToID)
        bindOptionalText(stmt, 6, message.runID)
        bindText(stmt, 7, formatDate(message.createdAt))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        return message
    }

    public func listMessages(threadID: String) throws -> [MessageRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, thread_id, role, content, reply_to_id, run_id, created_at
        FROM messages WHERE thread_id = ? ORDER BY created_at ASC;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        var items: [MessageRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let id = columnText(stmt, 0),
                let tid = columnText(stmt, 1),
                let rawRole = columnText(stmt, 2),
                let role = MessageRole(rawValue: rawRole),
                let content = columnText(stmt, 3),
                let createdAt = columnText(stmt, 6)
            else { continue }
            items.append(MessageRecord(
                id: id,
                threadID: tid,
                role: role,
                content: content,
                replyToID: columnText(stmt, 4),
                runID: columnText(stmt, 5),
                createdAt: parseDate(createdAt)
            ))
        }
        return items
    }

    public func insertRun(_ run: RunRecord) throws -> RunRecord {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO runs (id, thread_id, target_kind, target_id, status, exit_code, error_message, started_at, finished_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, run.id)
        bindText(stmt, 2, run.threadID)
        bindText(stmt, 3, run.targetKind)
        bindText(stmt, 4, run.targetID)
        bindText(stmt, 5, run.status.rawValue)
        if let code = run.exitCode {
            sqlite3_bind_int(stmt, 6, Int32(code))
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        bindOptionalText(stmt, 7, run.errorMessage)
        bindText(stmt, 8, formatDate(run.startedAt))
        bindOptionalText(stmt, 9, run.finishedAt.map(formatDate))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        return run
    }

    public func finishRun(id: String, status: RunStatus, exitCode: Int?, errorMessage: String?) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        UPDATE runs SET status = ?, exit_code = ?, error_message = ?, finished_at = ?
        WHERE id = ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, status.rawValue)
        if let code = exitCode {
            sqlite3_bind_int(stmt, 2, Int32(code))
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        bindOptionalText(stmt, 3, errorMessage)
        bindText(stmt, 4, formatDate(Date()))
        bindText(stmt, 5, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    // MARK: - API Bots

    public func createAPIBot(_ bot: APIBotRecord) throws -> APIBotRecord {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO api_bots (
            id, name, base_url, api_protocol, default_model, keychain_account, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, bot.id)
        bindText(stmt, 2, bot.name)
        bindText(stmt, 3, bot.baseURL)
        bindText(stmt, 4, bot.apiProtocol.rawValue)
        bindOptionalText(stmt, 5, bot.defaultModel)
        bindText(stmt, 6, bot.keychainAccount)
        bindText(stmt, 7, formatDate(bot.createdAt))
        bindText(stmt, 8, formatDate(bot.updatedAt))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        return bot
    }

    public func listAPIBots() throws -> [APIBotRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, name, base_url, api_protocol, default_model, keychain_account, created_at, updated_at
        FROM api_bots ORDER BY updated_at DESC;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var items: [APIBotRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let id = columnText(stmt, 0),
                let name = columnText(stmt, 1),
                let baseURL = columnText(stmt, 2),
                let rawProto = columnText(stmt, 3),
                let proto = APIBotProtocol(rawValue: rawProto),
                let keychainAccount = columnText(stmt, 5),
                let createdAt = columnText(stmt, 6),
                let updatedAt = columnText(stmt, 7)
            else { continue }
            items.append(APIBotRecord(
                id: id,
                name: name,
                baseURL: baseURL,
                apiProtocol: proto,
                defaultModel: columnText(stmt, 4),
                keychainAccount: keychainAccount,
                createdAt: parseDate(createdAt),
                updatedAt: parseDate(updatedAt)
            ))
        }
        return items
    }

    // MARK: - Plugin State

    public func getPluginState(pluginID: String) throws -> PluginStateRecord? {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "SELECT plugin_id, enabled, state_json, updated_at FROM plugin_state WHERE plugin_id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, pluginID)
        if sqlite3_step(stmt) == SQLITE_ROW,
           let pid = columnText(stmt, 0),
           let stateJSON = columnText(stmt, 2),
           let updatedAt = columnText(stmt, 3) {
            return PluginStateRecord(
                pluginID: pid,
                enabled: sqlite3_column_int(stmt, 1) != 0,
                stateJSON: stateJSON,
                updatedAt: parseDate(updatedAt)
            )
        }
        return nil
    }

    public func upsertPluginState(_ record: PluginStateRecord) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO plugin_state (plugin_id, enabled, state_json, updated_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(plugin_id) DO UPDATE SET
            enabled = excluded.enabled,
            state_json = excluded.state_json,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, record.pluginID)
        sqlite3_bind_int(stmt, 2, record.enabled ? 1 : 0)
        bindText(stmt, 3, record.stateJSON)
        bindText(stmt, 4, formatDate(record.updatedAt))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    // MARK: - Low-level Helpers

    private static func exec(_ db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(errMsg)
            throw SQLiteStoreError.executeFailed(msg)
        }
    }

    private func lastError(_ db: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(db))
    }

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String) {
        sqlite3_bind_text(stmt, idx, value, -1, sqliteTransient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func columnText(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: cStr)
    }

    private func formatDate(_ date: Date) -> String {
        date.formatted(isoFormatStyle)
    }

    private func parseDate(_ raw: String) -> Date {
        (try? Date(raw, strategy: isoFormatStyle))
            ?? (try? Date(raw, strategy: fallbackISOFormatStyle))
            ?? Date()
    }
}
