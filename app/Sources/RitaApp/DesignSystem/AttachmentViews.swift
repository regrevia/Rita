import SwiftUI
import AppKit
import ImageIO
import QuickLookThumbnailing

struct CustomFileOpener: Identifiable, Codable, Equatable {
    var id: String { appPath }
    let name: String
    let appPath: String
}

/// Native macOS file actions inspired by `regrevia/dsh-chat-link-actions`:
/// - Quote into composer (`引用到对话`)
/// - Reveal in Finder (`在访达中查看`)
/// - Copy absolute path (`复制路径`)
/// - Native macOS Share Sheet (`发送到…` — WeChat, AirDrop, Mail, etc.)
/// - Open with default app or custom Mac apps (`用指定应用打开…`)
@MainActor
enum RitaFileActionHelper {
    private static let customOpenersKey = "rita.custom.openers"

    private static let knownAppPaths: [(String, String)] = [
        ("Cursor", "/Applications/Cursor.app"),
        ("VS Code", "/Applications/Visual Studio Code.app"),
        ("Zed", "/Applications/Zed.app"),
        ("Xcode", "/Applications/Xcode.app"),
        ("Antigravity", "/Applications/Antigravity.app"),
        ("Ghostty", "/Applications/Ghostty.app"),
        ("iTerm", "/Applications/iTerm.app"),
        ("Obsidian", "/Applications/Obsidian.app"),
        ("Typora", "/Applications/Typora.app"),
        ("Sublime Text", "/Applications/Sublime Text.app"),
        ("Preview", "/System/Applications/Preview.app")
    ]

    static func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func copyPath(_ path: String) {
        ClipboardFeedback.copy(path)
    }

    static func openWithDefaultApp(path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    static func open(path: String, withAppAt appPath: String) {
        let fileURL = URL(fileURLWithPath: path)
        let appURL = URL(fileURLWithPath: appPath)
        NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }

    static func customOpeners() -> [CustomFileOpener] {
        guard let data = UserDefaults.standard.data(forKey: customOpenersKey),
              let decoded = try? JSONDecoder().decode([CustomFileOpener].self, from: data) else {
            return []
        }
        return decoded
    }

    static func saveCustomOpeners(_ openers: [CustomFileOpener]) {
        if let data = try? JSONEncoder().encode(openers) {
            UserDefaults.standard.set(data, forKey: customOpenersKey)
        }
    }

    static func availableOpeners() -> [CustomFileOpener] {
        let fm = FileManager.default
        var seen = Set<String>()
        var result: [CustomFileOpener] = []
        for item in customOpeners() where fm.fileExists(atPath: item.appPath) {
            if seen.insert(item.appPath).inserted { result.append(item) }
        }
        for (name, appPath) in knownAppPaths where fm.fileExists(atPath: appPath) {
            if seen.insert(appPath).inserted {
                result.append(CustomFileOpener(name: name, appPath: appPath))
            }
        }
        return result
    }

    static func pickCustomOpener() -> CustomFileOpener? {
        let panel = NSOpenPanel()
        panel.title = L10n.pick("选择用于打开文件的应用", "Choose Application")
        panel.prompt = L10n.pick("添加", "Add")
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        return CustomFileOpener(name: name, appPath: url.path)
    }

    static func pickAndAddCustomOpener() -> CustomFileOpener? {
        guard let opener = pickCustomOpener() else { return nil }
        var current = customOpeners()
        if !current.contains(where: { $0.appPath == opener.appPath }) {
            current.append(opener)
            saveCustomOpeners(current)
        }
        return opener
    }

    static func shareFile(path: String) {
        let url = URL(fileURLWithPath: path)
        guard let window = NSApp.keyWindow, let view = window.contentView else { return }
        let mouseInWindow = window.mouseLocationOutsideOfEventStream
        let pointInView = view.convert(mouseInWindow, from: nil)
        let rect = NSRect(x: pointInView.x - 1, y: pointInView.y - 1, width: 2, height: 2)
        let picker = NSSharingServicePicker(items: [url])
        picker.show(relativeTo: rect, of: view, preferredEdge: .minY)
    }

}

private actor FileArtwork {
    static let shared = FileArtwork()
    private let images = NSCache<NSString, CGImage>()

    init() { images.totalCostLimit = 12 * 1024 * 1024 }

    func load(path: String, thumbnail: Bool) async -> CGImage? {
        let url = URL(fileURLWithPath: path)
        let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let key = "\(thumbnail):\(modified?.timeIntervalSince1970 ?? 0):\(path)" as NSString
        if let cached = images.object(forKey: key) { return cached }
        var image: CGImage?
        if thumbnail, let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 360,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        }
        if thumbnail && image == nil {
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 174, height: 138),
                                                       scale: 2, representationTypes: .thumbnail)
            image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
        }
        if image == nil {
            let side: CGFloat = thumbnail ? 160 : 32
            var rect = CGRect(x: 0, y: 0, width: side, height: side)
            image = NSWorkspace.shared.icon(forFile: path).cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
        if let image { images.setObject(image, forKey: key, cost: image.bytesPerRow * image.height) }
        return image
    }
}

private struct FileArtworkView: View {
    let path: String
    let thumbnail: Bool
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 2).resizable() }
            else { Image(systemName: "doc").foregroundStyle(.secondary) }
        }
        .task(id: path) {
            image = nil
            let result = await FileArtwork.shared.load(path: path, thumbnail: thumbnail)
            if !Task.isCancelled { image = result }
        }
    }
}

private extension AttachmentKind {
    var symbol: (name: String, color: Color) {
        switch self {
        case .markdown: ("doc.richtext", .blue)
        case .code: ("chevron.left.forwardslash.chevron.right", .indigo)
        case .text: ("doc.plaintext", .secondary)
        case .image: ("photo", .blue)
        case .pdf: ("doc.text", .red)
        case .document: ("doc.richtext", .blue)
        case .sheet: ("tablecells", .green)
        case .slides: ("rectangle.on.rectangle", .orange)
        case .movie: ("film", .purple)
        case .audio: ("waveform", .pink)
        case .archive: ("doc.zipper", .brown)
        case .folder: ("folder.fill", .blue)
        case .system: ("doc", .secondary)
        case .unknown: ("questionmark", .secondary)
        }
    }
}

struct AttachmentStrip: View {
    @Environment(\.ritaScale) private var scale
    let items: [MessageAttachment]
    let quote: (String) -> Void
    var remove: ((String) -> Void)? = nil

    // Preserve attachment order. Three compact rows fit beside one large preview.
    static func columns(_ items: [MessageAttachment]) -> [[MessageAttachment]] {
        var columns: [[MessageAttachment]] = []
        for item in items {
            if !item.kind.large, let last = columns.last, last.count < 3, last.first?.kind.large == false {
                columns[columns.count - 1].append(item)
            } else {
                columns.append([item])
            }
        }
        return columns
    }

    var body: some View {
        if remove == nil && !items.contains(where: { $0.kind.large }) {
            VStack(alignment: .leading, spacing: 7 * scale) {
                ForEach(items) { item in
                    RitaAttachmentThumbnail(attachment: item, onQuoteToComposer: quote)
                }
            }
        } else {
            strip
        }
    }

    private var strip: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(Self.columns(items), id: \.first?.id) { column in
                    VStack(alignment: .leading, spacing: 7 * scale) {
                        ForEach(column) { item in
                            RitaAttachmentThumbnail(attachment: item, onQuoteToComposer: quote,
                                                    onRemove: remove.map { action in { action(item.id) } })
                        }
                    }
                }
            }
            .padding(2)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct RitaAttachmentThumbnail: View {
    @Environment(AppStore.self) private var store
    @Environment(\.ritaScale) private var scale
    let attachment: MessageAttachment
    let onQuoteToComposer: (String) -> Void
    let onRemove: (() -> Void)?

    @State private var isHovered = false

    init(
        attachment: MessageAttachment,
        onQuoteToComposer: @escaping (String) -> Void,
        onRemove: (() -> Void)? = nil
    ) {
        self.attachment = attachment
        self.onQuoteToComposer = onQuoteToComposer
        self.onRemove = onRemove
    }

    var body: some View {
        let url = URL(fileURLWithPath: attachment.path)
        let kind = attachment.kind
        let flexible = !kind.large && onRemove == nil
        let shape = RoundedRectangle(cornerRadius: 10 * scale, style: .continuous)
        Button {
            store.previewFile(url)
        } label: {
            VStack(alignment: .leading, spacing: 6 * scale) {
                if kind.large {
                    FileArtworkView(path: attachment.path, thumbnail: true)
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 5 * scale))
                }
                HStack(spacing: 6 * scale) {
                    if kind == .system {
                        FileArtworkView(path: attachment.path, thumbnail: false)
                            .frame(width: 16 * scale, height: 16 * scale)
                    } else {
                        Image(systemName: kind.symbol.name)
                            .foregroundStyle(kind.symbol.color)
                            .frame(width: 16 * scale)
                    }
                    Text(verbatim: attachment.displayName)
                        .lineLimit(flexible ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .truncationMode(.middle)
                }
                .font(.system(size: (kind.large ? 12 : 13) * scale))
                .padding(.trailing, !kind.large && onRemove != nil ? 18 * scale : 0)
            }
            .padding(.horizontal, 9 * scale)
            .padding(.vertical, kind.large ? 9 * scale : 0)
            .frame(width: flexible ? nil : (kind.large ? 122 : 212) * scale, height: kind.large ? 122 * scale : nil, alignment: .leading)
            .frame(minHeight: 36 * scale, alignment: .leading)
            .background(Color.primary.opacity(isHovered ? 0.055 : 0.015), in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(attachment.displayName)
        .overlay {
            shape.strokeBorder(Color.primary.opacity(isHovered ? 0.24 : 0.09))
        }
        .overlay(alignment: .topTrailing) {
            if let onRemove, isHovered {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16 * scale))
                        .foregroundStyle(.primary, Color(nsColor: .windowBackgroundColor))
                        .padding(5)
                }
                .buttonStyle(.plain)
                .actionHint(L10n.pick("移除附件", "Remove attachment"))
            }
        }
        .onHover { isHovered = $0 }
        .contextMenu {
            FileActionsMenu(url: url, quote: onQuoteToComposer, remove: onRemove) {
                store.previewFile(url)
            }
        }
        .help(attachment.path)
    }
}

struct FileActionsMenu: View {
    let url: URL
    let quote: (String) -> Void
    var remove: (() -> Void)? = nil
    var preview: (() -> Void)? = nil

    var body: some View {
        if let preview {
            Button(L10n.pick("预览", "Preview"), systemImage: "eye", action: preview)
        }
        if remove == nil {
            Button(L10n.t("inspector.quote_to_chat"), systemImage: "quote.bubble") { quote(url.path) }
        }
        Divider()
        Button(L10n.pick("打开", "Open"), systemImage: "arrow.up.forward.app") {
            RitaFileActionHelper.openWithDefaultApp(path: url.path)
        }
        Menu(L10n.pick("用指定应用打开", "Open With")) {
            ForEach(RitaFileActionHelper.availableOpeners()) { opener in
                Button(opener.name) {
                    RitaFileActionHelper.open(path: url.path, withAppAt: opener.appPath)
                }
            }
            Divider()
            Button(L10n.pick("添加自定义应用…", "Add Custom App…")) {
                if let added = RitaFileActionHelper.pickAndAddCustomOpener() {
                    RitaFileActionHelper.open(path: url.path, withAppAt: added.appPath)
                }
            }
        }
        Button(L10n.t("sidebar.reveal_finder"), systemImage: "folder") {
            RitaFileActionHelper.revealInFinder(path: url.path)
        }
        Divider()
        Button(L10n.pick("复制文件", "Copy File"), systemImage: "doc.on.doc") {
            ClipboardFeedback.copyFile(url)
        }
        Button(L10n.pick("复制文件路径", "Copy File Path"), systemImage: "link") { RitaFileActionHelper.copyPath(url.path) }
        Button(L10n.t("inspector.send_to"), systemImage: "square.and.arrow.up") {
            RitaFileActionHelper.shareFile(path: url.path)
        }
        if let remove {
            Divider()
            Button(L10n.pick("移除附件", "Remove attachment"), systemImage: "xmark", action: remove)
        }
    }
}
