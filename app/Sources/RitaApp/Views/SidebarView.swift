import SwiftUI
import AppKit
import RitaProtocol

/// Full-height translucent macOS sidebar with unified single-selection state
/// and native macOS right-click (`contextMenu`) on every Bot, Project, Thread, and Quota item.
struct SidebarView: View {
    @Bindable var store: AppStore
    @State private var renamingBot: RitaBotProfile?
    @State private var renamingThread: ThreadRecord?
    @State private var renameDraft: String = ""

    var body: some View {
        List(selection: $store.sidebarSelection) {
            Section {
                ForEach(store.bots) { bot in
                    HStack(spacing: 8) {
                        EngineIconView(engine: bot.engineID, size: 13)
                            .opacity(bot.isOnline ? 1.0 : 0.45)

                        Text(bot.name)
                            .font(.body)
                            .foregroundStyle(bot.isOnline ? .primary : .secondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if bot.isOnline {
                            Circle()
                                .fill(RitaPalette.statusReady)
                                .frame(width: 6, height: 6)
                        }
                    }
                    .tag(SidebarSelection.bot(bot.id))
                    .contextMenu {
                        Button("打开私聊") {
                            store.sidebarSelection = .bot(bot.id)
                        }
                        Button("重命名…") {
                            renamingBot = bot
                            renameDraft = bot.name
                        }
                        Divider()
                        Button("重新探测状态") {
                            Task { await store.probeEngines() }
                        }
                        Button("清空私聊记录", role: .destructive) {
                            Task { await store.clearDirectChat(for: bot) }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Agents")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        store.showAPIBotSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("添加自定义 API")
                }
            }

            ForEach(store.projects) { project in
                Section {
                    ForEach(projectThreads(for: project.id)) { thread in
                        HStack(spacing: 8) {
                            EngineIconView(engine: thread.engineID, size: 13)
                            Text(thread.title)
                                .font(.body)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                        }
                        .tag(SidebarSelection.thread(thread.id))
                        .contextMenu {
                            Button("重命名会话…") {
                                renamingThread = thread
                                renameDraft = thread.title
                            }
                            Button("复制标题") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(thread.title, forType: .string)
                            }
                            Divider()
                            Button("查看项目文件") {
                                store.openInspector(tab: .files)
                            }
                            Button("查看 Git Diff") {
                                store.openInspector(tab: .diff)
                            }
                            Divider()
                            Button("清空消息", role: .destructive) {
                                Task { await store.clearCurrentThread(threadID: thread.id) }
                            }
                            Button("删除会话", role: .destructive) {
                                Task { await store.deleteThread(id: thread.id) }
                            }
                        }
                    }
                } header: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder")
                            .font(.caption)
                        Text(project.name)
                            .font(.caption.weight(.medium))
                        Spacer()
                        Button {
                            Task { await store.createNewThread() }
                        } label: {
                            Image(systemName: "square.and.pencil")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("新建会话")
                    }
                    .foregroundStyle(.secondary)
                    .contextMenu {
                        Button("新建会话") {
                            Task { await store.createNewThread() }
                        }
                        Button("浏览项目文件") {
                            store.openInspector(tab: .files)
                        }
                        Button("查看 Git Diff") {
                            store.openInspector(tab: .diff)
                        }
                        Divider()
                        Button("在 Finder 中打开") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: project.rootPath))
                        }
                        Button("复制项目路径") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(project.rootPath, forType: .string)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: store.sidebarSelection) { _, newValue in
            Task { await store.handleSidebarSelectionChange(newValue) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarFooter
        }
        .sheet(item: $renamingBot) { bot in
            renameSheet(title: "重命名 Agent") {
                await store.renameBot(id: bot.id, newName: renameDraft)
                renamingBot = nil
            } onCancel: {
                renamingBot = nil
            }
        }
        .sheet(item: $renamingThread) { thread in
            renameSheet(title: "重命名会话") {
                await store.renameThread(id: thread.id, newTitle: renameDraft)
                renamingThread = nil
            } onCancel: {
                renamingThread = nil
            }
        }
        .navigationSplitViewColumnWidth(min: 224, ideal: 252, max: 300)
    }

    private func renameSheet(
        title: String,
        onSave: @escaping () async -> Void,
        onCancel: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)

            TextField("名称", text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    Task { await onSave() }
                }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)

                Button("保存") {
                    Task { await onSave() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 300)
    }

    private func projectThreads(for projectID: String) -> [ThreadRecord] {
        store.threads.filter { $0.projectID == projectID && !store.isDirectBotThread($0) }
    }

    private var sidebarFooter: some View {
        RitaGlassContainer(spacing: 8) {
            VStack(spacing: 8) {
                Button {
                    store.showQuotaPopover.toggle()
                } label: {
                    if let quota = store.primaryQuota {
                        QuotaRingView(
                            engine: quota.engineID,
                            title: quota.engineID.displayName,
                            remainingRatio: quota.remainingRatio,
                            resetCountdown: quota.formattedResetCountdown,
                            compact: true
                        )
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                    } else {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(store.readyEngineCount > 0 ? RitaPalette.statusReady : RitaPalette.statusWarning)
                                .frame(width: 7, height: 7)
                            Text("\(store.readyEngineCount)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.primary)
                            Text("就绪")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                    }
                }
                .buttonStyle(.plain)
                .ritaGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous), interactive: true)
                .contextMenu {
                    Button("刷新额度") {
                        Task { await store.probeEngines() }
                    }
                    Button("查看详情") {
                        store.showQuotaPopover = true
                    }
                }
                .popover(isPresented: $store.showQuotaPopover, arrowEdge: .trailing) {
                    QuotaPopoverView(store: store)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .padding(.top, 6)
        }
    }
}
