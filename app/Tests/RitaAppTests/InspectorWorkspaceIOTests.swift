import Foundation
import XCTest
@testable import RitaApp

final class InspectorWorkspaceIOTests: XCTestCase {
    func testFileEnumerationSkipsBuildArtifactsAndHonorsLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-inspector-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appendingPathComponent("Sources/a.swift"))
        try Data("b".utf8).write(to: root.appendingPathComponent("Sources/b.swift"))
        try Data("ignored".utf8).write(to: root.appendingPathComponent("node_modules/pkg/index.js"))

        XCTAssertTrue(InspectorWorkspaceIO.listFiles(root: root.path, maximum: 0).isEmpty)
        let files = InspectorWorkspaceIO.listFiles(root: root.path, maximum: 8)
        XCTAssertEqual(files.map(\.lastPathComponent), ["a.swift", "b.swift"])
    }

    func testPreviewSkipsNamedPipeWithoutWaitingForWriter() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard mkfifo(url.path, 0o600) == 0 else { return XCTFail("mkfifo") }
        defer { try? FileManager.default.removeItem(at: url) }
        let preview = InspectorWorkspaceIO.readFilePreview(url: url)
        XCTAssertEqual(preview, InspectorWorkspaceIO.readFilePreview(url: url.appendingPathExtension("missing")))
    }

    func testByteLimitedPreviewDoesNotSplitUnicodeScalar() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rita-unicode-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(String(repeating: "你", count: 100).utf8).write(to: url)
        let result = InspectorWorkspaceIO.readFilePreview(url: url, maximumBytes: 11)
        XCTAssertEqual(result, L10n.pick("你你你\n… 预览已截断", "你你你\n… Preview truncated"), "Eleven bytes yield three complete scalars plus a truncation marker")
    }

    func testUntrackedDiffHonorsLineAndByteLimits() throws {
        let root = try makeInspectorGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("large.txt")
        let text = (1...100).map { "line-\($0)" }.joined(separator: "\n")
        try Data(text.utf8).write(to: url)

        let lineLimited = InspectorWorkspaceIO.gitDiff(
            root: root.path,
            path: "large.txt",
            maximumLinesForNewFile: 3
        )
        XCTAssertEqual(lineLimited, L10n.pick("+line-1\n+line-2\n+line-3\n\n未跟踪文件 Diff 预览已截断", "+line-1\n+line-2\n+line-3\n\nUntracked diff truncated"))

        let longText = String(repeating: "长", count: 500)
        try Data(longText.utf8).write(to: url)
        let byteLimited = InspectorWorkspaceIO.gitDiff(
            root: root.path,
            path: "large.txt",
            maximumBytesForNewFile: 16
        )
        XCTAssertLessThan(byteLimited.utf8.count, 64)
        XCTAssertTrue(byteLimited.hasPrefix("+长长长长长"))
        XCTAssertFalse(byteLimited.contains(longText))
        XCTAssertTrue(byteLimited.hasSuffix(L10n.pick("未跟踪文件 Diff 预览已截断", "Untracked diff truncated")))
    }

    func testTrackedFileUsesGitDiffInsteadOfWholeFileFallback() throws {
        let root = try makeInspectorGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("staged.txt")
        try Data((1...500).map { "staged line \($0)\n" }.joined().utf8).write(to: url)
        let add = Process()
        add.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        add.arguments = ["add", "--", "staged.txt"]
        add.currentDirectoryURL = root
        try add.run()
        add.waitUntilExit()
        XCTAssertEqual(add.terminationStatus, 0)

        let diff = InspectorWorkspaceIO.gitDiff(root: root.path, path: "staged.txt")
        XCTAssertTrue(diff.contains("new file mode"))
        XCTAssertFalse(diff == "+staged line 1", "暂存文件不能被误当成未跟踪整文件预览")

        try Data(String(repeating: "大文件", count: 200_000).utf8).write(to: url)
        let bounded = InspectorWorkspaceIO.gitDiff(root: root.path, path: "staged.txt")
        XCTAssertLessThan(bounded.utf8.count, 256 * 1024 + 80)
        XCTAssertTrue(bounded.hasSuffix(L10n.pick("差异预览已截断", "Diff preview truncated")))
        XCTAssertFalse(bounded.contains("�"))
    }

    func testDraftUsesOnlyRequestedFileWithLiteralPath() throws {
        let root = try makeInspectorGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = " 变更 [1].txt "
        try Data("requested".utf8).write(to: root.appendingPathComponent(target))
        try Data("unrelated".utf8).write(to: root.appendingPathComponent(" 变更 1.txt "))
        let changes = try XCTUnwrap(InspectorWorkspaceIO.gitChanges(root: root.path))
        XCTAssertTrue(changes.contains { $0.path == target })
        let draft = InspectorWorkspaceIO.reviewDraft(root: root.path, path: target)
        XCTAssertTrue(draft.contains("+requested"))
        XCTAssertFalse(draft.contains("unrelated"))
    }

    func testGitStatusFailureIsDistinctFromCleanRepository() throws {
        let root = try makeInspectorGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(InspectorWorkspaceIO.gitChanges(root: root.path), [])
        XCTAssertNil(InspectorWorkspaceIO.gitChanges(root: root.appendingPathComponent("missing").path))
    }

    private func makeInspectorGitRepository() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rita-diff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["init", "--quiet"]
        process.currentDirectoryURL = root
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return root
    }
}
