import Foundation
import Observation
import RitaProtocol
import RitaRuntime

struct PrototypeMessage: Identifiable, Equatable {
    let id: String
    let role: MessageRole
    let authorName: String
    let engineID: EngineID?
    var content: String
    let codeSnippet: String?
    let codeLanguage: String?
    let replyPreview: String?
    let timestamp: Date
    var latencyText: String?
    var errorText: String?

    init(
        id: String = UUID().uuidString,
        role: MessageRole,
        authorName: String,
        engineID: EngineID? = nil,
        content: String,
        codeSnippet: String? = nil,
        codeLanguage: String? = nil,
        replyPreview: String? = nil,
        timestamp: Date = Date(),
        latencyText: String? = nil,
        errorText: String? = nil
    ) {
        self.id = id
        self.role = role
        self.authorName = authorName
        self.engineID = engineID
        self.content = content
        self.codeSnippet = codeSnippet
        self.codeLanguage = codeLanguage
        self.replyPreview = replyPreview
        self.timestamp = timestamp
        self.latencyText = latencyText
        self.errorText = errorText
    }
}

struct RitaBotProfile: Identifiable, Equatable {
    let id: String
    let name: String
    let engineID: EngineID?
    let apiBotID: String?
    let isOnline: Bool
}

enum SidebarSelection: Hashable {
    case bot(String)
    case thread(String)
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case files = "文件"
    case diff = "Git"
    case browser = "浏览器"

    var id: String { rawValue }
}

/// Plugin-registerable right-sidebar panel definition.
/// Core ships only essential panels (`文件`, `Git`, `浏览器`); future plugins register here automatically.
struct InspectorPanelDefinition: Identifiable, Equatable {
    let id: String
    let title: String
    let systemImage: String
    let tint: String // "orange", "green", "blue", "indigo"
    let shortcutHint: String?
    let builtInTab: InspectorTab?
    let pluginID: String?

    init(
        id: String,
        title: String,
        systemImage: String,
        tint: String,
        shortcutHint: String? = nil,
        builtInTab: InspectorTab? = nil,
        pluginID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.shortcutHint = shortcutHint
        self.builtInTab = builtInTab
        self.pluginID = pluginID
    }
}

struct InspectorTabInstance: Identifiable, Equatable {
    let id: String
    var panelID: String? // nil means the DSH-style "开始" (Start) launcher tab
    var title: String
    var systemImage: String

    static func startTab() -> InspectorTabInstance {
        InspectorTabInstance(
            id: UUID().uuidString,
            panelID: nil,
            title: "开始",
            systemImage: "safari"
        )
    }

    static func from(definition: InspectorPanelDefinition) -> InspectorTabInstance {
        InspectorTabInstance(
            id: UUID().uuidString,
            panelID: definition.id,
            title: definition.title,
            systemImage: definition.systemImage
        )
    }
}

enum BrowserMode: String, CaseIterable, Identifiable {
    case embedded = "内置预览"
    case sharedChrome = "本机 Chrome"

    var id: String { rawValue }
}

@Observable
@MainActor
final class AppStore {
    private var runtimeCore: RitaRuntimeCore?
    private var localServer: LocalServer?
    private var eventListenerTask: Task<Void, Never>?

    var projects: [ProjectRecord] = []
    var threads: [ThreadRecord] = []
    var engines: [EngineRecord] = []
    var apiBots: [APIBotRecord] = []
    var liveQuotas: [EngineQuotaInfo] = []
    var botAliases: [String: String] = [:]
    var projectModels: [String: String] = [:]
    var health: HealthResponse?

    var selectedProjectID: String?
    var selectedThreadID: String?
    var sidebarSelection: SidebarSelection?
    var activeEngineID: EngineID = .codex
    var activeAPIBotID: String?

    var messagesByThread: [String: [PrototypeMessage]] = [:]
    var composerText: String = ""
    var quotedMessage: PrototypeMessage?

    var isProbingEngines = false
    var isStreaming = false
    var lastErrorMessage: String?

    private var activeStreamTask: Task<Void, Never>?

    // UI popover, inspector, palette & sheet state
    var showQuotaPopover = false
    var showAPIBotSheet = false
    var showCommandPalette = false
    var showInspector = false
    var inspectorTab: InspectorTab = .files
    var registeredInspectorPanels: [InspectorPanelDefinition] = [
        InspectorPanelDefinition(
            id: "core.files",
            title: "文件",
            systemImage: "folder.fill",
            tint: "orange",
            shortcutHint: nil,
            builtInTab: .files
        ),
        InspectorPanelDefinition(
            id: "core.git",
            title: "Git",
            systemImage: "arrow.triangle.branch",
            tint: "green",
            shortcutHint: nil,
            builtInTab: .diff
        ),
        InspectorPanelDefinition(
            id: "core.browser",
            title: "浏览器",
            systemImage: "globe",
            tint: "blue",
            shortcutHint: "⌘T",
            builtInTab: .browser
        )
    ]
    var inspectorTabs: [InspectorTabInstance] = [InspectorTabInstance.startTab()]
    var activeInspectorTabID: String?
    var browserMode: BrowserMode = .embedded
    var browserURLString: String = "http://localhost:3000"

    var selectedProject: ProjectRecord? {
        projects.first { $0.id == selectedProjectID }
    }

    var selectedThread: ThreadRecord? {
        threads.first { $0.id == selectedThreadID }
    }

    var currentMessages: [PrototypeMessage] {
        guard let tid = selectedThreadID else { return [] }
        return messagesByThread[tid] ?? []
    }

    var activeTargetDisplayName: String {
        if let botID = activeAPIBotID, let bot = apiBots.first(where: { $0.id == botID }) {
            return botAliases["api:\(bot.id)"] ?? bot.name
        }
        return botAliases["engine:\(activeEngineID.rawValue)"] ?? activeEngineID.displayName
    }

    var activeBot: RitaBotProfile? {
        bots.first { $0.id == activeBotID }
    }

    var isDirectBotMode: Bool {
        if case .bot = sidebarSelection { return true }
        return false
    }

    var readyEngineCount: Int {
        engines.filter { $0.status == .ready }.count
    }

    /// Unified list of Rita Bots (digital teammates/contacts):
    /// bound local Agent Harnesses (ready first) + user-created API Bots.
    var bots: [RitaBotProfile] {
        let engineOrder: [EngineID] = [.codex, .claude, .antigravity, .dsh, .workbuddy]
        let engineBots: [RitaBotProfile] = engineOrder.map { id in
            let record = engines.first { $0.id == id }
            let key = "engine:\(id.rawValue)"
            return RitaBotProfile(
                id: key,
                name: botAliases[key] ?? id.displayName,
                engineID: id,
                apiBotID: nil,
                isOnline: record?.status == .ready
            )
        }
        let sortedEngineBots = engineBots.sorted { lhs, rhs in
            if lhs.isOnline != rhs.isOnline { return lhs.isOnline }
            return false
        }
        let customBots: [RitaBotProfile] = apiBots.map { bot in
            let key = "api:\(bot.id)"
            return RitaBotProfile(
                id: key,
                name: botAliases[key] ?? bot.name,
                engineID: nil,
                apiBotID: bot.id,
                isOnline: true
            )
        }
        return sortedEngineBots + customBots
    }

    func renameBot(id: String, newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            botAliases.removeValue(forKey: id)
        } else {
            botAliases[id] = trimmed
        }
        if let core = runtimeCore,
           let data = try? JSONSerialization.data(withJSONObject: botAliases),
           let json = String(data: data, encoding: .utf8) {
            try? await core.store.upsertPluginState(
                PluginStateRecord(pluginID: "core.bot_aliases", enabled: true, stateJSON: json)
            )
        }
    }

    var activeBotID: String {
        if let botID = activeAPIBotID {
            return "api:\(botID)"
        }
        return "engine:\(activeEngineID.rawValue)"
    }

    private var activeProjectModelKey: String {
        let pid = selectedProjectID ?? "default"
        return "\(pid)::\(activeBotID)"
    }

    /// Project-scoped model preference for the currently active Agent or API provider.
    var activeModel: String? {
        if let saved = projectModels[activeProjectModelKey], !saved.isEmpty {
            return saved
        }
        if let botID = activeAPIBotID, let bot = apiBots.first(where: { $0.id == botID }) {
            return bot.defaultModel
        }
        return nil
    }

    var presetModelsForActiveTarget: [String] {
        if let botID = activeAPIBotID, let bot = apiBots.first(where: { $0.id == botID }) {
            return [bot.defaultModel].compactMap { $0 }
        }
        switch activeEngineID {
        case .codex:
            return ["gpt-5.3-codex", "gpt-5.4", "o3"]
        case .claude:
            return ["claude-opus-4-6", "claude-sonnet-4-6", "claude-haiku-4-5"]
        case .antigravity:
            return ["gemini-3-pro", "gemini-2.5-pro", "gemini-2.5-flash"]
        case .dsh:
            return ["deepseek-reasoner", "deepseek-chat"]
        case .workbuddy:
            return ["claude-sonnet-4-6", "deepseek-reasoner"]
        }
    }

    func setActiveModel(_ model: String?) async {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            projectModels.removeValue(forKey: activeProjectModelKey)
        } else {
            projectModels[activeProjectModelKey] = trimmed
        }
        if let core = runtimeCore,
           let data = try? JSONSerialization.data(withJSONObject: projectModels),
           let json = String(data: data, encoding: .utf8) {
            try? await core.store.upsertPluginState(
                PluginStateRecord(pluginID: "core.project_models", enabled: true, stateJSON: json)
            )
        }
    }

    /// Returns true if a thread is a 1v1 direct chat backing a top-level Bot contact
    /// (so it stays represented by the Bot row and is never duplicated under Project threads).
    func isDirectBotThread(_ thread: ThreadRecord) -> Bool {
        if thread.worktreePath == "__direct_bot__" {
            return true
        }
        // Also hide legacy direct threads created with exact Bot display name or default engine name
        var botNames = Set(bots.map(\.name))
        for eng in EngineID.allCases { botNames.insert(eng.displayName) }
        return botNames.contains(thread.title)
    }

    func handleSidebarSelectionChange(_ selection: SidebarSelection?) async {
        guard let selection else { return }
        switch selection {
        case .bot(let botID):
            if let bot = bots.first(where: { $0.id == botID }) {
                await openDirectChat(with: bot)
            }
        case .thread(let threadID):
            selectedThreadID = threadID
            if let thread = threads.first(where: { $0.id == threadID }) {
                selectedProjectID = thread.projectID
                if let apiID = thread.apiBotID {
                    activeAPIBotID = apiID
                } else if let eng = thread.engineID {
                    activeAPIBotID = nil
                    activeEngineID = eng
                }
            }
        }
    }

    func openDirectChat(with bot: RitaBotProfile) async {
        if let apiID = bot.apiBotID {
            activeAPIBotID = apiID
        } else if let engine = bot.engineID {
            activeAPIBotID = nil
            activeEngineID = engine
        }

        // Reuse existing direct chat with this Bot if present
        if let existing = threads.first(where: { thread in
            isDirectBotThread(thread)
                && thread.engineID == bot.engineID
                && thread.apiBotID == bot.apiBotID
                && thread.title == bot.name
        }) {
            selectedThreadID = existing.id
            return
        }

        guard let core = runtimeCore, let projectID = selectedProjectID else { return }
        do {
            let created = try await core.createThread(
                CreateThreadRequest(
                    projectID: projectID,
                    title: bot.name,
                    engineID: bot.engineID,
                    apiBotID: bot.apiBotID
                )
            )
            threads.insert(created, at: 0)
            selectedThreadID = created.id
            messagesByThread[created.id] = []
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Resolves leading `@BotName` mention in composer text to route a group message to that Bot.
    func resolveMentionTarget(from text: String) -> (bot: RitaBotProfile?, cleanedPrompt: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@") else { return (nil, trimmed) }
        let afterAt = String(trimmed.dropFirst())
        for bot in bots {
            let candidateNames = [bot.name, bot.engineID?.rawValue].compactMap { $0 }
            for name in candidateNames {
                if afterAt.lowercased().hasPrefix(name.lowercased()) {
                    let remainder = String(afterAt.dropFirst(name.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return (bot, remainder.isEmpty ? trimmed : remainder)
                }
            }
        }
        return (nil, trimmed)
    }

    var activeEngineQuota: EngineQuotaInfo? {
        guard activeAPIBotID == nil else { return nil }
        return liveQuotas.first { $0.engineID == activeEngineID }
    }

    var primaryQuota: EngineQuotaInfo? {
        liveQuotas.first { $0.engineID == .codex } ?? liveQuotas.first
    }

    func bootstrap() async {
        do {
            let config = RuntimeConfig.fromEnvironment()
            let core = try RitaRuntimeCore(config: config)
            self.runtimeCore = core

            // Start embedded UDS LocalServer + write runtime.json (0600) so `rita` CLI can notify this UI
            let server = LocalServer(core: core, config: config)
            _ = try? server.start()
            self.localServer = server

            // Subscribe to EventBus so messages written by `rita chat` CLI refresh immediately
            let stream = await core.eventBus.subscribe(topics: [.runCompleted])
            self.eventListenerTask = Task { [weak self] in
                for await event in stream {
                    guard let self, let tid = event.threadID else { continue }
                    await self.reloadThreadMessages(threadID: tid)
                }
            }

            await probeEngines()
            try await loadWorkspaceData(core: core)
            await loadPlugins()
            self.health = try await core.health()
        } catch {
            self.lastErrorMessage = error.localizedDescription
        }
    }

    func reloadThreadMessages(threadID: String) async {
        guard let core = runtimeCore else { return }
        if let stored = try? await core.listMessages(threadID: threadID) {
            let threadEngine = threads.first(where: { $0.id == threadID })?.engineID
            messagesByThread[threadID] = stored.map { rec in
                PrototypeMessage(
                    id: rec.id,
                    role: rec.role,
                    authorName: rec.role == .user ? "你" : (threadEngine?.displayName ?? "Agent"),
                    engineID: rec.role == .assistant ? threadEngine : nil,
                    content: rec.content,
                    timestamp: rec.createdAt
                )
            }
        }
    }

    func probeEngines() async {
        guard let core = runtimeCore else { return }
        isProbingEngines = true
        defer { isProbingEngines = false }
        do {
            self.engines = try await core.probeEngines()
            self.liveQuotas = try await core.fetchLiveQuotas()
            self.health = try await core.health()
            self.lastErrorMessage = nil
        } catch {
            self.lastErrorMessage = error.localizedDescription
        }
    }

    func selectProject(_ id: String) {
        selectedProjectID = id
        if let first = threads.first(where: { $0.projectID == id }) {
            selectedThreadID = first.id
        } else {
            selectedThreadID = nil
        }
    }

    func createNewThread() async {
        guard let core = runtimeCore, let projectID = selectedProjectID else { return }
        do {
            let created = try await core.createThread(
                CreateThreadRequest(
                    projectID: projectID,
                    title: "新会话",
                    engineID: activeAPIBotID == nil ? activeEngineID : nil,
                    apiBotID: activeAPIBotID
                )
            )
            threads.insert(created, at: 0)
            selectedThreadID = created.id
            sidebarSelection = .thread(created.id)
            messagesByThread[created.id] = []
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func renameThread(id: String, newTitle: String) async {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let core = runtimeCore else { return }
        do {
            try await core.renameThread(id: id, title: trimmed)
            if let idx = threads.firstIndex(where: { $0.id == id }) {
                let old = threads[idx]
                threads[idx] = ThreadRecord(
                    id: old.id,
                    projectID: old.projectID,
                    title: trimmed,
                    engineID: old.engineID,
                    apiBotID: old.apiBotID,
                    worktreePath: old.worktreePath,
                    createdAt: old.createdAt,
                    updatedAt: Date()
                )
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func deleteThread(id: String) async {
        guard let core = runtimeCore else { return }
        do {
            try await core.deleteThread(id: id)
            threads.removeAll { $0.id == id }
            messagesByThread.removeValue(forKey: id)
            if selectedThreadID == id {
                if let next = threads.first(where: { !isDirectBotThread($0) }) {
                    selectedThreadID = next.id
                    sidebarSelection = .thread(next.id)
                } else if let firstBot = bots.first {
                    sidebarSelection = .bot(firstBot.id)
                    await openDirectChat(with: firstBot)
                } else {
                    selectedThreadID = nil
                    sidebarSelection = nil
                }
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func clearCurrentThread(threadID: String) async {
        guard let core = runtimeCore else { return }
        do {
            try await core.clearMessages(threadID: threadID)
            messagesByThread[threadID] = []
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func clearDirectChat(for bot: RitaBotProfile) async {
        if let existing = threads.first(where: { thread in
            isDirectBotThread(thread)
                && thread.engineID == bot.engineID
                && thread.apiBotID == bot.apiBotID
        }) {
            await clearCurrentThread(threadID: existing.id)
        }
    }

    func appendToComposer(_ snippet: String) {
        if composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            composerText = snippet
        } else {
            composerText += "\n" + snippet
        }
    }

    var activeInspectorTab: InspectorTabInstance? {
        if let id = activeInspectorTabID, let found = inspectorTabs.first(where: { $0.id == id }) {
            return found
        }
        return inspectorTabs.first
    }

    func registerInspectorPanel(_ definition: InspectorPanelDefinition) {
        if let idx = registeredInspectorPanels.firstIndex(where: { $0.id == definition.id }) {
            registeredInspectorPanels[idx] = definition
        } else {
            registeredInspectorPanels.append(definition)
        }
    }

    func openNewInspectorStartTab() {
        let tab = InspectorTabInstance.startTab()
        inspectorTabs.append(tab)
        activeInspectorTabID = tab.id
        showInspector = true
    }

    func activatePanelInCurrentOrNewTab(_ definition: InspectorPanelDefinition) {
        if let currentID = activeInspectorTab?.id,
           let idx = inspectorTabs.firstIndex(where: { $0.id == currentID }),
           inspectorTabs[idx].panelID == nil {
            // Replace the Start launcher tab in place
            inspectorTabs[idx] = InspectorTabInstance(
                id: currentID,
                panelID: definition.id,
                title: definition.title,
                systemImage: definition.systemImage
            )
            activeInspectorTabID = currentID
        } else if let existing = inspectorTabs.first(where: { $0.panelID == definition.id }) {
            activeInspectorTabID = existing.id
        } else {
            let newTab = InspectorTabInstance.from(definition: definition)
            inspectorTabs.append(newTab)
            activeInspectorTabID = newTab.id
        }
        if let builtIn = definition.builtInTab {
            inspectorTab = builtIn
        }
        showInspector = true
    }

    func closeInspectorTab(id: String) {
        inspectorTabs.removeAll { $0.id == id }
        if inspectorTabs.isEmpty {
            let start = InspectorTabInstance.startTab()
            inspectorTabs = [start]
            activeInspectorTabID = start.id
        } else if activeInspectorTabID == id {
            activeInspectorTabID = inspectorTabs.last?.id
        }
    }

    func loadPlugins() async {
        guard let core = runtimeCore else { return }
        let discovered = await core.discoverPlugins(projectRoot: selectedProject?.rootPath)
        for plugin in discovered where plugin.enabled {
            for panel in plugin.manifest.inspectorPanels {
                registerInspectorPanel(
                    InspectorPanelDefinition(
                        id: panel.id,
                        title: panel.title,
                        systemImage: panel.systemImage,
                        tint: panel.tint ?? "indigo",
                        shortcutHint: panel.shortcutHint,
                        builtInTab: nil,
                        pluginID: plugin.id
                    )
                )
            }
        }
    }

    func renderPluginPanel(pluginID: String, panelID: String) async throws -> UIElementDescriptor {
        guard let core = runtimeCore else {
            return .label(text: "运行时未就绪", tone: .error)
        }
        return try await core.renderPluginInspectorPanel(
            pluginID: pluginID,
            panelID: panelID,
            projectRoot: selectedProject?.rootPath
        )
    }

    func openInspector(tab: InspectorTab, url: String? = nil) {
        inspectorTab = tab
        if let url, !url.isEmpty {
            browserURLString = url
        }
        if let def = registeredInspectorPanels.first(where: { $0.builtInTab == tab }) {
            activatePanelInCurrentOrNewTab(def)
        } else {
            showInspector = true
        }
    }

    func createAPIBot(
        name: String,
        baseURL: String,
        apiProtocol: APIBotProtocol,
        defaultModel: String?,
        apiKey: String?
    ) async -> Bool {
        guard let core = runtimeCore else { return false }
        do {
            let bot = try await core.createAPIBot(
                CreateAPIBotRequest(
                    name: name,
                    baseURL: baseURL,
                    apiProtocol: apiProtocol,
                    defaultModel: defaultModel?.isEmpty == true ? nil : defaultModel,
                    apiKey: apiKey?.isEmpty == true ? nil : apiKey
                )
            )
            apiBots.insert(bot, at: 0)
            activeAPIBotID = bot.id
            lastErrorMessage = nil
            return true
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    func probeModels(baseURL: String, apiKey: String?) async throws -> [String] {
        guard let core = runtimeCore else { return [] }
        return try await core.probeAPIBotModels(baseURL: baseURL, apiKey: apiKey)
    }

    func stopStreaming() {
        activeStreamTask?.cancel()
        activeStreamTask = nil
        isStreaming = false
    }

    func handoffMessage(_ message: PrototypeMessage, to engine: EngineID) {
        activeAPIBotID = nil
        activeEngineID = engine
        quotedMessage = message
        composerText = "请接手继续处理上述结论："
    }

    func sendMessage() async {
        let rawTrimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty, let threadID = selectedThreadID, let core = runtimeCore else { return }

        stopStreaming()

        let (mentionedBot, trimmed) = resolveMentionTarget(from: rawTrimmed)
        if let mentionedBot {
            if let apiID = mentionedBot.apiBotID {
                activeAPIBotID = apiID
            } else if let eng = mentionedBot.engineID {
                activeAPIBotID = nil
                activeEngineID = eng
            }
        }

        let replyPreview = quotedMessage?.content
        let replyToID = quotedMessage?.id
        let promptText: String
        if let replyPreview, !replyPreview.isEmpty {
            promptText = "引用上下文：\n\(replyPreview)\n\n\(trimmed)"
        } else {
            promptText = trimmed
        }

        let userMsg = PrototypeMessage(
            role: .user,
            authorName: "你",
            content: trimmed,
            replyPreview: replyPreview
        )
        messagesByThread[threadID, default: []].append(userMsg)
        composerText = ""
        quotedMessage = nil
        lastErrorMessage = nil

        // Persist user message
        _ = try? await core.insertMessage(MessageRecord(
            id: userMsg.id,
            threadID: threadID,
            role: .user,
            content: trimmed,
            replyToID: replyToID
        ))

        let selectedBot = activeAPIBotID.flatMap { id in apiBots.first(where: { $0.id == id }) }
        let selectedEngine = activeEngineID
        let targetName = selectedBot?.name ?? selectedEngine.displayName
        let workingDir = selectedProject?.rootPath

        let runID = UUID().uuidString
        let runRecord = RunRecord(
            id: runID,
            threadID: threadID,
            targetKind: selectedBot != nil ? "api_bot" : "engine",
            targetID: selectedBot?.id ?? selectedEngine.rawValue,
            status: .running
        )
        _ = try? await core.insertRun(runRecord)

        let assistantMsgID = UUID().uuidString
        let placeholder = PrototypeMessage(
            id: assistantMsgID,
            role: .assistant,
            authorName: targetName,
            engineID: selectedBot == nil ? selectedEngine : nil,
            content: ""
        )
        messagesByThread[threadID, default: []].append(placeholder)

        isStreaming = true
        let startedAt = Date()

        // Capture prior messages (excluding current user message & assistant placeholder) for watermark delta sync
        let priorBeforeCurrent = (messagesByThread[threadID] ?? [])
            .dropLast(2)
            .map { (id: $0.id, author: $0.authorName, content: $0.content) }

        // Capture prior turns (including current user message) for stateless API Bots
        let priorTurns: [ChatTurn] = (messagesByThread[threadID] ?? [])
            .dropLast()
            .filter { $0.role == .user || $0.role == .assistant }
            .map { ChatTurn(role: $0.role.rawValue, content: $0.content) }

        let participantKey = selectedBot.map { "api:\($0.id)" } ?? "engine:\(selectedEngine.rawValue)"
        let chosenModel = activeModel

        let task = Task { [weak self] in
            guard let self else { return }
            var accumulated = ""
            var capturedSessionID: String?
            do {
                if let bot = selectedBot {
                    let stream = try await core.streamAPIBot(bot: bot, turns: priorTurns, modelOverride: chosenModel)
                    for try await chunk in stream {
                        if Task.isCancelled { break }
                        accumulated.append(chunk)
                        self.updateAssistantMessage(threadID: threadID, messageID: assistantMsgID) { msg in
                            msg.content = accumulated
                        }
                    }
                } else {
                    let existingBinding = try? await core.getSessionBinding(
                        threadID: threadID,
                        participantKey: participantKey
                    )
                    capturedSessionID = existingBinding?.externalSessionID
                    let effectivePrompt = RitaRuntimeCore.buildDeltaPrompt(
                        prompt: promptText,
                        priorMessages: priorBeforeCurrent,
                        lastSyncedMessageID: existingBinding?.lastSyncedMessageID
                    )

                    do {
                        let stream = await core.streamEngineEvents(
                            engine: selectedEngine,
                            prompt: effectivePrompt,
                            workingDirectory: workingDir,
                            resumeSessionID: existingBinding?.externalSessionID,
                            model: chosenModel
                        )
                        for try await event in stream {
                            if Task.isCancelled { break }
                            switch event {
                            case .sessionID(let sid):
                                capturedSessionID = sid
                            case .text(let chunk):
                                accumulated.append(chunk)
                                self.updateAssistantMessage(threadID: threadID, messageID: assistantMsgID) { msg in
                                    msg.content = accumulated
                                }
                            case .error(let errMsg):
                                self.updateAssistantMessage(threadID: threadID, messageID: assistantMsgID) { msg in
                                    msg.errorText = errMsg
                                }
                            }
                        }
                    } catch {
                        // Self-healing: if resume failed before emitting any text, clear stale session and retry fresh
                        if existingBinding != nil && accumulated.isEmpty && !Task.isCancelled {
                            try? await core.clearSessionBinding(threadID: threadID, participantKey: participantKey)
                            capturedSessionID = nil
                            let freshPrompt = RitaRuntimeCore.buildDeltaPrompt(
                                prompt: promptText,
                                priorMessages: priorBeforeCurrent,
                                lastSyncedMessageID: nil
                            )
                            let retryStream = await core.streamEngineEvents(
                                engine: selectedEngine,
                                prompt: freshPrompt,
                                workingDirectory: workingDir,
                                resumeSessionID: nil,
                                model: chosenModel
                            )
                            for try await event in retryStream {
                                if Task.isCancelled { break }
                                switch event {
                                case .sessionID(let sid):
                                    capturedSessionID = sid
                                case .text(let chunk):
                                    accumulated.append(chunk)
                                    self.updateAssistantMessage(threadID: threadID, messageID: assistantMsgID) { msg in
                                        msg.content = accumulated
                                    }
                                case .error(let errMsg):
                                    self.updateAssistantMessage(threadID: threadID, messageID: assistantMsgID) { msg in
                                        msg.errorText = errMsg
                                    }
                                }
                            }
                        } else {
                            throw error
                        }
                    }
                }

                let elapsed = String(format: "%.2fs", Date().timeIntervalSince(startedAt))
                let finalStatus: RunStatus = Task.isCancelled ? .cancelled : .completed
                self.updateAssistantMessage(threadID: threadID, messageID: assistantMsgID) { msg in
                    msg.latencyText = elapsed
                    if msg.content.isEmpty && finalStatus == .cancelled {
                        msg.content = "已停止"
                    }
                }

                if !accumulated.isEmpty {
                    _ = try? await core.insertMessage(MessageRecord(
                        id: assistantMsgID,
                        threadID: threadID,
                        role: .assistant,
                        content: accumulated,
                        runID: runID
                    ))
                }
                if let sid = capturedSessionID, !sid.isEmpty {
                    try? await core.saveSessionBinding(
                        threadID: threadID,
                        binding: ThreadSessionBinding(
                            participantKey: participantKey,
                            externalSessionID: sid,
                            lastSyncedMessageID: assistantMsgID,
                            worktreePath: workingDir
                        )
                    )
                }
                try? await core.finishRun(id: runID, status: finalStatus, exitCode: 0, errorMessage: nil)
            } catch {
                let elapsed = String(format: "%.2fs", Date().timeIntervalSince(startedAt))
                let errDesc = error.localizedDescription
                self.updateAssistantMessage(threadID: threadID, messageID: assistantMsgID) { msg in
                    msg.latencyText = elapsed
                    msg.errorText = errDesc
                }
                self.lastErrorMessage = errDesc
                try? await core.finishRun(id: runID, status: .failed, exitCode: 1, errorMessage: errDesc)
            }

            self.isStreaming = false
            self.activeStreamTask = nil
        }

        activeStreamTask = task
    }

    private func updateAssistantMessage(
        threadID: String,
        messageID: String,
        mutate: (inout PrototypeMessage) -> Void
    ) {
        guard var list = messagesByThread[threadID],
              let idx = list.firstIndex(where: { $0.id == messageID }) else { return }
        mutate(&list[idx])
        messagesByThread[threadID] = list
    }

    // MARK: - Private Seeding

    private func loadWorkspaceData(core: RitaRuntimeCore) async throws {
        if let aliasState = try? await core.store.getPluginState(pluginID: "core.bot_aliases"),
           let data = aliasState.stateJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            self.botAliases = decoded
        }
        if let modelState = try? await core.store.getPluginState(pluginID: "core.project_models"),
           let data = modelState.stateJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            self.projectModels = decoded
        }

        var loadedProjects = try await core.listProjects()
        if loadedProjects.isEmpty {
            let defaultProject = try await core.createProject(
                CreateProjectRequest(
                    name: "Rita",
                    rootPath: "/Users/apple/Desktop/2027/Rita",
                    defaultBranch: "main"
                )
            )
            loadedProjects = [defaultProject]
        }
        self.projects = loadedProjects
        self.selectedProjectID = loadedProjects.first?.id

        var loadedThreads = try await core.listThreads()
        if loadedThreads.isEmpty, let projectID = loadedProjects.first?.id {
            let t1 = try await core.createThread(
                CreateThreadRequest(
                    projectID: projectID,
                    title: "Phase 2 原生 macOS 界面原型",
                    engineID: .codex
                )
            )
            let t2 = try await core.createThread(
                CreateThreadRequest(
                    projectID: projectID,
                    title: "SQLite WAL 与 5 大 CLI 探测",
                    engineID: .claude
                )
            )
            loadedThreads = [t1, t2]
        }
        self.threads = loadedThreads
        self.apiBots = try await core.listAPIBots()
        if let firstProjectThread = loadedThreads.first(where: { !isDirectBotThread($0) }) {
            self.selectedThreadID = firstProjectThread.id
            self.sidebarSelection = .thread(firstProjectThread.id)
        } else if let firstBot = bots.first {
            self.sidebarSelection = .bot(firstBot.id)
            await openDirectChat(with: firstBot)
        }

        for thread in loadedThreads {
            let stored = try await core.listMessages(threadID: thread.id)
            if !stored.isEmpty {
                messagesByThread[thread.id] = stored.map { rec in
                    PrototypeMessage(
                        id: rec.id,
                        role: rec.role,
                        authorName: rec.role == .user ? "你" : (thread.engineID?.displayName ?? "Rita"),
                        engineID: rec.role == .assistant ? thread.engineID : nil,
                        content: rec.content,
                        timestamp: rec.createdAt
                    )
                }
            }
        }
    }
}
