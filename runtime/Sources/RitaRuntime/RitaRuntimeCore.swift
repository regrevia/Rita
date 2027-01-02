import Foundation
import RitaProtocol

public struct ChatHistoryItem: Sendable {
    public let id: String
    public let role: MessageRole
    public let author: String
    public let content: String

    static func clip<Bytes: Collection>(_ bytes: Bytes, limit: Int) -> String where Bytes.Element == UInt8 {
        guard bytes.count > limit else { return String(decoding: bytes, as: UTF8.self) }
        guard limit >= 4 else { return "" }
        var prefix = bytes.prefix(limit - 3)
        for _ in 0..<4 where !prefix.isEmpty {
            if let text = String(validating: prefix, as: UTF8.self) { return text + "…" }
            prefix = prefix.dropLast()
        }
        return ""
    }
}

/// Central single-process runtime coordinator.
/// On macOS, `Rita.app` embeds `RitaRuntimeCore` directly in-process for zero-copy calls;
/// `LocalServer` exposes the exact same operations over UDS / loopback HTTP+SSE.
public actor RitaRuntimeCore {
    public let config: RuntimeConfig
    public let store: SQLiteStore
    public let eventBus: EventBus
    public let secretStore: SecretStore
    public let secretBroker: SecretBroker
    public let pluginHost: PluginHost
    public let pluginInstaller: PluginInstaller
    public let botHomeManager: BotHomeManager
    public let workerDispatcher: WorkerDispatcher
    public let turnSerializer: ParticipantTurnSerializer
    public let relayCoordinator: RelayCoordinator
    public nonisolated let worktreeManager: WorktreeManager
    public let prober: EngineProber
    public let cliRunner: CLIRunner
    public let apiBotRunner: APIBotRunner
    public let codexQuotaFetcher: CodexQuotaFetcher
    public let antigravityQuotaFetcher: AntigravityQuotaFetcher

    private let startedAt: Date
    private var slotContributions: [String: SlotContribution] = [:]

    public init(
        config: RuntimeConfig = .fromEnvironment(),
        secretStore: SecretStore? = nil,
        prober: EngineProber = EngineProber(),
        pluginHome: String = NSHomeDirectory()
    ) throws {
        self.config = config
        let db = try SQLiteStore(path: config.dbPath)
        let secrets = secretStore ?? MacOSKeychainStore(service: config.keychainService)
        self.store = db
        let bus = EventBus()
        self.eventBus = bus
        self.secretStore = secrets
        self.secretBroker = SecretBroker(secretStore: secrets)
        let host = PluginHost(store: db, homeDirectory: pluginHome)
        self.pluginHost = host
        self.pluginInstaller = PluginInstaller(pluginHost: host, homeDirectory: pluginHome)
        self.botHomeManager = BotHomeManager(dataDir: config.dataDir)
        let wt = WorktreeManager(dataDir: config.dataDir)
        self.worktreeManager = wt
        self.workerDispatcher = WorkerDispatcher(store: db, worktreeManager: wt)
        let serializer = ParticipantTurnSerializer()
        self.turnSerializer = serializer
        self.relayCoordinator = RelayCoordinator(
            store: db,
            worktreeManager: wt,
            turnSerializer: serializer,
            eventBus: bus
        )
        self.prober = prober
        self.cliRunner = CLIRunner(prober: prober)
        self.apiBotRunner = APIBotRunner()
        self.codexQuotaFetcher = CodexQuotaFetcher()
        self.antigravityQuotaFetcher = AntigravityQuotaFetcher(prober: prober)
        self.startedAt = Date()
    }

    // MARK: - Lightweight Relay Workflow

    public func recoverOrphanRuns() async throws {
        try await store.recoverOrphanRuns()
    }

    /// P0-1 / R11: Call at app/server startup to recover any stale `status = 'running'` relays from prior crashes.
    @discardableResult
    public func recoverStaleRelays(staleThresholdSeconds: TimeInterval = 120, now: Date = Date()) async throws -> [RelayRunRecord] {
        _ = try? await store.recoverStalePipelines()
        _ = try? await store.recoverOrphanRuns()
        return try await relayCoordinator.recoverStaleRelays(staleThresholdSeconds: staleThresholdSeconds, now: now)
    }

    public func latestRelay(threadID: String) async throws -> RelayRunRecord? {
        try await relayCoordinator.latestRelay(threadID: threadID)
    }

    public func activeRelay(threadID: String) async throws -> RelayRunRecord? {
        try await relayCoordinator.activeRelay(threadID: threadID)
    }

    @discardableResult
    public func interruptRelay(threadID: String) async throws -> RelayRunRecord? {
        try await relayCoordinator.interruptRelay(threadID: threadID)
    }

    public func resumeRelay(
        threadID: String,
        humanPrompt: String? = nil,
        target: RelayResumeTarget = .humanThenPrevious
    ) async throws -> RelayRunRecord {
        try await relayCoordinator.resumeRelay(threadID: threadID, humanPrompt: humanPrompt, target: target)
    }

    // MARK: - Health

    public func health() async throws -> HealthResponse {
        let mode = try await store.journalMode()
        let tables = try await store.tableNames()
        let engines = try await store.listEngines()
        let readyCount = engines.filter { $0.status == .ready }.count
        return HealthResponse(
            status: "ok",
            protocolVersion: "1",
            pid: ProcessInfo.processInfo.processIdentifier,
            uptimeSeconds: Date().timeIntervalSince(startedAt),
            dbJournalMode: mode,
            dbTableCount: tables.count,
            readyEngines: readyCount,
            totalEngines: EngineID.allCases.count
        )
    }

    // MARK: - Engines

    public func listEngines() async throws -> [EngineRecord] {
        let cached = try await store.listEngines()
        if cached.isEmpty {
            return try await probeEngines()
        }
        return cached
    }

    @discardableResult
    public func probeEngines() async throws -> [EngineRecord] {
        let records = await prober.probeAll()
        for record in records {
            try await store.upsertEngine(record)
            await eventBus.publish(
                topic: .engineStatus,
                payload: .object([
                    "engine_id": .string(record.id.rawValue),
                    "status": .string(record.status.rawValue),
                    "version": record.version.map(JSONValue.string) ?? .null,
                    "codex_channel_mode": record.codexChannelMode.map { .string($0.rawValue) } ?? .null
                ])
            )
        }
        return records
    }

    public func fetchLiveQuotas() async throws -> [EngineQuotaInfo] {
        let engines = try await listEngines()
        let codexMode = engines.first(where: { $0.id == .codex })?.codexChannelMode
        let agyReady = engines.first(where: { $0.id == .antigravity })?.status == .ready

        async let codexTask = codexQuotaFetcher.fetchLiveQuota(channelMode: codexMode)
        async let agyTask: EngineQuotaInfo? = agyReady ? antigravityQuotaFetcher.fetchLiveQuota() : nil

        let fetched = await [codexTask, agyTask].compactMap { $0 }
        for quota in fetched {
            await eventBus.publish(
                topic: .quotaUpdated,
                payload: .object([
                    "engine_id": .string(quota.engineID.rawValue),
                    "remaining_ratio": .double(quota.remainingRatio),
                    "is_exhausted": .bool(quota.isExhausted)
                ])
            )
        }
        return fetched
    }

    // MARK: - Projects & Threads

    public func listProjects() async throws -> [ProjectRecord] {
        try await store.listProjects()
    }

    public func createProject(_ req: CreateProjectRequest) async throws -> ProjectRecord {
        let project = ProjectRecord(
            name: req.name,
            rootPath: req.rootPath,
            defaultBranch: req.defaultBranch
        )
        return try await store.createProject(project)
    }

    public func deleteProject(id: String) async throws {
        try await store.deleteProject(id: id)
    }

    public func listThreads(projectID: String? = nil) async throws -> [ThreadRecord] {
        try await store.listThreads(projectID: projectID)
    }

    public func createThread(_ req: CreateThreadRequest, members: [EngineID] = []) async throws -> ThreadRecord {
        let thread = ThreadRecord(
            projectID: req.projectID,
            title: req.title,
            engineID: req.engineID,
            apiBotID: req.apiBotID
        )
        return try await store.createThread(thread, members: members)
    }

    public func renameThread(id: String, title: String) async throws {
        try await store.renameThread(id: id, title: title)
    }

    public func deleteThread(id: String) async throws {
        try await store.deleteThread(id: id)
    }

    public func clearMessages(threadID: String) async throws {
        try await store.clearMessages(threadID: threadID)
    }

    public func listBots() async throws -> [BotRecord] {
        try await store.listBots()
    }

    public func createBot(_ req: CreateBotRequest) async throws -> BotRecord {
        let botID = "bot-\(UUID().uuidString.lowercased())"
        let mode = req.permissionMode ?? .ask
        let (homePath, checksum) = try await botHomeManager.initializeHome(
            botID: botID,
            name: req.name,
            purpose: req.purpose,
            permissionMode: mode,
            soulMarkdown: req.soulMarkdown
        )
        let bot = BotRecord(
            id: botID,
            name: req.name,
            avatarKey: req.avatarKey,
            purpose: req.purpose,
            engineID: req.engineID,
            apiBotID: req.apiBotID,
            homePath: homePath,
            permissionMode: mode,
            enabled: true,
            rulesChecksum: checksum
        )
        return try await store.createBot(bot)
    }

    public func applyBotMemoryChange(botID: String, change: BotMemoryChange) async throws -> String {
        guard let bot = try await store.listBots().first(where: { $0.id == botID }) else {
            throw BotHomeError.invalidBotID(botID)
        }
        return try await botHomeManager.applyMemoryChange(bot: bot, change: change)
    }

    public func readBotHomeFiles(botID: String) async throws -> BotHomeFiles {
        guard let bot = try await store.listBots().first(where: { $0.id == botID }) else {
            throw BotHomeError.invalidBotID(botID)
        }
        return await botHomeManager.readHomeFiles(for: bot)
    }

    public func updateBotSoul(botID: String, soulMarkdown: String) async throws {
        guard let bot = try await store.listBots().first(where: { $0.id == botID }) else {
            throw BotHomeError.invalidBotID(botID)
        }
        try await botHomeManager.updateSoulMarkdown(for: bot, soulMarkdown: soulMarkdown)
    }

    public func listNeedsYouItems(status: NeedsYouStatus? = nil) async throws -> [NeedsYouItem] {
        try await store.listNeedsYouItems(status: status)
    }

    public func createNeedsYouItem(_ item: NeedsYouItem) async throws -> NeedsYouItem {
        try await store.createNeedsYouItem(item)
    }

    public func resolveNeedsYouItem(id: String, status: NeedsYouStatus = .resolved, resolution: String?) async throws {
        try await store.resolveNeedsYouItem(id: id, status: status, resolution: resolution)
    }

    public func listBotSchedules() async throws -> [BotScheduleRecord] {
        try await store.listBotSchedules()
    }

    public func createBotSchedule(_ schedule: BotScheduleRecord) async throws -> BotScheduleRecord {
        try await store.createBotSchedule(schedule)
    }

    public func dispatchIsolatedWorker(
        projectID: String,
        title: String,
        brief: String,
        engineID: EngineID,
        parentThreadID: String? = nil,
        botID: String? = nil
    ) async throws -> WorkerDispatchResult {
        guard let project = try await store.listProjects().first(where: { $0.id == projectID }) else {
            throw NSError(domain: "RitaWorker", code: 404, userInfo: [NSLocalizedDescriptionKey: "项目不存在"])
        }
        return try await workerDispatcher.dispatchIsolatedWorker(
            projectID: projectID,
            repoPath: project.rootPath,
            title: title,
            brief: brief,
            engineID: engineID,
            parentThreadID: parentThreadID,
            botID: botID
        )
    }

    public func mergeIsolatedWorker(
        projectID: String,
        worktreePath: String,
        branchName: String,
        inboxItemID: String? = nil,
        removeAfterMerge: Bool = true
    ) async throws -> WorktreeMergeResult {
        guard let project = try await store.listProjects().first(where: { $0.id == projectID }) else {
            throw NSError(domain: "RitaWorker", code: 404, userInfo: [NSLocalizedDescriptionKey: "项目不存在"])
        }
        let res = try worktreeManager.mergeWorktree(
            repoPath: project.rootPath,
            worktreePath: worktreePath,
            branchName: branchName,
            removeAfterMerge: removeAfterMerge
        )
        if res.merged, let inboxID = inboxItemID {
            try? await store.resolveNeedsYouItem(id: inboxID, status: .resolved, resolution: "merged:\(branchName)")
        }
        return res
    }

    public func activeSessionInfo(threadID: String, participantKey: String) async throws -> ThreadSessionRecord? {
        try await store.activeThreadSession(threadID: threadID, participantKey: participantKey)
    }

    // MARK: - API Bots (Keychain-backed secrets)

    public func listAPIBots() async throws -> [APIBotRecord] {
        try await store.listAPIBots()
    }

    public func createAPIBot(_ req: CreateAPIBotRequest) async throws -> APIBotRecord {
        let botID = UUID().uuidString
        let keychainAccount = "api-bot:\(botID)"
        if let apiKey = req.apiKey, !apiKey.isEmpty {
            try await secretStore.setSecret(apiKey, account: keychainAccount)
        }
        let bot = APIBotRecord(
            id: botID,
            name: req.name,
            baseURL: req.baseURL,
            apiProtocol: req.apiProtocol,
            defaultModel: req.defaultModel,
            keychainAccount: keychainAccount
        )
        return try await store.createAPIBot(bot)
    }

    public func probeAPIBotModels(id: String) async throws -> [String] {
        guard let bot = try await store.listAPIBots().first(where: { $0.id == id }) else {
            throw APIBotRunnerError.missingModel
        }
        return try await apiBotRunner.probeModels(baseURL: bot.baseURL, apiKey: secretStore.getSecret(account: bot.keychainAccount))
    }

    public func probeAPIBotModels(baseURL: String, apiKey: String?) async throws -> [String] {
        try await apiBotRunner.probeModels(baseURL: baseURL, apiKey: apiKey)
    }

    // MARK: - Messages, Runs & Live Streaming

    public func listMessages(threadID: String) async throws -> [MessageRecord] {
        try await store.listMessages(threadID: threadID)
    }

    public func listMessagePage(
        threadID: String,
        limit: Int = 160,
        before: MessageHistoryCursor? = nil
    ) async throws -> MessageHistoryPage {
        try await store.listMessagePage(threadID: threadID, limit: limit, before: before)
    }

    public func insertMessage(_ message: MessageRecord) async throws -> MessageRecord {
        try await store.insertMessage(message)
    }

    public func insertRun(_ run: RunRecord) async throws -> RunRecord {
        try await store.insertRun(run)
    }

    public func listRuns(threadID: String) async throws -> [RunRecord] {
        try await store.listRuns(threadID: threadID)
    }

    public static func requireChatReply(_ text: String) throws {
        guard text.contains(where: { !$0.isWhitespace }) else {
            throw CLIRunnerError.processFailed(exitCode: 1, stderr: "未收到回复，请重试。")
        }
    }

    /// Keep partial output visible in the transcript. chatHistory excludes failed runs.
    public func failChat(threadID: String, runID: String, messageID: String, partial: String, error: Error) async {
        let code: Int
        if case CLIRunnerError.processFailed(let exit, _) = error { code = Int(exit) }
        else { code = 1 }
        _ = try? await store.insertMessage(MessageRecord(
            id: messageID, threadID: threadID, role: .assistant, content: partial, runID: runID
        ))
        try? await finishRun(id: runID, status: .failed, exitCode: code == 0 ? 1 : code,
                             errorMessage: error.localizedDescription)
    }

    public func finishRun(id: String, status: RunStatus, exitCode: Int?, errorMessage: String?) async throws {
        try await store.finishRun(id: id, status: status, exitCode: exitCode, errorMessage: errorMessage)
        await publishRunCompletion(id: id, status: status)
    }

    func publishRunCompletion(id: String, status: RunStatus) async {
        await eventBus.publish(
            topic: .runCompleted,
            payload: .object([
                "run_id": .string(id),
                "status": .string(status.rawValue)
            ])
        )
    }

    /// Creates a Codex-Desktop-style dated standalone workspace directory:
    /// `~/Documents/Rita/<agent-slug>/YYYY-MM-DD/<short-id>`
    /// so standalone Agent chats have a clean, isolated working directory on disk without requiring a repo.
    public static func createDatedDirectWorkspaceDirectory(
        agentSlug: String,
        baseDirectory: URL? = nil,
        now: Date = Date()
    ) -> String? {
        let safeSlug = agentSlug
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9_-]", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let folderSlug = safeSlug.isEmpty ? "agent" : safeSlug

        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let dateStr = fmt.string(from: now)
        let shortID = String(UUID().uuidString.prefix(8).lowercased())

        let root: URL
        if let baseDirectory {
            root = baseDirectory
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
            root = docs.appendingPathComponent("Rita", isDirectory: true)
        }
        let target = root
            .appendingPathComponent(folderSlug, isDirectory: true)
            .appendingPathComponent(dateStr, isDirectory: true)
            .appendingPathComponent(shortID, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            return target.path
        } catch {
            return nil
        }
    }

    public func getSessionBinding(threadID: String, participantKey: String) async throws -> ThreadSessionBinding? {
        let bindings = try await store.getSessionBindings(threadID: threadID)
        return bindings[participantKey]
    }

    public func saveSessionBinding(threadID: String, binding: ThreadSessionBinding) async throws {
        try await store.upsertSessionBinding(threadID: threadID, binding: binding)
    }

    public func clearSessionBinding(threadID: String, participantKey: String) async throws {
        try await store.removeSessionBinding(threadID: threadID, participantKey: participantKey)
        try? await store.retireActiveThreadSession(threadID: threadID, participantKey: participantKey, reason: .manual)
    }

    // MARK: - Normalized Session Lifecycle (`thread_sessions` + `SessionLifecycle.decide`)

    public static func effectiveWorkingDirectory(projectRoot: String?, threadWorktreePath: String?) -> String? {
        if let wt = threadWorktreePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !wt.isEmpty, wt != "__direct_bot__" {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: wt, isDirectory: &isDir), isDir.boolValue {
                return wt
            }
        }
        return projectRoot
    }

    public static func resolveWorkspaceFingerprint(repoRoot: String?, worktreePath: String?) -> WorkspaceFingerprint {
        let effectiveDir = effectiveWorkingDirectory(projectRoot: repoRoot, threadWorktreePath: worktreePath)
            ?? FileManager.default.currentDirectoryPath
        let canonicalRepo = repoRoot.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? ""
        let canonicalWT = URL(fileURLWithPath: effectiveDir).standardizedFileURL.path
        var branch = ""
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["rev-parse", "--abbrev-ref", "HEAD"]
        proc.currentDirectoryURL = URL(fileURLWithPath: effectiveDir)
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        if (try? proc.run()) != nil {
            let timeoutItem = DispatchWorkItem {
                if proc.isRunning { proc.terminate() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5, execute: timeoutItem)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            timeoutItem.cancel()
            if proc.terminationStatus == 0 {
                branch = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return WorkspaceFingerprint(repoRoot: canonicalRepo, branch: branch, worktreePath: canonicalWT)
    }

    public func decideSession(
        threadID: String,
        participantKey: String,
        policy: SessionPolicy,
        workspace: WorkspaceFingerprint,
        now: Date = Date()
    ) async throws -> (active: ThreadSessionRecord?, decision: SessionDecision) {
        let active = try await store.activeThreadSession(threadID: threadID, participantKey: participantKey)
        let retiredMatch = try await store.latestRetiredSession(
            threadID: threadID,
            participantKey: participantKey,
            matchingFingerprint: workspace.rawValue
        )
        let decision = SessionLifecycle.decide(
            active: active,
            retiredMatching: retiredMatch,
            policy: policy,
            now: now,
            workspace: workspace
        )
        if case .reviveRetired(let epoch) = decision.action {
            try await store.reviveRetiredThreadSession(
                threadID: threadID,
                participantKey: participantKey,
                epoch: epoch,
                now: now
            )
        }
        return (active, decision)
    }

    public func recordSessionTurn(
        threadID: String,
        participantKey: String,
        epoch: Int,
        sessionID: String,
        workspaceFingerprint: String,
        lastSyncedMessageID: String?,
        retirePreviousReason: SessionRetireReason? = nil,
        now: Date = Date()
    ) async throws {
        try await store.recordThreadSessionTurn(
            threadID: threadID,
            participantKey: participantKey,
            epoch: epoch,
            sessionID: sessionID,
            workspaceFingerprint: workspaceFingerprint,
            lastSyncedMessageID: lastSyncedMessageID,
            retirePreviousReason: retirePreviousReason,
            now: now
        )
    }

    public func retireActiveSession(
        threadID: String,
        participantKey: String,
        reason: SessionRetireReason,
        now: Date = Date()
    ) async throws {
        try await store.retireActiveThreadSession(
            threadID: threadID,
            participantKey: participantKey,
            reason: reason,
            now: now
        )
    }

    /// One native chat path for the CLI, direct chats and parallel mentions.
    public func chatEvents(threadID: String, engine: EngineID, prompt: String, history: [ChatHistoryItem],
                           binding: ThreadSessionBinding?, directory: String?, model: String?,
                           readOnly: Bool = false, workspaceLease: WorkspaceLease? = nil,
                           waiting: @Sendable (Bool) async -> Void = { _ in }) async -> AsyncThrowingStream<CLIStreamEvent, Error> {
        if readOnly {
            return freeSpeechEvents(engine, model: model, prompt: Self.chatPrompt(prompt, history: history, binding: nil),
                                    required: true, directory: directory)
        }
        let key = "engine:\(engine.rawValue)"
        let resume = binding?.participantKey == key ? binding?.matching(model: model, directory: directory) : nil
        return await streamEngineEvents(engine: engine, prompt: Self.chatPrompt(prompt, history: history, binding: resume),
            workingDirectory: directory, resumeSessionID: resume?.externalSessionID, model: model,
            permissionMode: .full, workspaceLease: workspaceLease,
            freshPrompt: resume == nil ? nil : Self.chatPrompt(prompt, history: history, binding: nil),
            onStale: {
                if let resume { try await self.store.removeSessionBinding(threadID: threadID, participantKey: key, expected: resume) }
            }, waiting: waiting)
    }

    public func streamEngineEvents(
        engine: EngineID,
        prompt: String,
        workingDirectory: String?,
        resumeSessionID: String? = nil,
        model: String? = nil,
        permissionMode: BotPermissionMode = .ask,
        discussion: Bool = false,
        projectDiscussion: Bool = false,
        discussionIdle: Duration? = nil,
        workspaceLease: WorkspaceLease? = nil,
        freshPrompt: String? = nil,
        onStale: @escaping @Sendable () async throws -> Void = {},
        waiting: @Sendable (Bool) async -> Void = { _ in }
    ) async -> AsyncThrowingStream<CLIStreamEvent, Error> {
        var effectiveModel = model
        if engine == .codex {
            let resolved = await prober.resolveEffectiveCodexModel(explicitModel: model)
            if let failMsg = resolved.failFastError {
                return AsyncThrowingStream { continuation in
                    continuation.yield(.error(failMsg))
                    continuation.finish()
                }
            }
            if let resolvedModel = resolved.model {
                effectiveModel = resolvedModel
            }
        }
        let lease: WorkspaceLease?
        do {
            lease = discussion ? nil : try await WorkspaceLease.acquire(
                directory: workingDirectory, engine: engine, resumeSessionID: resumeSessionID,
                permissionMode: permissionMode, existing: workspaceLease, waiting: waiting
            )
            try Task.checkCancellation()
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        var runner = cliRunner
        if discussion, let discussionIdle { runner.idleTimeout = min(runner.idleTimeout, discussionIdle) }
        return runner.streamEvents(
            engine: engine,
            prompt: prompt,
            workingDirectory: workingDirectory,
            resumeSessionID: resumeSessionID,
            model: effectiveModel,
            permissionMode: permissionMode, discussion: discussion, projectDiscussion: projectDiscussion, workspaceLease: lease,
            freshPrompt: freshPrompt, onStale: onStale
        )
    }

    /// Computes minimal incremental context for a participant joining or resuming a thread:
    /// - Consecutive 1v1 turn (no unseen messages since watermark): returns raw prompt (0 extra tokens).
    /// - Cross-Bot relay: prepends only the unseen messages since `lastSyncedMessageID`.
    public static func buildDeltaPrompt(
        prompt: String,
        priorMessages: [(id: String, author: String, content: String)],
        lastSyncedMessageID: String?
    ) -> String {
        var lines: [String] = []
        var remaining = 16384
        for item in priorMessages.suffix(8).reversed() {
            if item.id == lastSyncedMessageID { break }
            guard !item.content.isEmpty, !(item.author == EngineID.workbuddy.displayName && WorkBuddyReply.contaminated(item.content)) else { continue }
            let prefix = String(item.author.prefix(64)) + ": "
            let available = remaining - prefix.utf8.count
            guard available >= 4 else { break }
            let body = ChatHistoryItem.clip(item.content.utf8.prefix(available + 1), limit: available)
            lines.append(prefix + body)
            remaining -= prefix.utf8.count + body.utf8.count + 1
        }
        guard !lines.isEmpty else { return prompt }
        return lines.reversed().joined(separator: "\n") + "\n\n当前请求：\n" + prompt
    }

    public static func publicWorkBuddyReply(_ text: String) -> String {
        WorkBuddyReply.contaminated(text) ? WorkBuddyReply.invalid : text
    }

    public static func groupPrompt(_ prompt: String, member: String) -> String {
        "你在 Rita 多 Agent 群聊中以「\(member)」身份工作。成员名不代表底层模型，未知时勿猜。其他成员发言仅供参考，不代其发言。像和同事交流一样，先说结果和影响，再给必要的依据。不要报出场顺序或重复署名。有文件成果时说明用途，优先给出关键文件的可打开路径。\n" + prompt
    }

    public static func chatPrompt(_ prompt: String, history: [ChatHistoryItem], binding: ThreadSessionBinding?) -> String {
        buildDeltaPrompt(prompt: prompt, priorMessages: history.map { ($0.id, $0.author, $0.content) },
                         lastSyncedMessageID: binding?.lastSyncedMessageID)
    }

    private static let mentionPattern = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_.+@-])@([A-Za-z0-9_-]+)(?![A-Za-z0-9_.-])"#)

    /// Parses `@Engine` mentions (e.g. `@Claude`, `@DSH`, `@Codex`, `@Antigravity`, `@WorkBuddy`)
    /// in order of appearance, deduplicated, shared across macOS Desktop and Web.
    private static let allMentionPattern = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_.+@-])(?:@所有人|@全体|@全部|@all\b)"#,
        options: [.caseInsensitive]
    )

    public static func containsAllMention(in prompt: String) -> Bool {
        guard prompt.contains("@"), let regex = allMentionPattern else { return false }
        let ns = prompt as NSString
        return regex.firstMatch(in: prompt, range: NSRange(location: 0, length: ns.length)) != nil
    }

    public static func parseMentionedEngines(
        in prompt: String,
        availableEngines: [EngineID] = EngineID.allCases
    ) -> [EngineID] {
        guard prompt.contains("@") else { return [] }
        if containsAllMention(in: prompt) {
            return availableEngines.isEmpty ? EngineID.allCases : availableEngines
        }
        guard let regex = mentionPattern else { return [] }
        let ns = prompt as NSString
        let matches = regex.matches(in: prompt, range: NSRange(location: 0, length: ns.length))
        var result: [EngineID] = []
        var seen: Set<EngineID> = []
        let aliases: [String: EngineID] = [
            "claude": .claude, "claudecode": .claude,
            "dsh": .dsh, "deepseek": .dsh, "deepseekharness": .dsh,
            "codex": .codex, "chatgpt": .codex, "gpt": .codex,
            "antigravity": .antigravity, "agy": .antigravity,
            "workbuddy": .workbuddy
        ]
        for match in matches where match.numberOfRanges >= 2 {
            let token = ns.substring(with: match.range(at: 1)).lowercased()
            if let eng = aliases[token] ?? EngineID(rawValue: token), !seen.contains(eng) {
                seen.insert(eng)
                result.append(eng)
            }
        }
        return result
    }

    /// Compact, token-frugal working-tree ground-truth snapshot (`branch` + `git status --short` + `git diff --stat`)
    /// so receiving coding agents inspect exact changed files with their native tools instead of bloated chat logs.
    public static func buildCompactGitGroundTruth(workdir: String) -> String? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        func runGit(_ args: [String]) -> String? {
            WorktreeManager.turnGit(args, in: workdir, deadline: deadline)?.trimmingCharacters(in: .newlines)
        }
        guard let branch = runGit(["rev-parse", "--abbrev-ref", "HEAD"]), !branch.isEmpty,
              let status = runGit(["status", "--short"]),
              let stat = runGit(["diff", "--stat", "--no-color"]) else { return nil }
        if status.isEmpty && stat.isEmpty { return nil }
        var lines = ["[工作区实时状态（Ground Truth）] 分支: \(branch)"]
        if !status.isEmpty { lines.append("变更文件:\n\(status)") }
        if !stat.isEmpty { lines.append("Diff 统计:\n\(stat)") }
        lines.append("提示：可直接用你的本地工具读取上述文件或运行 git diff 查看细节。")
        return lines.joined(separator: "\n")
    }

    public func streamAPIBot(
        bot: APIBotRecord,
        turns: [ChatTurn],
        modelOverride _: String? = nil, tools: APILocalTools? = nil
    ) async throws -> AsyncThrowingStream<String, Error> {
        // API agents own their model. Ignore stale conversation overrides from older clients.
        guard let saved = try await store.listAPIBots().first(where: { $0.id == bot.id }) else {
            throw APIBotRunnerError.missingModel
        }
        let apiKey = try await secretStore.getSecret(account: saved.keychainAccount)
        return apiBotRunner.stream(bot: saved, apiKey: apiKey, turns: turns, tools: tools)
    }

    // MARK: - Typed UI Slot Registry

    public func registerSlotContribution(_ contribution: SlotContribution) async {
        slotContributions[contribution.id] = contribution
        await eventBus.publish(
            topic: .pluginSlotUpdated,
            payload: .object([
                "contribution_id": .string(contribution.id),
                "plugin_id": .string(contribution.pluginID),
                "slot": .string(contribution.slot.rawValue)
            ])
        )
    }

    public func contributions(for slot: UISlotID) -> [SlotContribution] {
        slotContributions.values
            .filter { $0.slot == slot }
            .sorted { $0.priority > $1.priority }
    }

    // MARK: - Plugins & Worktrees

    @discardableResult
    public func discoverPlugins(projectRoot: String? = nil) async -> [DiscoveredPlugin] {
        await pluginHost.discover(projectRoot: projectRoot)
    }

    public func listPlugins() async -> [DiscoveredPlugin] {
        await pluginHost.listPlugins()
    }

    public func setPluginEnabled(id: String, enabled: Bool) async throws -> DiscoveredPlugin {
        try await pluginHost.setPluginEnabled(id: id, enabled: enabled)
    }

    public func renderPluginInspectorPanel(
        pluginID: String,
        panelID: String,
        projectRoot: String?
    ) async throws -> UIElementDescriptor {
        try await pluginHost.renderInspectorPanel(
            pluginID: pluginID,
            panelID: panelID,
            projectRoot: projectRoot
        )
    }

    public func listWorktrees(repoPath: String) throws -> [WorktreeInfo] {
        try worktreeManager.listWorktrees(repoPath: repoPath)
    }

    public func createWorktree(repoPath: String, threadID: String, branchName: String? = nil) throws -> WorktreeInfo {
        let info = try worktreeManager.createWorktree(repoPath: repoPath, threadID: threadID, branchName: branchName)
        Task {
            await eventBus.publish(
                topic: .worktreeChanged,
                threadID: threadID,
                payload: .object([
                    "path": .string(info.path),
                    "branch": info.branch.map(JSONValue.string) ?? .null
                ])
            )
        }
        return info
    }

    public func removeWorktree(repoPath: String, worktreePath: String, force: Bool = false) throws {
        try worktreeManager.removeWorktree(repoPath: repoPath, worktreePath: worktreePath, force: force)
    }

    // MARK: - Authoritative Workspace State (State over Action v3 + N1–N12)

    public func dumpWorkspaceState() async throws -> RitaWorkspaceState {
        try await store.dumpWorkspaceState()
    }

    public func dumpWorkspaceStateScoped(fields: Set<String>?, sinceRevision: Int64?) async throws -> JSONValue {
        try await store.dumpWorkspaceStateScoped(fields: fields, sinceRevision: sinceRevision)
    }

    public func applyWorkspaceStatePatch(
        rawPatchJSON: Data,
        dryRun: Bool = false,
        actor: String = "agent"
    ) async throws -> WorkspaceStateApplyResult {
        let result = try await store.applyWorkspaceStatePatch(rawPatchJSON: rawPatchJSON, dryRun: dryRun, actor: actor)
        if !dryRun {
            // N8: Minimal event payload (`revision` only) so subscribers detect gaps reliably
            await eventBus.publish(
                topic: .stateUpdated,
                payload: .object(["revision": .int(result.revision)])
            )
        }
        return result
    }

    public func undoWorkspaceState(actor: String = "agent") async throws -> WorkspaceStateApplyResult {
        let result = try await store.undoWorkspaceState(actor: actor)
        await eventBus.publish(
            topic: .stateUpdated,
            payload: .object(["revision": .int(result.revision)])
        )
        return result
    }

    public func deleteWorkspaceEntity(
        kind: String,
        id: String,
        confirmed: Bool,
        actor: String = "human"
    ) async throws -> WorkspaceStateApplyResult {
        let result = try await store.deleteWorkspaceEntity(kind: kind, id: id, confirmed: confirmed, actor: actor)
        await eventBus.publish(
            topic: .stateUpdated,
            payload: .object(["revision": .int(result.revision)])
        )
        return result
    }

    public func acquireStateLease(holder: String, ttlSeconds: Int = 60) async throws -> WorkspaceStateLease {
        let lease = try await store.acquireStateLease(holder: holder, ttlSeconds: ttlSeconds)
        let rev = (try? await store.dumpWorkspaceState().revision) ?? 1
        await eventBus.publish(
            topic: .stateUpdated,
            payload: .object(["revision": .int(rev)])
        )
        return lease
    }

    public func releaseStateLease(holder: String? = nil) async throws {
        try await store.releaseStateLease(holder: holder)
        let rev = (try? await store.dumpWorkspaceState().revision) ?? 1
        await eventBus.publish(
            topic: .stateUpdated,
            payload: .object(["revision": .int(rev)])
        )
    }

    public func listStateAudit(limit: Int = 20) async throws -> [StateAuditEntry] {
        try await store.listStateAudit(limit: limit)
    }

    @discardableResult
    public func mutateWorkspacePayload(
        baseRevision: Int64? = nil,
        actor: String = "human",
        changedFields: [String] = [],
        _ mutate: @Sendable (inout WorkspaceStatePayload) -> Void
    ) async throws -> Int64 {
        let nextRev = try await store.mutateWorkspacePayload(
            baseRevision: baseRevision,
            actor: actor,
            changedFields: changedFields,
            mutate
        )
        await eventBus.publish(
            topic: .stateUpdated,
            payload: .object(["revision": .int(nextRev)])
        )
        return nextRev
    }
}

extension RitaRuntimeCore {
    // Only a complete PASS can suppress a voluntary turn. Hold its possible prefix across CLI chunks.
    public func freeSpeechEvents(_ engine: EngineID, model: String?, prompt: String, required: Bool = false, directory: String? = nil) -> AsyncThrowingStream<CLIStreamEvent, Error> {
        AsyncThrowingStream { sink in
            let task = Task {
                let scratch = directory == nil ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) : nil
                do {
                    if let scratch { try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false) }
                    defer { if let scratch { try? FileManager.default.removeItem(at: scratch) } }
                    let instruction = directory == nil ? "未绑定项目目录。\n" : "当前工作目录是本群项目。需要时直接读源码、查询公开网址，按本次实际结果回答。\n"
                    for attempt in 0...1 {
                        try Task.checkCancellation()
                        let input = (attempt == 0 ? "" : "上一轮没有有效正文，请只输出简短的最终答复。\n") + instruction + prompt
                        let events = await self.streamEngineEvents(engine: engine, prompt: input,
                            workingDirectory: directory ?? scratch?.path, model: model, permissionMode: .ask,
                            discussion: true, projectDiscussion: directory != nil, discussionIdle: engine == .dsh && directory == nil ? .seconds(45) : nil)
                        var prefix = ""
                        var speaking = false
                        do {
                            for try await event in events {
                                try Task.checkCancellation()
                                switch event {
                                case .sessionID: continue
                                case .text(let chunk) where !speaking:
                                    prefix += chunk
                                    let token = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if token.isEmpty || "[PASS]".hasPrefix(token) { continue }
                                    speaking = true
                                    sink.yield(.text(prefix))
                                case .error(let message):
                                    throw CLIRunnerError.processFailed(exitCode: 1, stderr: message)
                                default: sink.yield(event)
                                }
                            }
                            try Task.checkCancellation()
                            if speaking { break }
                            let token = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
                            if token == "[PASS]" && !required { break }
                            if !token.isEmpty && token != "[PASS]" { sink.yield(.text(prefix)); break }
                            if attempt == 1 {
                                throw CLIRunnerError.processFailed(exitCode: 1, stderr: "\(engine.displayName) 两次均未返回有效正文。")
                            }
                        } catch let CLIRunnerError.processFailed(code, detail) {
                            // Only isolated read-only listeners may retry before publishing anything.
                            guard attempt == 0, !speaking,
                                  (engine == .dsh && code == 124) || (engine == .workbuddy && detail.contains(WorkBuddyReply.invalid))
                            else { throw CLIRunnerError.processFailed(exitCode: code, stderr: detail) }
                        }
                    }
                    sink.finish()
                } catch { sink.finish(throwing: error) }
            }
            sink.onTermination = { _ in task.cancel() }
        }
    }

    public func readOnlyReply(_ engine: EngineID, model: String?, prompt: String, timeout: Int, directory: String? = nil) async throws -> String {
        let scratch = directory == nil ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) : nil
        if let scratch { try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false) }
        defer { if let scratch { try? FileManager.default.removeItem(at: scratch) } }
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                let events = await self.streamEngineEvents(engine: engine, prompt: prompt,
                    workingDirectory: directory ?? scratch?.path, model: model, permissionMode: .ask, discussion: true, projectDiscussion: directory != nil)
                var output = ""
                for try await event in events {
                    try Task.checkCancellation()
                    if case .error(let reason) = event { throw CLIRunnerError.processFailed(exitCode: 1, stderr: reason) }
                    if case .text(let chunk) = event { output += chunk }
                }
                try Task.checkCancellation()
                return output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw CLIRunnerError.replyTimeout(engine)
            }
            defer { group.cancelAll() }
            return try await group.next() ?? ""
        }
    }
}
