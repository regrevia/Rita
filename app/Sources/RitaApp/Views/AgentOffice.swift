import SwiftUI
import WebKit
import UniformTypeIdentifiers
import RitaProtocol

struct OfficeIntervalPicker: View {
    static let seconds = [1, 2, 5, 10, 30, 60]
    @AppStorage("rita.office.interval") private var interval = 5

    var body: some View {
        Picker(L10n.pick("轮询间隔", "Polling interval"), selection: $interval) {
            ForEach(Self.seconds, id: \.self) { n in
                Text(L10n.pick("\(n) 秒", "\(n) s")).monospacedDigit().tag(n)
            }
        }.pickerStyle(.segmented)
    }
}

struct OfficeMember: Identifiable, Equatable {
    let botID: String
    var id: String { thread.map { botID + ":" + $0 } ?? botID }
    let name: String
    let agent: String
    let thread: String?
    let status: String
    let title: String
    var label: String {
        name + "  " + (status == "typing" ? L10n.pick("运行中", "Running") : L10n.pick("空闲中", "Idle"))
    }
}

struct AgentOffice: View {
    let store: AppStore
    @AppStorage("rita.office.interval") private var interval = 5
    @AppStorage("rita.office.3d") private var threeD = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.ritaScale) private var scale
    @State private var snapshot: [String: Set<String>] = [:]
    @State private var expanded = false
    @State private var selectedSeat: String?

    static var name: String { L10n.pick("Agent 办公室", "Agent Office") }

    static func members(_ store: AppStore, snapshot: [String: Set<String>]) -> [OfficeMember] {
        var active = snapshot
        for id in store.runningThreadIDs.union(store.typingAgentsByThread.keys) {
            active[id] = store.runningMemberIDs(in: id)
        }
        var waiting: [String: Set<String>] = [:]
        for (id, relay) in store.activeRelayByThread {
            guard let key = relay.activeParticipantKey else { continue }
            if relay.status == .running { active[id, default: []].formUnion(store.runningMemberIDs(in: id)) }
            if relay.status == .waitingUser && relay.stopReason == .needsUser { waiting[key, default: []].insert(id) }
        }
        let bots = store.bots
        var rows: [OfficeMember] = []
        func add(_ bot: RitaBotProfile, _ thread: String?, _ status: String) {
            rows.append(OfficeMember(botID: bot.id, name: bot.name,
                agent: bot.engineID?.rawValue ?? "api", thread: thread, status: status,
                title: thread.flatMap { id in store.threads.first { $0.id == id }?.title } ?? ""))
        }
        let threads = active.keys.sorted()
        for bot in bots {
            let start = rows.count
            for id in threads where active[id]?.contains(bot.id) == true {
                add(bot, id, "typing")
            }
            if let ids = waiting[bot.id] {
                for id in ids.sorted() where active[id]?.contains(bot.id) != true { add(bot, id, "waiting") }
            }
            if bot.isOnline && rows.count == start {
                add(bot, store.latestDirectThread(for: bot)?.id, "idle")
            }
        }
        return rows
    }

    // One seat per agent in the sidebar. The office retains every session.
    static func seats(_ rows: [OfficeMember]) -> [OfficeMember] {
        var seen = Set<String>()
        return rows.filter { seen.insert($0.botID).inserted }
    }

    var body: some View {
        let rows = Self.members(store, snapshot: snapshot)
        let seats = Self.seats(rows)
        HStack(spacing: 4 * scale) {
            GeometryReader { bounds in
                let available = bounds.size.width / CGFloat(max(1, seats.count))
                let pitch = min(48 * scale, max(28, available))
                let strip = HStack(spacing: 0) {
                    ForEach(seats, id: \.botID) { row in
                        Button { selectedSeat = row.botID } label: {
                            VStack(spacing: 3) {
                                EngineIconView(engine: EngineID(rawValue: row.agent), customAvatar: store.agentAvatars[row.botID],
                                               size: min(31, (pitch - 4) / scale))
                                Circle().fill(.primary).frame(width: 4, height: 4)
                                    .opacity(row.status == "typing" ? 0.85 : 0)
                            }
                            .frame(width: pitch, height: 44 * scale)
                            .contentShape(Rectangle())
                            .draggable(AgentDrag(botID: row.botID)) {
                                EngineIconView(engine: EngineID(rawValue: row.agent), customAvatar: store.agentAvatars[row.botID], size: 32)
                            }
                        }
                        .buttonStyle(OfficeButtonStyle())
                        .help(row.label)
                        .popover(isPresented: Binding(
                            get: { selectedSeat == row.botID },
                            set: { if !$0 && selectedSeat == row.botID { selectedSeat = nil } }
                        ), arrowEdge: .trailing) {
                            if let bot = store.bots.first(where: { $0.id == row.botID }) {
                                sessions(bot, row, rows)
                            }
                        }
                        .accessibilityLabel(row.label)
                    }
                }
                if available < 28 {
                    ScrollView(.horizontal) { strip }.scrollIndicators(.hidden)
                } else {
                    strip
                }
            }.frame(height: 44 * scale)
            Button { expanded.toggle() } label: {
                Image(systemName: "building.2").frame(width: 26 * scale, height: 28 * scale)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Self.name)
            .help(Self.name)
            .popover(isPresented: $expanded, arrowEdge: .trailing) {
                VStack(spacing: 8) {
                    if !reduceMotion {
                        Picker(Self.name, selection: $threeD) {
                            Text("2D").tag(false)
                            Text("3D").tag(true)
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 116)
                        OfficeScene(rows: rows, threeD: threeD, jump: jump)
                            .id(threeD).frame(height: 320)
                    }
                    ScrollView {
                        LazyVStack {
                            ForEach(rows) { row in
                                Button { jump(row) } label: {
                                    HStack {
                                        EngineIconView(engine: EngineID(rawValue: row.agent), customAvatar: store.agentAvatars[row.botID], size: 20)
                                        Text(row.name)
                                        Text(row.title).foregroundStyle(.secondary).lineLimit(1)
                                        Spacer()
                                        if row.status == "waiting" { Image(systemName: "hand.raised") }
                                        Circle().fill(row.status == "typing" ? Color.green : Color.secondary.opacity(0.4))
                                            .frame(width: 7, height: 7)
                                    }.padding(4).contentShape(Rectangle())
                                }.buttonStyle(.plain).disabled(row.thread == nil).accessibilityLabel(row.label)
                            }
                        }
                    }.frame(height: min(160, CGFloat(rows.count) * 32))
                }.padding(12).frame(width: 480)
            }
        }
        .padding(.horizontal, 6)
        .task(id: interval) {
            let delay = OfficeIntervalPicker.seconds.contains(interval) ? interval : 5
            while !Task.isCancelled {
                let next = await store.externalActivity()
                guard !Task.isCancelled else { return }
                if snapshot != next { snapshot = next }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    private func sessions(_ bot: RitaBotProfile, _ seat: OfficeMember, _ rows: [OfficeMember]) -> some View {
        let active = rows.filter { $0.botID == bot.id && $0.status != "idle" }.compactMap(\.thread)
        let activeIDs = Set(active)
        let direct = store.directThreads(for: bot).filter { !activeIDs.contains($0.id) }
        let sessions = active.map { id in
            (id: id, thread: store.threads.first { $0.id == id })
        } + direct.map { (id: $0.id, thread: Optional($0)) }
        return VStack(alignment: .leading, spacing: 10) {
            Text(seat.label).font(.headline)
            Button { start(bot) } label: {
                Label(L10n.pick("新建会话", "New chat"), systemImage: "square.and.pencil")
            }.buttonStyle(.plain)
            Menu {
                ForEach(store.projects) { project in
                    Button(project.name) { start(bot, project.rootPath) }
                }
                Divider()
                Button(L10n.pick("其他文件夹…", "Other folder…")) {
                    selectedSeat = nil
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.begin { result in
                        if result == .OK, let path = panel.url?.path { start(bot, path) }
                    }
                }
            } label: {
                Label(L10n.pick("选择工作区", "Choose workspace"), systemImage: "folder")
            }.menuStyle(.borderlessButton)
            if !sessions.isEmpty {
                Divider()
                let list = LazyVStack(spacing: 2) {
                    ForEach(sessions, id: \.id) { session in
                        let (id, thread) = session
                        let title = thread?.title ?? L10n.pick("运行中的会话", "Running chat")
                        Button {
                            selectedSeat = nil
                            Task { await store.openActivity(id) }
                        } label: {
                            HStack {
                                if let thread, !store.isDirectBotThread(thread) {
                                    Image(systemName: "person.2")
                                        .foregroundStyle(.secondary)
                                        .help(L10n.pick("群聊", "Group chat"))
                                }
                                Text(title).lineLimit(1)
                                Spacer()
                                if id == store.selectedThreadID { Image(systemName: "checkmark") }
                            }.padding(.horizontal, 6).frame(height: 28).contentShape(Rectangle())
                        }.buttonStyle(OfficeButtonStyle()).accessibilityLabel(title).help(thread?.worktreePath ?? title)
                    }
                }
                if sessions.count <= 7 {
                    list
                } else {
                    ScrollView { list }.frame(height: 210)
                }
            }
        }.padding(14).frame(width: 260)
    }

    private func start(_ bot: RitaBotProfile, _ path: String? = nil) {
        selectedSeat = nil
        Task { await store.createDirectThread(for: bot, workingDirectory: path) }
    }

    private func jump(_ member: OfficeMember) {
        guard let id = member.thread else { expanded = true; return }
        expanded = false
        Task { await store.openActivity(id) }
    }
}

private struct OfficeButtonStyle: ButtonStyle {
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .offset(y: hovered && !configuration.isPressed && !reduceMotion ? -1 : 0)
            .background(.primary.opacity(configuration.isPressed ? 0.13 : hovered ? 0.07 : 0),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovered = $0 }
    }
}

struct AgentDrag: Codable, Transferable {
    let botID: String

    static let session = UUID()
    var source = session
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json).visibility(.ownProcess)
    }
}

struct RoomOffice: View {
    let store: AppStore
    let threadID: String
    @AppStorage("rita.builtin.office") private var enabled = true
    @AppStorage("rita.office.3d") private var threeD = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if enabled && !reduceMotion {
            let running = store.runningMemberIDs(in: threadID)
            let room = store.roomMembers(for: threadID)
            let relay = store.activeRelayByThread[threadID]
            let rows = store.bots.compactMap { bot -> OfficeMember? in
                guard running.contains(bot.id) || bot.engineID.map(room.contains) == true else { return nil }
                let waiting = relay?.status == .waitingUser && relay?.stopReason == .needsUser && relay?.activeParticipantKey == bot.id
                return OfficeMember(botID: bot.id, name: bot.name, agent: bot.engineID?.rawValue ?? "api",
                    thread: nil, status: running.contains(bot.id) ? "typing" : waiting ? "waiting" : "idle", title: "")
            }
            OfficeScene(rows: rows, threeD: threeD, jump: { _ in })
                .id(threeD).frame(height: 184).clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel(AgentOffice.name)
        }
    }
}

struct OfficeScene: NSViewRepresentable {
    let rows: [OfficeMember]
    let threeD: Bool
    let jump: (OfficeMember) -> Void

    static var page: URL? {
        let installed = Bundle.main.url(forResource: "Rita_RitaApp", withExtension: "bundle").flatMap(Bundle.init(url:))
        return (installed ?? Bundle.module).url(forResource: "index", withExtension: "html", subdirectory: "Office")
    }

    func makeCoordinator() -> Bridge { Bridge(self) }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "jump")
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        if let page = Self.page {
            let url = threeD ? URL(string: page.absoluteString + "#3d") ?? page : page
            web.loadFileURL(url, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        return web
    }
    func updateNSView(_ web: WKWebView, context: Context) {
        let bridge = context.coordinator
        let changed = bridge.scene.rows != rows
        bridge.scene = self
        if changed && !web.isLoading { bridge.update(web) }
    }
    static func dismantleNSView(_ web: WKWebView, coordinator: Bridge) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "jump")
        web.stopLoading()
        web.loadHTMLString("", baseURL: nil)
    }

    @MainActor final class Bridge: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var scene: OfficeScene
        private var keys: [String: String] = [:]
        init(_ scene: OfficeScene) { self.scene = scene }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { update(webView) }
        func update(_ web: WKWebView) {
            let ids = Set(scene.rows.map(\.id))
            keys = keys.filter { ids.contains($0.key) }
            let data: [[String: Any]] = scene.rows.map { row in
                let key = keys[row.id] ?? UUID().uuidString
                keys[row.id] = key
                return ["key": key, "name": row.name, "agent": row.agent,
                        "status": row.status, "jump": row.thread != nil]
            }
            web.callAsyncJavaScript("refresh(rows)", arguments: ["rows": data], in: nil, in: .page, completionHandler: nil)
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let key = message.body as? String, let row = scene.rows.first(where: { keys[$0.id] == key }) else { return }
            scene.jump(row)
        }
    }
}
