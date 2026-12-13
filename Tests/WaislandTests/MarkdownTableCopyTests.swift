import AppKit
import XCTest
@testable import Waisland

/// 表格复制按钮（A 案：表头带右侧、精灵左侧，hover 浮出，复制 GFM 原文）。
@MainActor
final class MarkdownTableCopyTests: XCTestCase {
    private let table = """
    | # | 插件 | Stars | 类型 |
    | --- | :-- | ---: | :-: |
    | 1 | zhu/dsh-web-ui | 929 | Web UI |
    | 2 | liustack/modlens | 858 | 视觉、OCR |
    """

    /// 复制的是可再解析的 GFM 原文：粘回去还是同一张表（列数、对齐、内容都不丢）。
    func testCopyContentRoundTripsToSameTable() throws {
        let rendered = MarkdownNSRenderer.render(table, cacheResult: false)
        let entry = try XCTUnwrap(MarkdownCodeBlockMetadata.entries(in: rendered)
            .first { $0.kind == .table })

        let blocks = MarkdownParser.cachedParse(entry.code, cacheResult: false)
        guard case .table(let header, let rows, let aligns) = blocks.first else {
            return XCTFail("复制出来的内容重新解析不成表格：\(entry.code)")
        }
        XCTAssertEqual(header, ["#", "插件", "Stars", "类型"])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[1], ["2", "liustack/modlens", "858", "视觉、OCR"])
        XCTAssertEqual(aligns, [.auto, .leading, .trailing, .center], "对齐没还原：\(aligns)")
    }

    /// 单元格里的竖线要转义，否则粘回去会把列拆坏。
    func testPipeInsideCellIsEscaped() throws {
        let rendered = MarkdownNSRenderer.render(
            "| A | B |\n|---|---|\n| a\\|b | 普通 |", cacheResult: false)
        let entry = try XCTUnwrap(MarkdownCodeBlockMetadata.entries(in: rendered)
            .first { $0.kind == .table })
        XCTAssertTrue(entry.code.contains("a\\|b"), "竖线没转义：\(entry.code)")

        let blocks = MarkdownParser.cachedParse(entry.code, cacheResult: false)
        guard case .table(_, let rows, _) = blocks.first else { return XCTFail("重新解析失败") }
        XCTAssertEqual(rows.first?.count, 2, "转义失效导致列被拆坏：\(rows)")
    }

    /// 公式与加粗按**原文**复制，不落成渲染后的 Unicode 近似。
    func testCopyKeepsSourceMarkupNotRenderedGlyphs() throws {
        let rendered = MarkdownNSRenderer.render(
            "| 维度 | 值 |\n|---|---|\n| KIE | **76–84** $\\approx$ 81 |", cacheResult: false)
        let entry = try XCTUnwrap(MarkdownCodeBlockMetadata.entries(in: rendered)
            .first { $0.kind == .table })
        XCTAssertTrue(entry.code.contains("**76–84**"), "加粗原文丢了：\(entry.code)")
        XCTAssertTrue(entry.code.contains("$\\approx$"), "公式原文丢了：\(entry.code)")
        XCTAssertFalse(entry.code.contains("≈"), "复制到了渲染结果而非原文：\(entry.code)")
    }
}
