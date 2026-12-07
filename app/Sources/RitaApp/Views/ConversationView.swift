import SwiftUI
import AppKit
import RitaProtocol

/// Codex Desktop-inspired native macOS 26/27 conversation canvas:
/// - Pure adaptive canvas (`textBackgroundColor`) with soft translucent scroll edges.
/// - 800pt centered editorial reading column (zero structural card soup).
/// - Right-aligned soft-tinted user pills + clean full-width assistant flow + hover action bar.
/// - Real-time exhausted quota notice + floating Liquid Glass composer dock.
struct ConversationView: View {
    @Bindable var store: AppStore
    @FocusState private var composerFocused: Bool
    @State private var showCustomModelSheet = false
    @State private var customModelDraft = ""

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(nsColor: .textBackgroundColor)
                .ignoresSafeArea()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if store.currentMessages.isEmpty {
                            emptyState
                        } else {
                            ForEach(store.currentMessages) { message in
                                MessageRowView(
                                    message: message,
                                    onQuote: { store.quotedMessage = message },
                                    onHandoff: { target in store.handoffMessage(message, to: target) },
                                    onOpenInspector: { tab in store.openInspector(tab: tab) }
                                )
                                .id(message.id)
                            }
                        }

                        if store.isStreaming {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("\(store.activeTargetDisplayName) 正在响应")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 2)
                        }

                        Color.clear.frame(height: 152)
                    }
                    .frame(maxWidth: 800, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.top, 20)
                    .frame(maxWidth: .infinity)
                }
                .ritaSoftScrollEdge()
                .onChange(of: store.currentMessages.count) { _, _ in
                    if let lastID = store.currentMessages.last?.id {
                        withAnimation(.easeOut(duration: 0.18)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            VStack(spacing: 10) {
                if let quota = store.activeEngineQuota, quota.isExhausted {
                    exhaustedQuotaBanner(quota)
                }

                if store.composerText.hasPrefix("@") && !store.composerText.contains(" ") {
                    mentionSuggestionBar
                }

                floatingComposer
            }
            .frame(maxWidth: 800)
            .padding(.horizontal, 28)
            .padding(.bottom, 18)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                EngineIconView(
                    engine: store.activeAPIBotID == nil ? store.activeEngineID : nil,
                    size: 26
                )

                Text(store.activeTargetDisplayName)
                    .font(.title.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            if let bot = store.activeBot, !bot.isOnline {
                Text("本机尚未检测到该 CLI，安装后即可直接对话。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 64)
    }

    private func exhaustedQuotaBanner(_ quota: EngineQuotaInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(RitaPalette.statusError)

            VStack(alignment: .leading, spacing: 1) {
                Text("\(quota.engineID.displayName) 额度已用完")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)

                if let reset = quota.formattedResetCountdown {
                    Text(reset)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button("切换引擎") {
                store.activeAPIBotID = nil
                store.activeEngineID = .claude
            }
            .buttonStyle(.plain)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .ritaGlassCapsule(interactive: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .ritaGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous), interactive: false, elevated: true)
    }

    private var mentionSuggestionBar: some View {
        let query = String(store.composerText.dropFirst()).lowercased()
        let matches = store.bots.filter { bot in
            query.isEmpty || bot.name.lowercased().contains(query) || (bot.engineID?.rawValue.contains(query) ?? false)
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(matches) { bot in
                    Button {
                        if let apiID = bot.apiBotID {
                            store.activeAPIBotID = apiID
                        } else if let eng = bot.engineID {
                            store.activeAPIBotID = nil
                            store.activeEngineID = eng
                        }
                        store.composerText = "@\(bot.name) "
                        composerFocused = true
                    } label: {
                        HStack(spacing: 5) {
                            EngineIconView(engine: bot.engineID, size: 12)
                            Text(bot.name)
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                    .ritaGlassCapsule(interactive: true)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private var floatingComposer: some View {
        RitaGlassContainer(spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                if let quoted = store.quotedMessage {
                    HStack(spacing: 8) {
                        Rectangle()
                            .fill(RitaPalette.slateIndigo)
                            .frame(width: 2.5, height: 18)
                        Text(quoted.content)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            store.quotedMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 4)
                }

                HStack(alignment: .bottom, spacing: 10) {
                    TextField("输入消息…", text: $store.composerText, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .lineLimit(1...6)
                        .focused($composerFocused)
                        .onSubmit {
                            Task { await store.sendMessage() }
                        }

                    if store.isStreaming {
                        Button {
                            store.stopStreaming()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(RitaPalette.statusError)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)
                        .ritaGlass(in: Circle(), interactive: true)
                        .help("停止生成")
                    } else {
                        Button {
                            Task { await store.sendMessage() }
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(
                                    store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? Color.secondary.opacity(0.6)
                                    : Color.primary
                                )
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)
                        .ritaGlass(in: Circle(), interactive: true)
                        .disabled(store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.return, modifiers: .command)
                    }
                }

                HStack(spacing: 8) {
                    Menu {
                        Section("Agents") {
                            ForEach(EngineID.allCases) { engine in
                                Button {
                                    store.activeAPIBotID = nil
                                    store.activeEngineID = engine
                                } label: {
                                    HStack(spacing: 6) {
                                        EngineIconView(engine: engine, size: 13)
                                        Text(engine.displayName)
                                    }
                                }
                            }
                        }

                        if !store.apiBots.isEmpty {
                            Section("API") {
                                ForEach(store.apiBots) { bot in
                                    Button {
                                        store.activeAPIBotID = bot.id
                                    } label: {
                                        HStack(spacing: 6) {
                                            EngineIconView(engine: nil, size: 12)
                                            Text(bot.name)
                                        }
                                    }
                                }
                            }
                        }

                        Divider()

                        Button {
                            store.showAPIBotSheet = true
                        } label: {
                            Label("添加 API…", systemImage: "plus")
                        }
                    } label: {
                        HStack(spacing: 6) {
                            EngineIconView(
                                engine: store.activeAPIBotID == nil ? store.activeEngineID : nil,
                                size: 13
                            )
                            Text(store.activeTargetDisplayName)
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .ritaGlassCapsule(interactive: true)

                    // Project-scoped Model Picker Pill
                    Menu {
                        Button {
                            Task { await store.setActiveModel(nil) }
                        } label: {
                            HStack {
                                Text("跟随默认")
                                if store.activeModel == nil {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }

                        if !store.presetModelsForActiveTarget.isEmpty {
                            Divider()
                            ForEach(store.presetModelsForActiveTarget, id: \.self) { modelID in
                                Button {
                                    Task { await store.setActiveModel(modelID) }
                                } label: {
                                    HStack {
                                        Text(modelID)
                                        if store.activeModel == modelID {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }

                        Divider()

                        Button("自定义模型…") {
                            customModelDraft = store.activeModel ?? ""
                            showCustomModelSheet = true
                        }
                    } label: {
                        Text(store.activeModel ?? "默认模型")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .ritaGlassCapsule(interactive: true)
                    .help("按当前项目保存模型偏好")

                    Spacer()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .ritaGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), interactive: false, elevated: true)
            .sheet(isPresented: $showCustomModelSheet) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("设置项目模型")
                        .font(.headline)

                    TextField("模型 ID（留空则跟随 CLI 默认）", text: $customModelDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            Task {
                                await store.setActiveModel(customModelDraft)
                                showCustomModelSheet = false
                            }
                        }

                    HStack {
                        Spacer()
                        Button("取消") {
                            showCustomModelSheet = false
                        }
                        .keyboardShortcut(.cancelAction)

                        Button("保存") {
                            Task {
                                await store.setActiveModel(customModelDraft)
                                showCustomModelSheet = false
                            }
                        }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(18)
                .frame(width: 340)
            }
        }
    }
}

private struct MessageRowView: View {
    let message: PrototypeMessage
    let onQuote: () -> Void
    let onHandoff: (EngineID) -> Void
    let onOpenInspector: (InspectorTab) -> Void

    @State private var isHovered = false
    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if message.role == .user {
                userBubbleRow
            } else {
                assistantEditorialRow
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("复制内容") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.content, forType: .string)
            }
            Button("引用回复", action: onQuote)
            Menu("转交给其他 Bot") {
                ForEach(EngineID.allCases) { engine in
                    Button(engine.displayName) {
                        onHandoff(engine)
                    }
                }
            }
            Divider()
            Button("在右侧查看 Diff") {
                onOpenInspector(.diff)
            }
            Button("在右侧打开浏览器") {
                onOpenInspector(.browser)
            }
        }
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovered = hovering
                }
            }
        }
    }

    private var userBubbleRow: some View {
        HStack {
            Spacer(minLength: 120)
            VStack(alignment: .trailing, spacing: 4) {
                if let replyPreview = message.replyPreview, !replyPreview.isEmpty {
                    Text(replyPreview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 4)
                }

                Text(message.content)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(
                        Color.accentColor.opacity(0.11),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
            }
        }
    }

    private var assistantEditorialRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                EngineIconView(engine: message.engineID, size: 14)

                Text(message.authorName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                if let latency = message.latencyText {
                    Text("用时 \(latency)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            if !message.content.isEmpty {
                Text(message.content)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineSpacing(5)
                    .textSelection(.enabled)
            }

            if let errorText = message.errorText, !errorText.isEmpty {
                Text(errorText)
                    .font(.callout)
                    .foregroundStyle(RitaPalette.statusError)
                    .textSelection(.enabled)
            }

            if let code = message.codeSnippet, !code.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if let lang = message.codeLanguage {
                        Text(lang)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(code)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.035))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contextMenu {
                    Button("复制代码") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                    }
                    Button("引用回复", action: onQuote)
                }
            }

            // Codex Desktop-style subtle bottom hover action row
            HStack(spacing: 10) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.content, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.2))
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("复制")

                Button(action: onQuote) {
                    Image(systemName: "quote.opening")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("引用")

                Menu {
                    ForEach(EngineID.allCases) { engine in
                        Button("转交 \(engine.displayName)") {
                            onHandoff(engine)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("转交其他引擎")
            }
            .padding(.top, 2)
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
        }
    }
}
