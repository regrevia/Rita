import SwiftUI
import AppKit
import UniformTypeIdentifiers
import RitaProtocol
import RitaRuntime

struct MemorySwitches: View {
    @Binding var projectMemory: Bool
    @Binding var globalMemory: Bool
    var body: some View {
        Toggle("项目记忆", isOn: $projectMemory).accessibilityLabel("项目记忆")
        Toggle("全局记忆", isOn: $globalMemory).accessibilityLabel("全局记忆")
    }
}

struct RitaSettingsView: View {
    let store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var editingAPI: APIBotRecord?
    @State private var showingPhone = false
    @State private var projectMemory = false
    @State private var globalMemory = false
    @State private var provider = ""
    @State private var interval = 1
    @State private var officeEnabled = true
    @State private var pluginMarketEnabled = false
    @State private var customOpeners: [CustomFileOpener] = []
    @AppStorage("rita.office.interval") private var savedInterval = 1
    @AppStorage("rita.builtin.office") private var savedOffice = true
    @AppStorage("rita.builtin.marketplace") private var savedMarket: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Button { showingPhone.toggle() } label: {
                    Label(L10n.pick("连接 iPhone", "Connect iPhone"), systemImage: "qrcode")
                }
                .popover(isPresented: $showingPhone) { PhonePairingView(store: store) }
                Section(L10n.pick("记忆", "Memory")) {
                    MemorySwitches(projectMemory: $projectMemory, globalMemory: $globalMemory)
                    if store.memoryProviders.isEmpty {
                        Text("尚未启用记忆插件").foregroundStyle(.secondary)
                    } else {
                        Picker("记忆插件", selection: $provider) {
                            ForEach(store.memoryProviders, id: \.id) { Text($0.manifest.name).tag($0.id) }
                        }
                    }
                    LabeledContent("自进化", value: "已关闭")
                    Text("群里输入「沉淀：内容」并确认后保存，默认仅本群。可指定「沉淀项目：内容」或「沉淀全局：内容」。输入「忘掉：标题」可归档。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section(L10n.pick("内置插件", "Built-in Plugins")) {
                    Toggle(L10n.pick("Agent 办公室", "Agent Office"), isOn: $officeEnabled)
                    if officeEnabled { OfficeIntervalPicker(interval: $interval) }
                    Toggle(isOn: $pluginMarketEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.pick("插件市场", "Plugin Market"))
                            Text(L10n.pick("开启后在侧栏显示插件入口，可浏览、安装与开关插件", "Show plugin market in sidebar to browse, install, and toggle plugins"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack {
                        Text(L10n.pick("右键自定义打开应用", "Custom Right-Click Openers"))
                        Spacer()
                        Button(L10n.pick("添加应用…", "Add App…")) {
                            if let opener = RitaFileActionHelper.pickCustomOpener(), !customOpeners.contains(where: { $0.id == opener.id }) {
                                customOpeners.append(opener)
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
                                customOpeners.removeAll { $0.id == opener.id }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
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
                                Button { editingAPI = bot } label: { Image(systemName: "pencil") }
                                    .help(L10n.pick("编辑 Agent", "Edit Agent"))
                                    .accessibilityLabel("编辑 Agent " + bot.name)
                            }
                        }
                    }
                }

            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button(L10n.pick("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.pick("保存", "Save")) {
                    store.projectMemory = projectMemory
                    store.globalMemory = globalMemory
                    store.memoryProviderID = provider
                    savedOffice = officeEnabled
                    savedInterval = interval
                    savedMarket = pluginMarketEnabled
                    if !pluginMarketEnabled && store.sidebarSelection == .marketplace {
                        store.sidebarSelection = store.selectedThreadID.map { .thread($0) }
                    }
                    if customOpeners != RitaFileActionHelper.customOpeners() {
                        RitaFileActionHelper.saveCustomOpeners(customOpeners)
                    }
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }.padding(14)
        }
        .frame(width: 520, height: 440)
        .onAppear {
            projectMemory = store.projectMemory
            globalMemory = store.globalMemory
            provider = store.memoryProviderID
            officeEnabled = savedOffice
            interval = savedInterval
            pluginMarketEnabled = savedMarket
            customOpeners = RitaFileActionHelper.customOpeners()
        }
        .sheet(item: $editingAPI) { APIBotSettingsView(store: store, editing: $0) }
        .task { if store.memoryProviders.isEmpty { await store.loadPlugins() } }
    }
}

/// Native macOS grouped form for adding a custom OpenAI-compatible API Agent
/// with custom name, avatar (preset SF Symbol or local image), `/models` probe, and Keychain storage.
struct APIBotSettingsView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var access = APIToolPolicy()
    @State private var selectedAvatar = "sparkles"
    @State private var baseURL = "https://api.openai.com/v1"
    @State private var apiProtocol: APIBotProtocol = .chatCompletions
    @State private var defaultModel = ""
    @State private var apiKey = ""
    @State private var discoveredModels: [String] = []
    @State private var isProbingModels = false
    @State private var savingAgent = false
    @State private var validationError: String?
    var editing: APIBotRecord? = nil
    @State private var cropSource: NSImage?
    @State private var avatarImage: NSImage?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section(L10n.pick("自定义 Agent（API）", "Custom Agent (API)")) {
                    if let editing {
                        LabeledContent(L10n.pick("名称", "Name"), value: editing.name)
                    } else {
                        TextField(L10n.pick("名称", "Name"), text: $name, prompt: Text("DeepSeek Reasoner"))
                    }
                    LabeledContent(L10n.pick("头像", "Avatar")) {
                        Button { pickLocalAvatarImage() } label: {
                            HStack {
                                if let avatarImage {
                                    Image(nsImage: avatarImage).resizable().frame(width: 36, height: 36).clipShape(Circle())
                                } else {
                                    EngineIconView(engine: nil, customAvatar: selectedAvatar, size: RitaTokens.Icon.lg)
                                }
                                Text(L10n.pick("上传图片…", "Upload Image…"))
                            }
                        }.buttonStyle(.plain)
                    }
                    if editing == nil {
                        TextField("Base URL", text: $baseURL, prompt: Text("https://api.example.com/v1"))
                            .onChange(of: baseURL) { discoveredModels = [] }
                        Picker(L10n.pick("协议", "Protocol"), selection: $apiProtocol) {
                            Text("Chat Completions").tag(APIBotProtocol.chatCompletions)
                            Text("Responses").tag(APIBotProtocol.responses)
                        }
                        SecureField("API Key", text: $apiKey, prompt: Text(L10n.pick("仅用于此 Agent", "For this agent only")))
                            .disabled(isProbingModels)
                            .onChange(of: apiKey) { discoveredModels = [] }
                    }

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
                }
                Section {
                    Picker(L10n.pick("本地工具", "Local tools"), selection: $access.mode) {
                        Text(L10n.pick("仅对话", "Chat only")).tag(APIToolPolicy.Mode.chat)
                        Text(L10n.pick("逐次确认", "Ask each time")).tag(APIToolPolicy.Mode.ask)
                        Text(L10n.pick("全自动", "Automatic")).tag(APIToolPolicy.Mode.automatic)
                    }.pickerStyle(.segmented)
                } footer: {
                    if access.mode != .chat {
                        Text(access.mode == .ask
                            ? L10n.pick("列目录、读文件和执行命令前先询问。结果会发给模型。", "Ask before listing, reading or running commands. Results go to the model.")
                            : L10n.pick("无需确认即可执行本机命令，可能修改项目外文件。结果会发给模型。", "Commands run without confirmation and may modify files outside the project. Results go to the model."))
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(savingAgent)
            Divider()
            HStack {
                Spacer()
                Button(L10n.pick("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(savingAgent)
                Button(editing == nil ? L10n.pick("添加 Agent", "Add Agent") : L10n.pick("保存", "Save")) {
                    Task { await saveBot() }
                }
                .disabled(isProbingModels || savingAgent)
                .keyboardShortcut(.defaultAction)
            }.padding(14)
        }
        .frame(width: 520, height: editing == nil ? 540 : 440)
        .interactiveDismissDisabled(savingAgent)
        .onAppear {
            guard let editing else { return }
            access = store.apiAccess(editing.id)
            name = editing.name
            baseURL = editing.baseURL
            defaultModel = editing.defaultModel ?? ""
            selectedAvatar = store.agentAvatars["api:" + editing.id] ?? "sparkles"
        }
        .sheet(isPresented: Binding(get: { cropSource != nil }, set: { if !$0 { cropSource = nil } })) {
            if let cropSource { AvatarCrop(image: cropSource) { avatarImage = $0 } }
        }
    }

    private func pickLocalAvatarImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let srcURL = panel.url {
            guard let image = NSImage(contentsOf: srcURL), image.isValid, image.size.width > 0, image.size.height > 0 else {
                validationError = L10n.pick("无法读取图片", "Cannot read image")
                return
            }
            cropSource = image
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
            let models: [String]
            if let editing, let core = store.runtimeCore {
                models = try await core.probeAPIBotModels(id: editing.id)
            } else {
                models = try await store.probeModels(baseURL: trimmedURL, apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
            }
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
        let model = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            validationError = L10n.pick("请选择模型", "Choose a model")
            return
        }
        var copiedAvatar: URL?
        if let avatarImage {
            do {
                let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("Rita/avatars", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let destination = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
                guard let data = avatarImage.tiffRepresentation, let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try png.write(to: destination, options: .atomic)
                copiedAvatar = destination
            } catch {
                validationError = L10n.pick("无法保存头像", "Could not save avatar")
                return
            }
        }
        let ok: Bool
        if let editing {
            ok = await store.updateAPIBot(editing.id, model: model, avatar: copiedAvatar?.path, access: access)
        } else {
            ok = await store.createAPIBot(name: trimmedName, baseURL: trimmedURL, apiProtocol: apiProtocol,
                defaultModel: model, apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
                discoveredModels: discoveredModels, avatar: copiedAvatar?.path ?? selectedAvatar, access: access)
        }
        if ok {
            apiKey = ""
            dismiss()
        } else {
            if let copiedAvatar { try? FileManager.default.removeItem(at: copiedAvatar) }
            validationError = store.lastErrorMessage ?? L10n.pick("保存失败", "Failed to save")
        }
    }
}

private struct AvatarCrop: View {
    let image: NSImage
    let accept: (NSImage) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var zoom = 1.0
    @State private var offset = CGSize.zero
    @GestureState private var drag = CGSize.zero

    var body: some View {
        let side: CGFloat = 256
        let scale = side / min(image.size.width, image.size.height) * zoom
        let w = image.size.width * scale
        let h = image.size.height * scale
        let dx = (w - side) / 2
        let dy = (h - side) / 2
        let x = min(dx, max(-dx, offset.width + drag.width))
        let y = min(dy, max(-dy, offset.height + drag.height))
        VStack(spacing: 16) {
            Text(L10n.pick("裁剪头像", "Crop avatar")).font(.headline)
            Image(nsImage: image).resizable().frame(width: w, height: h)
                .offset(x: x, y: y).frame(width: side, height: side).clipShape(Circle())
                .contentShape(Circle())
                .gesture(DragGesture().updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { value in
                        offset = CGSize(width: min(dx, max(-dx, offset.width + value.translation.width)),
                                        height: min(dy, max(-dy, offset.height + value.translation.height)))
                    })
            Slider(value: $zoom, in: 1...5).accessibilityLabel(L10n.pick("缩放", "Zoom"))
                .onChange(of: zoom) { _, _ in offset = CGSize(width: x, height: y) }
            HStack {
                Spacer()
                Button(L10n.pick("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.pick("完成", "Done")) {
                    let rect = NSRect(x: (dx - x) / scale, y: (dy + y) / scale, width: side / scale, height: side / scale)
                    let cropped = NSImage(size: NSSize(width: side, height: side))
                    cropped.lockFocus()
                    image.draw(in: NSRect(origin: .zero, size: cropped.size), from: rect, operation: .copy, fraction: 1)
                    cropped.unlockFocus()
                    accept(cropped)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }.frame(width: side).padding(22)
    }
}
