import Foundation
import RitaProtocol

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
    public let worktreeManager: WorktreeManager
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
        prober: EngineProber = EngineProber()
    ) throws {
        self.config = config
        let db = try SQLiteStore(path: config.dbPath)
        let secrets = secretStore ?? MacOSKeychainStore(service: config.keychainService)
        self.store = db
        self.eventBus = EventBus()
        self.secretStore = secrets
        self.secretBroker = SecretBroker(secretStore: secrets)
        self.pluginHost = PluginHost(store: db)
        self.worktreeManager = WorktreeManager(dataDir: config.dataDir)
        self.prober = prober
        self.cliRunner = CLIRunner(prober: prober)
        self.apiBotRunner = APIBotRunner()
        self.codexQuotaFetcher = CodexQuotaFetcher()
        self.antigravityQuotaFetcher = AntigravityQuotaFetcher(prober: prober)
        self.startedAt = Date()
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

    public func listThreads(projectID: String? = nil) async throws -> [ThreadRecord] {
        try await store.listThreads(projectID: projectID)
    }

    public func createThread(_ req: CreateThreadRequest) async throws -> ThreadRecord {
        let thread = ThreadRecord(
            projectID: req.projectID,
            title: req.title,
            engineID: req.engineID,
            apiBotID: req.apiBotID
        )
        return try await store.createThread(thread)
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

    public func probeAPIBotModels(baseURL: String, apiKey: String?) async throws -> [String] {
        try await apiBotRunner.probeModels(baseURL: baseURL, apiKey: apiKey)
    }

    // MARK: - Messages, Runs & Live Streaming

    public func listMessages(threadID: String) async throws -> [MessageRecord] {
        try await store.listMessages(threadID: threadID)
    }

    public func insertMessage(_ message: MessageRecord) async throws -> MessageRecord {
        try await store.insertMessage(message)
    }

    public func insertRun(_ run: RunRecord) async throws -> RunRecord {
        try await store.insertRun(run)
    }

    public func finishRun(id: String, status: RunStatus, exitCode: Int?, errorMessage: String?) async throws {
        try await store.finishRun(id: id, status: status, exitCode: exitCode, errorMessage: errorMessage)
        await eventBus.publish(
            topic: .runCompleted,
            payload: .object([
                "run_id": .string(id),
                "status": .string(status.rawValue)
            ])
        )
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
    }

    public func streamEngineEvents(
        engine: EngineID,
        prompt: String,
        workingDirectory: String?,
        resumeSessionID: String? = nil,
        model: String? = nil
    ) -> AsyncThrowingStream<CLIStreamEvent, Error> {
        cliRunner.streamEvents(
            engine: engine,
            prompt: prompt,
            workingDirectory: workingDirectory,
            resumeSessionID: resumeSessionID,
            model: model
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
        let unseen: [(id: String, author: String, content: String)]
        if let watermark = lastSyncedMessageID,
           let idx = priorMessages.lastIndex(where: { $0.id == watermark }) {
            let nextIdx = priorMessages.index(after: idx)
            unseen = nextIdx < priorMessages.endIndex ? Array(priorMessages[nextIdx...]) : []
        } else {
            unseen = Array(priorMessages.suffix(8))
        }

        let nonEmpty = unseen.filter { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else {
            return prompt
        }

        let contextBlock = nonEmpty
            .map { "\($0.author): \($0.content)" }
            .joined(separator: "\n\n")
        return "以下是本线程中你尚未看到的增量消息上下文：\n\(contextBlock)\n\n当前指令：\n\(prompt)"
    }

    public func streamAPIBot(
        bot: APIBotRecord,
        turns: [ChatTurn],
        modelOverride: String? = nil
    ) async throws -> AsyncThrowingStream<String, Error> {
        let apiKey = try await secretStore.getSecret(account: bot.keychainAccount)
        let effectiveBot: APIBotRecord
        if let override = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            effectiveBot = APIBotRecord(
                id: bot.id,
                name: bot.name,
                baseURL: bot.baseURL,
                apiProtocol: bot.apiProtocol,
                defaultModel: override,
                keychainAccount: bot.keychainAccount,
                createdAt: bot.createdAt,
                updatedAt: bot.updatedAt
            )
        } else {
            effectiveBot = bot
        }
        return apiBotRunner.stream(bot: effectiveBot, apiKey: apiKey, turns: turns)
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
}
