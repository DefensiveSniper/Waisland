import AppKit
import XCTest
@testable import Waisland

/// 两条检索链路的引用归一。
///
/// 模型自带检索（hosted）在网关不回传 annotations 时只会自己写一条裸域名链接，
/// 客户端检索（Brave/豆包）产出 `[[N]](<url>)`；不归一就会在同一条回复里出现两副样子。
final class CitationNormalizerTests: XCTestCase {
    override func setUp() {
        super.setUp()
        CitationSourceStore.shared.resetForTesting()
    }

    /// 裸域名链接改写成角标，并连带吃掉只包着它的那对括号。
    func testBareHostLinkBecomesBadge() {
        let result = CitationNormalizer.normalize(
            "直接使用对应模型即可。([docs.anthropic.com](https://docs.anthropic.com/en/docs/x))")
        XCTAssertEqual(result.text,
                       "直接使用对应模型即可。[[1]](<https://docs.anthropic.com/en/docs/x>)")
        XCTAssertEqual(result.references.count, 1)
        XCTAssertEqual(result.references[0].host, "docs.anthropic.com")
        XCTAssertEqual(result.references[0].label, "docs.anthropic.com")
    }

    /// 已成型的角标只做重新编号，两条链路混排时编号连续且同源同号。
    func testExistingBadgesAreRenumberedAndDeduped() {
        let result = CitationNormalizer.normalize("""
        甲。[[3]](<https://a.com/x>) 乙。([b.com](https://b.com/y)) 丙。[[3]](<https://a.com/x>)
        """)
        XCTAssertEqual(result.text, """
        甲。[[1]](<https://a.com/x>) 乙。[[2]](<https://b.com/y>) 丙。[[1]](<https://a.com/x>)
        """)
        XCTAssertEqual(result.references.map(\.number), [1, 2])
    }

    /// 有可读文字的普通链接不动——换成数字反而把信息丢了。
    func testDescriptiveLinksAreUntouched() {
        let raw = "详见[参赛队伍页](https://example.com/teams)。"
        XCTAssertEqual(CitationNormalizer.normalize(raw).text, raw)
        XCTAssertTrue(CitationNormalizer.normalize(raw).references.isEmpty)
    }

    /// 代码块与行内代码里的方括号不是链接。
    func testCodeIsNotRewritten() {
        let raw = """
        看这段：

        ```md
        [example.com](https://example.com/a)
        ```

        行内的 `[example.com](https://example.com/a)` 同理。
        """
        XCTAssertEqual(CitationNormalizer.normalize(raw).text, raw)
    }

    /// 渲染后：角标编号不进复制结果，来源行的标题和域名还在。
    @MainActor
    func testRenderedBadgeIsLeftOutOfCopy() {
        let rendered = MarkdownNSRenderer.render(
            "结论。([example.com](https://example.com/a))", cacheResult: false)
        let storage = NSTextStorage(attributedString: rendered)
        let copied = SelectableMarkdownTextView.plainText(
            from: storage, in: NSRange(location: 0, length: rendered.length))
        XCTAssertTrue(copied.hasPrefix("结论。\n"), copied)
        XCTAssertTrue(copied.contains("example.com"), copied)   // 来源列表仍带域名
    }

    /// 连着几个角标落在行尾:每个角标各自一段(复制成 [1][2][3],渲染按出现顺序重编号),且没有哪个被折到两行。
    @MainActor
    func testTrailingBadgesStaySeparateAndUnsplit() {
        let raw = "API Key 填生成的 Bedrock API Key[[3]](<https://a.example/3>)[[7]](<https://a.example/7>)"
            + "[[4]](<https://a.example/4>)；如果要统一分发，可直接作为一条上游写进配置。"
        for width in stride(from: CGFloat(180), through: 420, by: 3) {
            let tv = SelectableMarkdownTextView()
            tv.frame = NSRect(x: 0, y: 0, width: width, height: 10)
            tv.textContainer?.lineFragmentPadding = 0
            tv.textStorage?.setAttributedString(MarkdownNSRenderer.render(raw, availableWidth: width))
            let storage = tv.textStorage!, lm = tv.layoutManager!
            lm.ensureLayout(for: tv.textContainer!)
            var badges: [NSRange] = []
            storage.enumerateAttribute(.mdCitationBadge, in: NSRange(location: 0, length: storage.length)) { v, r, _ in
                if v != nil { badges.append(r) }
            }
            // 正文 3 个 + 来源列表 3 个
            XCTAssertEqual(badges.count, 6, "宽 \(width) 时角标被并成一段")
            for range in badges {
                let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                var line = NSRange()
                lm.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: &line)
                XCTAssertEqual(NSIntersectionRange(glyphs, line), glyphs, "宽 \(width) 时角标被折到两行")
            }
            let copied = SelectableMarkdownTextView.plainText(from: storage, in: NSRange(location: 0, length: storage.length))
            XCTAssertTrue(copied.contains("Key；"), "宽 \(width) 复制结果:\(copied.prefix(80))")
        }
    }

    /// 来源列表 1..13 角标落在行首时，圆角底块左侧不得越界被裁且数字居中。
    @MainActor
    func testFooterCitationBadgesAreNotClippedOnLeft() {
        let links = (1...13).map { "[[ \($0) ]](<https://s\($0).example.com/p\($0)>)".replacingOccurrences(of: " ", with: "") }
        let raw = "结论。" + links.joined()
        let tv = SelectableMarkdownTextView()
        tv.frame = NSRect(x: 0, y: 0, width: 420, height: 10)
        tv.textContainer?.lineFragmentPadding = 0
        tv.textStorage?.setAttributedString(MarkdownNSRenderer.render(raw, cacheResult: false, availableWidth: 420))
        guard let storage = tv.textStorage,
              let lm = tv.layoutManager as? MarkdownLayoutManager,
              let tc = tv.textContainer else {
            return XCTFail("TextKit 文本栈未初始化")
        }
        lm.ensureLayout(for: tc)
        var badgeRanges: [NSRange] = []
        storage.enumerateAttribute(.mdCitationBadge, in: NSRange(location: 0, length: storage.length)) { v, r, _ in
            if v != nil { badgeRanges.append(r) }
        }
        // 正文 13 个 + 末尾来源列表 13 个
        XCTAssertEqual(badgeRanges.count, 26)
        let footerRanges = Array(badgeRanges.suffix(13))
        for (idx, range) in footerRanges.enumerated() {
            let box = lm.citationBadgeRect(forCharacterRange: range, in: tc, at: .zero)
            XCTAssertGreaterThanOrEqual(box.minX, 0, "来源角标 \(idx + 1) 左侧越界: \(box)")
            XCTAssertGreaterThanOrEqual(box.width, MarkdownNSRenderer.citationBadgeSide - 0.1,
                                        "来源角标 \(idx + 1) 宽度不足最小底宽: \(box)")
            // 校验数字字形本身在底块内基本水平居中
            let digitRange = NSRange(location: range.location + 1, length: range.length - 2)
            let digitGlyphs = lm.glyphRange(forCharacterRange: digitRange, actualCharacterRange: nil)
            let digitRect = lm.boundingRect(forGlyphRange: digitGlyphs, in: tc)
            let leftGap = digitRect.minX - box.minX
            let rightGap = box.maxX - digitRect.maxX
            XCTAssertLessThan(abs(leftGap - rightGap), 1.5,
                              "来源角标 \(idx + 1) 数字偏心 left=\(leftGap) right=\(rightGap)")
        }
    }

    /// 正文角标与前字保留呼吸间距,相邻角标底块不重叠,且复制仍不含间距与角标。
    @MainActor
    func testInlineCitationBadgeSpacingAndNonOverlap() {
        let raw = "- 批准一个 client[[1]](<https://a.example/1>)[[2]](<https://b.example/2>) 结束"
        let tv = SelectableMarkdownTextView()
        tv.frame = NSRect(x: 0, y: 0, width: 420, height: 100)
        tv.textContainer?.lineFragmentPadding = 0
        tv.textStorage?.setAttributedString(MarkdownNSRenderer.render(raw, cacheResult: false, availableWidth: 420))
        guard let storage = tv.textStorage,
              let lm = tv.layoutManager as? MarkdownLayoutManager,
              let tc = tv.textContainer else {
            return XCTFail("TextKit 文本栈未初始化")
        }
        lm.ensureLayout(for: tc)
        var bodyBadges: [NSRange] = []
        storage.enumerateAttribute(.mdCitationBadge, in: NSRange(location: 0, length: storage.length)) { v, r, _ in
            if v != nil, bodyBadges.count < 2 { bodyBadges.append(r) }
        }
        XCTAssertEqual(bodyBadges.count, 2)
        let clientEnd = (storage.string as NSString).range(of: "client")
        XCTAssertNotEqual(clientEnd.location, NSNotFound)
        let clientGlyphs = lm.glyphRange(forCharacterRange: clientEnd, actualCharacterRange: nil)
        let clientRect = lm.boundingRect(forGlyphRange: clientGlyphs, in: tc)
        let box1 = lm.citationBadgeRect(forCharacterRange: bodyBadges[0], in: tc, at: .zero)
        let box2 = lm.citationBadgeRect(forCharacterRange: bodyBadges[1], in: tc, at: .zero)
        XCTAssertGreaterThanOrEqual(box1.minX - clientRect.maxX, 2.0, "角标与前字间距过紧: \(box1.minX - clientRect.maxX)")
        XCTAssertGreaterThanOrEqual(box2.minX - box1.maxX, 2.0, "相邻角标底块重叠或过紧: \(box2.minX - box1.maxX)")
        let copied = SelectableMarkdownTextView.plainText(from: storage, in: NSRange(location: 0, length: storage.length))
        XCTAssertTrue(copied.hasPrefix("批准一个 client 结束\n"), copied)
    }

    /// 列表条目内选中同行或跨角标文字时,角标数字不得被段落缩进二次右移。
    @MainActor
    func testCitationBadgePixelsMatchUnderListSelection() {
        let raw = "- 因此这是“Google 认可了这个 app”，而不是“Google 认可了第三方代理”[[1]](<https://a.example/1>)[[2]](<https://b.example/2>)"
        let tv = SelectableMarkdownTextView()
        tv.frame = NSRect(x: 0, y: 0, width: 420, height: 120)
        tv.textContainer?.lineFragmentPadding = 0
        tv.drawsBackground = true
        tv.backgroundColor = NSColor(white: 0.1, alpha: 1)
        tv.textStorage?.setAttributedString(MarkdownNSRenderer.render(raw, cacheResult: false, availableWidth: 420))
        guard let storage = tv.textStorage,
              let lm = tv.layoutManager as? MarkdownLayoutManager,
              let tc = tv.textContainer else {
            return XCTFail("TextKit 文本栈未初始化")
        }
        lm.ensureLayout(for: tc)
        var badges: [NSRange] = []
        storage.enumerateAttribute(.mdCitationBadge, in: NSRange(location: 0, length: storage.length)) { v, r, _ in
            if v != nil, badges.count < 2 { badges.append(r) }
        }
        XCTAssertEqual(badges.count, 2)
        let box1 = lm.citationBadgeRect(forCharacterRange: badges[0], in: tc, at: tv.textContainerOrigin)

        func render(_ selection: NSRange) -> NSBitmapImageRep {
            tv.setSelectedRange(selection)
            let rep = tv.bitmapImageRepForCachingDisplay(in: tv.bounds)!
            tv.cacheDisplay(in: tv.bounds, to: rep)
            return rep
        }

        let unselected = render(NSRange(location: 0, length: 0))
        let sameLineBefore = (storage.string as NSString).range(of: "而不是")
        let selectedBefore = render(sameLineBefore)
        let selectedAcross = render(NSRange(location: sameLineBefore.location,
                                            length: NSMaxRange(badges[1]) - sameLineBefore.location))

        func diffInside(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, rect: NSRect) -> Double {
            let minX = max(0, Int(floor(rect.minX))), maxX = min(a.pixelsWide - 1, Int(ceil(rect.maxX)))
            let minY = max(0, Int(floor(rect.minY))), maxY = min(a.pixelsHigh - 1, Int(ceil(rect.maxY)))
            var sum = 0.0, count = 0
            for y in minY...maxY {
                for x in minX...maxX {
                    guard let ca = a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          let cb = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    sum += abs(ca.redComponent - cb.redComponent)
                        + abs(ca.greenComponent - cb.greenComponent)
                        + abs(ca.blueComponent - cb.blueComponent)
                    count += 1
                }
            }
            return count > 0 ? sum / Double(count) : 1
        }

        XCTAssertLessThan(diffInside(unselected, selectedBefore, rect: box1), 0.02, "同行前置选区导致角标像素偏移")
        XCTAssertLessThan(diffInside(unselected, selectedAcross, rect: box1), 0.05, "跨角标选区导致角标数字偏移")
    }
}
