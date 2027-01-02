import XCTest
@testable import RitaApp

final class MarkdownParserTests: XCTestCase {
    func testLongLiveReplyUsesBoundedUnicodeTail() throws {
        XCTAssertNil(ReplyDocument.liveTail("short"))
        let text = "```diff\n" + String(repeating: "+更新🌍", count: 10_000)
        let preview = try XCTUnwrap(ReplyDocument.liveTail(text))
        XCTAssertLessThanOrEqual(preview.utf8.count, 4100)
        XCTAssertTrue(text.hasSuffix(String(preview.dropFirst(2))))
        XCTAssertFalse(preview.contains("�"))
    }

    func testStreamingTableMatchesFullParseAtEveryCharacter() {
        let parser = MarkdownParser()
        var input = ""
        for c in "标题\n\n名称 | 进度\n--- | ---\n甲 | 完成\n乙 | 等待\n\n下一段\n\n# 结束" {
            input.append(c)
            XCTAssertEqual(parser.blocks(for: input), MarkdownParser().blocks(for: input))
        }
    }

    func testSharedReplyListMarkersAndTaskText() {
        let blocks = MarkdownParser().blocks(for: "- [X] **完成**\n- [ ] 待办\n+ 普通\n12) 继续")
        XCTAssertEqual(blocks.map { $0.listLabel.marker }, ["☑", "☐", "•", "12."])
        XCTAssertEqual(blocks.map { $0.listLabel.body }, ["**完成**", "待办", "普通", "继续"])
    }

    func testWindowsLineEndingsAndNumberedSentence() {
        let input = "1) Run tests. Then review.\n\n| A | B |\n| --- | --- |\n| x | y |\n\n~~~swift\nlet a = 1\n~~~\n尾部"
        let blocks = MarkdownParser().blocks(for: input)
        XCTAssertEqual(blocks.first, .numbered(id: 0, index: "1", text: "Run tests. Then review."))
        let parser = MarkdownParser()
        let windows = input.replacingOccurrences(of: "\n", with: "\r\n")
        XCTAssertEqual(parser.blocks(for: windows), blocks)
        XCTAssertEqual(parser.blocks(for: windows + "\r\n\r\n# 标题"),
                       MarkdownParser().blocks(for: input + "\n\n# 标题"))
    }

    func testExtraTableCellsAreNeverSilentlyDropped() {
        let input = "| A | B |\n| --- | --- |\n| x | y | 不能丢 |"
        XCTAssertEqual(MarkdownParser().blocks(for: input), [.code(id: 0, language: "markdown", code: input)])
    }

    func testMixedListsPreserveInlineFormatting() {
        let blocks = MarkdownParser().blocks(for: "**进度**\n\n+ 已完成\n2) [结果](https://example.com)\n\n后续")
        XCTAssertEqual(blocks, [.paragraph(id: 0, text: "**进度**"), .bullet(id: 1, text: "已完成"),
                                .numbered(id: 2, index: "2", text: "[结果](https://example.com)"),
                                .paragraph(id: 3, text: "后续")])
    }


    func testOversizedSparseTablePreservesSourceWithoutBuildingGrid() {
        let header = String(repeating: "| x ", count: 32) + "|"
        let input = header + "\n|---|---|" + String(repeating: "\n| 1 |", count: 1000)
        let parser = MarkdownParser()
        XCTAssertEqual(parser.blocks(for: input + "\n"), [.code(id: 0, language: "markdown", code: input)])
        let appended = input + "\n| next |"
        XCTAssertEqual(parser.blocks(for: appended), MarkdownParser().blocks(for: appended))
    }

    func testStreamingListLikeTableHeaderAndFinalEscapedPipe() {
        let parser = MarkdownParser()
        var source = ""
        for character in "1. 名称 | 内容\n--- | ---\nx | y\\|" {
            source.append(character)
            XCTAssertEqual(parser.blocks(for: source), MarkdownParser().blocks(for: source))
        }
        XCTAssertEqual(parser.blocks(for: source), [.table(id: 0, headers: ["1. 名称", "内容"], rows: [["x", "y|"]])])
    }

    func testFencePreservesBlankLinesAndIndentedClosingMarker() {
        let parser = MarkdownParser()
        let source = "~~~swift\n\n示例 ~~~\n\n"
        XCTAssertEqual(parser.blocks(for: source), [.code(id: 0, language: "swift", code: "\n示例 ~~~\n\n")])
        XCTAssertEqual(parser.blocks(for: source + "  ~~~~  \n结束"),
                       [.code(id: 0, language: "swift", code: "\n示例 ~~~\n"), .paragraph(id: 1, text: "结束")])
    }

    func testTablePreservesPipes() {
        let blocks = MarkdownParser().blocks(for: "| Key | Value |\n| --- | --- |\n| a\\|b | `x|y` |")
        XCTAssertEqual(blocks, [.table(id: 0, headers: ["Key", "Value"], rows: [["a|b", "`x|y`"]])])
    }

    func testStreamingMatchesFullParseThroughFencesAndReplacements() {
        let parser = MarkdownParser()
        var source = ""
        let fence = String(repeating: "\u{60}", count: 3)
        for character in "# 标题\n\n正文 👩🏻‍💻\n第二行\n- 项目\n1. 列表\n> 引用\n\n\(fence)swift\nlet x = 1\n\n\(fence)\n收尾" {
            source.append(character)
            XCTAssertEqual(parser.blocks(for: source), MarkdownParser().blocks(for: source))
        }
        XCTAssertGreaterThan(parser.stableBytes, 0)
        XCTAssertEqual(parser.blocks(for: "重写"), [.paragraph(id: 0, text: "重写")])
        XCTAssertTrue(parser.blocks(for: "").isEmpty)
    }
}

extension MarkdownParserTests {
    func testMixedReadmePreviewPreservesFencedHTML() {
        let source = """
        <p align="center"><strong>简介</strong></p>
        <a href="https://example.org">下载</a>
        ~~~html
        <h1>示例</h1>
        ~~~
        """
        XCTAssertEqual(MarkdownFiles.previewText(source), "**简介**\n[下载](https://example.org)\n~~~html\n<h1>示例</h1>\n~~~")
    }

    func testLocalAttachmentsRespectDocumentRootAndFences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let source = docs.appendingPathComponent("intro.md")
        for name in ["intro.md", "设计 方案.md", "main.swift", "cover.png", "skip.md"] {
            try Data().write(to: docs.appendingPathComponent(name))
        }
        try FileManager.default.createSymbolicLink(at: docs.appendingPathComponent("outside.md"),
                                                  withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        let input = """
        [文档](设计%20方案.md#标题) `设计 方案.md` main.swift:23:4
        ![图](./cover.png) [外链](https://example.org/skip.md)
        [自己](intro.md) [越界](outside.md)
        ~~~swift
        skip.md
        ~~~
        """
        let items = MarkdownFiles.resolve(input, root: root, source: source)
        XCTAssertEqual(items.map(\.displayName), ["设计 方案.md", "main.swift", "cover.png"])
        XCTAssertEqual(items.map(\.kind), [.markdown, .code, .image])
        XCTAssertEqual(MarkdownFiles.resolve("`docs/设计 方案.md`，docs/main.swift:9", root: root).count, 2)
    }
}
