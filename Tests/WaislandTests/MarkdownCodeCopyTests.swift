import AppKit
import XCTest
@testable import Waisland

@MainActor
final class MarkdownCodeCopyTests: XCTestCase {
    /// 验证复制元数据只保存 fenced code 正文，不包含语言、围栏或渲染附加换行。
    func testRendererPreservesExactCodeCopyPayloads() {
        let raw = """
        正文
        ```swift
        let value = 42

        print(value)
        ```
        ```json
        {"ok":true}
        ```
        """

        let rendered = MarkdownNSRenderer.render(raw)
        let payloads = MarkdownCodeBlockMetadata.entries(in: rendered).map(\.code)

        XCTAssertEqual(payloads, ["let value = 42\n\nprint(value)", "{\"ok\":true}"])
    }

    /// 验证剪贴板入口只写代码正文，并完全替换此前内容。
    func testClipboardWritesOnlyCodeContent() {
        let pasteboard = NSPasteboard(name: .init("wai-markdown-code-copy-\(UUID().uuidString)"))
        pasteboard.setString("旧内容", forType: .string)

        XCTAssertTrue(MarkdownCodeClipboard.write("line 1\nline 2", to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "line 1\nline 2")
    }

    /// 窗头是 26px 定高占位行(B3 精灵窗标):进文本流但复制剔除,拖选只带走代码。
    func testTitleRowExcludedFromCopiedText() {
        let rendered = MarkdownNSRenderer.render("```swift\nlet a = 1\nlet b = 2\n```",
                                                 cacheResult: false)
        let storage = NSTextStorage(attributedString: rendered)
        let copied = SelectableMarkdownTextView.plainText(
            from: storage, in: NSRange(location: 0, length: rendered.length))

        XCTAssertEqual(rendered.string, "\nlet a = 1\nlet b = 2\n")   // 首个 \n = 窗头占位行
        XCTAssertEqual(copied, "let a = 1\nlet b = 2\n")
        XCTAssertNotNil(rendered.attribute(.mdCodeTitleRow, at: 0, effectiveRange: nil))
        XCTAssertEqual(MarkdownCodeBlockMetadata.entries(in: rendered).first?.language, "swift")
    }
}
