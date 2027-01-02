import SwiftUI
import RitaProtocol

struct AutomationOverviewView: View {
    let store: AppStore
    @State private var editing: RoomAutomation?
    @State private var deleting: RoomAutomation?
    private var scheduler: RoomAutomations { store.automations }
    private var rooms: [ThreadRecord] { store.threads.filter { !store.isDirectBotThread($0) } }

    private func create(_ name: String = "", _ prompt: String = "", _ frequency: RoomAutomation.Frequency = .daily) {
        let room = rooms.first { $0.id == store.selectedThreadID } ?? rooms.first { $0.projectID == store.selectedProjectID } ?? rooms.first
        editing = RoomAutomation(name: name, prompt: prompt, project: room?.projectID ?? "",
                                 thread: room?.id ?? "", frequency: frequency)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text(L10n.pick("定时任务", "Scheduled tasks")).font(.title2.bold())
                    Spacer()
                    Button { create() } label: {
                        Label(L10n.pick("新建任务", "New task"), systemImage: "plus")
                    }.buttonStyle(.borderedProminent).disabled(rooms.isEmpty)
                }
                if let error = scheduler.error { Text(error).foregroundStyle(.red) }
                if rooms.isEmpty {
                    Button(L10n.pick("先创建项目群聊", "Create a project chat first")) {
                        Task { await store.createNewThread() }
                    }.disabled(store.projects.isEmpty)
                }
                if scheduler.jobs.isEmpty {
                    Text(L10n.pick("选择一个示例，或新建任务让 Agent 定时在群里回复。", "Start from an example or schedule a prompt in a group chat."))
                        .foregroundStyle(.secondary)
                    VStack(spacing: 0) {
                        example("sunrise", L10n.pick("项目早报", "Project briefing"), .weekdays,
                                L10n.pick("只读查看最近一天的 Git 提交，概括进展、风险和待办。", "Review the last day of Git commits without editing. Summarize progress, risks and next steps."))
                        Divider()
                        example("checkmark.circle", L10n.pick("检查构建", "Build check"), .hourly,
                                L10n.pick("只读检查当前分支最新的 CI 结果，报告失败步骤和原因。", "Check the latest CI on this branch without making changes. Report failures and causes."))
                        Divider()
                        example("calendar", L10n.pick("每周回顾", "Weekly review"), .weekly,
                                L10n.pick("只读汇总过去七天的项目变更，列出下周需要跟进的问题。", "Review the last seven days of changes and list follow-ups without making changes."))
                    }.disabled(rooms.isEmpty)
                } else {
                    ForEach(scheduler.jobs) { job in
                        Divider()
                        row(job)
                    }
                }
                Text(L10n.pick("在本机运行。Rita 重新打开后，每项最多补发一次。群聊忙时跳过本次。", "Runs locally. On reopening Rita, each missed task runs at most once. Busy chats skip that run."))
                    .font(.callout).foregroundStyle(.secondary)
            }.frame(maxWidth: RitaTokens.Layout.readingColumnMaxWidth, alignment: .leading)
                .padding(32).frame(maxWidth: .infinity)
        }
        .sheet(item: $editing) { job in AutomationEditor(store: store, job: job, rooms: rooms) }
        .alert(L10n.pick("删除自动化任务？", "Delete automation?"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { job in
            Button(L10n.pick("删除", "Delete"), role: .destructive) { scheduler.remove(job) }
            Button(L10n.pick("取消", "Cancel"), role: .cancel) {}
        } message: { job in Text(job.name + L10n.pick(" 将停止调度，已发送的消息会保留。", " will stop. Sent messages will remain.")) }
    }

    private func example(_ icon: String, _ name: String, _ frequency: RoomAutomation.Frequency, _ prompt: String) -> some View {
        Button { create(name, prompt, frequency) } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.title2).frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.headline)
                    Text(prompt).foregroundStyle(.secondary)
                }
                Spacer()
                Text(frequency.title).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }.padding(.vertical, 16).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func row(_ job: RoomAutomation) -> some View {
        let room = rooms.first { $0.id == job.thread && $0.projectID == job.project }
        let pending = scheduler.sending.contains(job.id)
        let expired = job.frequency == .once && !job.enabled && job.start <= Date()
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Button(job.name) { editing = job }.buttonStyle(.plain).font(.headline).lineLimit(1)
                Spacer()
                if pending { ProgressView().controlSize(.small) }
                else {
                    RitaIconButton("play.fill", help: L10n.pick("立即运行", "Run now")) {
                        Task { await scheduler.run(job) }
                    }.disabled(room == nil || store.isRunning(job.thread))
                }
                if !expired {
                    Toggle(job.enabled ? L10n.pick("暂停", "Pause") : L10n.pick("恢复", "Resume"),
                           isOn: Binding(get: { job.enabled }, set: { enabled in
                        var copy = job
                        copy.enabled = enabled
                        _ = scheduler.save(copy)
                    })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .help(job.enabled ? L10n.pick("暂停", "Pause") : L10n.pick("恢复", "Resume"))
                }
                Menu {
                    Button(L10n.pick("编辑", "Edit")) { editing = job }
                    Button(L10n.pick("删除", "Delete"), role: .destructive) { deleting = job }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .actionHint(L10n.pick("更多操作", "More actions"))
            }.disabled(pending)
            Text(job.prompt).lineLimit(2).foregroundStyle(.secondary)
            HStack {
                if let project = store.projects.first(where: { $0.id == job.project }) { Text(project.name).lineLimit(1) }
                if let room {
                    Button { store.sidebarSelection = .thread(room.id) } label: {
                        Label(room.title, systemImage: "bubble.left").lineLimit(1)
                    }.buttonStyle(.link)
                } else { Text(L10n.pick("群聊不可用", "Room unavailable")).foregroundStyle(.red) }
                Text(job.engine.map { store.roomName($0, in: job.thread) } ?? L10n.pick("首位在线成员", "First online member"))
                Spacer()
                Text(job.frequency.title)
                if let date = job.due, job.enabled {
                    Text(date, format: .dateTime.month().day().hour().minute()).monospacedDigit()
                } else { Text(expired ? L10n.pick("已结束", "Ended") : L10n.pick("已暂停", "Paused")) }
            }.foregroundStyle(.secondary)
            if let last = job.last, let result = job.result, !pending {
                HStack {
                    Text(last, format: .dateTime.month().day().hour().minute()).monospacedDigit()
                    Text(result.title).foregroundStyle(result == .sent ? Color.secondary : .red)
                }.font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

private struct AutomationEditor: View {
    let store: AppStore
    @State var job: RoomAutomation
    let rooms: [ThreadRecord]
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false
    private var existing: Bool { store.automations.jobs.contains { $0.id == job.id } }
    private var members: [EngineID] { store.roomMembers(for: job.thread) }
    private var valid: Bool {
        !job.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !job.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        rooms.contains { $0.id == job.thread && $0.projectID == job.project } &&
        (job.engine.map(members.contains) ?? true) && job.next(after: Date()) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(existing ? L10n.pick("编辑任务", "Edit task") : L10n.pick("新建任务", "New task")).font(.title2.bold())
            TextField(L10n.pick("任务名称", "Task name"), text: $job.name).textFieldStyle(.roundedBorder)
            TextField(L10n.pick("希望 Agent 做什么？", "What should the agent do?"), text: $job.prompt, axis: .vertical)
                .lineLimit(4...8).textFieldStyle(.roundedBorder)
            Form {
                Picker(L10n.pick("项目", "Project"), selection: $job.project) {
                    ForEach(store.projects.filter { project in rooms.contains { $0.projectID == project.id } }) { Text($0.name).tag($0.id) }
                }.onChange(of: job.project) { _, project in
                    job.thread = rooms.first { $0.projectID == project }?.id ?? ""
                }
                Picker(L10n.pick("群聊", "Chat"), selection: $job.thread) {
                    ForEach(rooms.filter { $0.projectID == job.project }) { Text($0.title).tag($0.id) }
                }.onChange(of: job.thread) { _, _ in job.engine = nil }
                Picker(L10n.pick("执行成员", "Member"), selection: $job.engine) {
                    Text(L10n.pick("首位在线成员", "First online member")).tag(nil as EngineID?)
                    ForEach(members) { engine in Text(store.roomName(engine, in: job.thread)).tag(Optional(engine)) }
                }
                Picker(L10n.pick("重复", "Repeat"), selection: $job.frequency) {
                    ForEach(RoomAutomation.Frequency.allCases, id: \.self) { Text($0.title).tag($0) }
                }.onChange(of: job.frequency) { _, value in
                    if value == .once && job.start <= Date() { job.start = Date().addingTimeInterval(3600) }
                }
                if job.frequency == .weekly {
                    Picker(L10n.pick("星期", "Day"), selection: Binding(get: { Calendar.current.component(.weekday, from: job.start) },
                        set: { day in
                            let calendar = Calendar.current
                            job.start = calendar.date(byAdding: .day, value: day - calendar.component(.weekday, from: job.start), to: job.start) ?? job.start
                        })) {
                        ForEach(1...7, id: \.self) { day in Text(Calendar.current.weekdaySymbols[day - 1]).tag(day) }
                    }
                }
                if job.frequency == .hourly {
                    Stepper(L10n.pick("每小时第 ", "Minute ") + String(Calendar.current.component(.minute, from: job.start)) + L10n.pick(" 分", " of each hour"),
                            value: Binding(get: { Calendar.current.component(.minute, from: job.start) },
                                           set: { job.start = Calendar.current.date(bySetting: .minute, value: $0, of: job.start) ?? job.start }), in: 0...59).monospacedDigit()
                } else {
                    DatePicker(L10n.pick("时间", "Time"), selection: $job.start,
                               displayedComponents: job.frequency == .once ? [.date, .hourAndMinute] : [.hourAndMinute])
                }
            }
            Toggle(L10n.pick("启用定时运行", "Enable schedule"), isOn: $job.enabled)
            if let next = job.next(after: Date()) {
                HStack {
                    Text(job.enabled ? L10n.pick("下次运行", "Next run") : L10n.pick("已暂停", "Paused"))
                    if job.enabled { Text(next, format: .dateTime.weekday().month().day().hour().minute()).monospacedDigit() }
                }.foregroundStyle(.secondary)
            } else { Text(L10n.pick("请选择未来的时间", "Choose a future time")).foregroundStyle(.red) }
            if failed { Text(L10n.pick("未保存，请检查时间和存储权限", "Not saved. Check the time and storage permissions.")).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(L10n.pick("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(existing ? L10n.pick("保存", "Save") : L10n.pick("创建", "Create")) {
                    if store.automations.save(job) { dismiss() } else { failed = true }
                }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(24).frame(width: 480)
    }
}
