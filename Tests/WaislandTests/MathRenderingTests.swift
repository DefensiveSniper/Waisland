import AppKit
import XCTest
@testable import Waisland

/// 行内公式渲染:LaTeX 子集 → Unicode 文本流(留在同一选择域里)。
@MainActor
final class MathRenderingTests: XCTestCase {
    private func rendered(_ raw: String) -> NSAttributedString {
        MarkdownNSRenderer.render(raw, cacheResult: false)
    }

    /// 常见符号、希腊字母、上下标都要出字形,且不再残留 `$` 与反斜杠命令。
    func testCommonMathRendersToUnicode() {
        let text = rendered("一级 KIE $\\approx$ 76-84，$\\Delta E_a \\approx 0$，$\\alpha$-二级效应。").string
        XCTAssertTrue(text.contains("≈"), "\\approx 应渲染成 ≈：\(text)")
        XCTAssertTrue(text.contains("Δ"), "\\Delta 应渲染成 Δ：\(text)")
        XCTAssertTrue(text.contains("α"), "\\alpha 应渲染成 α：\(text)")
        XCTAssertFalse(text.contains("$"), "定界符不该留在正文里：\(text)")
        XCTAssertFalse(text.contains("\\"), "命令不该以反斜杠形式留下：\(text)")
    }

    /// 复制时还原成原始 LaTeX(渲染是 Unicode 近似,粘出去要能再编辑)。
    func testCopyRestoresLatexSource() {
        let s = rendered("温度依赖 $\\Delta E_a \\approx 1\\text{-}2$ kcal/mol")
        let storage = NSTextStorage(attributedString: s)
        let copied = SelectableMarkdownTextView.plainText(
            from: storage, in: NSRange(location: 0, length: s.length))
        XCTAssertTrue(copied.contains("$\\Delta E_a \\approx 1\\text{-}2$"),
                      "复制应还原 LaTeX 源码：\(copied)")
    }

    /// 价格不是公式:`$5` / `$1,234.00` 必须原样留着。
    func testCurrencyIsNotTreatedAsMath() {
        let text = rendered("套餐 $5 起，年费 $1,234.00。").string
        XCTAssertTrue(text.contains("$5"), "价格被误当公式：\(text)")
        XCTAssertTrue(text.contains("$1,234.00"), "价格被误当公式：\(text)")
    }
}
