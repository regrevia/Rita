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
                let pitch = min(48 * scale, max(28, available))
                let strip = HStack(spacing: 0) {
                    ForEach(seats, id: \.botID) { row in
                        Button { jump(row) } label: {
                            OfficeSprite(member: row, frozen: reduceMotion)
                                .frame(width: pitch, height: pitch)
                                .frame(width: pitch, height: 50 * scale)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(OfficeButtonStyle())
                        .help(row.title.isEmpty ? row.label : row.label + "\n" + row.title)
                        .accessibilityLabel(row.label)
                    }
                }
                if available < 28 {
                    ScrollView(.horizontal) { strip }.scrollIndicators(.hidden)
                } else {
                    strip
                }
            }.frame(height: 50 * scale)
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
                                        OfficeSprite(member: row, frozen: reduceMotion).frame(width: 48, height: 48)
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
                    }.frame(height: min(240, CGFloat(rows.count) * 64))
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
// Draw on a 100-unit grid with hard edges at the current display scale.
struct OfficeSprite: View {
    let member: OfficeMember
    let frozen: Bool
    @Environment(\.colorScheme) private var scheme

    static func colors(_ agent: String, dark: Bool = false) -> (shell: UInt32, trim: UInt32) {
        switch EngineID(rawValue: agent) {
        case .codex: (0xFAFAFC, 0x464A60)
        case .claude: (0xF39755, 0x9B442B)
        case .antigravity: (0x9484FF, 0x484DA6)
        case .dsh: dark ? (0x709AFF, 0x334C97) : (0x507DE0, 0x23386E)
        case .workbuddy: (0x04C6A4, 0x008571)
        case nil: (0x9982EF, 0x5C4B9D)
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.32, paused: frozen || member.status == "idle")) { tick in
            let up = !frozen && Int(tick.date.timeIntervalSinceReferenceDate * 3).isMultiple(of: 2)
            let engine = EngineID(rawValue: member.agent)
            let (shell, trim) = Self.colors(member.agent, dark: scheme == .dark)
            let typing = member.status == "typing"
            let wave = member.status == "waiting"
            Canvas { context, size in
                let unit = min(size.width, size.height) / 100
                context.scaleBy(x: unit, y: unit)
                let white: UInt32 = 0xFFFCF6
                let ink: UInt32 = 0x282338
                let skin: UInt32 = 0xFFE3CF
                let shade: UInt32 = engine == .codex ? 0xB1BED6 : trim
                let light: UInt32 = switch engine {
                case .claude: 0xFFD18C
                case .workbuddy: 0x91FFCE
                case .dsh: 0x9BCBFF
                case .antigravity: 0xDED1FF
                default: white
                }
                func fill(_ path: Path, _ rgb: UInt32) {
                    let color = Color(.sRGB, red: Double(rgb >> 16) / 255,
                                      green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
                    context.fill(path, with: .color(color), style: FillStyle(antialiased: false))
                }
                func box(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ rgb: UInt32, _ cut: Int = 0) {
                    let rect = CGRect(x: x, y: y, width: w, height: h)
                    if cut == 0 { fill(Path(rect), rgb); return }
                    var path = Path()
                    path.move(to: CGPoint(x: x + cut, y: y))
                    for (dx, dy) in [(w-cut,0),(w,cut),(w,h-cut),(w-cut,h),(cut,h),(0,h-cut),(0,cut)] {
                        path.addLine(to: CGPoint(x: x + dx, y: y + dy))
                    }
                    path.closeSubpath()
                    fill(path, rgb)
                }
                func pair(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: UInt32, _ cut: Int = 0) {
                    for left in [x, 100 - x - w] { box(left, y, w, h, color, cut) }
                }

                // Back hair, locks and silhouette.
                switch engine {
                case .claude, .dsh:
                    pair(12, 31, 28, 49, trim, 8)
                    pair(7, 58, 24, 22, trim, 6)
                    pair(10, 57, 17, 19, shell, 5)
                    pair(16, 41, 8, 28, shell, 3)
                    pair(13, 64, 4, 8, light, 1)
                case .workbuddy:
                    pair(6, 12, 25, 51, trim, 8)
                    pair(9, 15, 19, 42, shell, 6)
                    pair(8, 44, 9, 17, shell, 3)
                    pair(12, 21, 4, 13, light, 2)
                case .antigravity:
                    box(64, 9, 23, 62, trim, 9)
                    box(68, 12, 16, 53, shell, 7)
                    box(78, 42, 5, 17, light, 2)
                default: break
                }
                // Socks, shoes, flared jacket and cuffs.
                pair(35, 77, 12, 19, ink, 3)
                pair(36, 82, 10, 7, white)
                pair(32, 91, 15, 6, ink, 2)
                pair(34, 92, 6, 2, shade)
                box(32, 57, 36, 24, trim, 6)
                box(27, 73, 46, 11, ink, 4)
                box(29, 72, 42, 9, shell, 3)
                pair(34, 76, 4, 6, shade)
                pair(42, 76, 3, 6, shade)
                box(34, 59, 32, 16, shell, 4)
                box(37, 61, 26, 11, white, 5)
                box(44, 67, 12, 8, ink, 2)
                box(48, 67, 4, 6, 0xFFBE4B)
                for x in [23, 64] {
                    let y = wave && x == 64 ? 53 : 62
                    box(x, y, 13, 14, trim, 4)
                    box(x + 2, y, 9, 10, shell, 3)
                    box(x, y + 8, 13, 5, white, 2)
                    box(x + 2, y + 13, 9, 7, skin, 2)
                }

                // Scalloped hair cap and face.
                box(17, 7, 66, 57, trim, 16)
                box(25, 4, 50, 14, trim, 7)
                box(20, 10, 60, 49, shell, 14)
                box(28, 7, 44, 16, shell, 7)
                box(24, 27, 52, 34, shade, 10)
                box(26, 29, 48, 31, skin, 9)
                box(34, 54, 32, 9, skin, 4)
                pair(21, 28, 7, 27, shell, 3)
                pair(24, 30, 3, 15, light, 1)
                box(26, 19, 48, 13, shell)
                box(27, 23, 13, 14, shell, 4)
                box(39, 21, 14, 13, shell, 4)
                box(46, 25, 10, 13, shell, 3)
                box(59, 21, 12, 14, shell, 4)
                box(29, 16, 10, 4, light, 1)
                box(39, 13, 7, 4, light, 1)
                box(47, 14, 4, 3, light)
                box(32, 21, 4, 2, white)
                box(54, 21, 2, 10, shade)
                // Lashes, iris highlights, blush and expression.
                pair(30, 38, 13, 4, ink, 1)
                pair(32, 40, 10, 12, ink, 2)
                pair(34, 46, 7, 5, trim, 1)
                pair(35, 49, 5, 2, shell)
                pair(33, 40, 3, 3, white)
                pair(28, 51, 9, 4, 0xFFABA2, 1)
                box(47, 54, 6, 2, 0xAC5755)
                if wave { box(48, 56, 4, 2, 0xDE7771) }

                switch engine {
                case .claude:
                    box(71, 24, 7, 19, ink, 2)
                    box(77, 24, 6, 14, trim, 2)
                    for (x,y) in [(69,9),(76,12),(77,20),(69,24),(62,20),(62,12)] {
                        box(x, y, 9, 9, 0xFFCE68, 3)
                        box(x + 2, y + 2, 4, 4, 0xFFF0AD, 1)
                    }
                    box(69, 17, 9, 9, trim, 2)
                    box(71, 19, 5, 5, 0xFF973C, 1)
                case .dsh:
                    pair(10, 29, 14, 11, trim, 3)
                    pair(6, 26, 9, 9, shell, 2)
                    pair(14, 30, 8, 4, light)
                    for (x,y) in [(24,13),(33,8),(43,6),(53,6),(63,9)] {
                        box(x, y, 12, 8, white, 3)
                    }
                    box(46, 2, 5, 6, trim)
                    pair(39, 0, 8, 4, shell, 1)
                    box(67, 15, 11, 10, 0x55E0EF, 3)
                    box(75, 12, 9, 11, 0x55E0EF, 3)
                case .workbuddy:
                    pair(14, 16, 11, 11, ink, 3)
                    pair(16, 18, 7, 7, 0xBDFD65, 2)
                    box(61, 19, 16, 9, white, 3)
                    for x in [64, 70] { box(x, 22, 3, 4, trim) }
                case .antigravity:
                    for (x,y,color) in [(57,21,UInt32(0x44D7AE)),(63,15,0xFFD154),(69,21,0xFE7460)] {
                        box(x, y, 8, 8, color, 2)
                    }
                    box(78, 30, 3, 11, white)
                    box(75, 34, 9, 3, white)
                case .codex, nil:
                    pair(13, 31, 12, 20, ink, 4)
                    pair(15, 35, 8, 12, shade, 2)
                    pair(17, 37, 4, 6, 0x8EEBFF)
                    box(67, 20, 4, 10, trim)
                    box(73, 18, 4, 10, trim)
                }

                if wave {
                    box(72, 54, 14, 10, shell, 3)
                    box(80, 49, 9, 12, white, 2)
                    let y = up ? 35 : 38
                    box(80, y, 10, 15, skin, 3)
                    box(77, y + 6, 5, 5, skin, 1)
                }
                if typing {
                    box(26, 64, 48, 22, ink, 3)
                    box(28, 66, 44, 17, 0x46516C, 2)
                    box(43, 71, 5, 5, 0x91FFCE)
                    box(50, 76, up ? 4 : 8, 2, 0x91FFCE)
                    box(22, 85, 56, 4, 0x8391AA, 2)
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
