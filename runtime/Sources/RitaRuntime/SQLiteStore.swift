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
    private var isInsideStateTransaction: Bool = false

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

        CREATE TABLE IF NOT EXISTS message_recipients (
            message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
            participant_key TEXT NOT NULL,
            PRIMARY KEY (message_id, participant_key)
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

        CREATE TABLE IF NOT EXISTS workspace_state (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            revision INTEGER NOT NULL DEFAULT 1,
            payload_json TEXT NOT NULL DEFAULT '{}',
            undo_stack_json TEXT NOT NULL DEFAULT '[]',
            lease_holder TEXT,
            lease_expires_at TEXT,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS state_audit (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            revision INTEGER NOT NULL,
            actor TEXT NOT NULL,
            action TEXT NOT NULL,
            changed_fields_json TEXT NOT NULL DEFAULT '[]',
            patch_json TEXT NOT NULL DEFAULT '{}',
            created_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_threads_project_id ON threads(project_id, updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_messages_thread_id ON messages(thread_id, created_at ASC);
        CREATE INDEX IF NOT EXISTS idx_messages_history_page ON messages(thread_id, created_at DESC, id DESC);
        CREATE INDEX IF NOT EXISTS idx_active_runs ON runs(started_at DESC) WHERE status = 'running';
        CREATE INDEX IF NOT EXISTS idx_runs_thread_id ON runs(thread_id, started_at DESC);
        CREATE INDEX IF NOT EXISTS idx_attachments_message_id ON attachments(message_id);
        CREATE INDEX IF NOT EXISTS idx_state_audit_revision ON state_audit(revision DESC);
        PRAGMA user_version = 5;
        CREATE TABLE IF NOT EXISTS thread_sessions (
            thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
            participant_key TEXT NOT NULL,
            epoch INTEGER NOT NULL,
            session_id TEXT NOT NULL,
            state TEXT NOT NULL,
            turn_count INTEGER NOT NULL DEFAULT 0,
            started_at TEXT NOT NULL,
            last_active_at TEXT NOT NULL,
            workspace_fingerprint TEXT NOT NULL,
            last_synced_message_id TEXT,
            retire_reason TEXT,
            PRIMARY KEY (thread_id, participant_key, epoch)
        );
        CREATE UNIQUE INDEX IF NOT EXISTS ux_active_session
            ON thread_sessions(thread_id, participant_key) WHERE state = 'active';
        CREATE TABLE IF NOT EXISTS bots (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            avatar_key TEXT,
            purpose TEXT NOT NULL,
            engine_id TEXT,
            api_bot_id TEXT,
            home_path TEXT NOT NULL,
            permission_mode TEXT NOT NULL DEFAULT 'ask',
            enabled INTEGER NOT NULL DEFAULT 1,
            rules_checksum TEXT,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS bot_items (
            id TEXT PRIMARY KEY,
            bot_id TEXT,
            thread_id TEXT,
            title TEXT NOT NULL,
            question TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'pending',
            resolution TEXT,
            created_at TEXT NOT NULL,
            resolved_at TEXT
        );
        CREATE TABLE IF NOT EXISTS bot_schedules (
            id TEXT PRIMARY KEY,
            bot_id TEXT NOT NULL,
            project_id TEXT,
            name TEXT NOT NULL,
            interval_seconds INTEGER NOT NULL,
            prompt TEXT NOT NULL,
            enabled INTEGER NOT NULL DEFAULT 1,
            last_run_at TEXT,
            next_run_at TEXT
        );
        CREATE TABLE IF NOT EXISTS relay_runs (
            id TEXT PRIMARY KEY,
            thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
            project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
            goal TEXT NOT NULL,
            participants_json TEXT NOT NULL,
            status TEXT NOT NULL,
            current_round INTEGER NOT NULL DEFAULT 0,
            max_rounds INTEGER NOT NULL DEFAULT 6,
            active_participant_key TEXT,
            worktree_path TEXT,
            branch_name TEXT,
            generation INTEGER NOT NULL DEFAULT 1,
            progress_hash TEXT,
            no_progress_streak INTEGER NOT NULL DEFAULT 0,
            last_handoff_reason TEXT,
            stop_reason TEXT,
            heartbeat_at TEXT NOT NULL,
            round_deadline_at TEXT,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );
        CREATE UNIQUE INDEX IF NOT EXISTS ux_active_relay_per_thread
            ON relay_runs(thread_id) WHERE status = 'running';
        CREATE INDEX IF NOT EXISTS ix_aborted_relay_workspace
            ON relay_runs(thread_id, worktree_path) WHERE status = 'aborted' AND stop_reason = 'human_interrupt';
        CREATE TABLE IF NOT EXISTS pipeline_runs (
            id TEXT PRIMARY KEY,
            thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
            repo_path TEXT,
            name TEXT NOT NULL,
            status TEXT NOT NULL,
            current_step_index INTEGER NOT NULL DEFAULT 0,
            total_steps INTEGER NOT NULL,
            current_step_id TEXT,
            worktree_path TEXT,
            branch_name TEXT,
            last_output TEXT NOT NULL DEFAULT '',
            spec_json TEXT NOT NULL,
            error_message TEXT,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );
        CREATE UNIQUE INDEX IF NOT EXISTS ux_active_pipeline_per_thread
            ON pipeline_runs(thread_id) WHERE status = 'running';
        """
        try exec(db, sql: schemaSQL)

        // Build once for existing databases. The triggers also cover writes from older clients.
        var check: OpaquePointer?
        defer { sqlite3_finalize(check) }
        let lookup = "SELECT 1 FROM sqlite_master WHERE type='table' AND name='member_history'"
        guard sqlite3_prepare_v2(db, lookup, -1, &check, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        let step = sqlite3_step(check)
        sqlite3_reset(check)
        guard step == SQLITE_ROW || step == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
        if step == SQLITE_DONE {
            try exec(db, sql: """
            BEGIN IMMEDIATE;
            CREATE TABLE IF NOT EXISTS member_history (
                thread_id TEXT NOT NULL, participant_key TEXT NOT NULL, created_at TEXT NOT NULL,
                message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
                PRIMARY KEY(thread_id, participant_key, created_at, message_id)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS idx_member_history_message ON member_history(message_id);
            CREATE TRIGGER IF NOT EXISTS history_recipient AFTER INSERT ON message_recipients BEGIN
                INSERT OR IGNORE INTO member_history
                SELECT thread_id,NEW.participant_key,created_at,id FROM messages WHERE id=NEW.message_id AND role='user';
            END;
            CREATE TRIGGER IF NOT EXISTS history_answer AFTER INSERT ON messages WHEN NEW.role='assistant' BEGIN
                INSERT OR IGNORE INTO member_history
                SELECT NEW.thread_id,CASE target_kind WHEN 'engine' THEN 'engine:' WHEN 'api_bot' THEN 'api:' END || target_id,NEW.created_at,NEW.id
                FROM runs WHERE id=NEW.run_id AND thread_id=NEW.thread_id;
            END;
            INSERT OR IGNORE INTO member_history
                SELECT m.thread_id,mr.participant_key,m.created_at,m.id FROM message_recipients mr
                JOIN messages m ON m.id=mr.message_id WHERE m.role='user';
            INSERT OR IGNORE INTO member_history
                SELECT m.thread_id,CASE r.target_kind WHEN 'engine' THEN 'engine:' WHEN 'api_bot' THEN 'api:' END || r.target_id,m.created_at,m.id
                FROM messages m JOIN runs r ON r.id=m.run_id AND m.thread_id=r.thread_id WHERE m.role='assistant';
            COMMIT;
            """)
        }
        // Idempotent column migrations for existing databases
        for alterSQL in [
            "ALTER TABLE threads ADD COLUMN session_bindings_json TEXT NOT NULL DEFAULT '{}';",
            "ALTER TABLE messages ADD COLUMN workbuddy_credits REAL;",
            "ALTER TABLE runs ADD COLUMN owner_pid INTEGER;",
            "ALTER TABLE threads ADD COLUMN bot_id TEXT;",
            "ALTER TABLE workspace_state ADD COLUMN lease_holder TEXT;",
            "ALTER TABLE workspace_state ADD COLUMN lease_expires_at TEXT;"
        ] {
            var errMsg: UnsafeMutablePointer<CChar>?
            _ = sqlite3_exec(db, alterSQL, nil, nil, &errMsg)
            if let errMsg { sqlite3_free(errMsg) }
        }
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

    public func createProject(_ project: ProjectRecord, actor: String = "human") throws -> ProjectRecord {
        return try withDirectWriteTransaction { db, shouldBump in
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
            // Fetch back persisted row so ON CONFLICT(root_path) returns the real DB id, never a ghost id
            let actual = try fetchProjectByRootPath(db, rootPath: project.rootPath) ?? project
            if shouldBump {
                try bumpRevisionLocked(db, actor: actor, action: "create_project", fields: ["projects.\(actual.id)"])
            }
            return actual
        }
    }

    private func fetchProjectByRootPath(_ db: OpaquePointer, rootPath: String) throws -> ProjectRecord? {
        let sql = "SELECT id, name, root_path, default_branch, created_at, updated_at FROM projects WHERE root_path = ? LIMIT 1;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, rootPath)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let id = columnText(stmt, 0),
              let name = columnText(stmt, 1),
              let rp = columnText(stmt, 2),
              let createdAt = columnText(stmt, 4),
              let updatedAt = columnText(stmt, 5) else {
            return nil
        }
        return ProjectRecord(
            id: id,
            name: name,
            rootPath: rp,
            defaultBranch: columnText(stmt, 3),
            createdAt: parseDate(createdAt),
            updatedAt: parseDate(updatedAt)
        )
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

    public func deleteProject(id: String, actor: String = "human") throws {
        try withDirectWriteTransaction { db, shouldBump in
            let sql = "DELETE FROM projects WHERE id = ?;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.prepareFailed(lastError(db))
            }
            bindText(stmt, 1, id)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw SQLiteStoreError.stepFailed(lastError(db))
            }
            if shouldBump && sqlite3_changes(db) > 0 {
                try bumpRevisionLocked(db, actor: actor, action: "delete_project", fields: ["projects.\(id)"])
            }
        }
    }

    // MARK: - Threads

    public func createThread(_ thread: ThreadRecord, actor: String = "human", members: [EngineID] = []) throws -> ThreadRecord {
        return try withDirectWriteTransaction { db, shouldBump in
            // Auto-seed unprobed engine placeholder in `agents` so createThread never hits a raw FK error
            if let eng = thread.engineID {
                let seedSQL = """
                INSERT OR IGNORE INTO agents (id, display_name, status, probed_at)
                VALUES (?, ?, ?, ?);
                """
                var seedStmt: OpaquePointer?
                defer { sqlite3_finalize(seedStmt) }
                if sqlite3_prepare_v2(db, seedSQL, -1, &seedStmt, nil) == SQLITE_OK {
                    bindText(seedStmt, 1, eng.rawValue)
                    bindText(seedStmt, 2, eng.displayName)
                    bindText(seedStmt, 3, EngineHealthStatus.notInstalled.rawValue)
                    bindText(seedStmt, 4, formatDate(Date()))
                    _ = sqlite3_step(seedStmt)
                }
            }
            let sql = """
            INSERT INTO threads (id, project_id, title, engine_id, api_bot_id, bot_id, worktree_path, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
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
            bindOptionalText(stmt, 6, thread.botID)
            bindOptionalText(stmt, 7, thread.worktreePath)
            bindText(stmt, 8, formatDate(thread.createdAt))
            bindText(stmt, 9, formatDate(thread.updatedAt))
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw SQLiteStoreError.stepFailed(lastError(db))
            }
            if shouldBump {
                var fields = ["threads.\(thread.id)"]
                if !members.isEmpty { fields.append("thread_participants") }
                try bumpRevisionLocked(db, actor: actor, action: "create_thread", fields: fields) { payload in
                    if !members.isEmpty {
                        payload.threadParticipants[thread.id] = members.map(\.rawValue)
                    }
                }
            }
            return thread
        }
    }

    public func listThreads(projectID: String? = nil, threadID: String? = nil) throws -> [ThreadRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        var sql = """
        SELECT id, project_id, title, engine_id, api_bot_id, bot_id,
               CASE WHEN worktree_path IS NOT NULL AND EXISTS (
                   SELECT 1 FROM relay_runs r WHERE r.thread_id = threads.id
                     AND r.worktree_path = threads.worktree_path AND r.status = 'aborted'
                     AND r.stop_reason = 'human_interrupt'
               ) THEN NULL ELSE worktree_path END,
               created_at, updated_at
        FROM threads WHERE 1
        """
        if projectID != nil { sql += " AND project_id = ?1" }
        if threadID != nil { sql += " AND id = ?2" }
        sql += " ORDER BY updated_at DESC"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        if let projectID { bindText(stmt, 1, projectID) }
        if let threadID { bindText(stmt, 2, threadID) }
        var items: [ThreadRecord] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw SQLiteStoreError.stepFailed(lastError(db)) }
            guard
                let id = columnText(stmt, 0),
                let pid = columnText(stmt, 1),
                let title = columnText(stmt, 2),
                let createdAt = columnText(stmt, 7),
                let updatedAt = columnText(stmt, 8)
            else { continue }
            items.append(ThreadRecord(
                id: id,
                projectID: pid,
                title: title,
                engineID: columnText(stmt, 3).flatMap(EngineID.init(rawValue:)),
                apiBotID: columnText(stmt, 4),
                botID: columnText(stmt, 5),
                worktreePath: columnText(stmt, 6),
                createdAt: parseDate(createdAt),
                updatedAt: parseDate(updatedAt)
            ))
        }
        return items
    }

    public func renameThread(id: String, title: String, actor: String = "human") throws {
        try withDirectWriteTransaction { db, shouldBump in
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
            if shouldBump && sqlite3_changes(db) > 0 {
                try bumpRevisionLocked(db, actor: actor, action: "rename_thread", fields: ["threads.\(id).title"])
            }
        }
    }

    public func deleteThread(id: String, actor: String = "human") throws {
        try withDirectWriteTransaction { db, shouldBump in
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
            if shouldBump && sqlite3_changes(db) > 0 {
                try bumpRevisionLocked(db, actor: actor, action: "delete_thread", fields: ["threads.\(id)"])
            }
        }
    }

    public func clearMessages(threadID: String) throws {
        try withDirectWriteTransaction { db, _ in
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
            try retireAllActiveThreadSessions(threadID: threadID, reason: .manual, now: Date())
        }
    }

    // MARK: - Normalized Thread Sessions (`thread_sessions` + partial unique index `ux_active_session`)

    public func activeThreadSession(threadID: String, participantKey: String) throws -> ThreadSessionRecord? {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT thread_id, participant_key, epoch, session_id, state, turn_count,
               started_at, last_active_at, workspace_fingerprint, last_synced_message_id, retire_reason
        FROM thread_sessions
        WHERE thread_id = ? AND participant_key = ? AND state = 'active'
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        bindText(stmt, 2, participantKey)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return decodeThreadSessionRow(stmt)
        }
        return nil
    }

    public func latestRetiredSession(
        threadID: String,
        participantKey: String,
        matchingFingerprint: String
    ) throws -> ThreadSessionRecord? {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT thread_id, participant_key, epoch, session_id, state, turn_count,
               started_at, last_active_at, workspace_fingerprint, last_synced_message_id, retire_reason
        FROM thread_sessions
        WHERE thread_id = ? AND participant_key = ? AND state = 'retired' AND workspace_fingerprint = ?
        ORDER BY last_active_at DESC, epoch DESC
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        bindText(stmt, 2, participantKey)
        bindText(stmt, 3, matchingFingerprint)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return decodeThreadSessionRow(stmt)
        }
        return nil
    }

    public func listThreadSessions(threadID: String, participantKey: String? = nil) throws -> [ThreadSessionRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql: String
        if participantKey != nil {
            sql = """
            SELECT thread_id, participant_key, epoch, session_id, state, turn_count,
                   started_at, last_active_at, workspace_fingerprint, last_synced_message_id, retire_reason
            FROM thread_sessions
            WHERE thread_id = ? AND participant_key = ?
            ORDER BY epoch ASC;
            """
        } else {
            sql = """
            SELECT thread_id, participant_key, epoch, session_id, state, turn_count,
                   started_at, last_active_at, workspace_fingerprint, last_synced_message_id, retire_reason
            FROM thread_sessions
            WHERE thread_id = ?
            ORDER BY participant_key ASC, epoch ASC;
            """
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        if let participantKey { bindText(stmt, 2, participantKey) }
        var items: [ThreadSessionRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = decodeThreadSessionRow(stmt) {
                items.append(rec)
            }
        }
        return items
    }

    /// Raw insert enforcing SQLite's `ux_active_session` partial unique index (at most 1 active session per `(thread_id, participant_key)`).
    public func insertThreadSession(_ record: ThreadSessionRecord) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO thread_sessions (
            thread_id, participant_key, epoch, session_id, state, turn_count,
            started_at, last_active_at, workspace_fingerprint, last_synced_message_id, retire_reason
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, record.threadID)
        bindText(stmt, 2, record.participantKey)
        sqlite3_bind_int(stmt, 3, Int32(record.epoch))
        bindText(stmt, 4, record.sessionID)
        bindText(stmt, 5, record.state.rawValue)
        sqlite3_bind_int(stmt, 6, Int32(record.turnCount))
        bindText(stmt, 7, formatDate(record.startedAt))
        bindText(stmt, 8, formatDate(record.lastActiveAt))
        bindText(stmt, 9, record.workspaceFingerprint)
        bindOptionalText(stmt, 10, record.lastSyncedMessageID)
        bindOptionalText(stmt, 11, record.retireReason?.rawValue)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    public func retireActiveThreadSession(
        threadID: String,
        participantKey: String,
        reason: SessionRetireReason,
        now: Date = Date()
    ) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        UPDATE thread_sessions
        SET state = 'retired', retire_reason = ?, last_active_at = ?
        WHERE thread_id = ? AND participant_key = ? AND state = 'active';
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, reason.rawValue)
        bindText(stmt, 2, formatDate(now))
        bindText(stmt, 3, threadID)
        bindText(stmt, 4, participantKey)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    private func retireAllActiveThreadSessions(threadID: String, reason: SessionRetireReason, now: Date) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        UPDATE thread_sessions
        SET state = 'retired', retire_reason = ?, last_active_at = ?
        WHERE thread_id = ? AND (state = 'active' OR retire_reason = 'drift');
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, reason.rawValue)
        bindText(stmt, 2, formatDate(now))
        bindText(stmt, 3, threadID)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    /// Atomically retires any current active session (if present) and revives the specified retired epoch.
    public func reviveRetiredThreadSession(
        threadID: String,
        participantKey: String,
        epoch: Int,
        now: Date = Date()
    ) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            try retireActiveThreadSession(threadID: threadID, participantKey: participantKey, reason: .drift, now: now)
            let sql = """
            UPDATE thread_sessions
            SET state = 'active', retire_reason = NULL, last_active_at = ?
            WHERE thread_id = ? AND participant_key = ? AND epoch = ?;
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.prepareFailed(lastError(db))
            }
            bindText(stmt, 1, formatDate(now))
            bindText(stmt, 2, threadID)
            bindText(stmt, 3, participantKey)
            sqlite3_bind_int(stmt, 4, Int32(epoch))
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw SQLiteStoreError.stepFailed(lastError(db))
            }
            try Self.exec(db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Atomically records a completed turn on `thread_sessions`, retiring any older active epoch if `epoch` changed.
    public func recordThreadSessionTurn(
        threadID: String,
        participantKey: String,
        epoch: Int,
        sessionID: String,
        workspaceFingerprint: String,
        lastSyncedMessageID: String?,
        retirePreviousReason: SessionRetireReason? = nil,
        now: Date = Date()
    ) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            let currentActive = try activeThreadSession(threadID: threadID, participantKey: participantKey)
            if let currentActive, currentActive.epoch == epoch {
                let sql = """
                UPDATE thread_sessions
                SET session_id = ?, turn_count = turn_count + 1, last_active_at = ?,
                    workspace_fingerprint = ?, last_synced_message_id = COALESCE(?, last_synced_message_id)
                WHERE thread_id = ? AND participant_key = ? AND epoch = ?;
                """
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw SQLiteStoreError.prepareFailed(lastError(db))
                }
                bindText(stmt, 1, sessionID)
                bindText(stmt, 2, formatDate(now))
                bindText(stmt, 3, workspaceFingerprint)
                bindOptionalText(stmt, 4, lastSyncedMessageID)
                bindText(stmt, 5, threadID)
                bindText(stmt, 6, participantKey)
                sqlite3_bind_int(stmt, 7, Int32(epoch))
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw SQLiteStoreError.stepFailed(lastError(db))
                }
            } else {
                if currentActive != nil {
                    try retireActiveThreadSession(
                        threadID: threadID,
                        participantKey: participantKey,
                        reason: retirePreviousReason ?? .manual,
                        now: now
                    )
                }
                // A reset or branch revival can leave newer, retired epochs in this thread.
                var latest: OpaquePointer?
                defer { sqlite3_finalize(latest) }
                let query = "SELECT COALESCE(MAX(epoch), 0) FROM thread_sessions WHERE thread_id = ? AND participant_key = ?"
                guard sqlite3_prepare_v2(db, query, -1, &latest, nil) == SQLITE_OK else {
                    throw SQLiteStoreError.prepareFailed(lastError(db))
                }
                bindText(latest, 1, threadID)
                bindText(latest, 2, participantKey)
                guard sqlite3_step(latest) == SQLITE_ROW else { throw SQLiteStoreError.stepFailed(lastError(db)) }
                let nextEpoch = max(epoch, Int(sqlite3_column_int(latest, 0)) + 1)
                let nextRec = ThreadSessionRecord(
                    threadID: threadID,
                    participantKey: participantKey,
                    epoch: nextEpoch,
                    sessionID: sessionID,
                    state: .active,
                    turnCount: 1,
                    startedAt: now,
                    lastActiveAt: now,
                    workspaceFingerprint: workspaceFingerprint,
                    lastSyncedMessageID: lastSyncedMessageID,
                    retireReason: nil
                )
                try insertThreadSession(nextRec)
            }
            try Self.exec(db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    private func decodeThreadSessionRow(_ stmt: OpaquePointer?) -> ThreadSessionRecord? {
        guard let threadID = columnText(stmt, 0),
              let participantKey = columnText(stmt, 1),
              let sessionID = columnText(stmt, 3),
              let stateRaw = columnText(stmt, 4),
              let state = SessionState(rawValue: stateRaw),
              let startedAtStr = columnText(stmt, 6),
              let lastActiveStr = columnText(stmt, 7),
              let fingerprint = columnText(stmt, 8) else {
            return nil
        }
        return ThreadSessionRecord(
            threadID: threadID,
            participantKey: participantKey,
            epoch: Int(sqlite3_column_int(stmt, 2)),
            sessionID: sessionID,
            state: state,
            turnCount: Int(sqlite3_column_int(stmt, 5)),
            startedAt: parseDate(startedAtStr),
            lastActiveAt: parseDate(lastActiveStr),
            workspaceFingerprint: fingerprint,
            lastSyncedMessageID: columnText(stmt, 9),
            retireReason: columnText(stmt, 10).flatMap(SessionRetireReason.init(rawValue:))
        )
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
        try withDirectWriteTransaction { _, _ in
            var map = try getSessionBindings(threadID: threadID)
            map[binding.participantKey] = binding
            try saveSessionBindings(threadID: threadID, bindings: map)
        }
    }

    public func removeSessionBinding(threadID: String, participantKey: String, expected: ThreadSessionBinding? = nil) throws {
        try withDirectWriteTransaction { _, _ in
            var map = try getSessionBindings(threadID: threadID)
            if let expected, map[participantKey] != expected { return }
            map.removeValue(forKey: participantKey)
            try saveSessionBindings(threadID: threadID, bindings: map)
        }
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

    public func startTurn(message: MessageRecord, run: RunRecord) throws {
        try startTurn(message: message, runs: [run])
    }

    public func startTurn(message: MessageRecord, runs: [RunRecord]) throws {
        guard !runs.isEmpty, runs.allSatisfy({ $0.threadID == message.threadID }) else {
            throw SQLiteStoreError.executeFailed("Invalid turn participants")
        }
        try withDirectWriteTransaction { _, _ in
            let keys = runs.map { ($0.targetKind == "api_bot" ? "api:" : "engine:") + $0.targetID }
            // This transaction rolls back the message, recipients and every run together.
            _ = try insertMessage(message, recipients: keys, needsSavepoint: false)
            for run in runs { _ = try insertRun(run) }
        }
    }

    public func insertMessage(_ message: MessageRecord, recipients: [String] = []) throws -> MessageRecord {
        try insertMessage(message, recipients: recipients, needsSavepoint: !message.attachmentPaths.isEmpty || !recipients.isEmpty)
    }

    private func insertMessage(_ message: MessageRecord, recipients: [String], needsSavepoint: Bool) throws -> MessageRecord {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        if needsSavepoint { try Self.exec(db, sql: "SAVEPOINT message_files") }
        var committed = false
        defer {
            if needsSavepoint && !committed {
                try? Self.exec(db, sql: "ROLLBACK TO message_files; RELEASE message_files")
            }
        }
        let sql = """
        INSERT INTO messages (id, thread_id, role, content, reply_to_id, run_id, created_at, workbuddy_credits)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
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
        if let credits = message.workBuddyCredits { sqlite3_bind_double(stmt, 8, credits) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        if !recipients.isEmpty {
            var recipient: OpaquePointer?
            defer { sqlite3_finalize(recipient) }
            guard sqlite3_prepare_v2(db, "INSERT INTO message_recipients VALUES (?, ?)", -1, &recipient, nil) == SQLITE_OK else {
                throw SQLiteStoreError.prepareFailed(lastError(db))
            }
            bindText(recipient, 1, message.id)
            for key in Set(recipients) {
                sqlite3_reset(recipient)
                bindText(recipient, 2, key)
                guard sqlite3_step(recipient) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastError(db)) }
            }
        }
        if !message.attachmentPaths.isEmpty {
            let insert = """
            INSERT INTO attachments (id,message_id,file_name,file_path,mime_type,byte_size,created_at)
            VALUES (?,?,?,?,'application/octet-stream',?,?)
            """
            var file: OpaquePointer?
            defer { sqlite3_finalize(file) }
            guard sqlite3_prepare_v2(db, insert, -1, &file, nil) == SQLITE_OK else {
                throw SQLiteStoreError.prepareFailed(lastError(db))
            }
            for path in message.attachmentPaths {
                sqlite3_reset(file)
                bindText(file, 1, UUID().uuidString)
                bindText(file, 2, message.id)
                bindText(file, 3, (path as NSString).lastPathComponent)
                bindText(file, 4, path)
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                sqlite3_bind_int64(file, 5, (attrs?[.size] as? NSNumber)?.int64Value ?? 0)
                bindText(file, 6, formatDate(message.createdAt))
                guard sqlite3_step(file) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastError(db)) }
            }
        }
        if needsSavepoint {
            try Self.exec(db, sql: "RELEASE message_files")
            committed = true
        }
        return message
    }

    // Separate WAL reader so a missing keyword cannot stall streaming writes on the store actor.
    public nonisolated func searchMessages(_ query: String) async throws -> [(threadID: String, id: String, snippet: String)] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let worker = Task.detached(priority: .userInitiated) { [path] in
            var reader: OpaquePointer?
            defer { sqlite3_close(reader) }
            guard sqlite3_open_v2(path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                throw SQLiteStoreError.openFailed("History")
            }
            sqlite3_progress_handler(reader, 1000, { _ in Task.isCancelled ? 1 : 0 }, nil)
            let sql = """
            WITH matching_files AS (
                SELECT message_id, min(file_name) AS name FROM attachments
                WHERE instr(lower(file_name),lower(?1)) > 0 GROUP BY message_id
            )
            SELECT m.thread_id, m.id, coalesce(f.name, substr(m.content, max(1, instr(lower(m.content),lower(?1))-18), 90))
            FROM messages m LEFT JOIN matching_files f ON f.message_id = m.id
            WHERE m.role IN ('user','assistant') AND (f.name IS NOT NULL OR instr(lower(m.content),lower(?1)) > 0)
            ORDER BY m.created_at DESC, m.id DESC LIMIT 30
            """
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(reader, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw SQLiteStoreError.prepareFailed(String(cString: sqlite3_errmsg(reader)))
            }
            sqlite3_bind_text(stmt, 1, term, -1, sqliteTransient)
            var matches: [(String, String, String)] = []
            while true {
                try Task.checkCancellation()
                switch sqlite3_step(stmt) {
                case SQLITE_DONE: return matches
                case SQLITE_ROW:
                    matches.append((String(cString: sqlite3_column_text(stmt, 0)),
                                    String(cString: sqlite3_column_text(stmt, 1)),
                                    String(cString: sqlite3_column_text(stmt, 2))))
                default: throw SQLiteStoreError.stepFailed(String(cString: sqlite3_errmsg(reader)))
                }
            }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    public func preferredModel(thread: ThreadRecord, participant: String) throws -> String? {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        guard participant != "engine:dsh" else { return nil }
        let sql = """
        SELECT value FROM workspace_state, json_each(payload_json, '$.project_models')
        WHERE workspace_state.id = 1 AND key IN (?1, ?2) AND type = 'text' AND value != ''
        ORDER BY key = ?1 DESC LIMIT 1
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, "thread:\(thread.id)::\(participant)")
        bindText(stmt, 2, "\(thread.projectID)::\(participant)")
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW: return columnText(stmt, 0)
        default: throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    public func chatHistory(threadID: String, participant: String? = nil) throws -> [ChatHistoryItem] {
        try historySnapshot(threadID: threadID, participants: [participant])[0]
    }

    // One SQLite snapshot and prepared query per send. Keep recipient filters and byte budgets separate.
    public func chatHistories(threadID: String, participants: [String]) throws -> [String: [ChatHistoryItem]] {
        let keys = Array(Set(participants))
        let pages = try historySnapshot(threadID: threadID, participants: keys)
        return Dictionary(uniqueKeysWithValues: zip(keys, pages))
    }

    private func historySnapshot(threadID: String, participants: [String?]) throws -> [[ChatHistoryItem]] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        guard !participants.isEmpty else { return [] }
        // A participant lookup visits only its own entries, newest first. Keep the
        // source predicates below authoritative for cancelled runs and visibility.
        let scoped = participants[0] != nil
        let source = scoped ? "member_history h CROSS JOIN messages m ON m.id = h.message_id" : "messages m"
        let scope = scoped ? "h.thread_id = ?1 AND h.participant_key = ?2 AND" : ""
        let order = scoped ? "h.created_at DESC, h.message_id DESC" : "m.created_at DESC, m.id DESC"
        let sql = """
        SELECT m.id, m.role, r.target_kind, r.target_id,
               CASE WHEN r.status = 'cancelled' THEN NULL ELSE substr(CAST(m.content AS BLOB), 1, 16385) END
        FROM \(source) LEFT JOIN runs r ON r.id = m.run_id AND r.thread_id = m.thread_id
        WHERE \(scope) m.thread_id = ?1 AND m.role IN ('user','assistant') AND m.content != ''
          AND (m.run_id IS NULL OR r.status IN ('completed','cancelled'))
          AND (?2 IS NULL OR
              (m.role = 'user' AND EXISTS (SELECT 1 FROM message_recipients mr WHERE mr.message_id = m.id AND mr.participant_key = ?2))
              OR (m.role = 'assistant' AND CASE r.target_kind WHEN 'engine' THEN 'engine:' WHEN 'api_bot' THEN 'api:' END || r.target_id = ?2))
        ORDER BY \(order) LIMIT 8
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        try Self.exec(db, sql: "SAVEPOINT room_history")
        defer { try? Self.exec(db, sql: "RELEASE room_history") }
        return try participants.map { participant in
            defer { sqlite3_reset(stmt) }
            bindOptionalText(stmt, 2, participant)
            return try historyPage(stmt, db: db)
        }
    }

    private func historyPage(_ stmt: OpaquePointer?, db: OpaquePointer) throws -> [ChatHistoryItem] {
        var items: [ChatHistoryItem] = []
        var remaining = 16384
        while remaining > 0 {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let id = columnText(stmt, 0), let raw = columnText(stmt, 1),
                  let role = MessageRole(rawValue: raw) else {
                throw SQLiteStoreError.stepFailed(lastError(db))
            }
            // Retain cancelled IDs as sync boundaries without replaying incomplete replies.
            guard let data = sqlite3_column_blob(stmt, 4) else {
                items.append(ChatHistoryItem(id: id, role: role, author: "", content: ""))
                continue
            }
            let bytes = UnsafeRawBufferPointer(start: data, count: Int(sqlite3_column_bytes(stmt, 4)))
            let content = ChatHistoryItem.clip(bytes, limit: remaining)
            guard !content.isEmpty else { break }
            let engine = columnText(stmt, 2) == "engine" ? columnText(stmt, 3).flatMap(EngineID.init(rawValue:)) : nil
            let author = role == .user ? "用户" : engine?.displayName ?? "Agent"
            items.append(ChatHistoryItem(id: id, role: role, author: author, content: content))
            remaining -= content.utf8.count
        }
        return items.reversed()
    }

    private static let messageQuery = """
    SELECT m.id, m.thread_id, m.role, m.content, m.reply_to_id, m.run_id, m.created_at,
           CASE r.target_kind WHEN 'engine' THEN 'engine:' WHEN 'api_bot' THEN 'api:' END || r.target_id,
           CASE WHEN m.role = 'user' THEN (SELECT json_group_array(file_path) FROM
               (SELECT file_path FROM attachments WHERE message_id = m.id ORDER BY rowid)) END,
           CASE WHEN r.status = 'failed' THEN r.error_message END, m.workbuddy_credits
    FROM messages m LEFT JOIN runs r ON r.id = m.run_id AND r.thread_id = m.thread_id AND m.role = 'assistant'
    """

    /// Reads the most recent messages without decoding the entire thread.
    /// `before` is an exclusive, stable cursor over `(created_at, id)`.
    public func listMessagePage(
        threadID: String,
        limit: Int = 160,
        before: MessageHistoryCursor? = nil
    ) throws -> MessageHistoryPage {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let pageSize = max(1, min(1000, limit))
        let predicate: String
        if before == nil {
            predicate = "m.thread_id = ?"
        } else {
            predicate = "m.thread_id = ? AND (created_at < ? OR (created_at = ? AND m.id < ?))"
        }
        let sql = """
        \(Self.messageQuery) WHERE \(predicate)
        ORDER BY m.created_at DESC, m.id DESC LIMIT ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        if let before {
            let timestamp = formatDate(before.createdAt)
            bindText(stmt, 2, timestamp)
            bindText(stmt, 3, timestamp)
            bindText(stmt, 4, before.id)
        }
        sqlite3_bind_int(stmt, before == nil ? 2 : 5, Int32(pageSize + 1))

        var items: [MessageRecord] = []
        while true {
            let stepResult = sqlite3_step(stmt)
            if stepResult == SQLITE_DONE { break }
            guard stepResult == SQLITE_ROW else {
                throw SQLiteStoreError.stepFailed(lastError(db))
            }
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
                authorKey: columnText(stmt, 7),
                attachmentPaths: columnText(stmt, 8).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? [],
                runError: columnText(stmt, 9),
                workBuddyCredits: sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 10),
                createdAt: parseDate(createdAt)
            ))
        }
        let hasOlder = items.count > pageSize
        if hasOlder { items.removeLast() }
        items.reverse()
        let cursor = hasOlder ? items.first.map { MessageHistoryCursor(createdAt: $0.createdAt, id: $0.id) } : nil
        return MessageHistoryPage(messages: items, olderCursor: cursor)
    }

    public func listMessages(threadID: String) throws -> [MessageRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        \(Self.messageQuery) WHERE m.thread_id = ? ORDER BY m.created_at ASC, m.id ASC;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        var items: [MessageRecord] = []
        while true {
            let stepResult = sqlite3_step(stmt)
            if stepResult == SQLITE_DONE { break }
            guard stepResult == SQLITE_ROW else {
                throw SQLiteStoreError.stepFailed(lastError(db))
            }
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
                authorKey: columnText(stmt, 7),
                attachmentPaths: columnText(stmt, 8).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? [],
                runError: columnText(stmt, 9),
                workBuddyCredits: sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 10),
                createdAt: parseDate(createdAt)
            ))
        }
        return items
    }

    // Never infer death from a slow request or EPERM. Older clients had no owner marker.
    @discardableResult
    func recoverOrphanRuns(now: Date = Date(), gone: @Sendable (Int32) -> Bool = { kill($0, 0) == -1 && errno == ESRCH }) throws -> Int {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        var stmt: OpaquePointer?
        let sql = "SELECT DISTINCT owner_pid FROM runs WHERE status = 'running' AND finished_at IS NULL"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var dead: [Int32] = []
        var legacy = false
        while sqlite3_step(stmt) == SQLITE_ROW {
            let pid = sqlite3_column_int(stmt, 0)
            if pid > 0 && gone(pid) { dead.append(pid) }
            if pid == 0 { legacy = true }
        }
        sqlite3_finalize(stmt)
        guard legacy || !dead.isEmpty else { return 0 }
        let update = """
        UPDATE runs SET status='cancelled', exit_code=130, finished_at=?, error_message='运行进程已中断'
        WHERE status='running' AND finished_at IS NULL AND
        (owner_pid IN (\(dead.map(String.init).joined(separator: ","))) OR (owner_pid IS NULL AND started_at < ?))
        """
        guard sqlite3_prepare_v2(db, update, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, formatDate(now))
        bindText(stmt, 2, formatDate(now.addingTimeInterval(-86400)))
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastError(db)) }
        return Int(sqlite3_changes(db))
    }

    /// Small cross-process snapshot. Never read message bodies or tool arguments.
    public func runningMembers(since: Date) throws -> [String: Set<String>] {
        try recoverOrphanRuns()
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT thread_id, CASE target_kind WHEN 'engine' THEN 'engine:' WHEN 'api_bot' THEN 'api:' END || target_id
        FROM runs WHERE status = 'running' AND finished_at IS NULL AND started_at >= ?
        ORDER BY started_at DESC LIMIT 100
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, formatDate(since))
        var result: [String: Set<String>] = [:]
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw SQLiteStoreError.stepFailed(lastError(db)) }
            if let thread = columnText(stmt, 0), let member = columnText(stmt, 1) {
                result[thread, default: []].insert(member)
            }
        }
    }

    public func insertRun(_ run: RunRecord) throws -> RunRecord {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO runs (id, thread_id, target_kind, target_id, status, exit_code, error_message, started_at, finished_at, owner_pid)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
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
        if run.status == .running { sqlite3_bind_int(stmt, 10, getpid()) }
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

    public func listRuns(threadID: String) throws -> [RunRecord] {
        try queryRuns(threadID: threadID, latestOnly: false)
    }

    public func latestRun(threadID: String) throws -> RunRecord? {
        try queryRuns(threadID: threadID, latestOnly: true).first
    }

    private func queryRuns(threadID: String, latestOnly: Bool) throws -> [RunRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, thread_id, target_kind, target_id, status, exit_code, error_message, started_at, finished_at
        FROM runs WHERE thread_id = ?
        ORDER BY \(latestOnly ? "started_at DESC, rowid DESC LIMIT 1" : "started_at ASC, rowid ASC");
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        var result: [RunRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = columnText(stmt, 0) ?? ""
            let tID = columnText(stmt, 1) ?? ""
            let kind = columnText(stmt, 2) ?? "engine"
            let targetID = columnText(stmt, 3) ?? ""
            let status = RunStatus(rawValue: columnText(stmt, 4) ?? "") ?? .completed
            let exitCode: Int? = sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 5))
            let errMsg = columnText(stmt, 6)
            let startedAt = columnText(stmt, 7).flatMap(parseDate) ?? Date()
            let finishedAt = columnText(stmt, 8).flatMap(parseDate)
            result.append(RunRecord(
                id: id,
                threadID: tID,
                targetKind: kind,
                targetID: targetID,
                status: status,
                exitCode: exitCode,
                errorMessage: errMsg,
                startedAt: startedAt,
                finishedAt: finishedAt
            ))
        }
        return result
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

    public func updateAPIBotModel(id: String, model: String) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        guard !model.isEmpty, model.count <= 200, !model.contains(where: \.isNewline),
              !EngineProber.isPlaceholderModel(model) else { throw APIBotRunnerError.missingModel }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "UPDATE api_bots SET default_model = ?, updated_at = ? WHERE id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, model)
        bindText(stmt, 2, formatDate(Date()))
        bindText(stmt, 3, id)
        guard sqlite3_step(stmt) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
            throw SQLiteStoreError.stepFailed("Agent unavailable")
        }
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

    public func upsertPluginState(_ record: PluginStateRecord, actor: String = "human") throws {
        try withDirectWriteTransaction { db, shouldBump in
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
            if shouldBump {
                try bumpRevisionLocked(db, actor: actor, action: "upsert_plugin_state", fields: ["plugins.\(record.pluginID)"])
            }
        }
    }

    // MARK: - Authoritative Workspace State (State over Action v3 + D1/D2/D5)

    private struct RenamedThreadSnapshot: Codable, Sendable {
        let id: String
        let oldTitle: String
    }

    private struct StateUndoEntry: Codable, Sendable {
        let appliedRevision: Int64
        let previousPayload: WorkspaceStatePayload
        let addedProjectIDs: [String]
        let renamedThreads: [RenamedThreadSnapshot]
        let disabledPluginIDs: [String]

        init(
            appliedRevision: Int64,
            previousPayload: WorkspaceStatePayload,
            addedProjectIDs: [String] = [],
            renamedThreads: [RenamedThreadSnapshot] = [],
            disabledPluginIDs: [String] = []
        ) {
            self.appliedRevision = appliedRevision
            self.previousPayload = previousPayload
            self.addedProjectIDs = addedProjectIDs
            self.renamedThreads = renamedThreads
            self.disabledPluginIDs = disabledPluginIDs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.appliedRevision = try c.decode(Int64.self, forKey: .appliedRevision)
            self.previousPayload = try c.decode(WorkspaceStatePayload.self, forKey: .previousPayload)
            self.addedProjectIDs = try c.decodeIfPresent([String].self, forKey: .addedProjectIDs) ?? []
            self.renamedThreads = try c.decodeIfPresent([RenamedThreadSnapshot].self, forKey: .renamedThreads) ?? []
            self.disabledPluginIDs = try c.decodeIfPresent([String].self, forKey: .disabledPluginIDs) ?? []
        }
    }

    private func readOrSeedWorkspaceRow(_ db: OpaquePointer) throws -> (
        revision: Int64,
        payload: WorkspaceStatePayload,
        undoStack: [StateUndoEntry],
        lease: WorkspaceStateLease?
    ) {
        let selectSQL = "SELECT revision, payload_json, undo_stack_json, lease_holder, lease_expires_at FROM workspace_state WHERE id = 1;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        if sqlite3_step(stmt) == SQLITE_ROW {
            let rev = sqlite3_column_int64(stmt, 0)
            let payloadStr = columnText(stmt, 1) ?? "{}"
            let undoStr = columnText(stmt, 2) ?? "[]"
            let leaseHolder = columnText(stmt, 3)
            let leaseExpiresStr = columnText(stmt, 4)
            let decoder = RitaJSON.makeDecoder()
            let payload = (try? decoder.decode(WorkspaceStatePayload.self, from: Data(payloadStr.utf8))) ?? WorkspaceStatePayload()
            let undo = (try? decoder.decode([StateUndoEntry].self, from: Data(undoStr.utf8))) ?? []
            var activeLease: WorkspaceStateLease? = nil
            if let leaseHolder, !leaseHolder.isEmpty, let leaseExpiresStr {
                let exp = parseDate(leaseExpiresStr)
                if exp > Date() {
                    activeLease = WorkspaceStateLease(holder: leaseHolder, expiresAt: exp)
                }
            }
            return (rev, payload, undo, activeLease)
        }

        // Migrate any legacy `plugin_state` core.* keys on first initialization and remove stale rows (D5)
        var seeded = WorkspaceStatePayload()
        if let pinned = try? getPluginState(pluginID: "core.pinned_threads"),
           let arr = try? JSONDecoder().decode([String].self, from: Data(pinned.stateJSON.utf8)) {
            seeded.pinnedThreadIDs = arr
        }
        if let aliases = try? getPluginState(pluginID: "core.bot_aliases"),
           let map = try? JSONDecoder().decode([String: String].self, from: Data(aliases.stateJSON.utf8)) {
            seeded.botAliases = map
        }
        if let models = try? getPluginState(pluginID: "core.project_models"),
           let map = try? JSONDecoder().decode([String: String].self, from: Data(models.stateJSON.utf8)) {
            seeded.projectModels = map
        }
        if let avatars = try? getPluginState(pluginID: "core.agent_avatars"),
           let map = try? JSONDecoder().decode([String: String].self, from: Data(avatars.stateJSON.utf8)) {
            seeded.agentAvatars = map
        }

        let payloadData = try RitaJSON.makeEncoder().encode(seeded)
        let payloadJSON = String(data: payloadData, encoding: .utf8) ?? "{}"
        let insertSQL = """
        INSERT OR IGNORE INTO workspace_state (id, revision, payload_json, undo_stack_json, lease_holder, lease_expires_at, updated_at)
        VALUES (1, 1, ?, '[]', NULL, NULL, ?);
        """
        var insStmt: OpaquePointer?
        defer { sqlite3_finalize(insStmt) }
        guard sqlite3_prepare_v2(db, insertSQL, -1, &insStmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(insStmt, 1, payloadJSON)
        bindText(insStmt, 2, formatDate(Date()))
        guard sqlite3_step(insStmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        try? Self.exec(db, sql: "DELETE FROM plugin_state WHERE plugin_id IN ('core.pinned_threads','core.bot_aliases','core.project_models','core.agent_avatars');")
        return (1, seeded, [], nil)
    }

    private func writeWorkspaceRow(
        _ db: OpaquePointer,
        revision: Int64,
        payload: WorkspaceStatePayload,
        undoStack: [StateUndoEntry],
        lease: WorkspaceStateLease?
    ) throws {
        let encoder = RitaJSON.makeEncoder()
        let payloadJSON = String(data: try encoder.encode(payload), encoding: .utf8) ?? "{}"
        let cappedUndo = Array(undoStack.suffix(20))
        let undoJSON = String(data: try encoder.encode(cappedUndo), encoding: .utf8) ?? "[]"
        let sql = """
        INSERT INTO workspace_state (id, revision, payload_json, undo_stack_json, lease_holder, lease_expires_at, updated_at)
        VALUES (1, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            revision = excluded.revision,
            payload_json = excluded.payload_json,
            undo_stack_json = excluded.undo_stack_json,
            lease_holder = excluded.lease_holder,
            lease_expires_at = excluded.lease_expires_at,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        sqlite3_bind_int64(stmt, 1, revision)
        bindText(stmt, 2, payloadJSON)
        bindText(stmt, 3, undoJSON)
        if let lease, lease.isActive {
            bindText(stmt, 4, lease.holder)
            bindText(stmt, 5, formatDate(lease.expiresAt))
        } else {
            sqlite3_bind_null(stmt, 4)
            sqlite3_bind_null(stmt, 5)
        }
        bindText(stmt, 6, formatDate(Date()))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    private func listPluginEnabledMap(_ db: OpaquePointer) throws -> [String: Bool] {
        let sql = "SELECT plugin_id, enabled FROM plugin_state WHERE plugin_id NOT LIKE 'core.%' ORDER BY plugin_id ASC;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var map: [String: Bool] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let pid = columnText(stmt, 0) {
                map[pid] = sqlite3_column_int(stmt, 1) != 0
            }
        }
        return map
    }

    // Read native records once. The control-plane dump builds summaries and
    // plugin metadata which the desktop would discard and then query again.
    public func desktopWorkspace() throws -> (
        revision: Int64, activeLease: WorkspaceStateLease?, payload: WorkspaceStatePayload,
        projects: [ProjectRecord], threads: [ThreadRecord], bots: [APIBotRecord], engines: [EngineRecord]
    ) {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let row = try readOrSeedWorkspaceRow(db)
        return try (row.revision, row.lease, row.payload, listProjects(), listThreads(), listAPIBots(), listEngines())
    }

    public func dumpWorkspaceState() throws -> RitaWorkspaceState {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let row = try readOrSeedWorkspaceRow(db)
        let projects = try listProjects()
        let rawThreads = try listThreads()
        let pinnedSet = Set(row.payload.pinnedThreadIDs)
        let threads = rawThreads.map { t in
            WorkspaceThreadSummary(
                id: t.id,
                projectID: t.projectID,
                title: t.title,
                engineID: t.engineID,
                apiBotID: t.apiBotID,
                pinned: pinnedSet.contains(t.id),
                direct: t.botID?.isEmpty == false || t.worktreePath == "__direct_bot__" ? true : nil
            )
        }
        let bots = try listAPIBots().map { b in
            WorkspaceAPIBotSummary(
                id: b.id,
                name: b.name,
                baseURL: b.baseURL,
                apiProtocol: b.apiProtocol,
                defaultModel: b.defaultModel,
                hasSecret: !b.keychainAccount.isEmpty
            )
        }
        let plugins = try listPluginEnabledMap(db)

        return RitaWorkspaceState(
            schemaVersion: WorkspaceStateConstants.currentSchemaVersion,
            revision: row.revision,
            projects: projects,
            threads: threads,
            pinnedThreadIDs: row.payload.pinnedThreadIDs,
            collapsedProjectIDs: row.payload.collapsedProjectIDs,
            projectModels: row.payload.projectModels,
            botAliases: row.payload.botAliases,
            agentAvatars: row.payload.agentAvatars,
            threadParticipants: row.payload.threadParticipants,
            apiBots: bots,
            plugins: plugins,
            extra: row.payload.extra,
            activeLease: row.lease
        )
    }

    // MARK: - Persistent Short Lease with Real Write Enforcement (N3 + D2)

    public func activeStateLease() -> WorkspaceStateLease? {
        guard let db else { return nil }
        return (try? readOrSeedWorkspaceRow(db))?.lease
    }

    /// Acquires or renews a persisted SQLite lease inside `BEGIN IMMEDIATE`.
    /// Refuses with `409 lease_held` if an active lease is currently held by a DIFFERENT holder (Probe E).
    public func acquireStateLease(holder: String, ttlSeconds: Int = 60) throws -> WorkspaceStateLease {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let trimmed = holder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorkspaceStateError.invalidPatch("租约 holder 不能为空。")
        }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            let row = try readOrSeedWorkspaceRow(db)
            // P3: Humans can always preempt an Agent lease; Agents cannot steal human or other-Agent leases.
            if let existing = row.lease, existing.isActive, existing.holder != trimmed, trimmed != "human" {
                throw WorkspaceStateError.leaseHeld(holder: existing.holder, expiresAt: existing.expiresAt)
            }
            let clamped = max(5, min(60, ttlSeconds))
            let lease = WorkspaceStateLease(holder: trimmed, expiresAt: Date().addingTimeInterval(TimeInterval(clamped)))
            try writeWorkspaceRow(db, revision: row.revision, payload: row.payload, undoStack: row.undoStack, lease: lease)
            try Self.exec(db, sql: "COMMIT;")
            return lease
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func releaseStateLease(holder: String? = nil) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            let row = try readOrSeedWorkspaceRow(db)
            if let holder, holder != "human", let existing = row.lease, existing.isActive, existing.holder != holder {
                throw WorkspaceStateError.leaseHeld(holder: existing.holder, expiresAt: existing.expiresAt)
            }
            try writeWorkspaceRow(db, revision: row.revision, payload: row.payload, undoStack: row.undoStack, lease: nil)
            try Self.exec(db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// P3: Humans are NEVER locked out of their own workbench by an Agent lease.
    private func assertLeaseAllows(actor: String, lease: WorkspaceStateLease?) throws {
        if actor == "human" { return }
        if let lease, lease.isActive, lease.holder != actor {
            throw WorkspaceStateError.leaseHeld(holder: lease.holder, expiresAt: lease.expiresAt)
        }
    }

    /// P3: When a human writes while an Agent holds an active lease, automatically preempt the Agent's lease.
    private func effectiveLeaseAfterWrite(actor: String, existing: WorkspaceStateLease?) -> WorkspaceStateLease? {
        if actor == "human", let existing, existing.isActive, existing.holder != "human" {
            return nil
        }
        return existing
    }

    /// Atomically wraps direct writes + `workspace_state.revision` bump inside `BEGIN IMMEDIATE ... COMMIT`
    /// when called outside an outer state transaction (eliminating cross-process lost bumps & crash windows).
    private func withDirectWriteTransaction<T>(_ body: (_ db: OpaquePointer, _ shouldBump: Bool) throws -> T) throws -> T {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        if isInsideStateTransaction {
            return try body(db, false)
        }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        isInsideStateTransaction = true
        defer { isInsideStateTransaction = false }
        do {
            let value = try body(db, true)
            try Self.exec(db, sql: "COMMIT;")
            return value
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// P1/P2/P5 + Q1: Advances `workspace_state.revision` atomically inside an active `BEGIN IMMEDIATE` transaction,
    /// recording the true `actor` (never hardcoding `"human"` for agent-initiated worker writes!).
    private func bumpRevisionLocked(
        _ db: OpaquePointer, actor: String, action: String, fields: [String],
        mutate: (inout WorkspaceStatePayload) -> Void = { _ in }
    ) throws {
        var row = try readOrSeedWorkspaceRow(db)
        mutate(&row.payload)
        let nextRev = row.revision + 1
        let nextLease = effectiveLeaseAfterWrite(actor: actor, existing: row.lease)
        try writeWorkspaceRow(db, revision: nextRev, payload: row.payload, undoStack: row.undoStack, lease: nextLease)
        try appendStateAudit(
            db,
            revision: nextRev,
            actor: actor,
            action: action,
            changedFields: fields,
            patchJSON: "{}"
        )
    }

    // MARK: - Append-Only State Audit (N11) & Scoped Dump (N6)

    private func appendStateAudit(
        _ db: OpaquePointer,
        revision: Int64,
        actor: String,
        action: String,
        changedFields: [String],
        patchJSON: String
    ) throws {
        let sql = """
        INSERT INTO state_audit (revision, actor, action, changed_fields_json, patch_json, created_at)
        VALUES (?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        let fieldsJSON = (try? String(data: JSONEncoder().encode(changedFields), encoding: .utf8)) ?? "[]"
        sqlite3_bind_int64(stmt, 1, revision)
        bindText(stmt, 2, actor)
        bindText(stmt, 3, action)
        bindText(stmt, 4, fieldsJSON)
        bindText(stmt, 5, patchJSON)
        bindText(stmt, 6, formatDate(Date()))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    private func queryChangesSince(_ db: OpaquePointer, baseRevision: Int64) -> (fields: [String], lastActor: String) {
        let sql = """
        SELECT actor, changed_fields_json
        FROM state_audit
        WHERE revision > ?
        ORDER BY revision ASC;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return ([], "unknown")
        }
        sqlite3_bind_int64(stmt, 1, baseRevision)
        var fieldSet = Set<String>()
        var lastActor = "unknown"
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let actor = columnText(stmt, 0) {
                lastActor = actor
            }
            if let raw = columnText(stmt, 1),
               let arr = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) {
                for f in arr { fieldSet.insert(f) }
            }
        }
        return (Array(fieldSet).sorted(), lastActor)
    }

    public func listStateAudit(limit: Int = 20) throws -> [StateAuditEntry] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, revision, actor, action, changed_fields_json, patch_json, created_at
        FROM state_audit
        ORDER BY id DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        sqlite3_bind_int(stmt, 1, Int32(max(1, min(200, limit))))
        var items: [StateAuditEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let rev = sqlite3_column_int64(stmt, 1)
            let actor = columnText(stmt, 2) ?? "unknown"
            let action = columnText(stmt, 3) ?? ""
            let fieldsRaw = columnText(stmt, 4) ?? "[]"
            let fields = (try? JSONDecoder().decode([String].self, from: Data(fieldsRaw.utf8))) ?? []
            let patchJSON = columnText(stmt, 5) ?? "{}"
            let created = parseDate(columnText(stmt, 6) ?? "")
            items.append(StateAuditEntry(
                id: id,
                revision: rev,
                actor: actor,
                action: action,
                changedFields: fields,
                patchJSON: patchJSON,
                createdAt: created
            ))
        }
        return items
    }

    /// Scoped dump (N6): supports `--fields` projection and `--since-revision N` delta retrieval to save tokens.
    public func dumpWorkspaceStateScoped(fields: Set<String>?, sinceRevision: Int64?) throws -> JSONValue {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let full = try dumpWorkspaceState()
        let encoded = try RitaJSON.makeEncoder().encode(full)
        let fullJSON = try RitaJSON.makeDecoder().decode(JSONValue.self, from: encoded)
        guard case .object(let fullObj) = fullJSON else { return fullJSON }

        var selectedKeys: Set<String>
        var meta: [String: JSONValue] = [
            "schema_version": .int(Int64(full.schemaVersion)),
            "revision": .int(full.revision)
        ]

        if let sinceRevision {
            let delta = queryChangesSince(db, baseRevision: sinceRevision)
            meta["since_revision"] = .int(sinceRevision)
            meta["changed_fields"] = .array(delta.fields.map(JSONValue.string))
            meta["changed_by"] = .string(delta.lastActor)
            let topLevelDelta = Set(delta.fields.map { String($0.split(separator: ".").first ?? Substring($0)) })
            selectedKeys = fields ?? topLevelDelta
        } else if let fields, !fields.isEmpty {
            selectedKeys = fields
        } else {
            return fullJSON
        }

        for key in selectedKeys {
            if let val = fullObj[key] {
                meta[key] = val
            } else if key == "pinned", let val = fullObj["threads"] {
                meta["threads"] = val
            }
        }
        return .object(meta)
    }

    /// Actor-isolated atomic mutation for UI actions (N4: supports optional `baseRevision` optimistic lock
    /// and records append-only `state_audit` with `actor: "human"`).
    @discardableResult
    public func mutateWorkspacePayload(
        baseRevision: Int64? = nil,
        actor: String = "human",
        changedFields: [String] = [],
        _ mutate: @Sendable (inout WorkspaceStatePayload) -> Void
    ) throws -> Int64 {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        isInsideStateTransaction = true
        defer { isInsideStateTransaction = false }
        do {
            var row = try readOrSeedWorkspaceRow(db)
            try assertLeaseAllows(actor: actor, lease: row.lease)
            if let baseRevision, baseRevision != row.revision {
                let delta = queryChangesSince(db, baseRevision: baseRevision)
                throw WorkspaceStateError.revisionConflict(
                    expected: row.revision,
                    got: baseRevision,
                    changedFields: delta.fields,
                    changedBy: delta.lastActor
                )
            }
            mutate(&row.payload)
            let nextRev = row.revision + 1
            let nextLease = effectiveLeaseAfterWrite(actor: actor, existing: row.lease)
            try writeWorkspaceRow(db, revision: nextRev, payload: row.payload, undoStack: row.undoStack, lease: nextLease)
            try appendStateAudit(
                db,
                revision: nextRev,
                actor: actor,
                action: "ui_mutate",
                changedFields: changedFields,
                patchJSON: "{}"
            )
            try Self.exec(db, sql: "COMMIT;")
            return nextRev
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Single confirmed delete path for BOTH Human UI & CLI/Agent (N1 + D5):
    /// - Refuses without `confirmed == true` (422) and refuses non-existent target with `404` (Probe H).
    /// - Explicitly irreversible (cascade-deletes child threads/messages); enforces active lease & writes `state_audit`.
    public func deleteWorkspaceEntity(
        kind: String,
        id: String,
        confirmed: Bool,
        actor: String = "human"
    ) throws -> WorkspaceStateApplyResult {
        guard confirmed else {
            throw WorkspaceStateError.confirmationRequired("删除 \(kind) (\(id)) 将级联移除其下属数据。")
        }
        guard kind == "project" || kind == "thread" else {
            throw WorkspaceStateError.invalidPatch("不支持的删除类型：`\(kind)`（仅支持 project 或 thread）")
        }
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        isInsideStateTransaction = true
        defer { isInsideStateTransaction = false }
        do {
            var row = try readOrSeedWorkspaceRow(db)
            try assertLeaseAllows(actor: actor, lease: row.lease)
            if kind == "project" {
                let exists = try listProjects().contains(where: { $0.id == id })
                guard exists else {
                    throw WorkspaceStateError.notFound(kind: kind, id: id)
                }
                for thread in try listThreads(projectID: id) {
                    row.payload.threadParticipants.removeValue(forKey: thread.id)
                    row.payload.projectModels = row.payload.projectModels.filter { !$0.key.hasPrefix("thread:\(thread.id)::") }
                }
                try deleteProject(id: id)
                row.payload.collapsedProjectIDs.removeAll { $0 == id }
            } else {
                let exists = try listThreads().contains(where: { $0.id == id })
                guard exists else {
                    throw WorkspaceStateError.notFound(kind: kind, id: id)
                }
                try deleteThread(id: id)
                row.payload.pinnedThreadIDs.removeAll { $0 == id }
                row.payload.threadParticipants.removeValue(forKey: id)
                row.payload.projectModels = row.payload.projectModels.filter { !$0.key.hasPrefix("thread:\(id)::") }
            }
            let newRev = row.revision + 1
            let nextLease = effectiveLeaseAfterWrite(actor: actor, existing: row.lease)
            try writeWorkspaceRow(db, revision: newRev, payload: row.payload, undoStack: row.undoStack, lease: nextLease)
            let fields = ["\(kind)s.\(id)"]
            try appendStateAudit(
                db,
                revision: newRev,
                actor: actor,
                action: "delete_\(kind)",
                changedFields: fields,
                patchJSON: "{\"kind\":\"\(kind)\",\"id\":\"\(id)\",\"confirmed\":true}"
            )
            try Self.exec(db, sql: "COMMIT;")
            return WorkspaceStateApplyResult(
                revision: newRev,
                previousRevision: row.revision,
                changedFields: fields,
                changes: ["已确认永久删除 \(kind): \(id)"],
                dryRun: false
            )
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Actor-isolated atomic patch application inside `BEGIN IMMEDIATE ... COMMIT` (N2, N5, N7, N10, N11):
    /// - Requires `schema_version == 1` (else 409 `upgrade_required`).
    /// - Rejects `pinned_thread_ids` (N2) & read-only fields with 422, never silently ignores.
    /// - Returns rich 409 conflict (`current_revision`, `changed_fields`, `changed_by`) on version mismatch.
    /// - Appends immutable `state_audit` entry inside the same transaction.
    public func applyWorkspaceStatePatch(
        rawPatchJSON: Data,
        dryRun: Bool = false,
        actor: String = "agent"
    ) throws -> WorkspaceStateApplyResult {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }

        let parsedAny: Any
        do {
            parsedAny = try JSONSerialization.jsonObject(with: rawPatchJSON, options: [])
        } catch {
            throw WorkspaceStateError.invalidPatch("JSON 格式非法：\(error.localizedDescription)")
        }
        guard let patchObj = parsedAny as? [String: Any] else {
            throw WorkspaceStateError.invalidPatch("补丁顶层必须是 JSON Object。")
        }

        // N7: Mandatory `schema_version` check -> 409 `upgrade_required` on missing/mismatched version
        if let verNum = patchObj["schema_version"] as? NSNumber,
           CFGetTypeID(verNum) != CFBooleanGetTypeID() {
            let gotVer = verNum.intValue
            if gotVer != WorkspaceStateConstants.currentSchemaVersion {
                throw WorkspaceStateError.upgradeRequired(expected: WorkspaceStateConstants.currentSchemaVersion, got: gotVer)
            }
        } else {
            throw WorkspaceStateError.upgradeRequired(expected: WorkspaceStateConstants.currentSchemaVersion, got: nil)
        }

        // N2 + Security: read-only / forbidden keys MUST fail with 422 (never silently ignored)
        if patchObj["pinned_thread_ids"] != nil {
            throw WorkspaceStateError.readOnlyField(
                "pinned_thread_ids",
                hint: "pinned_thread_ids 为只读派生字段，请改用 update_threads 中的 pinned 字段。"
            )
        }
        let readOnlyKeys: Set<String> = [
            "api_bots", "revision",
            "plugins", "enable_plugins",
            "projects", "threads",
            "delete_projects", "delete_threads", "messages", "active_lease"
        ]
        let allowedKeys: Set<String> = [
            "schema_version", "base_revision", "add_projects", "update_threads",
            "collapsed_project_ids",
            "project_models", "bot_aliases", "agent_avatars", "thread_participants",
            "disable_plugins", "extra"
        ]
        for key in patchObj.keys.sorted() {
            if readOnlyKeys.contains(key) {
                throw WorkspaceStateError.readOnlyField(key)
            }
            if !allowedKeys.contains(key) {
                throw WorkspaceStateError.invalidPatch("不支持的补丁字段：`\(key)`")
            }
        }

        guard let baseRevNum = patchObj["base_revision"] as? NSNumber,
              CFGetTypeID(baseRevNum) != CFBooleanGetTypeID() else {
            throw WorkspaceStateError.invalidPatch("必须提供整数型 `base_revision`。")
        }
        let baseRevision = baseRevNum.int64Value

        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        isInsideStateTransaction = true
        defer { isInsideStateTransaction = false }
        do {
            let current = try readOrSeedWorkspaceRow(db)
            // D2: Enforce active lease (Probe D)
            try assertLeaseAllows(actor: actor, lease: current.lease)
            guard baseRevision == current.revision else {
                let delta = queryChangesSince(db, baseRevision: baseRevision)
                throw WorkspaceStateError.revisionConflict(
                    expected: current.revision,
                    got: baseRevision,
                    changedFields: delta.fields,
                    changedBy: delta.lastActor
                )
            }

            var nextPayload = current.payload
            var changes: [String] = []
            var changedFields: [String] = []
            var addedProjectIDs: [String] = []
            var renamedThreads: [RenamedThreadSnapshot] = []
            var disabledPluginIDs: [String] = []

            // 1. add_projects (strict path validation + D1 undo tracking)
            if let addProjectsRaw = patchObj["add_projects"] {
                guard let arr = addProjectsRaw as? [[String: Any]] else {
                    throw WorkspaceStateError.invalidPatch("`add_projects` 必须是对象数组。")
                }
                let existingProjectPaths = Set(try listProjects().map(\.rootPath))
                let homeCanonical = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
                for item in arr {
                    guard let rawPath = item["root_path"] as? String, !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw WorkspaceStateError.invalidPatch("`add_projects` 每项必须提供非空 `root_path`。")
                    }
                    let expanded = (rawPath as NSString).expandingTildeInPath
                    let canonical = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
                    if canonical == "/" || canonical == homeCanonical {
                        throw WorkspaceStateError.invalidPatch("禁止将根目录或用户主目录作为工作区：\(canonical)")
                    }
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDir), isDir.boolValue else {
                        throw WorkspaceStateError.invalidPatch("工作区目录不存在或不是文件夹：\(canonical)")
                    }
                    let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let finalName = (name?.isEmpty == false) ? name! : URL(fileURLWithPath: canonical).lastPathComponent
                    let branch = item["default_branch"] as? String
                    if !dryRun {
                        let created = try createProject(ProjectRecord(name: finalName, rootPath: canonical, defaultBranch: branch))
                        if !existingProjectPaths.contains(canonical) {
                            addedProjectIDs.append(created.id)
                        }
                    }
                    changes.append("添加工作区 \(finalName) (\(canonical))")
                    changedFields.append("projects")
                }
            }

            // 2. update_threads (title & pinned — single source of truth + D1 undo tracking)
            if let updateThreadsRaw = patchObj["update_threads"] {
                guard let arr = updateThreadsRaw as? [[String: Any]] else {
                    throw WorkspaceStateError.invalidPatch("`update_threads` 必须是对象数组。")
                }
                let existingThreadsByID = Dictionary(uniqueKeysWithValues: try listThreads().map { ($0.id, $0) })
                var pinnedSet = Set(nextPayload.pinnedThreadIDs)
                for item in arr {
                    guard let tid = item["id"] as? String, let existingThread = existingThreadsByID[tid] else {
                        throw WorkspaceStateError.invalidPatch("`update_threads` 引用了不存在的会话 ID。")
                    }
                    if let newTitle = item["title"] as? String {
                        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else {
                            throw WorkspaceStateError.invalidPatch("会话标题不能为空。")
                        }
                        if !dryRun {
                            if existingThread.title != trimmed {
                                renamedThreads.append(RenamedThreadSnapshot(id: tid, oldTitle: existingThread.title))
                            }
                            try renameThread(id: tid, title: trimmed)
                        }
                        changes.append("重命名会话 \(tid)")
                        changedFields.append("threads.\(tid).title")
                    }
                    if let pinVal = item["pinned"] as? Bool {
                        if pinVal { pinnedSet.insert(tid) } else { pinnedSet.remove(tid) }
                        changes.append("\(pinVal ? "置顶" : "取消置顶")会话 \(tid)")
                        changedFields.append("threads.\(tid).pinned")
                    }
                }
                nextPayload.pinnedThreadIDs = Array(pinnedSet).sorted()
            }

            // 3. collapsed_project_ids
            if let collapsedRaw = patchObj["collapsed_project_ids"] {
                guard let arr = collapsedRaw as? [String] else {
                    throw WorkspaceStateError.invalidPatch("`collapsed_project_ids` 必须是字符串数组。")
                }
                nextPayload.collapsedProjectIDs = Array(Set(arr)).sorted()
                changes.append("更新折叠工作区（\(nextPayload.collapsedProjectIDs.count) 项）")
                changedFields.append("collapsed_project_ids")
            }

            // 4. Merge-patch string maps (`project_models`, `bot_aliases`, `agent_avatars`)
            func mergeStringMap(key: String, target: inout [String: String], label: String) throws {
                guard let raw = patchObj[key] else { return }
                guard let dict = raw as? [String: Any] else {
                    throw WorkspaceStateError.invalidPatch("`\(key)` 必须是键值对对象。")
                }
                for (k, v) in dict {
                    if v is NSNull {
                        target.removeValue(forKey: k)
                    } else if let s = v as? String {
                        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty {
                            target.removeValue(forKey: k)
                        } else {
                            target[k] = trimmed
                        }
                    } else {
                        throw WorkspaceStateError.invalidPatch("`\(key).\(k)` 必须是字符串或 null。")
                    }
                }
                changes.append("更新\(label)（\(dict.count) 项）")
                changedFields.append(key)
            }

            try mergeStringMap(key: "project_models", target: &nextPayload.projectModels, label: "项目模型偏好")
            try mergeStringMap(key: "bot_aliases", target: &nextPayload.botAliases, label: "Agent 别名")
            try mergeStringMap(key: "agent_avatars", target: &nextPayload.agentAvatars, label: "Agent 头像")

            if let tpRaw = patchObj["thread_participants"] {
                guard let dict = tpRaw as? [String: Any] else {
                    throw WorkspaceStateError.invalidPatch("`thread_participants` 必须是对象映射。")
                }
                for (tid, val) in dict {
                    if val is NSNull {
                        nextPayload.threadParticipants.removeValue(forKey: tid)
                    } else if let arr = val as? [String] {
                        var seen = Set<String>()
                        let cleaned = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty && seen.insert($0).inserted }
                        if cleaned.isEmpty {
                            nextPayload.threadParticipants.removeValue(forKey: tid)
                        } else {
                            nextPayload.threadParticipants[tid] = cleaned
                        }
                    } else {
                        throw WorkspaceStateError.invalidPatch("`thread_participants.\(tid)` 必须是字符串数组或 null。")
                    }
                }
                changes.append("更新群聊成员（\(dict.count) 项）")
                changedFields.append("thread_participants")
            }

            // 5. disable_plugins (disable-only security boundary + D1 undo tracking)
            if let disableRaw = patchObj["disable_plugins"] {
                guard let arr = disableRaw as? [String] else {
                    throw WorkspaceStateError.invalidPatch("`disable_plugins` 必须是插件 ID 字符串数组。")
                }
                for pid in arr {
                    if !dryRun {
                        let existing = try getPluginState(pluginID: pid)
                        if existing?.enabled == true {
                            disabledPluginIDs.append(pid)
                        }
                        let existingState = existing?.stateJSON ?? "{}"
                        try upsertPluginState(PluginStateRecord(pluginID: pid, enabled: false, stateJSON: existingState))
                    }
                    changes.append("停用插件 \(pid)")
                    changedFields.append("plugins.\(pid)")
                }
            }

            // 6. extra (Phase 2 plugin extension namespace, JSON Merge Patch, 64KB cap)
            if let extraRaw = patchObj["extra"] {
                guard let dict = extraRaw as? [String: Any] else {
                    throw WorkspaceStateError.invalidPatch("`extra` 必须是对象。")
                }
                for (k, v) in dict {
                    if v is NSNull {
                        nextPayload.extra.removeValue(forKey: k)
                    } else {
                        let data = try JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed])
                        let decoded = try RitaJSON.makeDecoder().decode(JSONValue.self, from: data)
                        nextPayload.extra[k] = decoded
                    }
                    changedFields.append("extra.\(k)")
                }
                let extraEncoded = try RitaJSON.makeEncoder().encode(nextPayload.extra)
                guard extraEncoded.count <= 65_536 else {
                    throw WorkspaceStateError.invalidPatch("`extra` 总大小超过 64 KB 上限。")
                }
                changes.append("更新扩展状态 extra（\(dict.count) 项）")
            }

            let dedupFields = Array(Set(changedFields)).sorted()

            if dryRun {
                try Self.exec(db, sql: "ROLLBACK;")
                return WorkspaceStateApplyResult(
                    revision: current.revision,
                    previousRevision: current.revision,
                    changedFields: dedupFields,
                    changes: changes,
                    dryRun: true
                )
            }

            let newRevision = current.revision + 1
            var nextUndo = current.undoStack
            // D1 + N10: Undo snapshot stores declared WorkspaceStatePayload + exact reverse compensations
            // for projects/threads/plugins modified by this patch (never touches arbitrary plugin_state JSON).
            nextUndo.append(StateUndoEntry(
                appliedRevision: newRevision,
                previousPayload: current.payload,
                addedProjectIDs: addedProjectIDs,
                renamedThreads: renamedThreads,
                disabledPluginIDs: disabledPluginIDs
            ))
            let nextLease = effectiveLeaseAfterWrite(actor: actor, existing: current.lease)
            try writeWorkspaceRow(db, revision: newRevision, payload: nextPayload, undoStack: nextUndo, lease: nextLease)
            let patchStr = String(data: rawPatchJSON, encoding: .utf8) ?? "{}"
            try appendStateAudit(
                db,
                revision: newRevision,
                actor: actor,
                action: "patch",
                changedFields: dedupFields,
                patchJSON: patchStr
            )
            try Self.exec(db, sql: "COMMIT;")

            return WorkspaceStateApplyResult(
                revision: newRevision,
                previousRevision: current.revision,
                changedFields: dedupFields,
                changes: changes,
                dryRun: false
            )
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Actor-isolated atomic undo inside `BEGIN IMMEDIATE ... COMMIT` (D1, D2, N10, N11):
    /// - Enforces active lease & refuses undo with 409 if state was modified after the last patch.
    /// - Reverses ALL changes made by the patch: payload, added_projects, renamed_threads, disabled_plugins
    ///   (while never touching real plugin `state_json` data!).
    /// - Monotonically increments `revision = currentRevision + 1` and appends to `state_audit`.
    public func undoWorkspaceState(actor: String = "agent") throws -> WorkspaceStateApplyResult {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        isInsideStateTransaction = true
        defer { isInsideStateTransaction = false }
        do {
            let current = try readOrSeedWorkspaceRow(db)
            try assertLeaseAllows(actor: actor, lease: current.lease)
            guard let last = current.undoStack.last else {
                throw WorkspaceStateError.nothingToUndo
            }
            guard last.appliedRevision == current.revision else {
                let delta = queryChangesSince(db, baseRevision: last.appliedRevision)
                throw WorkspaceStateError.undoConflict(
                    expected: last.appliedRevision,
                    current: current.revision,
                    changedBy: delta.lastActor
                )
            }
            // D1 + P1/P2/P5: True reverse compensation with row-level preconditions and sqlite3_changes checks
            for addedProjID in last.addedProjectIDs {
                let childThreads = try listThreads(projectID: addedProjID)
                guard childThreads.isEmpty else {
                    throw WorkspaceStateError.undoConflict(
                        expected: last.appliedRevision,
                        current: current.revision,
                        changedBy: "human"
                    )
                }
                try deleteProject(id: addedProjID)
                guard sqlite3_changes(db) > 0 else {
                    throw WorkspaceStateError.undoConflict(
                        expected: last.appliedRevision,
                        current: current.revision,
                        changedBy: "human"
                    )
                }
            }
            for renamed in last.renamedThreads.reversed() {
                try renameThread(id: renamed.id, title: renamed.oldTitle)
                guard sqlite3_changes(db) > 0 else {
                    throw WorkspaceStateError.undoConflict(
                        expected: last.appliedRevision,
                        current: current.revision,
                        changedBy: "human"
                    )
                }
            }
            for disabledPluginID in last.disabledPluginIDs {
                let existingState = try getPluginState(pluginID: disabledPluginID)?.stateJSON ?? "{}"
                try upsertPluginState(PluginStateRecord(pluginID: disabledPluginID, enabled: true, stateJSON: existingState))
            }

            var remainingUndo = current.undoStack
            remainingUndo.removeLast()
            let newRevision = current.revision + 1
            let nextLease = effectiveLeaseAfterWrite(actor: actor, existing: current.lease)
            try writeWorkspaceRow(db, revision: newRevision, payload: last.previousPayload, undoStack: remainingUndo, lease: nextLease)
            try appendStateAudit(
                db,
                revision: newRevision,
                actor: actor,
                action: "undo",
                changedFields: ["workspace_state"],
                patchJSON: "{\"reverted_from\":\(current.revision)}"
            )
            try Self.exec(db, sql: "COMMIT;")
            return WorkspaceStateApplyResult(
                revision: newRevision,
                previousRevision: current.revision,
                changedFields: ["workspace_state"],
                changes: ["已撤回至版本 \(last.appliedRevision - 1) 对应状态（新版本 \(newRevision)）"],
                dryRun: false
            )
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    // MARK: - First-Class Bots (`bots` table)

    public func createBot(_ bot: BotRecord) throws -> BotRecord {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO bots (
            id, name, avatar_key, purpose, engine_id, api_bot_id,
            home_path, permission_mode, enabled, rules_checksum, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, bot.id)
        bindText(stmt, 2, bot.name)
        bindOptionalText(stmt, 3, bot.avatarKey)
        bindText(stmt, 4, bot.purpose)
        bindOptionalText(stmt, 5, bot.engineID?.rawValue)
        bindOptionalText(stmt, 6, bot.apiBotID)
        bindText(stmt, 7, bot.homePath)
        bindText(stmt, 8, bot.permissionMode.rawValue)
        sqlite3_bind_int(stmt, 9, bot.enabled ? 1 : 0)
        bindOptionalText(stmt, 10, bot.rulesChecksum)
        bindText(stmt, 11, formatDate(bot.createdAt))
        bindText(stmt, 12, formatDate(bot.updatedAt))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        return bot
    }

    public func listBots() throws -> [BotRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, name, avatar_key, purpose, engine_id, api_bot_id,
               home_path, permission_mode, enabled, rules_checksum, created_at, updated_at
        FROM bots ORDER BY created_at ASC;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var items: [BotRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = columnText(stmt, 0),
                  let name = columnText(stmt, 1),
                  let purpose = columnText(stmt, 3),
                  let homePath = columnText(stmt, 6),
                  let createdAt = columnText(stmt, 10),
                  let updatedAt = columnText(stmt, 11) else { continue }
            items.append(BotRecord(
                id: id,
                name: name,
                avatarKey: columnText(stmt, 2),
                purpose: purpose,
                engineID: columnText(stmt, 4).flatMap(EngineID.init(rawValue:)),
                apiBotID: columnText(stmt, 5),
                homePath: homePath,
                permissionMode: columnText(stmt, 7).flatMap(BotPermissionMode.init(rawValue:)) ?? .ask,
                enabled: sqlite3_column_int(stmt, 8) != 0,
                rulesChecksum: columnText(stmt, 9),
                createdAt: parseDate(createdAt),
                updatedAt: parseDate(updatedAt)
            ))
        }
        return items
    }

    public func deleteBot(id: String) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "DELETE FROM bots WHERE id = ?;"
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

    // MARK: - Needs You Inbox (`bot_items`) & Local Schedules (`bot_schedules`)

    public func createNeedsYouItem(_ item: NeedsYouItem) throws -> NeedsYouItem {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO bot_items (id, bot_id, thread_id, title, question, status, resolution, created_at, resolved_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, item.id)
        bindOptionalText(stmt, 2, item.botID)
        bindOptionalText(stmt, 3, item.threadID)
        bindText(stmt, 4, item.title)
        bindText(stmt, 5, item.question)
        bindText(stmt, 6, item.status.rawValue)
        bindOptionalText(stmt, 7, item.resolution)
        bindText(stmt, 8, formatDate(item.createdAt))
        bindOptionalText(stmt, 9, item.resolvedAt.map(formatDate))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        return item
    }

    public func listNeedsYouItems(status: NeedsYouStatus? = nil) throws -> [NeedsYouItem] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = status != nil
            ? "SELECT id, bot_id, thread_id, title, question, status, resolution, created_at, resolved_at FROM bot_items WHERE status = ? ORDER BY created_at DESC;"
            : "SELECT id, bot_id, thread_id, title, question, status, resolution, created_at, resolved_at FROM bot_items ORDER BY created_at DESC;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        if let status { bindText(stmt, 1, status.rawValue) }
        var items: [NeedsYouItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = columnText(stmt, 0),
                  let title = columnText(stmt, 3),
                  let question = columnText(stmt, 4),
                  let statusRaw = columnText(stmt, 5),
                  let st = NeedsYouStatus(rawValue: statusRaw),
                  let createdAt = columnText(stmt, 7) else { continue }
            items.append(NeedsYouItem(
                id: id,
                botID: columnText(stmt, 1),
                threadID: columnText(stmt, 2),
                title: title,
                question: question,
                status: st,
                resolution: columnText(stmt, 6),
                createdAt: parseDate(createdAt),
                resolvedAt: columnText(stmt, 8).map(parseDate)
            ))
        }
        return items
    }

    public func resolveNeedsYouItem(id: String, status: NeedsYouStatus = .resolved, resolution: String?) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "UPDATE bot_items SET status = ?, resolution = ?, resolved_at = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, status.rawValue)
        bindOptionalText(stmt, 2, resolution)
        bindText(stmt, 3, formatDate(Date()))
        bindText(stmt, 4, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    public func createBotSchedule(_ schedule: BotScheduleRecord) throws -> BotScheduleRecord {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO bot_schedules (id, bot_id, project_id, name, interval_seconds, prompt, enabled, last_run_at, next_run_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, schedule.id)
        bindText(stmt, 2, schedule.botID)
        bindOptionalText(stmt, 3, schedule.projectID)
        bindText(stmt, 4, schedule.name)
        sqlite3_bind_int(stmt, 5, Int32(schedule.intervalSeconds))
        bindText(stmt, 6, schedule.prompt)
        sqlite3_bind_int(stmt, 7, schedule.enabled ? 1 : 0)
        bindOptionalText(stmt, 8, schedule.lastRunAt.map(formatDate))
        bindOptionalText(stmt, 9, schedule.nextRunAt.map(formatDate))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        return schedule
    }

    public func listBotSchedules() throws -> [BotScheduleRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "SELECT id, bot_id, project_id, name, interval_seconds, prompt, enabled, last_run_at, next_run_at FROM bot_schedules ORDER BY name ASC;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var items: [BotScheduleRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = columnText(stmt, 0),
                  let botID = columnText(stmt, 1),
                  let name = columnText(stmt, 3),
                  let prompt = columnText(stmt, 5) else { continue }
            items.append(BotScheduleRecord(
                id: id,
                botID: botID,
                projectID: columnText(stmt, 2),
                name: name,
                intervalSeconds: Int(sqlite3_column_int(stmt, 4)),
                prompt: prompt,
                enabled: sqlite3_column_int(stmt, 6) != 0,
                lastRunAt: columnText(stmt, 7).map(parseDate),
                nextRunAt: columnText(stmt, 8).map(parseDate)
            ))
        }
        return items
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

    // MARK: - Lightweight Relay Runs (v5)

    /// Pins `threads.worktree_path` once at relay start so `SessionLifecycle` drifts at most once
    /// on Round 1 and stays stable for all subsequent rounds (R9).
    public func setThreadWorktreePath(threadID: String, worktreePath: String?) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "UPDATE threads SET worktree_path = ?, updated_at = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindOptionalText(stmt, 1, worktreePath)
        bindText(stmt, 2, formatDate(Date()))
        bindText(stmt, 3, threadID)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    public func createRelayRun(_ run: RelayRunRecord) throws -> RelayRunRecord {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO relay_runs (
            id, thread_id, project_id, goal, participants_json, status,
            current_round, max_rounds, active_participant_key, worktree_path, branch_name,
            generation, progress_hash, no_progress_streak, last_handoff_reason, stop_reason,
            heartbeat_at, round_deadline_at, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        let participantsJSON = (try? String(data: JSONEncoder().encode(run.participants), encoding: .utf8)) ?? "[]"
        bindText(stmt, 1, run.id)
        bindText(stmt, 2, run.threadID)
        bindText(stmt, 3, run.projectID)
        bindText(stmt, 4, run.goal)
        bindText(stmt, 5, participantsJSON)
        bindText(stmt, 6, run.status.rawValue)
        sqlite3_bind_int(stmt, 7, Int32(run.currentRound))
        sqlite3_bind_int(stmt, 8, Int32(run.maxRounds))
        bindOptionalText(stmt, 9, run.activeParticipantKey)
        bindOptionalText(stmt, 10, run.worktreePath)
        bindOptionalText(stmt, 11, run.branchName)
        sqlite3_bind_int(stmt, 12, Int32(run.generation))
        bindOptionalText(stmt, 13, run.progressHash)
        sqlite3_bind_int(stmt, 14, Int32(run.noProgressStreak))
        bindOptionalText(stmt, 15, run.lastHandoffReason)
        bindOptionalText(stmt, 16, run.stopReason?.rawValue)
        bindText(stmt, 17, formatDate(run.heartbeatAt))
        bindOptionalText(stmt, 18, run.roundDeadlineAt.map { formatDate($0) })
        bindText(stmt, 19, formatDate(run.createdAt))
        bindText(stmt, 20, formatDate(run.updatedAt))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        return run
    }

    // No partial discussion or late result may advance a paused workflow.
    func commitDiscussionStep(_ next: RelayRunRecord, previous: RelayRunRecord,
                              messages: [MessageRecord], records: [RunRecord]) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        try Self.exec(db, sql: "BEGIN IMMEDIATE")
        do {
            guard let live = try getActiveRelayRun(threadID: previous.threadID), live.id == previous.id,
                  live.generation == previous.generation, live.currentRound == previous.currentRound else {
                throw CancellationError()
            }
            for message in messages { _ = try insertMessage(message) }
            for record in records { try finishRun(id: record.id, status: .completed, exitCode: 0, errorMessage: nil) }
            try updateRelayRun(next)
            try Self.exec(db, sql: "COMMIT")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK")
            throw error
        }
    }

    // A desktop and a CLI resume can both observe the same paused generation.
    func commitRelayResume(_ run: RelayRunRecord, prompt: String?) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            guard let previous = try getLatestRelayRun(threadID: run.threadID),
                  previous.id == run.id, previous.canResume, previous.generation == run.generation - 1
            else { throw CancellationError() }
            try updateRelayRun(run)
            if let prompt, !prompt.isEmpty {
                _ = try insertMessage(MessageRecord(threadID: run.threadID, role: .user, content: prompt))
            }
            try Self.exec(db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func updateRelayRun(_ run: RelayRunRecord) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        UPDATE relay_runs SET
            status = ?, current_round = ?, active_participant_key = ?,
            worktree_path = ?, branch_name = ?, generation = ?,
            progress_hash = ?, no_progress_streak = ?, last_handoff_reason = ?,
            stop_reason = ?, heartbeat_at = ?, round_deadline_at = ?, updated_at = ?,
            participants_json = ?
        WHERE id = ? AND generation <= ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, run.status.rawValue)
        sqlite3_bind_int(stmt, 2, Int32(run.currentRound))
        bindOptionalText(stmt, 3, run.activeParticipantKey)
        bindOptionalText(stmt, 4, run.worktreePath)
        bindOptionalText(stmt, 5, run.branchName)
        sqlite3_bind_int(stmt, 6, Int32(run.generation))
        bindOptionalText(stmt, 7, run.progressHash)
        sqlite3_bind_int(stmt, 8, Int32(run.noProgressStreak))
        bindOptionalText(stmt, 9, run.lastHandoffReason)
        bindOptionalText(stmt, 10, run.stopReason?.rawValue)
        bindText(stmt, 11, formatDate(run.heartbeatAt))
        bindOptionalText(stmt, 12, run.roundDeadlineAt.map { formatDate($0) })
        bindText(stmt, 13, formatDate(Date()))
        let members = String(decoding: try JSONEncoder().encode(run.participants), as: UTF8.self)
        bindText(stmt, 14, members)
        bindText(stmt, 15, run.id)
        sqlite3_bind_int(stmt, 16, Int32(run.generation))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        guard sqlite3_changes(db) == 1 else { throw CancellationError() }
    }

    public func getActiveRelayRun(threadID: String) throws -> RelayRunRecord? {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, thread_id, project_id, goal, participants_json, status,
               current_round, max_rounds, active_participant_key, worktree_path, branch_name,
               generation, progress_hash, no_progress_streak, last_handoff_reason, stop_reason,
               heartbeat_at, round_deadline_at, created_at, updated_at
        FROM relay_runs
        WHERE thread_id = ? AND status = 'running'
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeRelayRow(stmt)
    }

    public func latestRelayRuns() throws -> [String: RelayRunRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, thread_id, project_id, goal, participants_json, status,
               current_round, max_rounds, active_participant_key, worktree_path, branch_name,
               generation, progress_hash, no_progress_streak, last_handoff_reason, stop_reason,
               heartbeat_at, round_deadline_at, created_at, updated_at
        FROM relay_runs
        WHERE rowid IN (
            SELECT rowid FROM (
                SELECT rowid, row_number() OVER (PARTITION BY thread_id ORDER BY updated_at DESC, rowid DESC) AS position
                FROM relay_runs
            ) WHERE position = 1
        );
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var runs: [String: RelayRunRecord] = [:]
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return runs
            case SQLITE_ROW:
                if let run = decodeRelayRow(stmt) { runs[run.threadID] = run }
            default: throw SQLiteStoreError.stepFailed(lastError(db))
            }
        }
    }

    public func getLatestRelayRun(threadID: String) throws -> RelayRunRecord? {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, thread_id, project_id, goal, participants_json, status,
               current_round, max_rounds, active_participant_key, worktree_path, branch_name,
               generation, progress_hash, no_progress_streak, last_handoff_reason, stop_reason,
               heartbeat_at, round_deadline_at, created_at, updated_at
        FROM relay_runs
        WHERE thread_id = ?
        ORDER BY updated_at DESC, rowid DESC
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        bindText(stmt, 1, threadID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeRelayRow(stmt)
    }

    /// P0-3 / R5: Atomically increments `generation` and transitions an active relay to `waiting_user`
    /// with `stop_reason = 'human_interrupt'`, releasing the `status = 'running'` unique index.
    @discardableResult
    public func interruptActiveRelay(threadID: String, now: Date = Date()) throws -> RelayRunRecord? {
        guard var active = try getActiveRelayRun(threadID: threadID) else { return nil }
        active.generation += 1
        active.status = .waitingUser
        active.stopReason = .humanInterrupt
        active.heartbeatAt = now
        active.updatedAt = now
        try updateRelayRun(active)
        return active
    }

    /// P1-2: Refreshes `heartbeat_at` during long-running streaming deltas so healthy slow turns
    /// are never misclassified as stale.
    public func touchRelayHeartbeat(runID: String, now: Date = Date()) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "UPDATE relay_runs SET heartbeat_at = ?, updated_at = ? WHERE id = ? AND status = 'running';"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        let ts = formatDate(now)
        bindText(stmt, 1, ts)
        bindText(stmt, 2, ts)
        bindText(stmt, 3, runID)
        _ = sqlite3_step(stmt)
    }

    /// P0-2: Releases `ux_active_relay_per_thread` immediately when an unsupported participant or
    /// fatal runtime error stops a relay, preventing any permanent lock leak.
    @discardableResult
    public func abortActiveRelay(
        threadID: String,
        stopReason: RelayStopReason = .engineError,
        systemNotice: String? = nil,
        now: Date = Date()
    ) throws -> RelayRunRecord? {
        var target = try getActiveRelayRun(threadID: threadID)
        if target == nil, stopReason == .humanInterrupt,
           let latest = try getLatestRelayRun(threadID: threadID), latest.canResume {
            target = latest
        }
        guard var active = target else { return nil }
        active.status = .aborted
        active.stopReason = stopReason
        active.generation += 1
        active.heartbeatAt = now
        active.updatedAt = now
        try updateRelayRun(active)
        if let notice = systemNotice, !notice.isEmpty {
            _ = try? insertMessage(MessageRecord(threadID: threadID, role: .system, content: notice))
        }
        return active
    }

    /// P0-1 / R11: Scans for stale `status = 'running'` relay rows whose `heartbeat_at` is older than
    /// `staleThresholdSeconds` (default 120s), transitions them to `aborted` (`stale_recovered`),
    /// releases the unique active index, and appends a system notice message to each affected thread.
    @discardableResult
    public func recoverStaleRelayRuns(staleThresholdSeconds: TimeInterval = 120, now: Date = Date()) throws -> [RelayRunRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, thread_id, project_id, goal, participants_json, status,
               current_round, max_rounds, active_participant_key, worktree_path, branch_name,
               generation, progress_hash, no_progress_streak, last_handoff_reason, stop_reason,
               heartbeat_at, round_deadline_at, created_at, updated_at
        FROM relay_runs
        WHERE status = 'running';
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var staleRuns: [RelayRunRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let run = decodeRelayRow(stmt),
               now.timeIntervalSince(run.heartbeatAt) >= staleThresholdSeconds {
                staleRuns.append(run)
            }
        }
        var recovered: [RelayRunRecord] = []
        for var run in staleRuns {
            run.status = run.isDiscussion ? .waitingUser : .aborted
            run.stopReason = .staleRecovered
            run.generation += 1
            run.updatedAt = now
            try updateRelayRun(run)
            let notice = MessageRecord(
                threadID: run.threadID,
                role: .system,
                content: run.sharedGoal != nil ? "目标已暂停，等待继续。" :
                    run.isDiscussion ? "圆桌已暂停，等待继续。" : "检测到上次多 Agent 接力（第 \(run.currentRound)/\(run.maxRounds) 轮）异常中断，已自动恢复并释放接力锁。"
            )
            _ = try? insertMessage(notice)
            recovered.append(run)
        }
        return recovered
    }

    private func decodeRelayRow(_ stmt: OpaquePointer?) -> RelayRunRecord? {
        guard let id = columnText(stmt, 0),
              let threadID = columnText(stmt, 1),
              let projectID = columnText(stmt, 2),
              let goal = columnText(stmt, 3),
              let participantsJSON = columnText(stmt, 4),
              let statusRaw = columnText(stmt, 5),
              let status = RelayStatus(rawValue: statusRaw) else {
            return nil
        }
        let participants = (try? JSONDecoder().decode([RelayParticipant].self, from: Data(participantsJSON.utf8))) ?? []
        let currentRound = Int(sqlite3_column_int(stmt, 6))
        let maxRounds = Int(sqlite3_column_int(stmt, 7))
        let activeKey = columnText(stmt, 8)
        let wtPath = columnText(stmt, 9)
        let branch = columnText(stmt, 10)
        let generation = Int(sqlite3_column_int(stmt, 11))
        let progressHash = columnText(stmt, 12)
        let noProgressStreak = Int(sqlite3_column_int(stmt, 13))
        let lastHandoff = columnText(stmt, 14)
        let stopReason = columnText(stmt, 15).flatMap { RelayStopReason(rawValue: $0) }
        let heartbeatAt = columnText(stmt, 16).map { parseDate($0) } ?? Date()
        let roundDeadlineAt = columnText(stmt, 17).map { parseDate($0) }
        let createdAt = columnText(stmt, 18).map { parseDate($0) } ?? Date()
        let updatedAt = columnText(stmt, 19).map { parseDate($0) } ?? Date()
        return RelayRunRecord(
            id: id,
            threadID: threadID,
            projectID: projectID,
            goal: goal,
            participants: participants,
            status: status,
            currentRound: currentRound,
            maxRounds: maxRounds,
            activeParticipantKey: activeKey,
            worktreePath: wtPath,
            branchName: branch,
            generation: generation,
            progressHash: progressHash,
            noProgressStreak: noProgressStreak,
            lastHandoffReason: lastHandoff,
            stopReason: stopReason,
            heartbeatAt: heartbeatAt,
            roundDeadlineAt: roundDeadlineAt,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    // MARK: - Pipeline Runs

    public func createPipelineRun(_ run: PipelineRunRecord) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        INSERT INTO pipeline_runs (
            id, thread_id, repo_path, name, status, current_step_index, total_steps,
            current_step_id, worktree_path, branch_name, last_output, spec_json,
            error_message, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, run.id)
        bindText(stmt, 2, run.threadID)
        bindOptionalText(stmt, 3, run.repoPath)
        bindText(stmt, 4, run.name)
        bindText(stmt, 5, run.status.rawValue)
        sqlite3_bind_int(stmt, 6, Int32(run.currentStepIndex))
        sqlite3_bind_int(stmt, 7, Int32(run.totalSteps))
        bindOptionalText(stmt, 8, run.currentStepID)
        bindOptionalText(stmt, 9, run.worktreePath)
        bindOptionalText(stmt, 10, run.branchName)
        bindText(stmt, 11, run.lastOutput)
        bindText(stmt, 12, run.specJSON)
        bindOptionalText(stmt, 13, run.errorMessage)
        bindText(stmt, 14, formatDate(run.createdAt))
        bindText(stmt, 15, formatDate(run.updatedAt))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    func completePipelineStep(_ run: PipelineRunRecord, stepRunID: String) throws {
        try withDirectWriteTransaction { _, _ in
            try updatePipelineRun(run, whileRunning: true)
            let id = run.id + String(format: "-%03d-", run.currentStepIndex - 1) + stepRunID
            _ = try insertMessage(MessageRecord(id: id, threadID: run.threadID, role: .assistant,
                                                content: run.lastOutput, runID: stepRunID))
            try finishRun(id: stepRunID, status: .completed, exitCode: 0, errorMessage: nil)
        }
    }

    func saveVerification(_ run: PipelineRunRecord, message: String) throws {
        try withDirectWriteTransaction { _, _ in
            try updatePipelineRun(run, whileRunning: true)
            // History breaks millisecond ties by message ID. Receipts follow numbered pipeline replies.
            let id = "\(run.id)-verify-\(run.status == .completed ? 1 : 0)-\(UUID().uuidString)"
            _ = try insertMessage(MessageRecord(id: id, threadID: run.threadID, role: .system, content: message))
        }
    }

    public func updatePipelineRun(_ run: PipelineRunRecord, whileRunning: Bool = false) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        UPDATE pipeline_runs SET
            status = ?, current_step_index = ?, current_step_id = ?,
            worktree_path = ?, branch_name = ?, last_output = ?,
            error_message = ?, updated_at = ?
        WHERE id = ? AND (? = 0 OR status = 'running');
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, run.status.rawValue)
        sqlite3_bind_int(stmt, 2, Int32(run.currentStepIndex))
        bindOptionalText(stmt, 3, run.currentStepID)
        bindOptionalText(stmt, 4, run.worktreePath)
        bindOptionalText(stmt, 5, run.branchName)
        bindText(stmt, 6, run.lastOutput)
        bindOptionalText(stmt, 7, run.errorMessage)
        bindText(stmt, 8, formatDate(run.updatedAt))
        bindText(stmt, 9, run.id)
        sqlite3_bind_int(stmt, 10, whileRunning ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastError(db))
        }
        if whileRunning && sqlite3_changes(db) == 0 { throw PipelineError.cancelled }
    }

    public func getPipelineRun(id: String) throws -> PipelineRunRecord? {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, thread_id, repo_path, name, status, current_step_index, total_steps,
               current_step_id, worktree_path, branch_name, last_output, spec_json,
               error_message, created_at, updated_at
        FROM pipeline_runs WHERE id = ? LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodePipelineRunRow(stmt)
    }

    public func listPipelineRuns(limit: Int = 20) throws -> [PipelineRunRecord] {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = """
        SELECT id, thread_id, repo_path, name, status, current_step_index, total_steps,
               current_step_id, worktree_path, branch_name, last_output, spec_json,
               error_message, created_at, updated_at
        FROM pipeline_runs ORDER BY updated_at DESC LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var rows: [PipelineRunRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = decodePipelineRunRow(stmt) { rows.append(rec) }
        }
        return rows
    }

    func pipelineIsRunning(_ id: String) throws -> Bool {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM pipeline_runs WHERE id = ? AND status = 'running'", -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw SQLiteStoreError.stepFailed(lastError(db))
        }
    }

    func cancelPipeline(_ id: String, reason: String) throws -> Bool {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        let sql = "UPDATE pipeline_runs SET status = 'cancelled', error_message = ?, updated_at = ? WHERE id = ? AND status = 'running'"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, reason)
        bindText(stmt, 2, formatDate(Date()))
        bindText(stmt, 3, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastError(db)) }
        return sqlite3_changes(db) == 1
    }

    // The owner lease must be held. Never infer step ownership from a shared thread or engine.
    func retirePipelineSteps(_ id: String) throws {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        var stmt: OpaquePointer?
        let sql = """
        UPDATE runs SET status = 'cancelled', exit_code = 130, finished_at = ?
        WHERE status = 'running' AND id GLOB ? AND thread_id = (SELECT thread_id FROM pipeline_runs WHERE id = ?)
        """
        guard UUID(uuidString: id) != nil, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, formatDate(Date()))
        bindText(stmt, 2, id + ":*")
        bindText(stmt, 3, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastError(db)) }
    }

    public func recoverStalePipelines() throws -> Int {
        guard let db else { throw SQLiteStoreError.openFailed("closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id FROM pipeline_runs WHERE status = 'running'", -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastError(db))
        }
        var ids: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(String(cString: sqlite3_column_text(stmt, 0)))
        }
        sqlite3_finalize(stmt)
        var count = 0
        for id in ids {
            guard let owner = try WorkspaceLease.pipeline(database: path, id: id) else { continue }
            defer { withExtendedLifetime(owner) {} }
            try withDirectWriteTransaction { _, _ in
                try retirePipelineSteps(id)
                if try cancelPipeline(id, reason: "进程异常退出后已自动回收") { count += 1 }
            }
        }
        return count
    }

    private func decodePipelineRunRow(_ stmt: OpaquePointer?) -> PipelineRunRecord? {
        guard let id = columnText(stmt, 0),
              let threadID = columnText(stmt, 1),
              let name = columnText(stmt, 3),
              let statusRaw = columnText(stmt, 4),
              let status = PipelineRunStatus(rawValue: statusRaw),
              let specJSON = columnText(stmt, 11) else {
            return nil
        }
        return PipelineRunRecord(
            id: id,
            threadID: threadID,
            repoPath: columnText(stmt, 2),
            name: name,
            status: status,
            currentStepIndex: Int(sqlite3_column_int(stmt, 5)),
            totalSteps: Int(sqlite3_column_int(stmt, 6)),
            currentStepID: columnText(stmt, 7),
            worktreePath: columnText(stmt, 8),
            branchName: columnText(stmt, 9),
            lastOutput: columnText(stmt, 10) ?? "",
            specJSON: specJSON,
            errorMessage: columnText(stmt, 12),
            createdAt: columnText(stmt, 13).map(parseDate) ?? Date(),
            updatedAt: columnText(stmt, 14).map(parseDate) ?? Date()
        )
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
