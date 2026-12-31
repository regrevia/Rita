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
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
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

    @discardableResult
    static func pickAndAddCustomOpener() -> CustomFileOpener? {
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
        let opener = CustomFileOpener(name: name, appPath: url.path)
        var current = customOpeners()
        if !current.contains(where: { $0.appPath == opener.appPath }) {
            current.append(opener)
            saveCustomOpeners(current)
        }
        return opener
    }

    static func removeCustomOpener(appPath: String) {
        var current = customOpeners()
        current.removeAll { $0.appPath == appPath }
        saveCustomOpeners(current)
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

/// Compact links in Markdown. Attachments use the larger preview below.
struct RitaFileLinkChip: View {
    @Environment(AppStore.self) private var store
    @Environment(\.ritaScale) private var scale
    let displayName: String
    let path: String
    let onQuoteToComposer: (String) -> Void
    @State private var isHovered = false

    private var parentFolderHint: String? {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
        return parent.isEmpty || parent == "/" ? nil : parent
    }

    var body: some View {
        HStack(spacing: 6) {
            FileArtworkView(path: path, thumbnail: false)
                .frame(width: 16 * scale, height: 16 * scale)

            VStack(alignment: .leading, spacing: 0.5) {
                Text(displayName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let parent = parentFolderHint {
                    Text(parent)
                        .font(.system(size: 9.5 * scale))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            Color.primary.opacity(isHovered ? 0.08 : 0.04),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(isHovered ? 0.16 : 0.08), lineWidth: 0.75)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            store.previewFile(URL(fileURLWithPath: path))
        }
        .contextMenu {
            Button(L10n.t("inspector.quote_to_chat")) { onQuoteToComposer(path) }
            Button(L10n.t("sidebar.reveal_finder")) { RitaFileActionHelper.revealInFinder(path: path) }
            Button(L10n.t("sidebar.copy_path")) { RitaFileActionHelper.copyPath(path) }
            Button(L10n.t("inspector.send_to")) { RitaFileActionHelper.shareFile(path: path) }
            Divider()
            Button(L10n.t("inspector.open_default_app")) { RitaFileActionHelper.openWithDefaultApp(path: path) }
            Menu(L10n.pick("用指定应用打开", "Open With")) {
                ForEach(RitaFileActionHelper.availableOpeners()) { opener in
                    Button(opener.name) {
                        RitaFileActionHelper.open(path: path, withAppAt: opener.appPath)
                    }
                }
                Divider()
                Button(L10n.pick("添加自定义应用…", "Add Custom App…")) {
                    if let added = RitaFileActionHelper.pickAndAddCustomOpener() {
                        RitaFileActionHelper.open(path: path, withAppAt: added.appPath)
                    }
                }
            }
        }
        .help(path)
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
                    Text(attachment.displayName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: (kind.large ? 12 : 13) * scale))
                .padding(.trailing, !kind.large && onRemove != nil ? 18 * scale : 0)
            }
            .padding(.horizontal, 9 * scale)
            .padding(.vertical, kind.large ? 9 * scale : 0)
            .frame(width: (kind.large ? 122 : 212) * scale, height: (kind.large ? 122 : 36) * scale, alignment: .leading)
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
                .accessibilityLabel(L10n.pick("移除附件", "Remove attachment"))
            }
        }
        .onHover { isHovered = $0 }
        .contextMenu {
            if let onRemove { Button(L10n.pick("移除附件", "Remove attachment"), action: onRemove) }
            Button(L10n.t("inspector.quote_to_chat")) { onQuoteToComposer(attachment.path) }
            Button(L10n.t("sidebar.reveal_finder")) { RitaFileActionHelper.revealInFinder(path: attachment.path) }
            Button(L10n.t("sidebar.copy_path")) { RitaFileActionHelper.copyPath(attachment.path) }
            Button(L10n.t("inspector.send_to")) { RitaFileActionHelper.shareFile(path: attachment.path) }
            Divider()
            Button(L10n.pick("打开", "Open")) { RitaFileActionHelper.openWithDefaultApp(path: attachment.path) }
            Menu(L10n.pick("用指定应用打开", "Open With")) {
                ForEach(RitaFileActionHelper.availableOpeners()) { opener in
                    Button(opener.name) {
                        RitaFileActionHelper.open(path: attachment.path, withAppAt: opener.appPath)
                    }
                }
                Divider()
                Button(L10n.pick("添加自定义应用…", "Add Custom App…")) {
                    if let added = RitaFileActionHelper.pickAndAddCustomOpener() {
                        RitaFileActionHelper.open(path: attachment.path, withAppAt: added.appPath)
                    }
                }
            }
        }
        .help(attachment.displayName)
    }
}

// MARK: - Antigravity-grade Markdown Block Renderer

enum MarkdownBlock: Identifiable, Equatable {
    var isListItem: Bool {
        switch self {
        case .bullet, .numbered: return true
        default: return false
        }
    }

    case heading(id: Int, level: Int, text: String)
    case code(id: Int, language: String?, code: String)
    case bullet(id: Int, text: String)
    case numbered(id: Int, index: String, text: String)
    case blockquote(id: Int, text: String)
    case divider(id: Int)
    case table(id: Int, headers: [String], rows: [[String]])
    case paragraph(id: Int, text: String)

    var id: Int {
        switch self {
        case .heading(let id, _, _),
             .code(let id, _, _),
             .bullet(let id, _),
             .numbered(let id, _, _),
             .blockquote(let id, _),
             .divider(let id),
             .table(let id, _, _),
             .paragraph(let id, _):
            return id
        }
    }
}

private struct ExtractedFileLink: Identifiable, Hashable {
    let id: String
    let label: String
    let path: String
}

/// Editorial Markdown renderer matching Antigravity's visual hierarchy:
/// - Clean typographic spacing (`lineSpacing(5)`)
/// - Headings, hanging-indent bullet & numbered lists, blockquotes
/// - Fenced code blocks with language badge & one-click copy
/// - Extracted `file://` links rendered as interactive `RitaFileLinkChip`s with `dsh-chat-link-actions`
struct RitaMarkdownView: View {
    @Environment(\.ritaScale) private var scale
    let markdown: String
    let onQuoteFile: (String) -> Void

    @State private var parser = MarkdownParser()
    @State private var fileLinks: [ExtractedFileLink] = []

    var body: some View {
        let blocks = parser.blocks(for: markdown)

        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks) { block in
                let grouped = block.id > 0 && block.isListItem && blocks[block.id - 1].isListItem
                renderBlock(block)
                    .padding(.top, block.id == 0 ? 0 : (grouped ? 4 : 13) * scale)
            }

            if !fileLinks.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(fileLinks) { link in
                            RitaFileLinkChip(
                                displayName: link.label,
                                path: link.path,
                                onQuoteToComposer: onQuoteFile
                            )
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .task(id: markdown) {
            guard markdown.contains("/") else { fileLinks = []; return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            let links = await Task.detached(priority: .utility) { [markdown] in
                Self.extractFileLinks(from: markdown)
            }.value
            if !Task.isCancelled { fileLinks = links }
        }
    }

    @ViewBuilder
    private func renderBlock(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(_, let level, let text):
            VStack(alignment: .leading, spacing: 4) {
                InlineMarkdown(raw: text).equatable()
                    .font(.system(size: (level == 1 ? 21 : level == 2 ? 17 : level == 3 ? 15 : 13) * scale,
                                  weight: level == 1 ? .bold : .semibold))
                    .foregroundStyle(level <= 3 ? .primary : .secondary)
                    .textSelection(.enabled)
                if level == 1 {
                    Divider().opacity(0.3)
                }
            }

        case .code(_, let lang, let code):
            CodeBlockCard(language: lang, code: code)

        case .bullet(_, let text), .numbered(_, _, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8 * scale) {
                Group {
                    if case .numbered(_, let number, _) = block {
                        Text("\(number).").monospacedDigit()
                    } else {
                        Text("•")
                    }
                }
                .fixedSize()
                .frame(minWidth: 20 * scale, alignment: .trailing)
                InlineMarkdown(raw: text).equatable()
                    .lineSpacing(5 * scale)
                    .textSelection(.enabled)
            }
            .font(.system(size: 14 * scale))
            .foregroundStyle(.primary)

        case .blockquote(_, let text):
            HStack(alignment: .top, spacing: 10) {
                Capsule()
                    .fill(RitaPalette.slateIndigo.opacity(0.55))
                    .frame(width: 3)
                InlineMarkdown(raw: text).equatable()
                    .font(.system(size: 12 * scale))
                    .foregroundStyle(.secondary)
                    .lineSpacing(4.5)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RitaPalette.slateIndigo.opacity(0.045),
                in: RoundedRectangle(cornerRadius: RitaTokens.Radius.sm, style: .continuous)
            )
            .padding(.vertical, 3)

        case .divider:
            Divider()
                .opacity(0.45)
                .padding(.vertical, 6)

        case .table(_, let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows)
                .padding(.vertical, 5)

        case .paragraph(_, let text):
            InlineMarkdown(raw: text).equatable()
                .font(.system(size: 14 * scale))
                .foregroundStyle(.primary)
                .lineSpacing(5 * scale)
                .textSelection(.enabled)
        }
    }

    nonisolated private static let regex = try! NSRegularExpression(pattern: #"\[([^\]]+)\]\(file://([^)#\s]+)(?:#[^)]+)?\)"#)
    nonisolated private static let pathRegex = try! NSRegularExpression(pattern: #"(?:~|/[A-Za-z0-9._-]+)(?:/[A-Za-z0-9._-]+)+\.[A-Za-z0-9]{1,8}"#)

    nonisolated private static func extractFileLinks(from text: String) -> [ExtractedFileLink] {
        var results: [ExtractedFileLink] = []
        var seen = Set<String>()

        // 1. Markdown `[label](file:///path#L10-L20)` links
        do {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in regex.matches(in: text, range: range) {
                if let r1 = Range(match.range(at: 1), in: text),
                   let r2 = Range(match.range(at: 2), in: text) {
                    let label = String(text[r1])
                    let rawPath = String(text[r2]).removingPercentEncoding ?? String(text[r2])
                    if !seen.contains(rawPath) {
                        seen.insert(rawPath)
                        results.append(ExtractedFileLink(id: rawPath, label: label, path: rawPath))
                    }
                }
            }
        }

        // 2. Inline absolute paths with file extensions (e.g. `~/Applications/Rita.app` or `/Users/.../foo.swift`)
        do {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in pathRegex.matches(in: text, range: range) {
                if let r = Range(match.range, in: text) {
                    let raw = String(text[r])
                    let expanded = (raw as NSString).expandingTildeInPath
                    if !seen.contains(expanded), FileManager.default.fileExists(atPath: expanded) {
                        seen.insert(expanded)
                        let label = URL(fileURLWithPath: expanded).lastPathComponent
                        results.append(ExtractedFileLink(id: expanded, label: label, path: expanded))
                    }
                }
            }
        }

        return results
    }

}

private struct InlineMarkdown: View, Equatable {
    @Environment(\.ritaScale) private var scale
    let raw: String

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.raw == rhs.raw }

    var body: some View {
        let cleaned = stripFileSchemeLinks(raw)
        if var attr = try? AttributedString(
            markdown: cleaned,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            for run in attr.runs {
                let range = run.range
                if let intent = run.inlinePresentationIntent {
                    if intent.contains(.code) {
                        attr[range].font = .system(size: 12 * scale, design: .monospaced)
                        attr[range].foregroundColor = Color(nsColor: .systemIndigo)
                        attr[range].backgroundColor = Color.primary.opacity(0.065)
                    }
                    if intent.contains(.stronglyEmphasized) {
                        attr[range].foregroundColor = .primary
                    }
                    if intent.contains(.emphasized) {
                        attr[range].foregroundColor = .secondary
                    }
                }
                if run.link != nil {
                    attr[range].foregroundColor = Color(nsColor: .linkColor)
                }
            }
            return Text(attr)
        }
        return Text(cleaned)
    }

    private static let fileLink = try! NSRegularExpression(pattern: #"\[([^\]]+)\]\(file://[^)]+\)"#)

    private func stripFileSchemeLinks(_ text: String) -> String {
        guard text.contains("file://") else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return Self.fileLink.stringByReplacingMatches(in: text, range: range, withTemplate: "`$1`")
    }

}

// Resume at the last complete block boundary. An unfinished fence or paragraph stays mutable.
final class MarkdownParser {
    private var previous = ""
    private var rendered: [MarkdownBlock] = []
    private var stableCount = 0
    private(set) var stableBytes = 0

    func blocks(for input: String) -> [MarkdownBlock] {
        if input.utf8.elementsEqual(previous.utf8) { return rendered }
        if !input.utf8.starts(with: previous.utf8) {
            stableBytes = 0
            stableCount = 0
        }
        previous = input
        let suffix = String(decoding: input.utf8.dropFirst(stableBytes), as: UTF8.self)
        let lines = suffix.components(separatedBy: "\n")
        var blocks = Array(rendered.prefix(stableCount))
        var offset = stableBytes
        var idx = 0
        var blockID = stableCount
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            let joined = paragraphBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.paragraph(id: blockID, text: joined))
                blockID += 1
            }
            paragraphBuffer.removeAll()
        }

        while idx < lines.count {
            let line = lines[idx]
            let lineStart = offset
            offset += line.utf8.count + 1
            if paragraphBuffer.isEmpty {
                stableBytes = lineStart
                stableCount = blocks.count
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block
            if trimmed.hasPrefix("```") {
                flushParagraph()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                idx += 1
                while idx < lines.count {
                    offset += lines[idx].utf8.count + 1
                    if lines[idx].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        idx += 1
                        break
                    }
                    codeLines.append(lines[idx])
                    idx += 1
                }
                blocks.append(.code(id: blockID, language: lang.isEmpty ? nil : lang, code: codeLines.joined(separator: "\n")))
                blockID += 1
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                idx += 1
                continue
            }

            // Horizontal rule (`---`, `***`, `___`)
            if trimmed.count >= 3 && (trimmed.allSatisfy({ $0 == "-" || $0 == " " }) && trimmed.filter({ $0 == "-" }).count >= 3
                || trimmed.allSatisfy({ $0 == "*" || $0 == " " }) && trimmed.filter({ $0 == "*" }).count >= 3
                || trimmed.allSatisfy({ $0 == "_" || $0 == " " }) && trimmed.filter({ $0 == "_" }).count >= 3) {
                flushParagraph()
                blocks.append(.divider(id: blockID))
                blockID += 1
                idx += 1
                continue
            }

            // Markdown table (`| a | b |` followed by `| --- | --- |`)
            if trimmed.contains("|"), idx + 1 < lines.count {
                let nextTrimmed = lines[idx + 1].trimmingCharacters(in: .whitespaces)
                if nextTrimmed.contains("|") && nextTrimmed.contains("-") &&
                   nextTrimmed.allSatisfy({ "|-: ".contains($0) }) {
                    flushParagraph()
                    let headers = Self.splitTableRow(trimmed)
                    idx += 2
                    var tableRows: [[String]] = []
                    while idx < lines.count {
                        let rowTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                        guard rowTrimmed.contains("|"), !rowTrimmed.isEmpty else { break }
                        tableRows.append(Self.splitTableRow(rowTrimmed))
                        idx += 1
                    }
                    blocks.append(.table(id: blockID, headers: headers, rows: tableRows))
                    blockID += 1
                    continue
                }
            }

            // Headings
            if trimmed.hasPrefix("#### ") {
                flushParagraph()
                blocks.append(.heading(id: blockID, level: 4, text: String(trimmed.dropFirst(5))))
                blockID += 1
                idx += 1
                continue
            } else if trimmed.hasPrefix("### ") {
                flushParagraph()
                blocks.append(.heading(id: blockID, level: 3, text: String(trimmed.dropFirst(4))))
                blockID += 1
                idx += 1
                continue
            } else if trimmed.hasPrefix("## ") {
                flushParagraph()
                blocks.append(.heading(id: blockID, level: 2, text: String(trimmed.dropFirst(3))))
                blockID += 1
                idx += 1
                continue
            } else if trimmed.hasPrefix("# ") {
                flushParagraph()
                blocks.append(.heading(id: blockID, level: 1, text: String(trimmed.dropFirst(2))))
                blockID += 1
                idx += 1
                continue
            }

            // Bullet list
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                blocks.append(.bullet(id: blockID, text: String(trimmed.dropFirst(2))))
                blockID += 1
                idx += 1
                continue
            }

            // Numbered list (`1. ...`)
            if let dotRange = trimmed.range(of: ". ") ?? trimmed.range(of: ") "),
               dotRange.lowerBound > trimmed.startIndex,
               trimmed[trimmed.startIndex..<dotRange.lowerBound].allSatisfy(\.isNumber) {
                flushParagraph()
                let num = String(trimmed[trimmed.startIndex..<dotRange.lowerBound])
                let rest = String(trimmed[dotRange.upperBound...])
                blocks.append(.numbered(id: blockID, index: num, text: rest))
                blockID += 1
                idx += 1
                continue
            }

            // Blockquote
            if trimmed.hasPrefix("> ") {
                flushParagraph()
                blocks.append(.blockquote(id: blockID, text: String(trimmed.dropFirst(2))))
                blockID += 1
                idx += 1
                continue
            }

            paragraphBuffer.append(line)
            idx += 1
        }

        flushParagraph()
        rendered = blocks
        return blocks
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        var cells: [String] = []
        var cell = ""
        var code = false
        for ch in trimmed {
            if ch == "`" { code.toggle() }
            if ch == "|", cell.last == "\\" {
                cell.removeLast()
            } else if ch == "|", !code {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
                continue
            }
            cell.append(ch)
        }
        return cells + [cell.trimmingCharacters(in: .whitespaces)]
    }
}

private struct MarkdownTableView: View {
    @Environment(\.ritaScale) private var scale
    let headers: [String]
    let rows: [[String]]

    var body: some View {
        let widths = headers.indices.map { index in
            let length = rows.reduce(headers[index].prefix(32).count) { width, row in
                max(width, row.indices.contains(index) ? row[index].prefix(32).count : 0)
            }
            return CGFloat(min(288, max(86, length * 10))) * scale
        }
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { index, header in
                        InlineMarkdown(raw: header).equatable()
                            .font(.system(size: 12 * scale, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: widths[index], alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                    }
                }
                .background(Color.primary.opacity(0.03))

                Divider().opacity(0.5)

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    HStack(spacing: 0) {
                        ForEach(0..<headers.count, id: \.self) { colIdx in
                            let cell = colIdx < row.count ? row[colIdx] : ""
                            InlineMarkdown(raw: cell).equatable()
                                .font(.system(size: 12 * scale).monospacedDigit())
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: widths[colIdx], alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .textSelection(.enabled)
                        }
                    }
                    if rowIdx + 1 < rows.count {
                        Divider().opacity(0.3)
                    }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: RitaTokens.Radius.sm, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            )
            .clipShape(RoundedRectangle(cornerRadius: RitaTokens.Radius.sm, style: .continuous))
        }
    }
}

private struct CodeBlockCard: View {
    @Environment(\.ritaScale) private var scale
    let language: String?
    let code: String
    @State private var copied = false
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? "code")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.2))
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(copied ? RitaPalette.statusReady : .secondary)
                }
                .buttonStyle(.borderless)
                .help(copied ? L10n.t("composer.copied") : L10n.t("composer.copy"))
                .opacity(isHovered || copied ? 1 : 0.45)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.025))

            Divider().opacity(0.35)

            ScrollView(.horizontal) {
                Text(Self.highlight(code: code, language: language))
                    .font(.system(size: 12 * scale, design: .monospaced))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(12)
            }
        }
        .background(Color.primary.opacity(0.025))
        .overlay(
            RoundedRectangle(cornerRadius: RitaTokens.Radius.md, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: RitaTokens.Radius.md, style: .continuous))
        .onHover { isHovered = $0 }
    }

    private static let kwRegex = try! NSRegularExpression(
        pattern: #"\b(func|let|var|struct|class|enum|actor|protocol|import|return|guard|if|else|for|while|switch|case|async|await|try|throw|throws|public|private|internal|static|final|const|function|export|default|from|def|class|elif|None|True|False|true|false|nil|null)\b"#
    )
    private static let strRegex = try! NSRegularExpression(pattern: #""(?:\\.|[^"\\])*""#)
    private static let numRegex = try! NSRegularExpression(pattern: #"\b\d+(?:\.\d+)?\b"#)
    private static let commentRegex = try! NSRegularExpression(pattern: #"(?m)(//.*$|#.*$)"#)

    private static func highlight(code: String, language: String?) -> AttributedString {
        var result = AttributedString(code)
        result.foregroundColor = .primary

        // Fast diff tinting when language is `diff`
        if language?.lowercased() == "diff" {
            var cursor = code.startIndex
            for line in code.split(separator: "\n", omittingEmptySubsequences: false) {
                let end = code.index(cursor, offsetBy: line.count, limitedBy: code.endIndex) ?? code.endIndex
                if let attrRange = Range(cursor..<end, in: result) {
                    if line.hasPrefix("+") && !line.hasPrefix("+++") {
                        result[attrRange].foregroundColor = Color(nsColor: .systemGreen)
                    } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                        result[attrRange].foregroundColor = Color(nsColor: .systemRed)
                    } else if line.hasPrefix("@@") {
                        result[attrRange].foregroundColor = Color(nsColor: .systemIndigo)
                    }
                }
                cursor = end < code.endIndex ? code.index(after: end) : code.endIndex
            }
            return result
        }

        guard code.utf8.count <= 24_000 else { return result }
        let nsRange = NSRange(code.startIndex..<code.endIndex, in: code)

        func apply(_ regex: NSRegularExpression, color: Color) {
            for match in regex.matches(in: code, range: nsRange) {
                if let r = Range(match.range, in: code), let attrRange = Range(r, in: result) {
                    result[attrRange].foregroundColor = color
                }
            }
        }

        apply(kwRegex, color: Color(nsColor: .systemPurple))
        apply(numRegex, color: Color(nsColor: .systemOrange))
        apply(strRegex, color: Color(nsColor: .systemTeal))
        apply(commentRegex, color: .secondary)
        return result
    }
}
