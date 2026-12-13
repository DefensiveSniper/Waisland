import AppKit
import XCTest
@testable import Waisland

/// 多 circle 回复合并进单一 NSTextStorage 的组合契约:跨段选择/复制的前提是
/// 整条回复同一个选择域,而流式性能的前提是封板前缀在逐 token 更新中分毫不动。
@MainActor
final class MarkdownSegmentComposerTests: XCTestCase {
    private let width: CGFloat = 400

    @discardableResult
    private func update(_ composer: MarkdownSegmentComposer, _ storage: NSTextStorage,
                        stable: [MarkdownSegmentComposer.Item], tail: String,
                        cacheResult: Bool = false) -> MarkdownSegmentComposer.Update? {
        composer.update(storage: storage, stable: stable, tail: tail,
                        cacheResult: cacheResult, width: width)
    }

    /// 段与尾巴拼进同一 storage,段间由块间距空行分隔 —— 纯文本与 `text` 的 "\n\n" 契约一致。
    func testComposeJoinsSegmentsAndTail() {
        let storage = NSTextStorage()
        let composer = MarkdownSegmentComposer()
        let result = update(composer, storage, stable: [.text("第一段")], tail: "第二段")

        XCTAssertEqual(result?.replacedFrom, 0)
        XCTAssertEqual(result?.stablePrefixChanged, true)
        XCTAssertEqual(storage.string, "第一段\n\n第二段\n")
    }

    /// 逐 token 尾巴更新:替换点必须落在封板前缀之后(前缀排版/选区/按钮存活的前提)。
    func testTailTokenUpdateReplacesOnlyTailRange() {
        let storage = NSTextStorage()
        let composer = MarkdownSegmentComposer()
        update(composer, storage, stable: [.text("第一段")], tail: "第二")
        let prefixLen = ("第一段\n" as NSString).length

        let result = update(composer, storage, stable: [.text("第一段")], tail: "第二段还在写")

        XCTAssertEqual(result?.replacedFrom, prefixLen, "替换从前缀之后的间隔行开始")
        XCTAssertEqual(result?.stablePrefixChanged, false, "前缀没动,按钮不需重建")
        XCTAssertEqual(result?.stablePrefixLength, prefixLen)
        XCTAssertEqual(storage.string, "第一段\n\n第二段还在写\n")
    }

    /// 尾巴封板成段、新尾巴续上:稳定前缀长大,控件按新前缀重建。
    func testSealTransitionGrowsPrefix() {
        let storage = NSTextStorage()
        let composer = MarkdownSegmentComposer()
        update(composer, storage, stable: [.text("先看结论")], tail: "补充说明")

        let result = update(composer, storage,
                            stable: [.text("先看结论"), .text("补充说明")], tail: "第三段开写")

        XCTAssertEqual(result?.stablePrefixChanged, true, "前缀边界后移也要通知控件重建")
        XCTAssertEqual(result?.replacedFrom, ("先看结论\n\n补充说明\n" as NSString).length,
                       "旧尾巴原文封板 → piece 原地复用,只追加新尾巴")
        XCTAssertEqual(result?.stablePrefixLength,
                       ("先看结论\n\n补充说明\n" as NSString).length)
        XCTAssertEqual(storage.string, "先看结论\n\n补充说明\n\n第三段开写\n")
    }

    /// 同输入重复 update 不触碰 storage:历史气泡滚回视口不清用户选区。
    func testNoopWhenUnchanged() {
        let storage = NSTextStorage()
        let composer = MarkdownSegmentComposer()
        update(composer, storage, stable: [.text("一段")], tail: "尾巴", cacheResult: true)

        XCTAssertNil(update(composer, storage, stable: [.text("一段")], tail: "尾巴",
                            cacheResult: true))
    }

    /// 没有表格的正文与宽度无关:改宽只交给 TextKit 重新折行,storage 不动(拖动调宽时不重建浮层)。
    func testWidthChangeWithoutTableKeepsStorage() {
        let storage = NSTextStorage()
        let composer = MarkdownSegmentComposer()
        update(composer, storage, stable: [.text("一段\n\n```\nlet x = 1\n```")], tail: "尾巴")

        let result = composer.update(storage: storage, stable: [.text("一段\n\n```\nlet x = 1\n```")],
                                     tail: "尾巴", cacheResult: false, width: width + 100)

        XCTAssertNil(result)
        XCTAssertEqual(composer.width, width + 100)
    }

    /// 超宽表格按可用宽分列:宽度跨档时从该段起重组。
    func testWidthChangeRecomposesWideTable() {
        let row = "| " + String(repeating: "很长的单元格内容 ", count: 20) + " | 2 |"
        let table = "| 名称 | 数 |\n|---|---|\n" + row
        let storage = NSTextStorage()
        let composer = MarkdownSegmentComposer()
        update(composer, storage, stable: [.text(table)], tail: "")

        let result = composer.update(storage: storage, stable: [.text(table)], tail: "",
                                     cacheResult: true, width: width - 100)

        XCTAssertEqual(result?.replacedFrom, 0)
    }

    /// turn 收尾只翻缓存档位(正文不变):重渲最后一段落缓存,封板前缀仍不动。
    func testCacheFlipRerendersOnlyLastPiece() {
        let storage = NSTextStorage()
        let composer = MarkdownSegmentComposer()
        update(composer, storage, stable: [.text("一段")], tail: "定稿尾巴")

        let result = update(composer, storage, stable: [.text("一段")], tail: "定稿尾巴",
                            cacheResult: true)

        XCTAssertEqual(result?.replacedFrom, ("一段\n" as NSString).length)
        XCTAssertEqual(storage.string, "一段\n\n定稿尾巴\n")
    }

    /// 跨段拖选复制:段间隔行被剔除,只留上一段行尾的单个换行,不多出空行。
    func testCrossSegmentCopySpansCircles() {
        let storage = NSTextStorage()
        let composer = MarkdownSegmentComposer()
        update(composer, storage, stable: [.text("先看结论")], tail: "补充说明", cacheResult: true)

        let copied = SelectableMarkdownTextView.plainText(
            from: storage, in: NSRange(location: 0, length: storage.length))

        XCTAssertEqual(storage.string, "先看结论\n\n补充说明\n", "间隔行仍在文本流里撑排版")
        XCTAssertEqual(copied, "先看结论\n补充说明\n", "复制只带正文换行,间隔行剔除")
    }

    /// 封板前缀里的用户选区在逐 token 尾巴更新中存活(单一选择域修复的核心承诺:
    /// 之前分视图方案里流式一动选区就没了,合并后前缀编辑点之前的选区原地保留)。
    func testPrefixSelectionSurvivesTailUpdates() {
        let tv = SelectableMarkdownTextView()
        tv.frame = NSRect(x: 0, y: 0, width: width, height: 0)
        tv.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        let composer = MarkdownSegmentComposer()
        guard let storage = tv.textStorage else { return XCTFail("TextKit 文本栈未初始化") }
        _ = composer.update(storage: storage, stable: [.text("先看结论")], tail: "补充",
                            cacheResult: false, width: width)
        let selection = NSRange(location: 1, length: 3)
        tv.setSelectedRange(selection)

        _ = composer.update(storage: storage, stable: [.text("先看结论")], tail: "补充说明继续写",
                            cacheResult: false, width: width)

        XCTAssertEqual(tv.selectedRange(), selection, "前缀选区不被尾巴替换清掉")
    }

    /// 流式中控件只认封板前缀:尾巴里的代码块不建按钮(字符范围会随替换漂移),
    /// 定稿后全量扫出。
    func testStreamingButtonsBoundToStablePrefix() {
        let tv = SelectableMarkdownTextView()
        tv.frame = NSRect(x: 0, y: 0, width: width, height: 0)
        tv.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        let composer = MarkdownSegmentComposer()
        guard let storage = tv.textStorage else { return XCTFail("TextKit 文本栈未初始化") }
        let sealedCode = "```swift\nlet a = 1\n```"
        let result = composer.update(storage: storage, stable: [.text(sealedCode)],
                                     tail: "```\nstill streaming", cacheResult: false,
                                     width: width)

        tv.refreshCodeCopyButtons(enabled: true, upTo: result?.stablePrefixLength ?? 0)
        XCTAssertEqual(tv.codeCopyButtonCount, 1, "只有封板段的代码块有按钮")

        tv.refreshCodeCopyButtons(enabled: true)
        XCTAssertEqual(tv.codeCopyButtonCount, 2, "定稿后尾段代码块的按钮补齐")
    }
}
