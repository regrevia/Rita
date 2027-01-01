import SwiftUI
import AppKit

/// One native selection range across adjacent paragraphs, headings and list items.
struct SelectableReply: NSViewRepresentable {
    let blocks: ArraySlice<MarkdownBlock>
    let scale: CGFloat
    var lineLimit = 0

    final class Reader: NSTextView {
        var rendered: ArraySlice<MarkdownBlock> = []
        var scale: CGFloat = 0
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
    }

    func makeNSView(context: Context) -> Reader {
        let view = Reader(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.maximumNumberOfLines = lineLimit
        if lineLimit > 0 { view.textContainer?.lineBreakMode = .byTruncatingTail }
        view.isVerticallyResizable = false
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: Reader, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let container = view.textContainer, let layout = view.layoutManager else { return nil }
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }

    func updateNSView(_ view: Reader, context: Context) {
        guard view.scale != scale || view.rendered != blocks else { return }
        view.scale = scale
        view.rendered = blocks
        let result = NSMutableAttributedString()
        var list = false
        for block in blocks {
            let raw: String
            var marker = ""
            var size: CGFloat = 14
            var weight: NSFont.Weight = .regular
            switch block {
            case .heading(_, let level, let text):
                raw = text
                size = level == 1 ? 21 : level == 2 ? 17 : level == 3 ? 15 : 13
                weight = level == 1 ? .bold : .semibold
            case .paragraph(_, let text): raw = text
            case .numbered(_, let number, let text): raw = text; marker = number + ".  "
            case .bullet(_, let text):
                let prefix = text.prefix(4).lowercased()
                let task = prefix == "[x] " || prefix == "[ ] "
                raw = task ? String(text.dropFirst(4)) : text
                marker = task ? (prefix == "[x] " ? "☑  " : "☐  ") : "•  "
            default: continue
            }
            let style = NSMutableParagraphStyle()
            if result.length > 0 {
                result.append(NSAttributedString(string: "\n", attributes: result.attributes(at: result.length - 1, effectiveRange: nil).filter { $0.key != .link && $0.key != .backgroundColor }))
                style.paragraphSpacingBefore = (list && block.isListItem ? 4 : 13) * scale
            }
            list = block.isListItem
            style.lineSpacing = 5 * scale
            let font = NSFont.systemFont(ofSize: size * scale, weight: weight)
            style.headIndent = (marker as NSString).size(withAttributes: [.font: font]).width
            let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
            result.append(NSAttributedString(string: marker, attributes: base))
            let parsed = (try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(raw)
            for run in parsed.runs {
                var attrs = base
                let intent = run.inlinePresentationIntent ?? []
                if intent.contains(.code) {
                    attrs[.font] = NSFont.monospacedSystemFont(ofSize: 12 * scale, weight: .regular)
                    attrs[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.065)
                } else {
                    var traits: NSFontTraitMask = []
                    if intent.contains(.stronglyEmphasized) { traits.insert(.boldFontMask) }
                    if intent.contains(.emphasized) { traits.insert(.italicFontMask) }
                    if !traits.isEmpty { attrs[.font] = NSFontManager.shared.convert(font, toHaveTrait: traits) }
                }
                if intent.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if let link = run.link, ["https","http","mailto"].contains(link.scheme?.lowercased() ?? "") { attrs[.link] = link }
                result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attrs))
            }
        }
        let selection = view.selectedRange()
        view.textStorage?.setAttributedString(result)
        if selection.length > 0, NSMaxRange(selection) <= result.length { view.setSelectedRange(selection) }
    }
}
