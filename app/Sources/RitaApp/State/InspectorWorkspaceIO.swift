import Foundation
import Darwin

struct GitChangeItem: Identifiable, Hashable {
    let code: String
    let path: String
    var id: String { path }
    var isAdded: Bool { code.contains("A") || code.contains("?") }
}

/// Blocking filesystem and Git work for the inspector, deliberately outside the UI actor.
/// Every operation takes a captured root so switching projects cannot mix source directories.
enum InspectorWorkspaceIO {
    static let ignoredDirectories: Set<String> = [".git", ".build", "node_modules", ".swiftpm", "DerivedData"]

    static func listFiles(root: String, maximum: Int = 250) -> [URL] {
        guard maximum > 0, !Task.isCancelled else { return [] }
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var result: [URL] = []
        result.reserveCapacity(min(maximum, 250))
        for case let url as URL in enumerator {
            if Task.isCancelled { return [] }
            if ignoredDirectories.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                result.append(url)
                if result.count >= maximum { break }
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    static func readFilePreview(url: URL, maximumBytes: Int = 60_000) -> String {
        guard let preview = readTextPreview(url: url, maximumBytes: maximumBytes) else {
            return L10n.pick("二进制文件或暂不支持文本预览（右键可在 Finder 中打开）", "Preview unavailable. Right-click to open in Finder.")
        }
        return preview.text + (preview.truncated ? L10n.pick("\n… 预览已截断", "\n… Preview truncated") : "")
    }

    static func gitDiff(
        root: String,
        path: String,
        maximumLinesForNewFile: Int = 200,
        maximumBytesForNewFile: Int = 60_000
    ) -> String {
        for arguments in [["diff", "--", path], ["diff", "--cached", "--", path]] {
            guard let diff = runGit(arguments, root: root) else { return "" }
            if !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return diff
            }
        }
        // An empty worktree diff can be an unchanged tracked file, not an untracked file.
        guard runGit(["ls-files", "--error-unmatch", "--", path], root: root) == nil else { return "" }
        let url = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(path)
        guard let preview = readTextPreview(
            url: url,
            maximumBytes: maximumBytesForNewFile,
            maximumLines: maximumLinesForNewFile
        ) else { return "" }
        let patch = preview.text.components(separatedBy: .newlines).map { "+\($0)" }.joined(separator: "\n")
        return patch + (preview.truncated ? L10n.pick("\n\n未跟踪文件 Diff 预览已截断", "\n\nUntracked diff truncated") : "")
    }

    private static func readTextPreview(
        url: URL,
        maximumBytes: Int,
        maximumLines: Int? = nil
    ) -> (text: String, truncated: Bool)? {
        guard maximumBytes > 0, maximumLines.map({ $0 > 0 }) ?? true,
              url.isFileURL else { return nil }
        // Opening a FIFO for reading can otherwise block before we can check its type.
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        guard var data = try? handle.read(upToCount: maximumBytes), !data.isEmpty else { return nil }
        let truncatedBytes: Bool
        if data.count == maximumBytes {
            truncatedBytes = (try? handle.read(upToCount: 1))?.isEmpty == false
        } else {
            truncatedBytes = false
        }
        // If the byte cap ends inside a UTF-8 sequence, trim at most its trailing partial scalar.
        for _ in 0..<3 where String(data: data, encoding: .utf8) == nil {
            data.removeLast()
        }
        guard var text = String(data: data, encoding: .utf8) else { return nil }
        var truncated = truncatedBytes
        if let maximumLines {
            let lines = text.components(separatedBy: .newlines)
            if lines.count > maximumLines {
                text = lines.prefix(maximumLines).joined(separator: "\n")
                truncated = true
            }
        }
        return (text, truncated)
    }

    static func gitChanges(root: String) -> [GitChangeItem]? {
        guard let output = runGit(["status", "--porcelain=v1", "-z"], root: root) else { return nil }
        var records = output.split(separator: "\0").makeIterator()
        var items: [GitChangeItem] = []
        while let record = records.next() {
            let code = String(record.prefix(2)).trimmingCharacters(in: .whitespaces)
            // In -z mode the destination comes first, followed by the original name.
            if code.contains("R") || code.contains("C") { _ = records.next() }
            items.append(GitChangeItem(code: code, path: String(record.dropFirst(3))))
        }
        return items
    }

    static func reviewDraft(root: String, path: String) -> String {
        let diff = gitDiff(root: root, path: path)
        let prompt = L10n.pick("请审阅 `\(path)` 的改动", "Review changes to `\(path)`")
        guard !diff.isEmpty else { return prompt }
        return prompt + "\n```diff\n\(diff.prefix(3000))\n```"
    }

    private static func runGit(_ arguments: [String], root: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--literal-pathspecs"] + arguments
        if arguments.first == "diff" {
            process.arguments?.insert(contentsOf: ["--no-ext-diff", "--no-textconv"], at: 2)
        }
        process.currentDirectoryURL = URL(fileURLWithPath: root, isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let isDiff = arguments.first == "diff"
        let limit = isDiff ? 256 * 1024 : 8 * 1024 * 1024
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        let handle = outputPipe.fileHandleForReading
        defer {
            try? handle.close()
            if process.isRunning { process.terminate() }
        }
        var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while !Task.isCancelled {
            if ContinuousClock.now >= deadline {
                return isDiff ? L10n.pick("差异预览超时", "Diff preview timed out") : nil
            }
            let ready = poll(&descriptor, 1, 50)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return nil }
            let count = read(descriptor.fd, &buffer, min(buffer.count, limit + 1 - data.count))
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            if data.count > limit {
                guard isDiff else { return nil }
                data.removeLast()
                for _ in 0..<3 where String(data: data, encoding: .utf8) == nil { data.removeLast() }
                return String(decoding: data, as: UTF8.self) + L10n.pick("\n… 差异预览已截断", "\n… Diff preview truncated")
            }
        }
        while process.isRunning && ContinuousClock.now < deadline && !Task.isCancelled {
            Thread.sleep(forTimeInterval: 0.005)
        }
        guard !process.isRunning, !Task.isCancelled else { return nil }
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
