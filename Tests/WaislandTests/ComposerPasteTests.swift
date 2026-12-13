import XCTest
import AppKit
@testable import Waisland

/// 输入框粘贴口径（bug-record「输入框原格式问题」）：带样式的内容一律降级成纯文本，
/// 用输入框自己的字号/颜色渲染；文件名/URL 类型保持可读（文件与图片仍走附件路径）。
@MainActor
final class ComposerPasteTests: XCTestCase {

    private let baseFont = NSFont.systemFont(ofSize: 15)

    /// 私有粘贴板（**不碰用户系统剪贴板**）：同时放 RTF 与纯文本，模拟从 Word/网页复制。
    private func styledPasteboard(text: String, name: String) throws -> NSPasteboard {
        let styled = NSAttributedString(string: text, attributes: [
            .font: NSFont(name: "Courier", size: 24) ?? NSFont.systemFont(ofSize: 24),
            .foregroundColor: NSColor.red,
        ])
        let rtf = try XCTUnwrap(styled.rtf(from: NSRange(location: 0, length: styled.length),
                                           documentAttributes: [:]))
        let pb = NSPasteboard(name: NSPasteboard.Name(name))
        pb.clearContents()
        pb.setData(rtf, forType: .rtf)
        pb.setString(text, forType: .string)
        return pb
    }

    private func makeTextView() -> SubmittableTextView {
        let tv = SubmittableTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 40))
        tv.isRichText = true                      // 与 GrowingTextView 同款（skill chip 需要）
        tv.font = baseFont
        tv.textColor = .white
        tv.typingAttributes = [.font: baseFont, .foregroundColor: NSColor.white]
        return tv
    }

    /// 富文本粘贴进来只留字，样式一律换成输入框自己的（原先会带来源字体/字号/颜色）。
    func testStyledPasteLandsAsPlainText() throws {
        let tv = makeTextView()
        let pb = try styledPasteboard(text: "红色 Courier 24 的文字", name: "wai-test-styled")

        XCTAssertTrue(tv.readSelection(from: pb), "纯文本表示应当仍可读入")
        let storage = try XCTUnwrap(tv.textStorage)
        XCTAssertEqual(storage.string, "红色 Courier 24 的文字")

        var attrs: [NSAttributedString.Key: Any] = [:]
        if storage.length > 0 { attrs = storage.attributes(at: 0, effectiveRange: nil) }
        XCTAssertEqual(attrs[.font] as? NSFont, baseFont, "字体应是输入框基础字体，而非来源的 Courier 24")
        XCTAssertEqual(attrs[.foregroundColor] as? NSColor, .white, "颜色应是输入框基础色，而非来源的红")
        XCTAssertNil(attrs[.attachment], "不得带进任何附件（否则会以 U+FFFC 混进发给模型的正文）")
    }

    /// 可读类型表：摘掉带样式的那几种，留下纯文本与 URL/文件名（附件路径不受影响）。
    /// 注意 NSTextView 报的是旧类型名（`NSStringPboardType` 等），断言按 rawValue 关键词匹配。
    func testReadableTypesDropStyledButKeepPlainAndFiles() {
        let raw = makeTextView().readablePasteboardTypes.map(\.rawValue)
        for styled in ["rtf", "RTF", "html", "HTML", "NSColor", "font", "ruler"] {
            XCTAssertFalse(raw.contains { $0.contains(styled) }, "带样式类型 \(styled) 不应可读：\(raw)")
        }
        XCTAssertTrue(raw.contains { $0.contains("String") || $0 == NSPasteboard.PasteboardType.string.rawValue },
                      "纯文本必须仍可读：\(raw)")
        XCTAssertTrue(raw.contains { $0.contains("Filenames") || $0.contains("url") || $0.contains("URL") },
                      "文件/URL 类型保持原样——文件与图片仍走附件路径：\(raw)")
    }
}
