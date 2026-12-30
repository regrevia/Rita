import SwiftUI
import AppKit
import ImageIO

/// Native macOS file actions inspired by `regrevia/dsh-chat-link-actions`:
/// - Quote into composer (`引用到对话`)
/// - Reveal in Finder (`在访达中查看`)
/// - Copy absolute path (`复制路径`)
/// - Native macOS Share Sheet (`发送到…` — WeChat, AirDrop, Mail, etc.)
/// - Open with default app (`打开文件`)
@MainActor
enum RitaFileActionHelper {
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

    func load(path: String, thumbnail: Bool) -> CGImage? {
        let url = URL(fileURLWithPath: path)
        let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let key = "\(thumbnail):\(modified?.timeIntervalSince1970 ?? 0):\(path)" as NSString
        if let cached = images.object(forKey: key) { return cached }
        let image: CGImage?
        if thumbnail, let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 160,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        } else {
            var rect = CGRect(x: 0, y: 0, width: 28, height: 28)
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
            else { Image(systemName: thumbnail ? "photo" : "doc").resizable().scaledToFit() }
        }
        .task(id: path) {
            image = nil
            let result = await FileArtwork.shared.load(path: path, thumbnail: thumbnail)
            if !Task.isCancelled { image = result }
        }
    }
}

/// Compact file/folder link chip rendered in transcripts and composer strips.
/// Supports left-click open + right-click `dsh-chat-link-actions` presets.
struct RitaFileLinkChip: View {
    let displayName: String
    let path: String
    let onQuoteToComposer: (String) -> Void
    let onRemove: (() -> Void)?

    @State private var isHovered = false
    @State private var showActionPopover = false

    init(
        displayName: String,
        path: String,
        onQuoteToComposer: @escaping (String) -> Void,
        onRemove: (() -> Void)? = nil
    ) {
        self.displayName = displayName
        self.path = path
        self.onQuoteToComposer = onQuoteToComposer
        self.onRemove = onRemove
    }

    var body: some View {
        HStack(spacing: 5) {
            FileArtworkView(path: path, thumbnail: false)
                .frame(width: 14, height: 14)

            Text(displayName)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Color.primary.opacity(isHovered ? 0.085 : 0.045),
            in: RoundedRectangle(cornerRadius: RitaTokens.Radius.sm, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: RitaTokens.Radius.sm, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            RitaFileActionHelper.openWithDefaultApp(path: path)
        }
        .contextMenu {
            Button(L10n.t("inspector.quote_to_chat")) { onQuoteToComposer(path) }
            Button(L10n.t("sidebar.reveal_finder")) { RitaFileActionHelper.revealInFinder(path: path) }
            Button(L10n.t("sidebar.copy_path")) { RitaFileActionHelper.copyPath(path) }
            Button(L10n.t("inspector.send_to")) { RitaFileActionHelper.shareFile(path: path) }
            Divider()
            Button(L10n.t("inspector.open_default_app")) { RitaFileActionHelper.openWithDefaultApp(path: path) }
        }
        .help(path)
    }
}

/// Antigravity-style rounded square image attachment thumbnail (60×60pt)
/// with native `dsh-chat-link-actions` right-click & click-to-open.
struct RitaAttachmentThumbnail: View {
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
        if attachment.isImage {
            ZStack(alignment: .topTrailing) {
                FileArtworkView(path: attachment.path, thumbnail: true)
                    .scaledToFill()
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    )
                    .shadow(color: Color.black.opacity(0.06), radius: 4, y: 2)
                    .onTapGesture {
                        RitaFileActionHelper.openWithDefaultApp(path: attachment.path)
                    }

                if let onRemove {
                    Button(action: onRemove) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.primary, Color(nsColor: .windowBackgroundColor))
                    }
                    .buttonStyle(.plain)
                    .offset(x: 4, y: -4)
                }
            }
            .contextMenu {
                Button(L10n.t("inspector.quote_to_chat")) { onQuoteToComposer(attachment.path) }
                Button(L10n.t("sidebar.reveal_finder")) { RitaFileActionHelper.revealInFinder(path: attachment.path) }
                Button(L10n.t("sidebar.copy_path")) { RitaFileActionHelper.copyPath(attachment.path) }
                Button(L10n.t("inspector.send_to")) { RitaFileActionHelper.shareFile(path: attachment.path) }
                Divider()
                Button(L10n.pick("打开图片", "Open Image")) { RitaFileActionHelper.openWithDefaultApp(path: attachment.path) }
            }
            .help(attachment.displayName)
        } else {
            RitaFileLinkChip(
                displayName: attachment.displayName,
                path: attachment.path,
                onQuoteToComposer: onQuoteToComposer,
                onRemove: onRemove
            )
        }
    }
}

// MARK: - Antigravity-grade Markdown Block Renderer

enum MarkdownBlock: Identifiable, Equatable {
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
    let markdown: String
    let onQuoteFile: (String) -> Void

    @State private var parser = MarkdownParser()
    @State private var fileLinks: [ExtractedFileLink] = []

    var body: some View {
        let blocks = parser.blocks(for: markdown)

        VStack(alignment: .leading, spacing: 5) {
            ForEach(blocks) { block in
                renderBlock(block)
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
            InlineMarkdown(raw: text).equatable()
                .font(level == 1 ? .title3.weight(.semibold) : (level == 2 ? .headline.weight(.semibold) : .subheadline.weight(.semibold)))
                .foregroundStyle(.primary)
                .padding(.top, level <= 2 ? 10 : 6)
                .padding(.bottom, 1)
                .textSelection(.enabled)

        case .code(_, let lang, let code):
            CodeBlockCard(language: lang, code: code)
                .padding(.vertical, 4)

        case .bullet(_, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .fill(Color.secondary.opacity(0.65))
                    .frame(width: 4.5, height: 4.5)
                    .offset(y: -2)
                InlineMarkdown(raw: text).equatable()
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
            }
            .padding(.leading, 6)

        case .numbered(_, let idx, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(idx).")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 16, alignment: .trailing)
                InlineMarkdown(raw: text).equatable()
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
            }
            .padding(.leading, 2)

        case .blockquote(_, let text):
            HStack(alignment: .top, spacing: 10) {
                Capsule()
                    .fill(Color.primary.opacity(0.20))
                    .frame(width: 2.5)
                InlineMarkdown(raw: text).equatable()
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 3)

        case .divider:
            Divider()
                .opacity(0.45)
                .padding(.vertical, 6)

        case .table(_, let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows)
                .padding(.vertical, 4)

        case .paragraph(_, let text):
            InlineMarkdown(raw: text).equatable()
                .font(.body)
                .foregroundStyle(.primary)
                .lineSpacing(4.5)
                .padding(.vertical, 2)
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
    let raw: String

    var body: some View {
        // Replace markdown file links `[Name](file:///...)` with clean bold-styled filename
        // while interactive chips below provide full `dsh-chat-link-actions`.
        let cleaned = stripFileSchemeLinks(raw)
        if let attr = try? AttributedString(
            markdown: cleaned,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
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
            if trimmed.hasPrefix("### ") {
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
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                blocks.append(.bullet(id: blockID, text: String(trimmed.dropFirst(2))))
                blockID += 1
                idx += 1
                continue
            }

            // Numbered list (`1. ...`)
            if let dotRange = trimmed.range(of: ". "),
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
        return trimmed.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

private struct MarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                        InlineMarkdown(raw: header).equatable()
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 110, alignment: .leading)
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
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.primary)
                                .frame(minWidth: 110, alignment: .leading)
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

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .padding(12)
            }
        }
        .background(Color.primary.opacity(0.02))
        .overlay(
            RoundedRectangle(cornerRadius: RitaTokens.Radius.md, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.065), lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: RitaTokens.Radius.md, style: .continuous))
        .onHover { isHovered = $0 }
    }
}
