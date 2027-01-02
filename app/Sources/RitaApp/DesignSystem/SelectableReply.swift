import SwiftUI
import AppKit

/// One native selection range across adjacent paragraphs, headings and list items.
struct SelectableReply: NSViewRepresentable {
    @Environment(\.transcriptSelection) private var selectionGroup
    @Environment(\.transcriptMessageID) private var messageID
    let blocks: ArraySlice<MarkdownBlock>
    let scale: CGFloat
    var lineLimit = 0
    var plain: String?
    var mentionNames: [String] = []

    final class Reader: NSTextView {
        var mentionNames: [String] = []
        var rendered: ArraySlice<MarkdownBlock> = []
        var scale: CGFloat = 0
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        weak var group: TranscriptSelection?
        var key = TranscriptSelection.Key(message: "", section: 0)

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if newSize.width > 0, textContainer?.containerSize.width != newSize.width {
                textContainer?.containerSize = CGSize(width: newSize.width, height: .greatestFiniteMagnitude)
            }
        }

        override func copy(_ sender: Any?) {
            guard let group, group.active, case let text = group.text, !text.isEmpty else { super.copy(sender); return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            if result { group?.clear() }
            return result
        }

        override func mouseDown(with event: NSEvent) {
            guard let group, let window, let scroll = enclosingScrollView else { super.mouseDown(with: event); return }
            group.clear()
            let point = convert(event.locationInWindow, from: nil)
            let index = characterIndexForInsertion(at: point)
            guard event.clickCount == 1, !event.modifierFlags.contains(.shift),
                  index >= string.utf16.count || textStorage?.attribute(.link, at: index, effectiveRange: nil) == nil
            else { super.mouseDown(with: event); return }
            window.makeFirstResponder(self)
            group.begin(self, at: point)
            defer { group.finish() }
            var cursor = event.locationInWindow
            var dragged = false
            while window.isVisible {
                let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .scrollWheel],
                                            until: Date().addingTimeInterval(0.04), inMode: .eventTracking, dequeue: true)
                if let next {
                    if next.type == .leftMouseUp { break }
                    if next.type == .scrollWheel { scroll.scrollWheel(with: next) }
                    else { cursor = next.locationInWindow }
                    dragged = true
                } else if NSEvent.pressedMouseButtons & 1 == 0 { break }
                guard dragged else { continue }
                let clip = scroll.contentView
                let y = clip.convert(cursor, from: nil).y
                if next == nil {
                    let delta = y - min(max(y, clip.bounds.minY + 12), clip.bounds.maxY - 12)
                    if delta != 0 {
                        var bounds = clip.bounds
                        bounds.origin.y += min(32, max(-32, delta))
                        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                        scroll.reflectScrolledClipView(clip)
                    }
                }
                group.extend(to: cursor, in: window)
            }
        }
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
        let used = layout.usedRect(for: container)
        // SwiftUI can probe a narrow width without changing the final frame.
        if view.bounds.width > 0 && view.bounds.width != width {
            container.containerSize = CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude)
        }
        return CGSize(width: plain == nil ? width : min(width, ceil(used.width) + 1), height: ceil(used.height))
    }

    func updateNSView(_ view: Reader, context: Context) {
        let key = TranscriptSelection.Key(message: messageID, section: blocks.startIndex)
        if view.group !== selectionGroup || key != view.key {
            view.group?.readers.remove(view)
            view.group = selectionGroup
            view.key = key
            selectionGroup?.readers.add(view)
            view.setSelectedRange(NSRange(location: 0, length: 0))
        } else if view.scale == scale && view.mentionNames == mentionNames && view.rendered == blocks && (plain == nil || plain == view.string) { return }
        view.scale = scale
        view.mentionNames = mentionNames
        view.rendered = blocks
        let result = NSMutableAttributedString()
        if let plain {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 5 * scale
            result.append(NSAttributedString(string: plain, attributes: [.font: NSFont.systemFont(ofSize: 14 * scale),
                .foregroundColor: NSColor.labelColor, .paragraphStyle: style]))
            for range in MentionHighlighter.matches(in: plain, names: mentionNames) {
                result.addAttributes([.foregroundColor: NSColor.controlAccentColor,
                    .font: NSFont.boldSystemFont(ofSize: 14 * scale)], range: range)
            }
        }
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
        selectionGroup?.restore(view)
    }
}
