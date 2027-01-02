import SwiftUI
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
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
    @State private var selections: [String: String] = [:]
    @State private var attachments: [String: [MobileUpload]] = [:]
    @State private var photos: [PhotosPickerItem] = []
    @State private var pickingPhotos = false
    @State private var pickingFiles = false
    @State private var importID: String?
    @State private var importing = false
    @State private var uploadError: String?
    @State private var preview: UIImage?
    @Environment(\.accessibilityReduceTransparency) var opaque
    @FocusState private var focused: Bool
    private var engine: String {
        let agents = link.state?.agents ?? []
        guard let id = link.state?.threadID, let selected = selections[id] else { return agents.first ?? "" }
        return agents.contains(selected) ? selected : ""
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
                        if let number = link.state?.deviceNumber { Text(link.state?.deviceName ?? "设备 \(number)") }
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
                if !paired { attachments = [:]; importID = nil; draft = ""; drafts = [:]; draftID = nil; projects = nil; selections = [:]; detail = ""; pendingDraft = nil }
            }
            .onChange(of: link.state?.revision) { _, _ in
                if let state = link.state {
                    if draftID != state.threadID {
                        if let draftID { drafts[draftID] = draft }
                        draftID = state.threadID
                        draft = draftID.flatMap { drafts.removeValue(forKey: $0) } ?? ""
                        pendingDraft = nil
                        detail = ""
                        preview = nil
                    }
                    if let list = state.projects, projects != list {
                        projects = list
                        var valid = Set(list.flatMap(\.chats).map(\.id))
                        if let id = state.threadID { valid.insert(id) }
                        if let importID, !valid.contains(importID) { self.importID = nil }
                        attachments = attachments.filter { valid.contains($0.key) }
                        selections = selections.filter { valid.contains($0.key) }
                        drafts = drafts.filter { valid.contains($0.key) }
                    }
                    if picking && link.available {
                        picking = false
                        if !state.error { browser = false }
                    }
                } else {
                    projects = nil
                    picking = false
                    browser = false
                    detail = ""
                    preview = nil
                }
                if let pendingDraft, link.available, let state = link.state {
                    if !state.error {
                        if draft == pendingDraft { draft = "" }
                        if let id = state.threadID { attachments[id] = nil }
                    }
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
            .photosPicker(isPresented: $pickingPhotos, selection: $photos, maxSelectionCount: max(1, MobileUpload.maxCount - (importID.flatMap { attachments[$0]?.count } ?? 0)), matching: .images)
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                loadAttachments {
                    var files: [MobileUpload] = []
                    for photo in items {
                        guard let bytes = try await photo.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadUnknown) }
                        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                              let type = CGImageSourceGetType(source),
                              let ext = UTType(type as String)?.preferredFilenameExtension else { throw CocoaError(.fileReadUnknown) }
                        files.append(MobileUpload(name: "照片-\(UUID().uuidString.prefix(6)).\(ext)", data: bytes))
                        guard files.reduce(0, { $0 + $1.data.count }) <= MobileUpload.limit else { throw CocoaError(.fileReadTooLarge) }
                    }
                    return files
                }
            }
            .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else {
                    if case .failure = result { uploadError = "无法打开所选文件" }
                    return
                }
                loadAttachments {
                    try await Task.detached {
                        guard urls.count <= MobileUpload.maxCount else { throw CocoaError(.fileReadTooLarge) }
                        var remaining = MobileUpload.limit
                        return try urls.map { url in
                            let access = url.startAccessingSecurityScopedResource()
                            defer { if access { url.stopAccessingSecurityScopedResource() } }
                            let file = try FileHandle(forReadingFrom: url)
                            defer { try? file.close() }
                            let size = try file.seekToEnd()
                            guard size > 0, size <= remaining else { throw CocoaError(.fileReadTooLarge) }
                            try file.seek(toOffset: 0)
                            guard let data = try file.read(upToCount: remaining + 1), data.count == size else { throw CocoaError(.fileReadUnknown) }
                            remaining -= data.count
                            return MobileUpload(name: url.lastPathComponent, data: data)
                        }
                    }.value
                }
            }
            .sheet(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
                if let preview { Image(uiImage: preview).resizable().scaledToFit().presentationDragIndicator(.visible) }
            }
            .alert("无法添加附件", isPresented: Binding(get: { uploadError != nil }, set: { if !$0 { uploadError = nil } })) {
                Button("好") {}
            } message: { Text(uploadError ?? "") }
            .alert("相机不可用",isPresented:$alert) { Button("好") {} }
            .alert("请求未完成，请检查 Mac 上的 Rita",isPresented:Binding(get:{link.problem},set:{_ in link.problem = false})) { Button("好") {} }
        }
    }

    private func choose(_ project: String, _ thread: String?) {
        guard !picking, link.available else { return }
        picking = true
        let displayed = link.state
        Task {
            guard let displayed, link.available, link.state?.acceptsAction(from: displayed) == true else {
                picking = false
                return
            }
            await link.request(thread == nil ? "create" : "select", engine: project, text: thread ?? "")
        }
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

    private func loadAttachments(_ load: @escaping () async throws -> [MobileUpload]) {
        guard let id = importID else { return }
        importing = true
        Task {
            defer { importing = false }
            do {
                let added = try await load()
                let files = (attachments[id] ?? []) + added
                guard importID == id, link.paired else { return }
                guard files.count <= MobileUpload.maxCount, files.allSatisfy({ !$0.data.isEmpty }),
                      files.reduce(0, { $0 + $1.data.count }) <= MobileUpload.limit else { throw CocoaError(.fileReadTooLarge) }
                attachments[id] = files
            } catch {
                uploadError = "请选择可读取的非空文件。每条最多 5 个，合计不超过 10 MB。"
            }
        }
    }

    @ViewBuilder private func attachmentStrip(_ files: [MobileUpload], id: String) -> some View {
        if !files.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(files) { file in
                        HStack(spacing: 6) {
                            if UTType(filenameExtension: (file.name as NSString).pathExtension)?.conforms(to: .image) == true,
                               let image = UIImage(data: file.data) {
                                Button { preview = image } label: {
                                    Image(uiImage: image).resizable().scaledToFill().frame(width: 48, height: 48).clipped()
                                }.accessibilityLabel("预览" + file.name)
                            } else {
                                Label(file.name, systemImage: "doc").lineLimit(1).truncationMode(.middle).frame(maxWidth: 155)
                            }
                            Button { attachments[id]?.removeAll { $0.id == file.id } } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 36, height: 44)
                            }.accessibilityLabel("移除" + file.name).disabled(pendingDraft != nil)
                        }.font(.caption).padding(.leading, 6).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
        }
    }

    func composer(_ state: MobilePacket) -> some View {
        let text = draft.trimmingCharacters(in:.whitespacesAndNewlines)
        let id = state.threadID ?? ""
        let files = attachments[id] ?? []
        return VStack(spacing: 8) {
            attachmentStrip(files, id: id)
            if let progress = link.uploadProgress { ProgressView(value: progress).accessibilityLabel("正在上传") }
            else if importing { ProgressView().controlSize(.small) }
            TextField("输入消息", text:$draft, axis:.vertical).lineLimit(1...6).focused($focused).padding(.horizontal, 8)
            HStack {
                Menu {
                    Button("照片", systemImage: "photo") { importID = id; pickingPhotos = true }
                    Button("文件", systemImage: "folder") { importID = id; pickingFiles = true }
                } label: { Image(systemName: "plus").frame(width: 44, height: 44).background(.quaternary, in: Circle()) }
                .accessibilityLabel("添加附件")
                .disabled(importing || pendingDraft != nil || files.count >= MobileUpload.maxCount)
                Menu {
                    ForEach(state.agents,id:\.self) { name in
                        Button { selections[id] = name } label: {
                            if name == engine { Label(name, systemImage: "checkmark") }
                            else if let data = link.agentIcons[name], let image = UIImage(data: data) {
                                Label { Text(name) } icon: { Image(uiImage: image).renderingMode(.original) }
                            } else { Text(name) }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "at")
                        if !engine.isEmpty { AgentIcon(data: link.agentIcons[engine], name: engine) }
                        Text(engine.isEmpty ? (state.agents.isEmpty ? "无在线成员" : "请重新选择") : engine)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }.font(.subheadline)
                }
                .accessibilityLabel("选择回复成员")
                .accessibilityValue(engine)
                Spacer()
                Button {
                    if state.canStop {
                        Task {
                            guard link.state?.acceptsAction(from: state) == true else { return }
                            await link.request("stop")
                        }
                    }
                    else {
                        guard files.isEmpty || state.acceptsUploads == true else {
                            uploadError = "请先更新 Mac 上的 Rita，再发送附件。"
                            return
                        }
                        let target = engine
                        pendingDraft = draft
                        Task {
                            guard link.available, link.state?.acceptsAction(from: state) == true else {
                                pendingDraft = nil
                                link.problem = true
                                return
                            }
                            await link.request("send", engine: target, text: text, uploads: files)
                        }
                    }
                } label: {
                    Image(systemName:state.canStop ? "stop.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size:34)).frame(width:44,height:44)
                }.accessibilityLabel(state.canStop ? "停止" : "发送")
                 .disabled(!link.available || (!state.canStop && (draftID != id || state.busy || importing || pendingDraft != nil || (text.isEmpty && files.isEmpty) || text.count > 8000 || engine.isEmpty)))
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
                let body = line.bodyText
                if !body.isEmpty { RitaMarkdownView(markdown: body) }
                if let warning = line.warning {
                    Label(warning, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.red)
                }
            }
        }
    }
}
