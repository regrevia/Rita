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
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([url as NSURL])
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

struct RitaMarkdownView: View {
    @Environment(\.ritaScale) private var scale
    let markdown: String

    @State private var parser = MarkdownParser()

    var body: some View {
        let blocks = parser.blocks(for: markdown)

        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks) { block in
                let grouped = block.id > 0 && block.isListItem && blocks[block.id - 1].isListItem
                renderBlock(block)
                    .padding(.top, block.id == 0 ? 0 : (grouped ? 4 : 13) * scale)
            }
        }
        .lineLimit(nil)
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
            CodeBlockCard(language: lang, code: code).equatable()

        case .bullet(_, let text), .numbered(_, _, let text):
            let marker = text.prefix(4).lowercased()
            let task = marker == "[x] " || marker == "[ ] "
            HStack(alignment: .firstTextBaseline, spacing: 8 * scale) {
                Group {
                    if task {
                        Image(systemName: marker == "[x] " ? "checkmark.square" : "square")
                            .accessibilityLabel(marker == "[x] " ? L10n.pick("已完成", "Done") : L10n.pick("待办", "To do"))
                    } else if case .numbered(_, let number, _) = block {
                        Text("\(number).").monospacedDigit()
                    } else {
                        Text("•")
                    }
                }
                .fixedSize()
                .frame(minWidth: 20 * scale, alignment: .trailing)
                InlineMarkdown(raw: task ? String(text.dropFirst(4)) : text).equatable()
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
            MarkdownTableView(headers: headers, rows: rows).equatable()
                .padding(.vertical, 5)

        case .paragraph(_, let text):
            InlineMarkdown(raw: text).equatable()
                .font(.system(size: 14 * scale))
                .foregroundStyle(.primary)
                .lineSpacing(5 * scale)
                .textSelection(.enabled)
        }
    }

}

struct InlineMarkdown: View, Equatable {
    @Environment(\.ritaScale) private var scale
    let raw: String

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.raw == rhs.raw }

    var body: some View {
        if var attr = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            for run in attr.runs {
                let range = run.range
                if let intent = run.inlinePresentationIntent {
                    if intent.contains(.code) {
                        attr[range].font = .system(size: 12 * scale, design: .monospaced)
                        attr[range].foregroundColor = Color.primary
                        attr[range].backgroundColor = Color.primary.opacity(0.065)
                    }
                    if intent.contains(.stronglyEmphasized) {
                        attr[range].foregroundColor = .primary
                    }
                    if intent.contains(.emphasized) {
                        attr[range].foregroundColor = .secondary
                    }
                }
                if let link = run.link {
                    if ["https", "http", "mailto"].contains(link.scheme?.lowercased() ?? "") {
                        attr[range].foregroundColor = Color(nsColor: .linkColor)
                    } else {
                        // Local targets are handled by the attachment preview.
                        attr[range].link = nil
                    }
                }
            }
            return Text(attr).fixedSize(horizontal: false, vertical: true)
        }
        return Text(raw).fixedSize(horizontal: false, vertical: true)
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
            // Until the line ends, it can still acquire a pipe and extend the table.
            let mutableTable: Bool
            switch blocks.last {
            case .table?, .code(_, "markdown", _)?:
                mutableTable = idx == lines.count - 1
            default: mutableTable = false
            }
            if paragraphBuffer.isEmpty && !mutableTable {
                stableBytes = lineStart
                stableCount = blocks.count
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let fence = trimmed.prefix { $0 == trimmed.first }
                flushParagraph()
                let lang = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                idx += 1
                while idx < lines.count {
                    offset += lines[idx].utf8.count + 1
                    let closing = lines[idx].trimmingCharacters(in: .whitespaces)
                    if closing.hasPrefix(fence), closing.allSatisfy({ $0 == fence.first }) {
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
                    let start = idx
                    let headers = Self.splitTableRow(trimmed)
                    offset += lines[idx + 1].utf8.count + 1
                    idx += 2
                    var tableRows: [[String]] = []
                    while idx < lines.count {
                        let rowTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                        guard rowTrimmed.contains("|"), !rowTrimmed.isEmpty else { break }
                        offset += lines[idx].utf8.count + 1
                        tableRows.append(Self.splitTableRow(rowTrimmed))
                        idx += 1
                    }
                    // A wide header and many sparse rows can multiply into millions of views.
                    if headers.count > 32 || tableRows.count + 1 > 512 / headers.count {
                        blocks.append(.code(id: blockID, language: "markdown", code: lines[start..<idx].joined(separator: "\n")))
                    } else {
                        blocks.append(.table(id: blockID, headers: headers, rows: tableRows))
                    }
                    blockID += 1
                    continue
                }
            }

            let level = trimmed.prefix(while: { $0 == "#" }).count
            if (1...6).contains(level), trimmed.dropFirst(level).first == " " {
                flushParagraph()
                blocks.append(.heading(id: blockID, level: level, text: String(trimmed.dropFirst(level + 1))))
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

private struct MarkdownTableView: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.headers == rhs.headers && lhs.rows == rhs.rows
    }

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

private struct CodeBlockCard: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.language == rhs.language && lhs.code == rhs.code
    }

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

        guard code.utf8.count <= 24_000, language != "markdown" else { return result }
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
                        result[attrRange].foregroundColor = Color.primary
                    }
                }
                cursor = end < code.endIndex ? code.index(after: end) : code.endIndex
            }
            return result
        }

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
