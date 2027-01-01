import SwiftUI
import AppKit
import UniformTypeIdentifiers
import RitaProtocol

/// Native macOS grouped form for adding a custom OpenAI-compatible API Agent
/// with custom name, avatar (preset SF Symbol or local image), `/models` probe, and Keychain storage.
struct APIBotSettingsView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var showingPhone = false
    @State private var name = ""
    @State private var selectedAvatar = "sparkles"
    @State private var baseURL = "https://api.openai.com/v1"
    @State private var apiProtocol: APIBotProtocol = .chatCompletions
    @State private var defaultModel = ""
    @State private var apiKey = ""
    @State private var discoveredModels: [String] = []
    @State private var isProbingModels = false
    @State private var savingAgent = false
    @State private var validationError: String?
    @State private var customOpeners: [CustomFileOpener] = RitaFileActionHelper.customOpeners()
    @AppStorage("rita.builtin.office") private var officeEnabled = true
    @AppStorage("rita.builtin.marketplace") private var pluginMarketEnabled: Bool = false

    private let presetSymbols = [
        "sparkles", "cpu", "bolt.fill", "flame.fill",
        "brain", "globe", "terminal", "wand.and.stars"
    ]

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Button { showingPhone.toggle() } label: {
                    Label(L10n.pick("连接 iPhone", "Connect iPhone"), systemImage: "qrcode")
                }
                .popover(isPresented: $showingPhone) { PhonePairingView(store: store) }
                Section(L10n.pick("记忆", "Memory")) {
                    MemorySwitches(store: store)
                    if store.memoryProviders.isEmpty {
                        Text("尚未启用记忆插件").foregroundStyle(.secondary)
                    } else {
                        Picker("记忆插件", selection: $store.memoryProviderID) {
                            ForEach(store.memoryProviders, id: \.id) { Text($0.manifest.name).tag($0.id) }
                        }
                    }
                    LabeledContent("自进化", value: "已关闭")
                    Text("群里输入「沉淀：内容」并确认后保存，默认仅本群。可指定「沉淀项目：内容」或「沉淀全局：内容」。输入「忘掉：标题」可归档。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section(L10n.pick("内置插件", "Built-in Plugins")) {
                    Toggle(L10n.pick("Agent 办公室", "Agent Office"), isOn: $officeEnabled)
                    if officeEnabled { OfficeIntervalPicker() }
                    Toggle(isOn: $pluginMarketEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.pick("插件市场", "Plugin Market"))
                            Text(L10n.pick("开启后在侧栏显示插件入口，可浏览、安装与开关插件", "Show plugin market in sidebar to browse, install, and toggle plugins"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: pluginMarketEnabled) { _, enabled in
                        if !enabled && store.sidebarSelection == .marketplace {
                            store.sidebarSelection = store.selectedThreadID.map { .thread($0) }
                        }
                    }

                    HStack {
                        Text(L10n.pick("右键自定义打开应用", "Custom Right-Click Openers"))
                        Spacer()
                        Button(L10n.pick("添加应用…", "Add App…")) {
                            if RitaFileActionHelper.pickAndAddCustomOpener() != nil {
                                customOpeners = RitaFileActionHelper.customOpeners()
                            }
                        }
                        .controlSize(.small)
                    }

                    ForEach(customOpeners) { opener in
                        HStack(spacing: 8) {
                            Text(opener.name)
                                .font(.callout)
                            Text(opener.appPath)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                RitaFileActionHelper.removeCustomOpener(appPath: opener.appPath)
                                customOpeners = RitaFileActionHelper.customOpeners()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                Section(L10n.pick("自定义 Agent（API）", "Custom Agent (API)")) {
                    TextField(L10n.pick("名称", "Name"), text: $name, prompt: Text("DeepSeek Reasoner"))

                    HStack(spacing: 10) {
                        Text(L10n.pick("头像", "Avatar"))
                        Spacer()
                        HStack(spacing: 6) {
                            ForEach(presetSymbols, id: \.self) { symbol in
                                Button {
                                    selectedAvatar = symbol
                                } label: {
                                    Image(systemName: symbol)
                                        .font(.caption)
                                        .frame(width: 24, height: 24)
                                        .background(
                                            selectedAvatar == symbol
                                            ? Color.accentColor.opacity(0.18)
                                            : Color.primary.opacity(0.05),
                                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        )
                                }
                                .buttonStyle(.plain)
                            }

                            Button(L10n.pick("图片…", "Image…")) {
                                pickLocalAvatarImage()
                            }
                            .controlSize(.small)
                        }
                    }

                    TextField("Base URL", text: $baseURL, prompt: Text("https://api.example.com/v1"))
                        .onChange(of: baseURL) { discoveredModels = [] }
                    Picker(L10n.pick("协议", "Protocol"), selection: $apiProtocol) {
                        Text("Chat Completions").tag(APIBotProtocol.chatCompletions)
                        Text("Responses").tag(APIBotProtocol.responses)
                    }
                    SecureField("API Key", text: $apiKey, prompt: Text(L10n.pick("仅用于此 Agent", "For this agent only")))
                        .disabled(isProbingModels)
                        .onChange(of: apiKey) { discoveredModels = [] }

                    HStack {
                        TextField(L10n.pick("默认模型", "Default Model"), text: $defaultModel, prompt: Text(L10n.pick("输入或探测模型", "Enter or probe model")))
                        Button {
                            Task { await probeModels() }
                        } label: {
                            if isProbingModels {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(L10n.pick("探测模型", "Probe"))
                            }
                        }
                        .disabled(isProbingModels)
                    }

                    if !discoveredModels.isEmpty {
                        Picker(L10n.pick("已发现模型", "Discovered Models"), selection: $defaultModel) {
                            ForEach(discoveredModels, id: \.self) { modelID in
                                Text(modelID).tag(modelID)
                            }
                        }
                    }
                    if let validationError {
                        Text(validationError).font(.caption).foregroundStyle(RitaPalette.statusError)
                    }
                    Button(L10n.pick("添加 Agent", "Add Agent")) {
                        Task { await saveBot() }
                    }.disabled(isProbingModels || savingAgent)
                }

                if !store.apiBots.isEmpty {
                    Section(L10n.pick("已添加的自定义 Agent", "Saved Custom Agents")) {
                        ForEach(store.apiBots) { bot in
                            HStack(spacing: 8) {
                                EngineIconView(
                                    engine: nil,
                                    customAvatar: store.agentAvatars["api:\(bot.id)"] ?? "sparkles",
                                    size: RitaTokens.Icon.sm
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bot.name)
                                        .font(.body)
                                    Text(bot.baseURL)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(bot.apiProtocol == .responses ? "Responses" : "Chat")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button(L10n.pick("保存", "Save")) { dismiss() }
                    .disabled(savingAgent)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(14)
        }
        .frame(width: 520, height: 440)
        .task { if store.memoryProviders.isEmpty { await store.loadPlugins() } }
    }

    private func pickLocalAvatarImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let srcURL = panel.url {
            let avatarsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Rita/avatars", isDirectory: true)
            if let avatarsDir {
                try? FileManager.default.createDirectory(at: avatarsDir, withIntermediateDirectories: true)
                let dst = avatarsDir.appendingPathComponent("\(UUID().uuidString).\(srcURL.pathExtension)")
                if (try? FileManager.default.copyItem(at: srcURL, to: dst)) != nil {
                    selectedAvatar = dst.path
                    return
                }
            }
            selectedAvatar = srcURL.path
        }
    }

    private func probeModels() async {
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard URL(string: trimmedURL)?.scheme != nil else {
            validationError = L10n.pick("请输入有效的 Base URL", "Enter a valid Base URL")
            return
        }
        validationError = nil
        isProbingModels = true
        defer { isProbingModels = false }
        do {
            let models = try await store.probeModels(
                baseURL: trimmedURL,
                apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            guard trimmedURL == baseURL.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            discoveredModels = models
            if defaultModel.isEmpty, let first = models.first {
                defaultModel = first
            }
            if models.isEmpty {
                validationError = L10n.pick("未返回可用模型列表", "No models returned")
            }
        } catch {
            validationError = error.localizedDescription
        }
    }

    private func saveBot() async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            validationError = L10n.pick("请输入 Agent 名称", "Enter an agent name")
            return
        }
        guard URL(string: trimmedURL)?.scheme != nil else {
            validationError = L10n.pick("请输入有效的 Base URL", "Enter a valid Base URL")
            return
        }
        validationError = nil
        guard !savingAgent else { return }
        savingAgent = true
        defer { savingAgent = false }
        let ok = await store.createAPIBot(
            name: trimmedName,
            baseURL: trimmedURL,
            apiProtocol: apiProtocol,
            defaultModel: defaultModel.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            discoveredModels: discoveredModels,
            avatar: selectedAvatar
        )
        if ok {
            apiKey = ""
            name = ""
            defaultModel = ""
            discoveredModels = []
            selectedAvatar = "sparkles"
        } else {
            validationError = store.lastErrorMessage ?? L10n.pick("保存失败", "Failed to save")
        }
    }
}


struct MemorySwitches: View {
    @Bindable var store: AppStore
    var body: some View {
        Toggle("项目记忆", isOn: $store.projectMemory).accessibilityLabel("项目记忆")
        Toggle("全局记忆", isOn: $store.globalMemory).accessibilityLabel("全局记忆")
    }
}
