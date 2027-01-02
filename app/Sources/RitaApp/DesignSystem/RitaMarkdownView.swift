import SwiftUI

#if os(iOS)
private enum MarkdownStyle {
    static let quote = Color.indigo
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    static let link = Color(uiColor: .link)
}
#else
private enum MarkdownStyle {
    static let quote = RitaPalette.slateIndigo
    static let small = RitaTokens.Radius.sm
    static let medium = RitaTokens.Radius.md
    static let link = Color(nsColor: .linkColor)
}
#endif

enum MarkdownBlock: Identifiable, Equatable {
    var listLabel: (marker: String, body: String) {
        switch self {
        case .numbered(_, let number, let text): return (number + ".", text)
        case .bullet(_, let text):
            switch text.prefix(4).lowercased() {
            case "[x] ": return ("☑", String(text.dropFirst(4)))
            case "[ ] ": return ("☐", String(text.dropFirst(4)))
            default: return ("•", text)
            }
        default: return ("", "")
        }
    }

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
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 17.0 / 14
    #else
    @Environment(\.ritaScale) private var scale
    #endif
    let markdown: String

    @State private var parser = MarkdownParser()

    var body: some View {
        let blocks = parser.blocks(for: markdown)

        VStack(alignment: .leading, spacing: 0) {
            ForEach(sections(blocks), id: \.startIndex) { section in
                render(section)
                    .padding(.top, section.startIndex == 0 ? 0 : 13 * scale)
            }
        }
        .lineLimit(nil)
    }

    private func sections(_ blocks: [MarkdownBlock]) -> [ArraySlice<MarkdownBlock>] {
        var result = [ArraySlice<MarkdownBlock>]()
        var start = 0
        for (i, block) in blocks.enumerated() {
            switch block {
            case .code, .table, .divider, .blockquote:
                if start < i { result.append(blocks[start..<i]) }
                result.append(blocks[i...i])
                start = i + 1
            default: break
            }
        }
        if start < blocks.count { result.append(blocks[start...]) }
        return result
    }

    @ViewBuilder
    private func render(_ section: ArraySlice<MarkdownBlock>) -> some View {
        switch section[section.startIndex] {
        case .code(_, let lang, let code):
            CodeBlockCard(language: lang, code: code).equatable()

        case .blockquote(_, let text):
            HStack(alignment: .top, spacing: 10) {
                Capsule()
                    .fill(MarkdownStyle.quote.opacity(0.55))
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
                MarkdownStyle.quote.opacity(0.045),
                in: RoundedRectangle(cornerRadius: MarkdownStyle.small, style: .continuous)
            )
            .padding(.vertical, 3)

        case .divider:
            Divider()
                .opacity(0.45)
                .padding(.vertical, 6)

        case .table(_, let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows).equatable()
                .padding(.vertical, 5)

        default:
            #if os(iOS)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(section) { block in
                    let first = block.id == section.startIndex
                    let compact = !first && block.isListItem && section[block.id - 1].isListItem
                    mobileText(block)
                        .lineSpacing(4)
                        .padding(.top, first ? 0 : compact ? 5 : 13)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            #else
            SelectableReply(blocks: section, scale: scale)
                .frame(maxWidth: .infinity, alignment: .leading)
            #endif
        }
    }

    #if os(iOS)
    @ViewBuilder private func mobileText(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(_, let level, let text):
            InlineMarkdown(raw: text)
                .font(level == 1 ? .title.bold() : level == 2 ? .title2.weight(.semibold) : .headline)
                .accessibilityAddTraits(.isHeader)
        case .paragraph(_, let text):
            InlineMarkdown(raw: text).equatable()
        case .bullet, .numbered:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(block.listLabel.marker).monospacedDigit()
                InlineMarkdown(raw: block.listLabel.body).equatable()
            }
        default: EmptyView()
        }
    }
    #endif
}

struct InlineMarkdown: View, Equatable {
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 17.0 / 14
    #else
    @Environment(\.ritaScale) private var scale
    #endif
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
                        attr[range].foregroundColor = MarkdownStyle.link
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

    func blocks(for source: String) -> [MarkdownBlock] {
        let input = source.utf8.contains(13) ? source.replacingOccurrences(of: "\r\n", with: "\n") : source
        if input.utf8.elementsEqual(previous.utf8) { return rendered }
        if !input.utf8.starts(with: previous.utf8) {
            stableBytes = 0
            stableCount = 0
        }
        previous = input
        // Keep byte ranges into the original reply. A streaming fence can span thousands of lines.
        let lines = input.utf8.dropFirst(stableBytes).split(separator: 10, omittingEmptySubsequences: false)
        func lineText(_ index: Int) -> String {
            String(decoding: lines[index], as: UTF8.self)
        }
        func sourceText(_ range: Range<Int>) -> String {
            guard let first = range.first, let last = range.last else { return "" }
            return String(decoding: input.utf8[lines[first].startIndex..<lines[last].endIndex], as: UTF8.self)
        }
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
            let line = lineText(idx)
            let lineStart = offset
            offset += line.utf8.count + 1
            // Until the line ends, it can still acquire a pipe and extend the table.
            let mutableTable: Bool
            switch blocks.last {
            case .table?, .code(_, "markdown", _)?:
                mutableTable = idx == lines.count - 1
            default:
                // A list item or heading can still become a header as the separator arrives.
                mutableTable = idx == lines.count - 1 && idx > 0 && lines[idx - 1].contains(124)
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
                let marker: UInt8 = trimmed.hasPrefix("~") ? 126 : 96
                idx += 1
                let start = idx
                while idx < lines.count {
                    offset += lines[idx].count + 1
                    if lines[idx].contains(marker) {
                        let closing = lineText(idx).trimmingCharacters(in: .whitespaces)
                        if closing.hasPrefix(fence), closing.allSatisfy({ $0 == fence.first }) { break }
                    }
                    idx += 1
                }
                blocks.append(.code(id: blockID, language: lang.isEmpty ? nil : lang, code: sourceText(start..<idx)))
                if idx < lines.count { idx += 1 }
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
                let nextTrimmed = lineText(idx + 1).trimmingCharacters(in: .whitespaces)
                if nextTrimmed.contains("|") && nextTrimmed.contains("-") &&
                   nextTrimmed.allSatisfy({ "|-: ".contains($0) }) {
                    flushParagraph()
                    let start = idx
                    let headers = Self.splitTableRow(trimmed)
                    offset += lines[idx + 1].count + 1
                    idx += 2
                    var tableRows: [[String]] = []
                    while idx < lines.count {
                        let rowTrimmed = lineText(idx).trimmingCharacters(in: .whitespaces)
                        guard rowTrimmed.contains("|"), !rowTrimmed.isEmpty else { break }
                        offset += lines[idx].count + 1
                        tableRows.append(Self.splitTableRow(rowTrimmed))
                        idx += 1
                    }
                    // A wide header and many sparse rows can multiply into millions of views.
                    if headers.count > 32 || tableRows.count + 1 > 512 / headers.count
                        || tableRows.contains(where: { $0.count > headers.count }) {
                        blocks.append(.code(id: blockID, language: "markdown", code: sourceText(start..<idx)))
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
            let digits = trimmed.prefix(while: \.isNumber)
            let remainder = trimmed[digits.endIndex...]
            if !digits.isEmpty, remainder.hasPrefix(". ") || remainder.hasPrefix(") ") {
                flushParagraph()
                let num = String(digits)
                let rest = String(remainder.dropFirst(2))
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
        if !cell.isEmpty || cells.isEmpty { cells.append(cell.trimmingCharacters(in: .whitespaces)) }
        return cells
    }
}

private struct MarkdownTableView: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.headers == rhs.headers && lhs.rows == rhs.rows
    }

    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 17.0 / 14
    #else
    @Environment(\.ritaScale) private var scale
    #endif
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
                RoundedRectangle(cornerRadius: MarkdownStyle.small, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            )
            .clipShape(RoundedRectangle(cornerRadius: MarkdownStyle.small, style: .continuous))
        }
    }
}

private struct CodeBlockCard: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.language == rhs.language && lhs.code == rhs.code
    }

    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 17.0 / 14
    #else
    @Environment(\.ritaScale) private var scale
    #endif
    let language: String?
    let code: String
    #if os(iOS)
    @State private var copied = false
    #else
    @State private var isHovered = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? "code")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                #if os(iOS)
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(copied ? "已复制到剪贴板" : "复制代码")
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
                #else
                Button {
                    ClipboardFeedback.copy(code)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(RitaTactileIconButtonStyle(isHovered: false))
                .help(L10n.t("composer.copy"))
                .opacity(isHovered ? 1 : 0.45)
                #endif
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
            RoundedRectangle(cornerRadius: MarkdownStyle.medium, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: MarkdownStyle.medium, style: .continuous))
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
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
                        result[attrRange].foregroundColor = Color.green
                    } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                        result[attrRange].foregroundColor = Color.red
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

        apply(kwRegex, color: Color.purple)
        apply(numRegex, color: Color.orange)
        apply(strRegex, color: Color.teal)
        apply(commentRegex, color: .secondary)
        return result
    }
}
