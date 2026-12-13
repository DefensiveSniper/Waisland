import AppKit
import XCTest
@testable import Waisland

@MainActor
final class MarkdownHTMLTests: XCTestCase {
    // MARK: - 文件标签 HTML 渲染（MarkdownHTMLRenderer）

    func testCenteredParagraphAndImagesAvoidNestedParagraph() {
        let md = """
        <p align="center">
          <img src="docs/banner.svg" alt="dsh-purge" width="720">
        </p>
        """
        let html = MarkdownHTMLRenderer.renderBody(md)
        XCTAssertTrue(html.contains("<p align=\"center\">"))
        XCTAssertTrue(html.contains("<img src=\"docs/banner.svg\" alt=\"dsh-purge\" width=\"720\">"))
        XCTAssertFalse(html.contains("<p><img"))
    }

    func testHeadingLinksBadgesAndDetailsRender() {
        let md = """
        <h1 align="center">标题</h1>

        <p align="center">
          <a href="https://github.com/org/repo"><img src="https://img.shields.io/badge/test-1-blue" alt="GitHub stars"></a>
          <br>
          <a href="README.md">English</a> | <a href="README.zh-CN.md">中文</a>
        </p>

        <details>
        <summary><strong>给 AI 助手</strong></summary>

        **Bold** and `code`

        ```sh
        echo hi
        ```

        </details>

        ![清洗](docs/preview/dock-clean.png)
        """
        let html = MarkdownHTMLRenderer.renderBody(md)
        XCTAssertTrue(html.contains("<h1 align=\"center\">标题</h1>"))
        XCTAssertTrue(html.contains("<a href=\"https://github.com/org/repo\"><img src=\"https://img.shields.io/badge/test-1-blue\" alt=\"GitHub stars\"></a>"))
        XCTAssertTrue(html.contains("<a href=\"README.md\">English</a> | <a href=\"README.zh-CN.md\">中文</a>"))
        XCTAssertTrue(html.contains("<details>"))
        XCTAssertTrue(html.contains("<summary><strong>给 AI 助手</strong></summary>"))
        XCTAssertTrue(html.contains("<strong>Bold</strong>"))
        XCTAssertTrue(html.contains("<code>code</code>"))
        XCTAssertTrue(html.contains("<pre><code class=\"language-sh\">echo hi</code></pre>"))
        XCTAssertTrue(html.contains("<img src=\"docs/preview/dock-clean.png\" alt=\"清洗\">"))
    }

    func testNonHTMLAngleBracketsAreEscapedNotDropped() {
        let md = "命令 /rules list | use <id> 与 `profiles/<web|desktop>`"
        let html = MarkdownHTMLRenderer.renderBody(md)
        XCTAssertTrue(html.contains("&lt;id&gt;"))
        XCTAssertTrue(html.contains("<code>profiles/&lt;web|desktop&gt;</code>"))
    }

    func testDangerousHTMLAndScriptsAreSanitized() {
        let md = """
        <!-- secret -->
        <script>alert(1)</script>
        <img src="x" onerror="alert(1)" alt="ok">
        <a href="javascript:alert(1)">bad</a>
        """
        let html = MarkdownHTMLRenderer.renderBody(md)
        XCTAssertFalse(html.contains("secret"))
        XCTAssertFalse(html.contains("<script"))
        XCTAssertFalse(html.contains("alert(1)"))
        XCTAssertFalse(html.contains("onerror"))
        XCTAssertFalse(html.contains("javascript:"))
        XCTAssertTrue(html.contains("<img src=\"x\" alt=\"ok\">"))
    }

    // MARK: - 会话/Wiki 原生 Markdown 渲染（MarkdownParser + MathInline）

    func testNativeMarkdownRewritesAttributedHTMLWithoutRawTags() {
        let md = """
        <p align="center"><a href="https://example.com"><img src="x" alt="GitHub stars"></a></p>

        <h1 align="center">标题</h1>

        <p align="center">
          <a href="README.md">English</a> | <a href="README.zh-CN.md">中文</a>
        </p>

        <a id="sponsor"></a>
        <!-- comment -->
        """
        let blocks = MarkdownParser.parse(md)
        XCTAssertTrue(blocks.contains {
            if case .heading(level: 1, text: "标题") = $0 { return true }
            return false
        })

        let rendered = MarkdownNSRenderer.render(md, cacheResult: false)
        let text = rendered.string
        XCTAssertTrue(text.contains("GitHub stars"))
        XCTAssertTrue(text.contains("English | 中文"))
        XCTAssertFalse(text.contains("<p"))
        XCTAssertFalse(text.contains("<a"))
        XCTAssertFalse(text.contains("<img"))
        XCTAssertFalse(text.contains("<h1"))
        XCTAssertFalse(text.contains("comment"))

        var links: [String] = []
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length), options: []) { val, _, _ in
            if let url = val as? URL { links.append(url.absoluteString) }
        }
        XCTAssertTrue(links.contains("https://example.com"))
    }

    func testNativeMarkdownPreservesNonHTMLAngleBrackets() {
        let md = "用法：use <id>，且 a < b"
        let text = MarkdownNSRenderer.render(md, cacheResult: false).string
        XCTAssertTrue(text.contains("<id>"))
        XCTAssertTrue(text.contains("a < b"))
    }
}
