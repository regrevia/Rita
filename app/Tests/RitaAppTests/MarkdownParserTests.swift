import XCTest
@testable import RitaApp

final class MarkdownParserTests: XCTestCase {
    func testMixedListsPreserveInlineFormatting() {
        let blocks = MarkdownParser().blocks(for: "**进度**\n\n+ 已完成\n2) [结果](https://example.com)\n\n后续")
        XCTAssertEqual(blocks, [.paragraph(id: 0, text: "**进度**"), .bullet(id: 1, text: "已完成"),
                                .numbered(id: 2, index: "2", text: "[结果](https://example.com)"),
                                .paragraph(id: 3, text: "后续")])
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
