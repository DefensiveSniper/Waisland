import XCTest
import AppKit
import CoreText
@testable import Waisland

/// 知识库资料抽取:PDF 文本层直取、扫描页(无文本层)与图片走 Vision OCR。
final class WikiExtractTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("wiki-extract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// 一页带文本层的 PDF + 一页只有位图(模拟扫描件)。
    private func makePDF() throws -> URL {
        let url = dir.appendingPathComponent("doc.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        drawText("Gateway limit is 373k tokens per request", in: ctx, at: CGPoint(x: 72, y: 700))
        ctx.endPDFPage()
        ctx.beginPDFPage(nil)
        let image = try XCTUnwrap(renderTextImage("Scanned page about timeouts"))
        ctx.draw(image, in: CGRect(x: 72, y: 600, width: 468, height: 80))
        ctx.endPDFPage()
        ctx.closePDF()
        return url
    }

    private func drawText(_ text: String, in ctx: CGContext, at point: CGPoint) {
        let attr = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 18)])
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textPosition = point
        CTLineDraw(line, ctx)
    }

    private func renderTextImage(_ text: String) -> CGImage? {
        let size = NSSize(width: 1170, height: 200)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        (text as NSString).draw(at: NSPoint(x: 20, y: 70),
                                withAttributes: [.font: NSFont.systemFont(ofSize: 64),
                                                 .foregroundColor: NSColor.black])
        image.unlockFocus()
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    func testPDFTextLayerAndScannedPage() async throws {
        let url = try makePDF()
        let result = await WikiBridge.extract(path: url.path, maxPages: 200)
        XCTAssertEqual(result["ok"] as? Bool, true)
        let pages = try XCTUnwrap(result["pages"] as? [String])
        XCTAssertEqual(pages.count, 2)
        XCTAssertTrue(pages[0].contains("373k"), pages[0])
        XCTAssertEqual(result["ocr_pages"] as? [Int], [2])
        XCTAssertTrue(pages[1].lowercased().contains("timeouts"), pages[1])
    }

    func testPageLimit() async throws {
        let url = try makePDF()
        let result = await WikiBridge.extract(path: url.path, maxPages: 1)
        XCTAssertEqual(result["ok"] as? Bool, false)
    }

    func testImageOCR() async throws {
        let cg = try XCTUnwrap(renderTextImage("Knowledge base inbox"))
        let rep = NSBitmapImageRep(cgImage: cg)
        let url = dir.appendingPathComponent("shot.png")
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        let result = await WikiBridge.extract(path: url.path, maxPages: 200)
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertTrue((result["text"] as? String ?? "").lowercased().contains("inbox"))
    }

    func testExtractEndpointPathScope() {
        XCTAssertTrue(WikiBridge.isAllowedExtractPath(WikiBridge.root + "/inbox/raw/a.pdf"))
        XCTAssertFalse(WikiBridge.isAllowedExtractPath("/etc/passwd"))
        XCTAssertFalse(WikiBridge.isAllowedExtractPath(WikiBridge.root + "/../secrets.pdf"))
    }
}
