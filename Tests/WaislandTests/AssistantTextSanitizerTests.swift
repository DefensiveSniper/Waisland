import XCTest
@testable import Waisland

final class AssistantTextSanitizerTests: XCTestCase {
    /// 完整 cite 标记应整体消失，正文与 Markdown 样式字符保持原位。
    func testRemovesCompleteCitationMarkers() {
        let raw = "**结论**。\u{E200}cite\u{E202}turn2view0\u{E201} 下一句。"

        XCTAssertEqual(AssistantTextSanitizer.displayText(raw), "**结论**。 下一句。")
    }

    /// 一个 cite 中可包含多个引用 ID，连续出现的多个 cite 也必须全部移除。
    func testRemovesMultipleCitationReferences() {
        let raw = "内容\u{E200}cite\u{E202}turn7search0\u{E202}turn7search1\u{E201}" +
            "补充\u{E200}cite\u{E202}turn6view0\u{E201}"

        XCTAssertEqual(AssistantTextSanitizer.displayText(raw), "内容补充")
    }

    /// 流式输出可能停在 cite 前缀或正文中间，半截标记不能短暂显示为乱码。
    func testHidesIncompleteStreamingCitation() {
        XCTAssertEqual(AssistantTextSanitizer.displayText("正文\u{E200}ci"), "正文")
        XCTAssertEqual(AssistantTextSanitizer.displayText("正文\u{E200}cite\u{E202}turn0search0"), "正文")
    }

    /// 普通 Markdown 链接和不属于 cite 协议的私有区字符必须保持不变。
    func testPreservesRegularLinksAndUnrelatedPrivateUseText() {
        let raw = "[GitHub](https://github.com/example/repo?utm_source=openai) \u{E200}note"

        XCTAssertEqual(AssistantTextSanitizer.displayText(raw), raw)
    }

    /// 完成态引用 Markdown 应渲染成可点的角标徽章（正文一处 + 来源列表一处），
    /// 复制出去仍是 `[1]` 这种可读写法。
    func testCompletedCitationMarkdownRendersClickableLink() {
        let url = URL(string: "https://example.com/source?q=grok")!
        let rendered = MarkdownNSRenderer.render("结论。[[1]](<\(url.absoluteString)>)")
        var links: [URL] = []
        var badges = 0

        rendered.enumerateAttributes(
            in: NSRange(location: 0, length: rendered.length)
        ) { attrs, _, _ in
            if let link = attrs[.link] as? URL { links.append(link) }
            if attrs[.mdCitationBadge] != nil { badges += 1 }
        }

        XCTAssertEqual(badges, 2)                       // 正文角标 + 来源行的角标
        XCTAssertEqual(Set(links), [url])
        let storage = NSTextStorage(attributedString: rendered)
        let copied = SelectableMarkdownTextView.plainText(
            from: storage, in: NSRange(location: 0, length: rendered.length))
        XCTAssertTrue(copied.hasPrefix("结论。\n"), copied)
    }
}
