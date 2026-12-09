import SwiftUI
import AppKit
import UniformTypeIdentifiers
import RitaProtocol

/// Native macOS grouped form for adding a custom OpenAI-compatible API Agent
/// with custom name, avatar (preset SF Symbol or local image), `/models` probe, and Keychain storage.
struct APIBotSettingsView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selectedAvatar = "sparkles"
    @State private var baseURL = "https://api.openai.com/v1"
    @State private var apiProtocol: APIBotProtocol = .chatCompletions
    @State private var defaultModel = ""
    @State private var apiKey = ""
    @State private var discoveredModels: [String] = []
    @State private var isProbingModels = false
    @State private var validationError: String?

    private let presetSymbols = [
        "sparkles", "cpu", "bolt.fill", "flame.fill",
        "brain", "globe", "terminal", "wand.and.stars"
    ]

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("自定义 Agent（API）") {
                    TextField("名称", text: $name, prompt: Text("DeepSeek Reasoner"))

                    HStack(spacing: 10) {
                        Text("头像")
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

                            Button("图片…") {
                                pickLocalAvatarImage()
                            }
                            .controlSize(.small)
                        }
                    }

                    TextField("Base URL", text: $baseURL, prompt: Text("https://api.example.com/v1"))
                    Picker("协议", selection: $apiProtocol) {
                        Text("Chat Completions").tag(APIBotProtocol.chatCompletions)
                        Text("Responses").tag(APIBotProtocol.responses)
                    }
                    SecureField("API Key", text: $apiKey, prompt: Text("存入 macOS Keychain"))

                    HStack {
                        TextField("默认模型", text: $defaultModel, prompt: Text("输入或探测模型"))
                        Button {
                            Task { await probeModels() }
                        } label: {
                            if isProbingModels {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("探测模型")
                            }
                        }
                        .disabled(isProbingModels)
                    }

                    if !discoveredModels.isEmpty {
                        Picker("已发现模型", selection: $defaultModel) {
                            ForEach(discoveredModels, id: \.self) { modelID in
                                Text(modelID).tag(modelID)
                            }
                        }
                    }
                }

                if !store.apiBots.isEmpty {
                    Section("已添加的自定义 Agent") {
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

                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(RitaPalette.statusError)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("保存到 Keychain") {
                    Task { await saveBot() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(14)
        }
        .frame(width: 520, height: 440)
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
            validationError = "请输入有效的 Base URL"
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
            discoveredModels = models
            if defaultModel.isEmpty, let first = models.first {
                defaultModel = first
            }
            if models.isEmpty {
                validationError = "未返回可用模型列表"
            }
        } catch {
            validationError = error.localizedDescription
        }
    }

    private func saveBot() async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            validationError = "请输入 Agent 名称"
            return
        }
        guard URL(string: trimmedURL)?.scheme != nil else {
            validationError = "请输入有效的 Base URL"
            return
        }
        validationError = nil
        let ok = await store.createAPIBot(
            name: trimmedName,
            baseURL: trimmedURL,
            apiProtocol: apiProtocol,
            defaultModel: defaultModel.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            avatar: selectedAvatar
        )
        if ok {
            dismiss()
        } else {
            validationError = store.lastErrorMessage ?? "保存失败"
        }
    }
}
