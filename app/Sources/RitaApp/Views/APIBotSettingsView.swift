import SwiftUI
import RitaProtocol

/// Native macOS grouped form for adding OpenAI-compatible API Bots.
/// Secrets are stored exclusively in macOS Keychain (`app.rita.desktop`).
struct APIBotSettingsView: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var baseURL = "https://api.openai.com/v1"
    @State private var apiProtocol: APIBotProtocol = .chatCompletions
    @State private var defaultModel = ""
    @State private var apiKey = ""
    @State private var discoveredModels: [String] = []
    @State private var isProbingModels = false
    @State private var validationError: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("API Bot") {
                    TextField("名称", text: $name, prompt: Text("DeepSeek Reasoner"))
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
                    Section("已保存的 API Bot") {
                        ForEach(store.apiBots) { bot in
                            HStack {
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
        .frame(width: 480, height: 390)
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
            validationError = "请输入 API Bot 名称"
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
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        if ok {
            dismiss()
        } else {
            validationError = store.lastErrorMessage ?? "保存失败"
        }
    }
}
