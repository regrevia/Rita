import SwiftUI
import RitaProtocol

struct SharedGoalBar: View {
    let store: AppStore
    let run: RelayRunRecord
    let edit: () -> Void
    @State private var confirmDelete = false

    private var state: String {
        switch run.status {
        case .done: "已验收"
        case .running: run.activeParticipant?.role ?? "进行中"
        default: run.stopReason == .maxRounds ? "已达上限，未验收" : "已暂停"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: run.status == .done ? "checkmark.circle" : "target")
            Button(run.sharedGoal ?? "", action: edit)
                .lineLimit(1).help(run.sharedGoal ?? "")
            Spacer(minLength: 0)
            let count = max(1, run.participants.count)
            Text("\(state)  第 \((run.currentRound - 1) / count + 1) 轮")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if run.status == .running || run.canResume {
                Button {
                    Task {
                        if run.status == .running { await store.pauseCurrentRelay() }
                        else { await store.resumeCurrentRelay() }
                    }
                } label: {
                    Image(systemName: run.status == .running ? "pause.fill" : "play.fill").frame(width: 24, height: 24)
                }
                .help(run.status == .running ? "暂停目标" : "继续目标")
                .accessibilityLabel(run.status == .running ? "暂停目标" : "继续目标")
            }
            Menu {
                Button("编辑目标", systemImage: "pencil", action: edit)
                Button("删除目标", systemImage: "trash", role: .destructive) { confirmDelete = true }
            } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("目标操作")
            .confirmationDialog("删除目标？", isPresented: $confirmDelete) {
                Button("删除目标", role: .destructive) { Task { await store.changeGoal(run, objective: nil) } }
            } message: { Text("停止推进并移除目标。保留会话记录和工作树文件。") }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14).padding(.vertical, 5)
        .ritaGlassCapsule(interactive: false)
    }
}

struct SharedGoalEditor: View {
    let store: AppStore
    let threadID: String
    let run: RelayRunRecord?
    @State var objective: String
    @State private var cycles = 3
    @State private var edits = false
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        let members = store.orderedOnlineEngines(in: threadID)
        let text = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 14) {
            Label(run == nil ? "设定群目标" : "编辑目标", systemImage: "target").font(.headline)
            TextField("描述目标和验收条件…", text: $objective, axis: .vertical)
                .lineLimit(4...10).textFieldStyle(.roundedBorder).focused($focused)
            if run == nil {
                if let last = members.last, members.count >= 2 {
                    Text(members.map { store.roomName($0, in: threadID) }.joined(separator: " → "))
                    Text("成员轮流推进，由\(store.roomName(last, in: threadID))核对验收条件。到达上限仍未通过时停止。")
                        .foregroundStyle(.secondary)
                } else {
                    Text("请先在群里添加至少两位在线成员。").foregroundStyle(.secondary)
                }
                Stepper("最多 \(cycles) 轮", value: $cycles, in: 1...10).monospacedDigit()
                Toggle("允许在独立 Git 工作树中修改代码", isOn: $edits)
            } else {
                Text("保存后目标保持暂停。可在群里补充信息，或点击继续。").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(run == nil ? "开始" : "保存") {
                    dismiss()
                    Task {
                        guard store.selectedThreadID == threadID else { return }
                        if let run { await store.changeGoal(run, objective: text) }
                        else { await store.startGoal(text, cycles: cycles, allowEdits: edits) }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text.isEmpty || (run == nil && (members.count < 2 || store.isStreaming || store.currentThreadRelay?.canResume == true || store.queuedPreview != nil)))
            }
        }.padding(22).frame(width: 440).onAppear { focused = true }
    }
}
