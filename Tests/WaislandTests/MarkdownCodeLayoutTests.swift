import AppKit
import XCTest
@testable import Waisland

/// 代码块的三条硬约束:围栏按 CommonMark 剥缩进、正文吸附到终端网格、超宽不折行改横滚。
@MainActor
final class MarkdownCodeLayoutTests: XCTestCase {

    private func codeBlocks(_ raw: String) -> [(language: String?, code: String)] {
        MarkdownParser.parse(raw).compactMap {
            if case .code(let lang, let code) = $0 { return (lang, code) }
            return nil
        }
    }

    // MARK: 围栏剥缩进(CommonMark: 开栏缩进 N 列 → 每行剥至多 N 列)

    /// 嵌在列表项里的围栏带着容器缩进,不剥就整块不顶格。
    func testFenceInsideListIsDedented() {
        let raw = """
        1. **模型输出了什么**
           - 一段 JSON：
             ```json
             {
               "name": "get_weather"
             }
             ```
        """
        XCTAssertEqual(codeBlocks(raw).first?.code, "{\n  \"name\": \"get_weather\"\n}")
    }

    /// 内容行缩进浅于开栏时全剥,不能把正文字符也吃掉。
    func testDedentStopsAtContentAndKeepsDeeperIndent() {
        let raw = "  ```\n      deep\n one\nflush\n  ```"
        XCTAssertEqual(codeBlocks(raw).first?.code, "    deep\none\nflush")
    }

    // MARK: 终端网格(ASCII 图靠它对齐)

    /// 每个字形都必须落在 ASCII 单元宽的整数倍上 —— 这正是 ASCII 图对齐的充要条件。
    /// 不做吸附时中文实测只有 1.6 格,同列竖线会逐行漂移。
    func testEveryGlyphLandsOnTheMonospaceGrid() {
        let font = MarkdownTableStyle.codeFontNS
        let cell = MonoGrid.cellWidth(font)
        let line = "用户 (User) | 大模型 (LLM) ->| 真实天气服务"
        let attributed = MonoGrid.attributed(line, font: font,
                                             attributes: [.font: font])

        let storage = NSTextStorage(attributedString: attributed)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 100_000, height: 100_000))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)

        for glyph in 0..<layout.numberOfGlyphs {
            let x = layout.location(forGlyphAt: glyph).x
            let cells = (x / cell).rounded()
            XCTAssertEqual(x, cells * cell, accuracy: 0.05,
                           "字形 \(glyph) 落在 \(x / cell) 格上,没吸附到整格")
        }
    }

    /// 只有中文之后还要对齐列的文本才吸附:框线图、中文后跟 `|` 或连续空格的多行;
    /// 行尾中文注释、中文提示词按自然宽排,不把汉字撑开。
    func testGridOnlyWhenColumnsFollowWideText() {
        XCTAssertTrue(MonoGrid.needsGrid("┌──┐\n│ 图 │\n└──┘"))
        XCTAssertTrue(MonoGrid.needsGrid("+------+------+\n| 名称 | 状态 |\n| 甲 | 乙 |"))
        XCTAssertTrue(MonoGrid.needsGrid("名称    状态\n调度器  运行"))
        XCTAssertFalse(MonoGrid.needsGrid("x = 1  # 计数\ny = 2  # 总数"))
        XCTAssertFalse(MonoGrid.needsGrid("请先只读检查定时任务。\n\n目标与要求：\n1. 保持兼容。"))
        XCTAssertFalse(MonoGrid.needsGrid("let a  = 1\nlet bb = 2"))
    }

    // MARK: 不折行 + 横滚

    /// 代码段一律 byClipping:折行会毁掉 ASCII 图的列,超宽改走窗内横滚。
    func testCodeParagraphDoesNotWrap() {
        let rendered = MarkdownNSRenderer.render("```text\n" + String(repeating: "x", count: 400) + "\n```",
                                                 availableWidth: 600)
        var sawCode = false
        rendered.enumerateAttribute(.mdCodeFrame, in: NSRange(location: 0, length: rendered.length),
                                    options: []) { value, range, _ in
            guard value is MarkdownCodeFrameSpec, range.length > 1 else { return }
            let style = rendered.attribute(.paragraphStyle, at: range.location + range.length - 1,
                                           effectiveRange: nil) as? NSParagraphStyle
            XCTAssertEqual(style?.lineBreakMode, .byClipping)
            sawCode = true
        }
        XCTAssertTrue(sawCode)
    }

    /// 滚轮横滚的命中测试:窗内命中、窗右外与块外都不命中(坐标系口径一错就整块滚不动)。
    func testScrollableCodeFrameHitTesting() {
        let tv = SelectableMarkdownTextView()
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        tv.textContainer?.containerSize = NSSize(width: 600, height: 10_000)
        tv.textStorage?.setAttributedString(
            MarkdownNSRenderer.render("```text\n" + String(repeating: "x", count: 400) + "\n```",
                                      cacheResult: false, availableWidth: 600))
        tv.clampCodeFrames(toAvailable: 600)   // 窗宽在视图里按容器宽收

        guard let lm = tv.layoutManager as? MarkdownLayoutManager,
              let tc = tv.textContainer,
              let storage = tv.textStorage,
              let spec = storage.attribute(.mdCodeFrame, at: 0, effectiveRange: nil)
                  as? MarkdownCodeFrameSpec else {
            return XCTFail("缺 MarkdownLayoutManager / mdCodeFrame spec")
        }
        lm.ensureLayout(for: tc)
        XCTAssertGreaterThan(spec.overflow, 0)

        let origin = tv.textContainerOrigin
        let band = lm.boundingRect(forGlyphRange: lm.glyphRange(for: tc), in: tc)
            .offsetBy(dx: origin.x, dy: origin.y)
        XCTAssertNotNil(lm.scrollableFrame(at: NSPoint(x: origin.x + 20, y: band.midY),
                                               in: tc, at: origin))
        XCTAssertNil(lm.scrollableFrame(at: NSPoint(x: origin.x + spec.width + 40, y: band.midY),
                                            in: tc, at: origin))
        XCTAssertNil(lm.scrollableFrame(at: NSPoint(x: origin.x + 20, y: band.maxY + 200),
                                            in: tc, at: origin))
    }

    /// 列多的表装不下时:各列保底宽排开(词不被拦腰截断),右侧列排在容器外,
    /// 窗内可横滚;滚到最右后点窗右侧,命中的是末列的字。
    func testWideTableScrollsInsteadOfWrappingPerCharacter() {
        let tv = SelectableMarkdownTextView()
        tv.textContainerInset = .zero
        tv.frame = NSRect(x: 0, y: 0, width: 360, height: 400)
        tv.textContainer?.containerSize = NSSize(width: 360, height: 10_000)
        let markdown = """
            | id | 导出名 | 来源 | 路径 | 用途 | 第三方依赖 | 运行状态 |
            |---|---|---|---|---|---|---|
            | announcement-bar | AnnouncementBar | free | uiarc-free/components | 站点顶部公告条 | lucide, motion | 末列终点 |
            """
        tv.textStorage?.setAttributedString(
            MarkdownNSRenderer.render(markdown, cacheResult: false, availableWidth: 360))
        tv.clampCodeFrames(toAvailable: 360)

        guard let lm = tv.layoutManager as? MarkdownLayoutManager, let tc = tv.textContainer,
              let storage = tv.textStorage,
              let spec = storage.attribute(.mdScrollFrame, at: 0, effectiveRange: nil)
                  as? MarkdownTableFrameSpec else {
            return XCTFail("缺表格的横滚 spec")
        }
        lm.ensureLayout(for: tc)
        XCTAssertGreaterThan(spec.overflow, 0)
        XCTAssertLessThanOrEqual(spec.width, 360)

        let text = storage.string as NSString
        // 词不被拦腰截断:整个 id 落在同一行
        let id = text.range(of: "announcement-bar")
        var line = NSRange()
        _ = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: id.location), effectiveRange: &line)
        XCTAssertTrue(NSLocationInRange(lm.glyphIndexForCharacter(at: NSMaxRange(id) - 1), line),
                      "announcement-bar 被折成了两行")
        // 末列排在容器外
        let last = text.range(of: "末列终点")
        let lastRect = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: last, actualCharacterRange: nil),
                                       in: tc)
        XCTAssertGreaterThan(lastRect.minX, 360)

        // 滚到最右:末列移进窗内,点它命中的就是它
        spec.setScrollX(spec.overflow)
        let shown = lm.displayedRect(lastRect, forCharacterAt: last.location, origin: .zero)
        XCTAssertFalse(shown.isEmpty)
        XCTAssertLessThanOrEqual(shown.maxX, spec.width + 1)
        let hit = lm.characterIndex(for: NSPoint(x: shown.midX, y: shown.midY), in: tc,
                                    fractionOfDistanceBetweenInsertionPoints: nil)
        XCTAssertTrue(NSLocationInRange(hit, last), "滚到最右后点末列,命中了第 \(hit) 个字符")
    }

    /// 单元格里的行内代码按等宽字体量列宽:`string`、`onReorder` 整词落在一行。
    func testInlineCodeCellsAreMeasuredInTheirOwnFont() {
        let tv = SelectableMarkdownTextView()
        tv.textContainerInset = .zero
        tv.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        tv.textContainer?.containerSize = NSSize(width: 600, height: 10_000)
        let markdown = """
            | 字段 | 类型 | 说明 |
            |---|---|---|
            | `onReorder` | `string` | 唯一标识项 |
            | `title` | `string` | 主标题 |
            """
        tv.textStorage?.setAttributedString(
            MarkdownNSRenderer.render(markdown, cacheResult: false, availableWidth: 600))
        guard let lm = tv.layoutManager, let storage = tv.textStorage else { return XCTFail() }
        lm.ensureLayout(for: tv.textContainer!)
        let text = storage.string as NSString
        for word in ["onReorder", "string", "title"] {
            let r = text.range(of: word)
            var line = NSRange()
            _ = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: r.location), effectiveRange: &line)
            XCTAssertTrue(NSLocationInRange(lm.glyphIndexForCharacter(at: NSMaxRange(r) - 1), line),
                          "\(word) 被折成了两行")
        }
    }

    /// 超宽块给出可滚量并把位移钳在 [0, overflow];装得下的块滚不动。
    func testScrollOffsetIsClampedToOverflow() {
        let wide = MarkdownCodeFrameSpec(width: 200, language: nil, contentWidth: 900)
        XCTAssertEqual(wide.overflow, 900 - wide.viewportWidth, accuracy: 0.01)
        XCTAssertTrue(wide.setScrollX(10_000))
        XCTAssertEqual(wide.scrollX, wide.overflow, accuracy: 0.01)
        XCTAssertFalse(wide.setScrollX(10_000))
        XCTAssertTrue(wide.setScrollX(-50))
        XCTAssertEqual(wide.scrollX, 0, accuracy: 0.01)

        let narrow = MarkdownCodeFrameSpec(width: 200, language: nil, contentWidth: 40)
        XCTAssertEqual(narrow.overflow, 0, accuracy: 0.01)
        XCTAssertFalse(narrow.setScrollX(120))
    }
}
