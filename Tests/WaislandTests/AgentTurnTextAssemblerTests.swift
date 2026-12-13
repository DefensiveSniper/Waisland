import XCTest
@testable import Waisland

final class AgentTurnTextAssemblerTests: XCTestCase {
    /// 普通流式增量应连续追加，同一轮的多个 agent message 之间自动插入空行。
    func testAppendsMultipleVisibleSegments() {
        var assembler = AgentTurnTextAssembler()

        XCTAssertEqual(assembler.appendDelta("第一", itemID: "a"), .append("第一"))
        XCTAssertEqual(assembler.appendDelta("段", itemID: "a"), .append("段"))
        XCTAssertEqual(assembler.appendDelta("第二段", itemID: "b"), .append("\n\n第二段"))
    }

    /// 只有省略号的占位段不应上屏，后续实质内容到达时才整体放行。
    func testHoldsEllipsisPlaceholderUntilContentArrives() {
        var assembler = AgentTurnTextAssembler()

        XCTAssertNil(assembler.appendDelta("...", itemID: "a"))
        XCTAssertEqual(assembler.appendDelta("开始处理", itemID: "a"), .append("...开始处理"))
    }

    /// item/completed 文本应覆盖流式原文，使引用 marker 可替换成真实 Markdown 链接。
    func testCompletedTextReplacesStreamedCitationMarker() {
        var assembler = AgentTurnTextAssembler()
        let marker = "\u{E200}cite\u{E202}turn7search0\u{E201}"
        let completed = "结论。[[1]](<https://example.com/source>)"

        XCTAssertEqual(assembler.appendDelta("结论。\(marker)", itemID: "a"),
                       .append("结论。\(marker)"))
        XCTAssertEqual(assembler.complete(itemID: "a", text: completed), .replace(completed))
    }

    /// 较早段落完成态变化时必须整体替换，且保留其后的已显示段落。
    func testCompletedEarlierSegmentPreservesFollowingSegments() {
        var assembler = AgentTurnTextAssembler()
        _ = assembler.appendDelta("第一段", itemID: "a")
        _ = assembler.appendDelta("第二段", itemID: "b")

        XCTAssertEqual(
            assembler.complete(itemID: "a", text: "第一段[[1]](<https://example.com>)"),
            .replace("第一段[[1]](<https://example.com>)\n\n第二段")
        )
    }
}
