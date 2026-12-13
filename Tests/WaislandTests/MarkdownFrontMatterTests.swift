import XCTest
@testable import Waisland

final class MarkdownFrontMatterTests: XCTestCase {
    func testSplitsFieldsAndBody() throws {
        let text = "---\r\nagent: wai-lint\r\ntitle: \"Swift: 并发\"\r\nrelated:\r\n  - a.md\r\n  - b.md\r\n---\r\n\r\n# 正文\r\n"
        let split = try XCTUnwrap(MarkdownFrontMatter.split(text))
        XCTAssertEqual(split.fields.map(\.key), ["agent", "title", "related"])
        XCTAssertEqual(split.fields[1].value, "Swift: 并发")
        XCTAssertEqual(split.fields[2].value, "- a.md - b.md")
        XCTAssertTrue(split.body.hasPrefix("# 正文"))
    }

    func testNoHeaderOrUnclosedHeaderIsLeftAlone() {
        XCTAssertNil(MarkdownFrontMatter.split("# 标题\n---\n正文"))
        XCTAssertNil(MarkdownFrontMatter.split("---\nagent: x\n正文没有收尾"))
    }
}
