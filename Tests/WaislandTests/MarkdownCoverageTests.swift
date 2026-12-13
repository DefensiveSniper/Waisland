import AppKit
import XCTest
@testable import Waisland

/// 常见 Markdown 形态的覆盖回归。
/// 这些都是模型实际会写、而早期渲染器漏掉的写法(审计一轮后逐条补齐)。
@MainActor
final class MarkdownCoverageTests: XCTestCase {
    private func text(_ raw: String) -> String {
        MarkdownNSRenderer.render(raw, cacheResult: false).string
    }

    /// 行内代码里的美元符不是公式定界符 —— 公式提取必须让开代码段。
    func testCodeSpanProtectsDollarSigns() {
        let t = text("变量 `$PATH` 与 `$HOME`")
        XCTAssertTrue(t.contains("$PATH") && t.contains("$HOME"), "代码段里的 $ 被当成公式吃了：\(t)")
    }

    /// 常见行内 HTML 转成等价排版,不显示成标签。
    func testInlineHTMLIsRewritten() {
        let t = text("按 <kbd>⌘C</kbd>，水 H<sub>2</sub>O，<b>粗</b> <i>斜</i>")
        XCTAssertFalse(t.contains("<"), "残留 HTML 标签：\(t)")
        XCTAssertTrue(t.contains("H2O"), "下标内容丢了：\(t)")
    }

    /// `<br>` 不能破坏 Markdown 的强调判定。
    ///
    /// U+2028 不被解析器当空白 → 闭合的 `**` 前是标点(如 `)`)、后是非空白时,
    /// flanking 规则判定失败,整段加粗不成立(数字/汉字结尾的才侥幸生效)。
    /// 故 `<br>` 先落成真换行 + 标记,解析完再还原成行内换行符。
    func testBoldSurvivesLineBreakTag() {
        let s = MarkdownNSRenderer.render(
            "| A | B |\n|---|---|\n| **极高 (首选推荐)**<br>活性位由局部残基 | **中等 (Medium)**<br>x |",
            cacheResult: false)
        var bold = false
        s.enumerateAttribute(.font, in: NSRange(location: 0, length: s.length), options: []) { v, _, _ in
            if let f = v as? NSFont, f.fontDescriptor.symbolicTraits.contains(.bold) { bold = true }
        }
        XCTAssertTrue(bold, "括号结尾的加粗被 <br> 破坏了：\(s.string)")
        XCTAssertFalse(s.string.contains("**"), "残留星号：\(s.string)")
        XCTAssertTrue(s.string.contains("\u{2028}"), "<br> 应还原成行内换行：\(s.string)")
        XCTAssertFalse(s.string.contains("\u{E002}"), "残留还原标记：\(s.string)")
    }

    // MARK: 代码围栏

    private func codeBlocks(_ raw: String) -> [(language: String?, code: String)] {
        MarkdownParser.parse(raw).compactMap {
            if case .code(let language, let code) = $0 { return (language, code) }
            return nil
        }
    }

    /// markdown 块里直接再套三个反引号的代码块(带语言名的与不带的都有),整份仍是一个块,内层原样保留。
    func testNestedFencesInsideMarkdownBlockStayOneBlock() {
        let raw = """
            下面是草稿：

            ```markdown
            ### 现象描述
            返回：
            ```json
            { "code": 429 }
            ```
            ### 定位结果
            ```
            - Follow style/role-play instructions only when they do not conflict.
            ```
            ### 建议
            调整这一行。
            ```

            需要我再改吗？
            """
        let blocks = codeBlocks(raw)
        XCTAssertEqual(blocks.count, 1, "被拆成了 \(blocks.count) 块")
        XCTAssertEqual(blocks.first?.language, "markdown")
        XCTAssertTrue(blocks.first?.code.contains("```json") == true)
        XCTAssertTrue(blocks.first?.code.hasSuffix("调整这一行。") == true)
        XCTAssertTrue(text(raw).contains("需要我再改吗"), "块后的正文丢了")
    }

    /// markdown 块之后另起的 ```bash 块是独立的一块,不并进前面的 markdown 块。
    func testCodeBlockAfterMarkdownBlockStaysSeparate() {
        let blocks = codeBlocks("```markdown\n# 标题\n```\n\n然后运行：\n\n```bash\nnpm test\n```")
        XCTAssertEqual(blocks.map(\.language), ["markdown", "bash"])
    }

    /// 收栏不能带语言名;四个反引号的外层围栏能包住三个反引号的内层。
    func testClosingFenceRulesFollowCommonMark() {
        let inner = codeBlocks("```\na\n```json\nb\n```")
        XCTAssertEqual(inner.count, 1)
        XCTAssertEqual(inner.first?.code, "a\n```json\nb")
        let quad = codeBlocks("````markdown\n```swift\nlet x = 1\n```\n````")
        XCTAssertEqual(quad.count, 1)
        XCTAssertEqual(quad.first?.code, "```swift\nlet x = 1\n```")
    }
}
