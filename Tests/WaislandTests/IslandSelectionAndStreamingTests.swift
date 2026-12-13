import AppKit
import SwiftUI
import XCTest
@testable import Waisland

/// 岛前端这一轮修复的回归:选区能取消、代码横滚命中对齐、流式分块与整段渲染等价、
/// 每个懒加载行只渲染一次。
@MainActor
final class IslandSelectionAndStreamingTests: XCTestCase {

    // MARK: - 选区

    private func hostedTranscript(replies: Int = 3, salt: String = "") -> (IslandPanel, [SelectableMarkdownTextView]) {
        _ = NSApplication.shared
        let store = TranscriptStore()
        var msgs: [ChatMessage] = []
        for i in 0..<replies {
            msgs.append(ChatMessage(role: .user, text: "问题 \(i)"))
            let body = (0..<3).map { "\(salt)第\(i)-\($0)段 这是一段较长的中文文本，用来测试折行与选区，宽度变化会影响折行位置。" }
                .joined(separator: "\n\n")
            msgs.append(ChatMessage(role: .assistant, text: body))
        }
        store.replace(with: msgs)
        let host = NSHostingView(rootView: ResponseArea(transcript: store)
            .frame(width: Layout.expandedWidth, height: 900))
        let panel = IslandPanel(contentRect: NSRect(x: 0, y: 0, width: Layout.expandedWidth, height: 900))
        panel.contentView = host
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        var tvs: [SelectableMarkdownTextView] = []
        func walk(_ v: NSView) {
            if let t = v as? SelectableMarkdownTextView, t.textStorage?.length ?? 0 > 20 { tvs.append(t) }
            v.subviews.forEach(walk)
        }
        walk(host)
        return (panel, tvs)
    }

    /// 焦点移到另一条消息:旧选区必须收起(否则两处高亮并存、看起来取消不掉)。
    func testSelectionClearsWhenAnotherMessageTakesFocus() {
        let (panel, tvs) = hostedTranscript()
        XCTAssertGreaterThanOrEqual(tvs.count, 2)
        panel.makeFirstResponder(tvs[0])
        tvs[0].setSelectedRange(NSRange(location: 2, length: 10))
        panel.makeFirstResponder(tvs[1])
        XCTAssertEqual(tvs[0].selectedRange().length, 0)
    }

    /// 点在正文之外(空白处):选区收起,焦点留在原处。
    func testClickOutsideTextCollapsesSelection() {
        let (panel, tvs) = hostedTranscript()
        let tv = tvs[0]
        panel.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: 2, length: 10))
        // 窗口最右侧边缘:不落在任何文本视图上
        let outside = NSPoint(x: Layout.expandedWidth - 2, y: 450)
        XCTAssertFalse(panel.contentView!.hitTest(outside)?.isDescendant(of: tv) ?? false)
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: outside, modifierFlags: [],
                                      timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                      eventNumber: 0, clickCount: 1, pressure: 1)!
        panel.sendEvent(down)
        XCTAssertEqual(tv.selectedRange().length, 0)
    }

    // MARK: - 代码块横滚命中

    func testHitTestFollowsCodeHorizontalScroll() {
        let long = "let veryLongIdentifier = [" + (0..<60).map { "item\($0)" }.joined(separator: ", ") + "]"
        let raw = "```swift\n\(long)\n```"
        let tv = SelectableMarkdownTextView()
        tv.frame = NSRect(x: 0, y: 0, width: 400, height: 10)
        tv.textContainer?.lineFragmentPadding = 0
        tv.textStorage?.setAttributedString(MarkdownNSRenderer.render(raw, availableWidth: 400))
        tv.clampCodeFrames(toAvailable: 400)   // 代码窗按自然宽渲染,真宽由视图钳(同 apply)
        let lm = tv.layoutManager as! MarkdownLayoutManager
        let tc = tv.textContainer!
        lm.ensureLayout(for: tc)

        var spec: MarkdownCodeFrameSpec?
        let storage = tv.textStorage!
        storage.enumerateAttribute(.mdCodeFrame, in: NSRange(location: 0, length: storage.length)) { v, _, stop in
            if let s = v as? MarkdownCodeFrameSpec { spec = s; stop.pointee = true }
        }
        guard let spec, spec.overflow > 0 else { return XCTFail("代码行应超出窗宽") }

        let codeStart = (storage.string as NSString).range(of: "let veryLong").location
        let lineRect = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: codeStart), effectiveRange: nil)
        let point = NSPoint(x: 60, y: lineRect.midY)
        let before = lm.characterIndex(for: point, in: tc, fractionOfDistanceBetweenInsertionPoints: nil)
        _ = spec.setScrollX(120)
        let after = lm.characterIndex(for: point, in: tc, fractionOfDistanceBetweenInsertionPoints: nil)
        XCTAssertGreaterThan(after, before, "横滚后同一点命中的应是更靠右的字符")
        // 只平移一次:等于「不横滚时点在右侧 scrollX 处」
        let viaGlyph = lm.glyphIndex(for: point, in: tc, fractionOfDistanceThroughGlyph: nil)
        _ = spec.setScrollX(0)
        let reference = NSPoint(x: point.x + 120, y: point.y)
        XCTAssertEqual(after, lm.characterIndex(for: reference, in: tc,
                                                fractionOfDistanceBetweenInsertionPoints: nil))
        XCTAssertEqual(viaGlyph, lm.glyphIndex(for: reference, in: tc, fractionOfDistanceThroughGlyph: nil))
        _ = spec.setScrollX(0)
        XCTAssertEqual(lm.characterIndex(for: point, in: tc, fractionOfDistanceBetweenInsertionPoints: nil), before)
    }

    // MARK: - 流式分块

    private func longReply(paragraphs: Int) -> String {
        var parts: [String] = []
        for i in 0..<paragraphs {
            switch i % 5 {
            case 1: parts.append("- 列表项 \(i) 说明\n- 列表项 \(i) 第二条\n\n  续行段落属于上一项")
            case 2: parts.append("1. 有序 \(i)\n\n2. 有序 \(i) 第二项")
            case 3: parts.append("```swift\nlet a = 1\n\nlet b = 2\n```")
            default:
                parts.append("第\(i)段 **加粗** 和 `code` 的中文说明文字，写得长一些让它折行，继续补充更多内容以便测试切块。")
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// 切块渲染与整段渲染逐字一致(块间隔与块内空行同为一个换行)。
    func testChunkedRenderMatchesWholeRender() {
        let raw = longReply(paragraphs: 120)
        let chunks = StreamingTailChunker.chunks(raw)
        XCTAssertGreaterThan(chunks.count, 1)
        let storage = NSTextStorage()
        _ = MarkdownSegmentComposer().update(
            storage: storage, stable: chunks.dropLast().map { .text($0) }, tail: chunks.last!,
            cacheResult: true, width: 600)
        let whole = MarkdownNSRenderer.render(raw, cacheResult: false, availableWidth: 600)
        XCTAssertEqual(storage.string, whole.string)
    }

    /// 切点只落在安全位置:不在围栏内,下一块不以列表项/续行开头。
    func testChunkBoundariesAreSafe() {
        let chunks = StreamingTailChunker.chunks(longReply(paragraphs: 120))
        for chunk in chunks {
            let fences = chunk.components(separatedBy: "\n").filter { $0.hasPrefix("```") }.count
            XCTAssertEqual(fences % 2, 0, "块内围栏必须成对")
            let first = chunk.first!
            XCTAssertFalse(first.isWhitespace)
            XCTAssertFalse(chunk.hasPrefix("- ") || chunk.hasPrefix("2. "))
        }
    }

    /// 文本继续增长时,已切出的块原样不变(否则组合器的前缀缓存失效,退回整段重渲)。
    func testChunksAreStableAsTextGrows() {
        let full = longReply(paragraphs: 150)
        let early = StreamingTailChunker.chunks(String(full.prefix(full.count * 2 / 3)))
        let late = StreamingTailChunker.chunks(full)
        for (a, b) in zip(early.dropLast(), late) { XCTAssertEqual(a, b) }
    }

    /// 含引用角标的回复不切(角标编号与来源列表按渲染单元各算一份)。
    func testCitedReplyIsNotChunked() {
        let raw = longReply(paragraphs: 120) + "\n\n结论见此 ([docs.anthropic.com](https://docs.anthropic.com/x))"
        XCTAssertEqual(StreamingTailChunker.chunks(raw).count, 1)
    }

    // MARK: - 懒加载行只渲染一次

    func testEachRealizedRowRendersOnce() {
        MarkdownNSRenderer.resetRenderCountForTests()
        let (_, tvs) = hostedTranscript(replies: 3, salt: UUID().uuidString)
        XCTAssertEqual(tvs.count, 3)
        XCTAssertEqual(MarkdownNSRenderer.renderCountForTests, 3,
                       "每条回复应只按真实宽渲染一次,不再先按参考宽渲一遍")
    }

    // MARK: - 用户气泡

    // MARK: - 选区高亮不探进邻行

    /// 窗口里按像素对齐后,系统交来的高亮矩形会比行高略高、探进下一行。
    /// 只选第一行的几个字时,第二行同一横向区间不能被涂上高亮(用户实测截图里的「假选区」)。
    func testHighlightRectBleedingIntoNextLineIsIgnored() {
        let raw = "若只做纯文本研究，前三项中的 `computer` 和记忆都可省；若要像 WAI 一样操作个人电脑，`exec`、网络、`computer`、受控文件读写是底座。邮件、日历、代码托管等专用工具属于按需扩展。"
        let width: CGFloat = 607
        let tv = SelectableMarkdownTextView()
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.frame = NSRect(x: 0, y: 0, width: width, height: 10)
        tv.textStorage?.setAttributedString(MarkdownNSRenderer.render(raw, availableWidth: width))
        let lm = tv.layoutManager!, tc = tv.textContainer!
        lm.ensureLayout(for: tc)
        var frags: [NSRect] = []
        var lineChars: [NSRange] = []
        lm.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs)) { r, _, _, g, _ in
            frags.append(r); lineChars.append(lm.characterRange(forGlyphRange: g, actualGlyphRange: nil))
        }
        XCTAssertGreaterThanOrEqual(frags.count, 2)
        let l1 = frags[0], l2 = frags[1]
        let sel = NSRange(location: lineChars[0].location + 9, length: 8)

        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width), pixelsHigh: Int(ceil(l2.maxY)) + 4,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = ctx
        // 翻转成与文本视图一致的坐标(y 向下)
        ctx.cgContext.translateBy(x: 0, y: CGFloat(rep.pixelsHigh)); ctx.cgContext.scaleBy(x: 1, y: -1)
        var bleed = NSRect(x: 140, y: l1.minY, width: 60, height: l1.height + 2)   // 探进下一行 2pt
        lm.fillBackgroundRectArray(&bleed, count: 1, forCharacterRange: sel, color: .red)
        NSGraphicsContext.restoreGraphicsState()

        func painted(_ y: CGFloat) -> Bool {
            // 位图行号自上而下
            let c = rep.colorAt(x: 170, y: Int(y))!
            return c.alphaComponent > 0.5
        }
        XCTAssertTrue(painted(l1.midY), "选中行应有高亮")
        XCTAssertFalse(painted(l2.minY + 1), "下一行不能被涂上高亮")
        XCTAssertFalse(painted(l2.midY), "下一行不能被涂上高亮")
    }
}
