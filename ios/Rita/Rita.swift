import SwiftUI
import VisionKit
import AVFoundation

@main
struct RitaMobile: App {
    @State private var link = DeviceLink()
    @Environment(\.scenePhase) var phase
    var body: some Scene {
        WindowGroup {
            Chat(link: link)
                .task(id: phase) {
                    if phase == .active { await link.restoreFromDisk() }
                    if phase == .background { link.suspend() }
                }
        }
    }
}

struct Chat: View {
    let link: DeviceLink
    @State private var scan = false
    @State private var browser = false
    @State private var projects: [PhoneProject]?
    @State private var drafts: [String: String] = [:]
    @State private var draftID: String?
    @State private var picking = false
    @State private var alert = false
    @State private var demo = false
    @State private var forget = false
    @State private var detail = ""
    @State private var draft = ""
    @State private var pendingDraft: String?
    @State private var selected = ""
    @Environment(\.accessibilityReduceTransparency) var opaque
    @FocusState private var focused: Bool
    private var engine: String {
        let agents = link.state?.agents ?? []
        return agents.contains(selected) ? selected : agents.first ?? ""
    }

    var body: some View {
        NavigationStack {
            Group {
                if demo {
                    transcript([MobileLine(id: "a", author: "", text: "把上线前的检查整理成三步。", mine: true),
                                MobileLine(id: "b", author: "Rita", text: "1. 在隔离工作区验证变更。\n2. 运行测试并复核结果。\n3. 确认版本和回滚方式。", mine: false)])
                } else if let state = link.state {
                    transcript(state.lines).id(state.threadID)
                        .safeAreaInset(edge: .bottom) {
                            if state.threadID != nil { composer(state) }
                        }
                } else if link.pairing {
                    ProgressView("正在配对")
                    Button("取消") { link.cancelPairing() }
                } else if link.paired {
                    ContentUnavailableView("等待 Mac 连接", systemImage: "desktopcomputer",
                        description: Text("保持 Mac 上的 Rita 在线，并检查两端网络。"))
                } else {
                    VStack(spacing: 22) {
                        Spacer()
                        Image("Brand").resizable().scaledToFit().frame(width: 96,height: 96)
                        Text("连接你的 Mac").font(.title.bold())
                        Text("点击 Mac 侧栏的二维码图标，扫描配对码。")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Spacer()
                        Button { openScanner() } label: {
                            Label("扫码连接", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity).padding(.vertical, 7)
                        }.modifier(ConnectStyle(opaque:opaque)).controlSize(.large)
                        Button("查看示例") { demo = true }
                        Link("使用与隐私", destination: URL(string:"https://rita.regrevia.com/")!).font(.footnote)
                    }.padding(30)
                }
            }
            .navigationTitle(demo ? "示例会话" : link.state?.title ?? "Rita")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if !demo, let state = link.state, let project = state.projectName, !project.isEmpty {
                        VStack(spacing: 1) {
                            Text(project).font(.headline)
                            Text(state.title).font(.caption).foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .accessibilityElement(children: .combine)
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    if !demo && link.state != nil {
                        Button("项目与会话", systemImage: "sidebar.left") {
                            projects = nil
                            browser = true
                            Task { await link.request("browse") }
                        }.disabled(!link.available)
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                if demo {
                    Button("完成") { demo = false }
                } else if link.paired {
                    if let panels = link.state?.panels, !panels.isEmpty {
                        Menu {
                            ForEach(panels) { panel in
                                Button(panel.title) { Task { await link.request("panel",engine:panel.id) } }
                            }
                        } label: { Image(systemName:"puzzlepiece.extension") }
                        .disabled(!link.available)
                    }
                    Menu {
                        Button("刷新", systemImage:"arrow.clockwise") {
                            link.suspend()
                            link.restore()
                        }
                        Button("解除配对", systemImage:"link.badge.plus", role:.destructive) { forget = true }
                    } label: { Image(systemName:"ellipsis") }
                }
            }
            }
            .sheet(isPresented: $browser) {
                NavigationStack {
                    Group {
                        if let projects {
                            List {
                                ForEach(projects) { project in
                                    Section(project.title) {
                                        Button("新建会话", systemImage: "square.and.pencil") {
                                            choose(project.id, nil)
                                        }
                                        ForEach(project.chats) { chat in
                                            Button { choose(project.id, chat.id) } label: {
                                                HStack {
                                                    Text(chat.title).foregroundStyle(.primary).lineLimit(2)
                                                    Spacer()
                                                    if chat.id == link.state?.threadID { Image(systemName: "checkmark") }
                                                }.contentShape(Rectangle())
                                            }
                                        }
                                    }
                                }
                            }.disabled(picking || !link.available)
                            .overlay { if projects.isEmpty { ContentUnavailableView("暂无项目", systemImage: "folder") } }
                        } else { ProgressView() }
                    }
                    .navigationTitle("项目与会话")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("关闭") { browser = false } }
                }
            }
            .confirmationDialog("解除与 Mac 的配对？", isPresented:$forget) {
                Button("解除配对",role:.destructive) { Task { await link.unpair() } }
            }
            .onChange(of: link.paired) { _, paired in
                if !paired { draft = ""; drafts = [:]; draftID = nil; projects = nil; selected = ""; detail = "" }
            }
            .onChange(of: link.state?.revision) { _, _ in
                if let state = link.state {
                    if draftID != state.threadID {
                        if let draftID { drafts[draftID] = draft }
                        draftID = state.threadID
                        draft = draftID.flatMap { drafts.removeValue(forKey: $0) } ?? ""
                        pendingDraft = nil
                        selected = ""
                        detail = ""
                    }
                    if let list = state.projects { projects = list }
                    if picking && link.available { picking = false; browser = false }
                } else { picking = false; browser = false }
                if let pendingDraft, link.available, let state = link.state {
                    if !state.error && draft == pendingDraft { draft = "" }
                    self.pendingDraft = nil
                } else if link.state == nil { pendingDraft = nil }
                if let text = link.state?.detail, !text.isEmpty { detail = text }
            }
            .sheet(isPresented: Binding(get:{!detail.isEmpty},set:{ if !$0 { detail = "" } })) {
                ScrollView { Text(detail).monospacedDigit().textSelection(.enabled).padding(24) }
                    .presentationDetents([.medium,.large]).presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $scan) {
                NavigationStack {
                    Scanner { value in
                        guard let key = Pairing(code: value), scan else { return }
                        scan = false
                        link.begin(key)
                    }
                    .navigationTitle("扫描 Rita 配对码").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("取消") { scan = false } }
                }
            }
            .alert("相机不可用",isPresented:$alert) { Button("好") {} }
            .alert("请求未完成，请检查 Mac 上的 Rita",isPresented:Binding(get:{link.problem},set:{_ in link.problem = false})) { Button("好") {} }
        }
    }

    private func choose(_ project: String, _ thread: String?) {
        guard !picking, link.available else { return }
        picking = true
        Task { await link.request(thread == nil ? "create" : "select", engine: project, text: thread ?? "") }
    }

    func openScanner() {
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isSupported,
                  DataScannerViewController.isAvailable else { alert = true; return }
            scan = true
        }
    }

    func transcript(_ lines: [MobileLine]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                ForEach(lines) { line in
                    TranscriptLine(line: line, icon: link.agentIcons[line.agent ?? line.author]).equatable()
                }
                if link.state?.busy == true { ProgressView().controlSize(.small) }
            }.padding(18)
        }.defaultScrollAnchor(.bottom).scrollDismissesKeyboard(.interactively)
    }

    func composer(_ state: MobilePacket) -> some View {
        let text = draft.trimmingCharacters(in:.whitespacesAndNewlines)
        return VStack(spacing: 8) {
            TextField("输入消息", text:$draft, axis:.vertical).lineLimit(1...6).focused($focused).padding(.horizontal, 8)
            HStack {
                Menu {
                    ForEach(state.agents,id:\.self) { name in
                        Button { selected = name } label: {
                            if name == engine { Label(name, systemImage: "checkmark") }
                            else { Label { Text(name) } icon: { AgentIcon(data: link.agentIcons[name], name: name) } }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if !engine.isEmpty { AgentIcon(data: link.agentIcons[engine], name: engine) }
                        Text(engine.isEmpty ? "无在线成员" : engine)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }.font(.subheadline)
                }
                Spacer()
                Button {
                    if state.canStop { Task { await link.request("stop") } }
                    else {
                        let target = engine
                        pendingDraft = draft
                        Task { await link.request("send",engine:target,text:text) }
                    }
                } label: {
                    Image(systemName:state.canStop ? "stop.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size:34)).frame(width:44,height:44)
                }.accessibilityLabel(state.canStop ? "停止" : "发送")
                 .disabled(!link.available || (!state.canStop && (state.busy || text.isEmpty || text.count > 8000 || engine.isEmpty)))
            }.padding(.leading, 8)
        }.padding(10).modifier(ComposerMaterial(opaque:opaque)).padding(.horizontal,12).padding(.bottom,6)
    }
}

struct ComposerMaterial: ViewModifier {
    let opaque: Bool
    func body(content:Content) -> some View {
        let shape = RoundedRectangle(cornerRadius:26,style:.continuous)
        if opaque {
            content.background(Color(uiColor:.secondarySystemBackground),in:shape).overlay(shape.stroke(.quaternary))
        } else if #available(iOS 26, *) {
            content.glassEffect(.regular,in:shape)
        } else {
            content.background(.regularMaterial,in:shape)
        }
    }
}

struct Scanner: UIViewControllerRepresentable {
    let receive: (String) -> Void
    func makeCoordinator() -> Delegate { Delegate(receive) }
    func makeUIViewController(context:Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes:[.barcode(symbologies:[.qr])],isHighlightingEnabled:true)
        scanner.delegate = context.coordinator
        DispatchQueue.main.async { try? scanner.startScanning() }
        return scanner
    }
    func updateUIViewController(_ uiViewController:DataScannerViewController, context:Context) {}
    static func dismantleUIViewController(_ controller:DataScannerViewController, coordinator:Delegate) { controller.stopScanning() }
    final class Delegate: NSObject, DataScannerViewControllerDelegate {
        let receive: (String) -> Void
        init(_ receive: @escaping (String) -> Void) { self.receive = receive }
        func dataScanner(_ scanner: DataScannerViewController, didAdd items:[RecognizedItem], allItems:[RecognizedItem]) {
            for item in items {
                if case .barcode(let code) = item, let value = code.payloadStringValue { receive(value) }
            }
        }
    }
}

struct ConnectStyle: ViewModifier {
    let opaque: Bool
    func body(content: Content) -> some View {
        if #available(iOS 26, *), !opaque {
            content.buttonStyle(.glassProminent)
        } else {
            content.buttonStyle(.borderedProminent)
        }
    }
}


private struct AgentIcon: View {
    let data: Data?
    let name: String
    @ScaledMetric(relativeTo: .subheadline) private var side: CGFloat = 19

    var body: some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image).renderingMode(.original).resizable().scaledToFit()
            } else if name == "Rita" {
                Image("Brand").resizable().scaledToFit()
            } else {
                Text(String(name.prefix(1))).font(.caption.bold()).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(name == "Claude Code" ? Color.orange : Color.indigo)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side * 0.24))
        .accessibilityHidden(true)
    }
}

private struct TranscriptLine: View, Equatable {
    let line: MobileLine
    let icon: Data?
    var body: some View {
        if line.mine {
            Text(line.text).textSelection(.enabled).padding(13)
                .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 20))
                .padding(.leading, 44).frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            VStack(alignment:.leading, spacing:7) {
                HStack(spacing: 7) {
                    AgentIcon(data: icon, name: line.agent ?? line.author)
                    Text(line.author).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                }
                Text((try? AttributedString(markdown: line.text, options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace))) ?? AttributedString(line.text))
                    .lineSpacing(4).textSelection(.enabled)
            }
        }
    }
}
