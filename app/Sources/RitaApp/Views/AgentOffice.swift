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
                add(bot, store.directThreads(for: bot).first?.id, "idle")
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
                let pitch = min(33 * scale, max(26, available))
                let strip = HStack(spacing: 0) {
                    ForEach(seats, id: \.botID) { row in
                        Button { jump(row) } label: {
                            OfficeSprite(member: row, frozen: reduceMotion)
                                .frame(width: pitch - 3, height: pitch - 3)
                                .frame(width: pitch, height: 32 * scale)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(OfficeButtonStyle())
                        .help(row.title.isEmpty ? row.label : row.label + "\n" + row.title)
                        .accessibilityLabel(row.label)
                    }
                }
                if available < 26 {
                    ScrollView(.horizontal) { strip }.scrollIndicators(.hidden)
                } else {
                    strip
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

// Small native sprites keep WebKit out of the always-visible sidebar.
// Each pixel is snapped to the display grid, including at non-default zoom.
struct OfficeSprite: View {
    let member: OfficeMember
    let frozen: Bool
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var scheme

    static func colors(_ agent: String, dark: Bool = false) -> (shell: UInt32, trim: UInt32) {
        switch EngineID(rawValue: agent) {
        case .codex: (0xFAFAFC, 0x464A60)
        case .claude: (0xEE744B, 0xAE4629)
        case .antigravity: (0x4989FF, 0x3057BC)
        case .dsh: dark ? (0x64728B, 0x424E65) : (0x353B4B, 0x171B29)
        case .workbuddy: (0x04C6A4, 0x008571)
        case nil: (0x9982EF, 0x5C4B9D)
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.32, paused: frozen || member.status == "idle")) { tick in
            let up = !frozen && Int(tick.date.timeIntervalSinceReferenceDate * 3).isMultiple(of: 2)
            let (shell, trim) = Self.colors(member.agent, dark: scheme == .dark)
            Canvas { [displayScale] context, size in
                let unit = min(size.width, size.height) * displayScale / 16
                let white: UInt32 = 0xFAFAFC
                let ink: UInt32 = 0x232739
                func block(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ rgb: UInt32, opacity: Double = 1) {
                    func edge(_ n: Int) -> CGFloat { (CGFloat(n) * unit).rounded() / displayScale }
                    let rect = CGRect(x: edge(x), y: edge(y), width: edge(x + w) - edge(x), height: edge(y + h) - edge(y))
                    let color = Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
                                      blue: Double(rgb & 255) / 255, opacity: opacity)
                    context.fill(Path(rect), with: .color(color))
                }

                // Boots and jacket.
                for x in [5, 9] {
                    block(x, 13, 2, 2, trim)
                    block(x, 14, 2, 1, ink)
                }
                block(5, 9, 6, 4, trim)
                block(5, 10, 6, 2, shell)
                block(7, 10, 2, 1, member.agent == "codex" ? ink : white)

                // Helmet, visor and eyes.
                block(4, 3, 8, 6, trim)
                block(3, 4, 10, 4, trim)
                block(4, 2, 8, 6, shell)
                block(5, 2, 2, 1, white, opacity: 0.32)
                block(3, 3, 10, 4, shell)
                let light = member.agent == "workbuddy" || member.agent == "dsh"
                block(4, 4, 8, 3, light ? white : ink)
                for x in [6, 9] { block(x, 5, 1, 1, light ? trim : white) }
                switch EngineID(rawValue: member.agent) {
                case .workbuddy:
                    for x in [4, 10] { block(x, 1, 2, 2, shell) }
                    block(9, 7, 3, 1, 0x75DA6C)
                case .claude:
                    for x in [5, 7, 9] { block(x, 1, 1, 2, shell) }
                    block(7, 2, 1, 2, white)
                    block(6, 3, 3, 1, white)
                case .antigravity:
                    block(5, 2, 2, 2, 0x44CBA2)
                    block(7, 1, 2, 2, 0xFFBE47)
                    block(9, 2, 2, 2, 0xF76A61)
                case .dsh:
                    block(8, 1, 3, 1, shell)
                    block(10, 0, 2, 1, shell)
                case .codex, nil:
                    block(7, 1, 2, 2, trim)
                    for x in [2, 12] { block(x, 4, 2, 3, trim) }
                }

                let typing = member.status == "typing"
                for x in [3, 11] {
                    let raised = member.status == "waiting" && x == 11
                    let y = typing && up == (x == 3) ? 9 : 10
                    let arm = typing ? (x == 3 ? 2 : 12) : x
                    if raised {
                        block(11, 9, 4, 2, shell)
                        block(14, 6, 1, 4, trim)
                        block(14, up ? 3 : 4, 2, 3, shell)
                    } else {
                        block(arm, y - 1, 2, 2, shell)
                        block(arm, y + 1, 2, 1, trim)
                    }
                }
                if typing {
                    block(4, 10, 8, 4, 0x454F65)
                    block(5, 11, 6, 2, 0x202A3C)
                    block(6, 11, 2, 1, 0x78EBC6)
                    block(8, 12, up ? 1 : 2, 1, 0x78EBC6)
                    block(3, 14, 10, 1, 0x535D73)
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
                        "shirt": String(format: "#%06X", OfficeSprite.colors(row.agent).shell), "status": row.status, "jump": row.thread != nil]
            }
            web.callAsyncJavaScript("refresh(rows)", arguments: ["rows": data], in: nil, in: .page, completionHandler: nil)
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let key = message.body as? String, let row = scene.rows.first(where: { keys[$0.id] == key }) else { return }
            scene.jump(row)
        }
    }
}
