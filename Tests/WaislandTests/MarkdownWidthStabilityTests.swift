import AppKit
import XCTest
@testable import Waisland

/// 渲染宽度必须是**每个视图各自的**,不能进程级共享。
///
/// 岛(窄)与「本轮对话」窗(宽)会同时开着;若两边共享一个"最近实测宽",
/// 每个 SwiftUI 更新周期都会互相改写对方的宽度 → 两窗所有可见消息整段重渲重排,
/// 帧预算被持续打爆,表现为长表格局部内容画不出来。
@MainActor
final class MarkdownWidthStabilityTests: XCTestCase {
    private func table(rows: Int = 8) -> String {
        let body = (0..<rows).map {
            "| 行\($0) | 一级校正本征 KIE 约 76-84，严格温度无关 \($0) | 亚油酸 C11 位 pro-S 碳 | PDB: 1YGE 等 |"
        }.joined(separator: "\n")
        return "| 维度 | 大豆脂氧合酶 | 甲胺脱氢酶 | 醇脱氢酶 |\n|---|---|---|---|\n\(body)"
    }

    /// 两种宽度交替渲染同一段原文:各自定稿后必须都命中缓存,不再重建。
    func testAlternatingWidthsStayCached() {
        let raw = table()
        _ = MarkdownNSRenderer.render(raw, cacheResult: true, availableWidth: 607)
        _ = MarkdownNSRenderer.render(raw, cacheResult: true, availableWidth: 684)

        MarkdownNSRenderer.resetRenderCountForTests()
        for _ in 0..<6 {
            _ = MarkdownNSRenderer.render(raw, cacheResult: true, availableWidth: 607)
            _ = MarkdownNSRenderer.render(raw, cacheResult: true, availableWidth: 684)
        }
        XCTAssertEqual(MarkdownNSRenderer.renderCountForTests, 0,
                       "同一段原文在两种宽度下应各自命中缓存,不该反复重建")
    }

    /// 渲染缓存按宽度分桶:同文不同宽是两份结果,互不覆盖。
    func testRenderCacheIsKeyedByWidth() {
        let raw = table(rows: 3)
        func tableWidth(_ s: NSAttributedString) -> CGFloat {
            var w: CGFloat = 0
            s.enumerateAttribute(NSAttributedString.Key.mdTableFrame,
                                 in: NSRange(location: 0, length: s.length), options: []) { v, _, stop in
                if let spec = v as? MarkdownTableFrameSpec { w = spec.width; stop.pointee = true }
            }
            return w
        }
        let narrow = tableWidth(MarkdownNSRenderer.render(raw, cacheResult: true, availableWidth: 500))
        let wide = tableWidth(MarkdownNSRenderer.render(raw, cacheResult: true, availableWidth: 800))
        XCTAssertGreaterThan(wide, narrow, "宽容器里的表应该更宽")

        // 再取窄的:必须还是窄的那份(没被宽的覆盖)
        let narrowAgain = tableWidth(MarkdownNSRenderer.render(raw, cacheResult: true, availableWidth: 500))
        XCTAssertEqual(narrowAgain, narrow, accuracy: 0.5)
    }
}
