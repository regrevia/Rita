import SwiftUI
import WebKit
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
    let id: String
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
            rows.append(OfficeMember(id: bot.id + ":" + (thread ?? ""), name: bot.name,
                agent: bot.engineID?.rawValue ?? "api", thread: thread, status: status,
                title: thread.flatMap { id in store.threads.first { $0.id == id }?.title } ?? ""))
        }
        for id in active.keys.sorted() {
            for bot in bots where active[id]?.contains(bot.id) == true { add(bot, id, "typing") }
        }
        for bot in bots {
            if let ids = waiting[bot.id] {
                for id in ids.sorted() where active[id]?.contains(bot.id) != true { add(bot, id, "waiting") }
            }
            else if bot.isOnline && !active.values.contains(where: { $0.contains(bot.id) }) {
                add(bot, store.directThreads(for: bot).first?.id, "idle")
            }
        }
        return rows
    }

    var body: some View {
        let rows = Self.members(store, snapshot: snapshot)
        HStack(spacing: 4 * scale) {
            GeometryReader { bounds in
                let count = max(1, Int(bounds.size.width / (33 * scale)))
                HStack(spacing: 3 * scale) {
                    ForEach(rows.prefix(count)) { row in
                        Button { jump(row) } label: {
                            OfficeSprite(member: row, frozen: reduceMotion)
                                .frame(width: 30 * scale, height: 30 * scale)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(row.title.isEmpty ? row.label : row.label + "\n" + row.title)
                        .accessibilityLabel(row.label)
                    }
                }
            }.frame(height: 32 * scale)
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
        .padding(.horizontal, 12)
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

    private func jump(_ member: OfficeMember) {
        guard let id = member.thread else { expanded = true; return }
        expanded = false
        Task { await store.openActivity(id) }
    }
}

// Small native sprites keep WebKit out of the always-visible sidebar.
private struct OfficeSprite: View {
    let member: OfficeMember
    let frozen: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.32, paused: frozen || member.status == "idle")) { tick in
            Canvas { context, size in
                let unit = size.width / 16
                let up = !frozen && Int(tick.date.timeIntervalSinceReferenceDate * 3).isMultiple(of: 2)
                let shirt: Color = switch member.agent {
                case "codex": .mint
                case "claude": .orange
                case "antigravity": .blue
                case "workbuddy": .green
                default: .indigo
                }
                func block(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color) {
                    context.fill(Path(CGRect(x: x * unit, y: y * unit, width: w * unit, height: h * unit)), with: .color(color))
                }
                let skin = Color(red: 0.95, green: 0.78, blue: 0.63)
                block(5, 13, 2, 2, .secondary)
                block(9, 13, 2, 2, .secondary)
                block(4, 8, 8, 5, shirt)
                block(4, 3, 8, 5, skin)
                block(4, 2, 8, 2, .brown)
                block(5, 1, 6, 1, .brown)
                for x: CGFloat in [6, 10] { block(x, 5, 1, 1, .black) }
                if member.status == "typing" {
                    block(3, up ? 9 : 10, 2, 2, skin)
                    block(11, up ? 10 : 9, 2, 2, skin)
                    block(5, 10, 6, 4, .gray)
                    block(3, 14, 10, 1, .secondary)
                } else if member.status == "waiting" {
                    block(12, 6, 2, 4, shirt)
                    block(up ? 12 : 13, 4, 2, 2, skin)
                }
            }
        }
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
                return OfficeMember(id: bot.id, name: bot.name, agent: bot.engineID?.rawValue ?? "api",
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
                return ["key": key, "name": row.name, "agent": row.agent, "status": row.status, "jump": row.thread != nil]
            }
            web.callAsyncJavaScript("refresh(rows)", arguments: ["rows": data], in: nil, in: .page, completionHandler: nil)
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let key = message.body as? String, let row = scene.rows.first(where: { keys[$0.id] == key }) else { return }
            scene.jump(row)
        }
    }
}
