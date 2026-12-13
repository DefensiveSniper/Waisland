import AppKit
import XCTest
@testable import Waisland

/// 像素窗(表格 / 代码块)整块装饰的绘制契约。
///
/// AppKit 对大文档是**按批**绘制的:同一次 `draw(_:)` 里会多次「先 drawBackground
/// 再 drawGlyphs」。窗底是整块重填,一旦放进按批调用的 `drawBackground`,后一批的
/// 填充就会盖掉前一批已经画好的字 —— 真机表现是长表格里一条条未渲染的黑带,
/// 双击(触发局部重绘)才恢复。故整块窗体只能在每个绘制周期前置画一次。
@MainActor
final class MarkdownBlockWindowDrawingTests: XCTestCase {
    private func longTable(rows: Int = 12) -> String {
        let body = (0..<rows).map { i in
            "| 行\(i) | 一级校正本征 KIE 约 76-84 (Knapp 2002 测得 81)，严格温度无关 \(i) | "
                + "亚油酸 C11 位 pro-S 碳，氢原子转移至 Fe(III)-OH 辅因子氧原子 | "
                + "催化碱 Asp428 羧酸根氧，特异为 O1 通道 | PDB: 1YGE, 1F8N \(i) |"
        }.joined(separator: "\n")
        return """
        | 维度 | 大豆脂氧合酶 | 甲胺脱氢酶 | 芳香胺脱氢酶 | 醇脱氢酶 |
        |---|---|---|---|---|
        \(body)
        """
    }

    /// 按 `SelectableMarkdownTextView.draw(_:)` 的真实顺序绘制:
    /// 先前置画一次整块窗体,再分批「底→字」。分批不得丢字。
    private func render(_ tv: SelectableMarkdownTextView, chunks: Int) -> NSBitmapImageRep {
        let lm = tv.layoutManager as! MarkdownLayoutManager
        let tc = tv.textContainer!
        let size = tv.bounds.size
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                   pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.cgContext.translateBy(x: 0, y: size.height)      // NSTextView 是 flipped
        ctx.cgContext.scaleBy(x: 1, y: -1)

        lm.drawBlockWindows(dirtyRect: tv.bounds, in: tc, at: .zero)
        let total = lm.numberOfGlyphs
        let step = max(1, total / chunks)
        var start = 0
        while start < total {
            let r = NSRange(location: start, length: min(step, total - start))
            lm.drawBackground(forGlyphRange: r, at: .zero)
            lm.drawGlyphs(forGlyphRange: r, at: .zero)
            start += r.length
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private func makeView(_ raw: String, width: CGFloat) -> SelectableMarkdownTextView {
        let tv = SelectableMarkdownTextView()
        tv.frame = NSRect(x: 0, y: 0, width: width, height: 4000)
        tv.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        tv.textStorage?.setAttributedString(
            MarkdownNSRenderer.render(raw, cacheResult: false, availableWidth: width))
        let lm = tv.layoutManager!
        lm.ensureLayout(for: tv.textContainer!)
        tv.frame = NSRect(x: 0, y: 0, width: width,
                          height: ceil(lm.usedRect(for: tv.textContainer!).height))
        return tv
    }

    /// 分批绘制与一次性绘制必须逐像素等价 —— 丢字即回归。
    private func assertChunkedKeepsInk(_ raw: String, width: CGFloat,
                                       file: StaticString = #filePath, line: UInt = #line) {
        let tv = makeView(raw, width: width)
        let once = render(tv, chunks: 1)
        let chunked = render(tv, chunks: 4)
        var lost = 0, ink = 0
        for y in stride(from: 0, to: Int(tv.bounds.height), by: 2) {
            for x in stride(from: 0, to: Int(width), by: 2) {
                guard let a = once.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      let b = chunked.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if a.redComponent > 0.35 {                    // 文字是浅色
                    ink += 1
                    if b.redComponent < 0.2 { lost += 1 }     // 分批后这里被窗底盖掉了
                }
            }
        }
        XCTAssertGreaterThan(ink, 500, "样张没画出文字,断言失去意义", file: file, line: line)
        XCTAssertEqual(lost, 0, "分批绘制丢字 \(lost)/\(ink) → 整块窗体又被按批重填",
                       file: file, line: line)
    }

    func testLongTableSurvivesChunkedDrawing() {
        assertChunkedKeepsInk(longTable(), width: 700)
    }

    /// 表格的行间距/内边距是**没有字形**的横条。AppKit 滚动时会只标脏这种细条,
    /// 装饰层若按「脏矩形里的 glyph」取范围就会一无所获、整条不画 —— 真机表现同样是黑带。
    /// 这里逐条模拟「只标脏一条无字形横条」,窗底必须照常画出来。
    func testGlyphFreeStripsStillPaintWindowBackground() {
        let width: CGFloat = 700
        let tv = makeView(longTable(), width: width)
        let lm = tv.layoutManager as! MarkdownLayoutManager
        let tc = tv.textContainer!
        let height = tv.bounds.height

        // 表格窗体的纵向范围(窗外的空白本就不该落笔,不在断言范围内)
        let ts = tv.textStorage!
        var box = NSRect.zero
        ts.enumerateAttribute(.mdTableFrame, in: NSRange(location: 0, length: ts.length),
                              options: []) { value, range, _ in
            guard value is MarkdownTableFrameSpec else { return }
            box = lm.tableDecorationRect(forCharacterRange: range, in: tc, at: .zero)
        }
        XCTAssertFalse(box.isEmpty, "没找到表格窗体")

        // 找出窗体内所有无字形横条
        var strips: [NSRect] = []
        var y = box.minY + 2
        while y < box.maxY - 4 {
            let strip = NSRect(x: 0, y: y, width: width, height: 2)
            if lm.glyphRange(forBoundingRect: strip, in: tc).length == 0 {
                strips.append(strip)
            }
            y += 2
        }
        XCTAssertFalse(strips.isEmpty, "样张里没有无字形横条,断言失去意义")

        // 逐条单独绘制,检查窗底是否落笔(位图初始全透明,alpha=0 即没画)
        var unpainted: [CGFloat] = []
        for strip in strips {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                       pixelsWide: Int(width), pixelsHigh: Int(height),
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                       isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0)!
            let ctx = NSGraphicsContext(bitmapImageRep: rep)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.cgContext.translateBy(x: 0, y: height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            ctx.cgContext.clip(to: strip)                 // AppKit 只标脏这一条
            lm.drawBlockWindows(dirtyRect: strip, in: tc, at: .zero)
            NSGraphicsContext.restoreGraphicsState()

            let probeY = Int(strip.midY)
            let painted = stride(from: 40, to: Int(width) - 40, by: 20).contains { x in
                (rep.colorAt(x: x, y: probeY)?.alphaComponent ?? 0) > 0.9
            }
            if !painted { unpainted.append(strip.minY) }
        }
        XCTAssertTrue(unpainted.isEmpty,
                      "这些无字形横条没画窗底(y=\(unpainted.prefix(6))…共 \(unpainted.count) 条) → 黑带")
    }

    func testCodeBlockSurvivesChunkedDrawing() {
        let code = (0..<20).map { "let value\($0) = compute(\($0), scale: 1.5)  // 第 \($0) 行" }
            .joined(separator: "\n")
        assertChunkedKeepsInk("说明：\n\n```swift\n\(code)\n```\n\n结束。", width: 700)
    }

    /// 表格与代码块混排:两类窗体互不覆盖。
    func testMixedBlocksSurviveChunkedDrawing() {
        assertChunkedKeepsInk("""
        先看表：

        \(longTable(rows: 6))

        再看代码：

        ```bash
        curl -fsSL https://example.com/v1/models | jq '.data[].id' | sort | head -20
        echo done
        ```
        """, width: 700)
    }
}
