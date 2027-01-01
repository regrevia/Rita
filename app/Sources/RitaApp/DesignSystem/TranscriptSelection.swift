import SwiftUI
import AppKit

extension EnvironmentValues {
    @Entry var transcriptSelection: TranscriptSelection? = nil
    @Entry var transcriptMessageID = ""
}

/// Keep the anchor in document order, even when LazyVStack recycles its reader.
@MainActor final class TranscriptSelection {
    typealias Reader = SelectableReply.Reader
    struct Key: Hashable {
        let message: String
        let section: Int
    }
    let readers = NSHashTable<Reader>.weakObjects()
    var order: [String] = []
    private var anchor: (Key, Int)?
    private var parts: [Key: String] = [:]
    private var ranges: [Key: NSRange] = [:]
    var active: Bool { anchor != nil || !parts.isEmpty }
    var text: String {
        order.flatMap { id in
            parts.keys.filter { $0.message == id }.sorted { $0.section < $1.section }.compactMap { parts[$0] }
        }.joined(separator: "\n\n")
    }

    func clear() {
        anchor = nil
        parts.removeAll()
        ranges.removeAll()
        for view in readers.allObjects where view.selectedRange().length > 0 {
            view.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    func restore(_ view: Reader) {
        if let range = ranges[view.key], NSMaxRange(range) <= view.string.utf16.count {
            view.setSelectedRange(range)
        }
    }

    func begin(_ view: Reader, at point: NSPoint) {
        clear()
        anchor = (view.key, view.characterIndexForInsertion(at: point))
    }

    func extend(to point: NSPoint, in window: NSWindow) {
        guard let (start, offset) = anchor else { return }
        let views = readers.allObjects.filter { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }
        func distance(_ view: Reader) -> CGFloat {
            let rect = view.convert(view.bounds, to: nil)
            return max(0, rect.minY - point.y, point.y - rect.maxY)
        }
        guard let end = views.min(by: { distance($0) < distance($1) }) else { return }
        let local = end.convert(point, from: nil)
        let stop = local.y < 0 ? 0 : local.y > end.bounds.height ? end.string.utf16.count : end.characterIndexForInsertion(at: local)
        let positions = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        func position(_ key: Key) -> (Int, Int) { (positions[key.message] ?? -1, key.section) }
        let forward = position(start) < position(end.key) || (start == end.key && offset <= stop)
        let (first, last) = forward ? (start, end.key) : (end.key, start)
        func included(_ key: Key) -> Bool { position(first) <= position(key) && position(key) <= position(last) }
        for key in Array(parts.keys) where !included(key) {
            parts[key] = nil
            ranges[key] = nil
        }
        for view in views {
            let key = view.key
            let length = view.string.utf16.count
            let lo = key == first ? min(length, forward ? offset : stop) : 0
            let hi = key == last ? min(length, forward ? stop : offset) : length
            let range = NSRange(location: lo, length: included(key) ? max(0, hi - lo) : 0)
            if view.selectedRange() != range { view.setSelectedRange(range) }
            if range.length > 0 {
                if ranges[key] != range { parts[key] = (view.string as NSString).substring(with: range) }
                ranges[key] = range
            } else {
                ranges[key] = nil
                parts[key] = nil
            }
        }
    }

    func finish() { anchor = nil }
}
