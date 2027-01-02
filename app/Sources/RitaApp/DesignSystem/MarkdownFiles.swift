import SwiftUI
import RitaRuntime

/// Only resolve local project files. Never request remote images from a reply.
enum MarkdownFiles {
    private static let candidate = try! NSRegularExpression(pattern:
        #"!?\[[^\]\n]*\]\(([^)\n]+)\)|`([^`\n]+)`|(?:^|[\s（(，：])((?:file:///|/|\./|\.\./)?[\p{L}\p{N}_./-]+\.[a-zA-Z0-9]{1,12}(?::\d+(?::\d+)?)?)"#)
    private static let lineNumber = try! NSRegularExpression(pattern: #":\d+(?::\d+)?$"#)

    // GitHub READMEs often prefix Markdown with a centered HTML title, logo and links.
    // Translate presentation tags only. Code examples must remain literal.
    static func previewText(_ source: String) -> String {
        guard source.contains("<") else { return source }
        var fence: Substring?
        return source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { line in
            let text = line.drop(while: \.isWhitespace)
            if let marker = fence {
                if text.hasPrefix(marker), text.drop(while: { $0 == marker.first }).allSatisfy(\.isWhitespace) { fence = nil }
                return line
            }
            if text.hasPrefix("```") || text.hasPrefix("~~~") {
                fence = text.prefix { $0 == text.first }
                return line
            }
            guard text.first == "<" else { return line }
            var result = line
            for (pattern, replacement) in [
                (#"(?i)<h([1-6])\b[^>]*>"#, "## "),
                (#"(?i)<a\b[^>]*\bhref=["']((?:https?://|#)[^"']+)["'][^>]*>(.*?)</a>"#, "[$2]($1)"),
                (#"(?i)<img\b[^>]*\balt=["']([^"']*)["'][^>]*>"#, "$1"),
                (#"(?i)</?(?:strong|b)>"#, "**"),
                (#"(?i)</?(?:a|p|picture|source|h[1-6]|br|div|img)\b[^>]*>"#, "")
            ] {
                result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
            }
            return result
        }.joined(separator: "\n")
    }

    static func resolve(_ text: String, root: URL, source: URL? = nil) -> [MessageAttachment] {
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        let document = source?.resolvingSymlinksInPath()
        let parent = document?.deletingLastPathComponent()
        guard base.path != "/" else { return [] }
        let directory = parent.flatMap { $0.path.hasPrefix(base.path + "/") ? $0 : nil } ?? base
        let folder = directory.appendingPathComponent("", isDirectory: true)
        var files = [MessageAttachment]()
        var seen = Set<String>()
        var fence: Substring?
        for line in text.prefix(131072).split(separator: "\n") {
            let trimmed = line.drop(while: \.isWhitespace)
            if let opening = fence {
                if trimmed.hasPrefix(opening), trimmed.dropFirst(opening.count).allSatisfy(\.isWhitespace) {
                    fence = nil
                }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = trimmed.prefix { $0 == trimmed.first }
                continue
            }
            guard line.contains(".") else { continue }
            let string = String(line)
            for match in candidate.matches(in: string, range: NSRange(string.startIndex..., in: string)) {
                guard files.count < 12, seen.count < 64 else { return files }
                guard let range = (1...3).compactMap({ Range(match.range(at: $0), in: string) }).first,
                      let raw = string[range].split(whereSeparator: { $0 == "#" || $0 == "?" }).first,
                      let decoded = String(raw).removingPercentEncoding, decoded.contains(".") else { continue }
                let value = lineNumber.stringByReplacingMatches(in: decoded, range: NSRange(decoded.startIndex..., in: decoded), withTemplate: "")
                let path = value.hasPrefix("file:///") ? String(value.dropFirst(7)) : value
                guard !path.contains(":"), !path.hasPrefix("//"), !path.contains("\0") else { continue }
                let local = URL(fileURLWithPath: path, isDirectory: false, relativeTo: folder).standardizedFileURL
                guard local.path.hasPrefix(base.path + "/"), seen.insert(local.path).inserted else { continue }
                let file = local.resolvingSymlinksInPath()
                guard file.path.hasPrefix(base.path + "/"), file != document,
                      !file.path.dropFirst(base.path.count).contains("/."),
                      !files.contains(where: { $0.path == file.path }),
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                files.append(MessageAttachment.from(path: file.path))
            }
        }
        return files
    }

    static func distinguishNames(_ files: [MessageAttachment], root: String?) -> [MessageAttachment] {
        let groups = Dictionary(grouping: files, by: \.displayName)
        let prefix = root.map { URL(fileURLWithPath: $0).standardizedFileURL.path + "/" }
        return files.map { file in
            guard (groups[file.displayName]?.count ?? 0) > 1 else { return file }
            let label = prefix.flatMap { file.path.hasPrefix($0) ? String(file.path.dropFirst($0.count)) : nil }
            return MessageAttachment(id: file.id, path: file.path, displayName: label ?? file.path, kind: file.kind)
        }
    }
}

struct MarkdownAttachments: View {
    @Environment(AppStore.self) private var store
    let text: String
    let quote: (String) -> Void
    var attached: [MessageAttachment] = []
    var source: URL? = nil
    @State private var links: [MessageAttachment] = []

    private struct Request: Equatable {
        let text: String
        let root: String?
        let worktree: String?
        let source: URL?
    }

    var body: some View {
        let request = Request(text: text, root: store.selectedProject?.rootPath,
                              worktree: store.selectedThread?.worktreePath, source: source)
        let paths = Set(attached.map(\.path))
        let files = attached + links.filter { !paths.contains($0.path) }
        VStack(spacing: 0) {
            if !files.isEmpty { AttachmentStrip(items: MarkdownFiles.distinguishNames(files, root: request.worktree ?? request.root), quote: quote) }
        }
        .task(id: request) {
            links = []
            guard request.text.contains(".") else { return }
            let result = await Task.detached(priority: .utility) { () -> [MessageAttachment] in
                guard let root = RitaRuntimeCore.effectiveWorkingDirectory(
                    projectRoot: request.root, threadWorktreePath: request.worktree
                ), root.hasPrefix("/"), root != "/" else { return [] }
                return MarkdownFiles.resolve(request.text, root: URL(fileURLWithPath: root), source: request.source)
            }.value
            if !Task.isCancelled { links = result }
        }
    }
}
