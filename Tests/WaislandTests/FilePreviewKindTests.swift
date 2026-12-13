import XCTest
@testable import Waisland

/// 文件预览的分派:Markdown / 代码 / 图片 / PDF / 二进制 / 超大,以及文本读取的编码与行数。
final class FilePreviewKindTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-preview-kind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    @discardableResult
    private func write(_ name: String, _ bytes: [UInt8]) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    @discardableResult
    private func write(_ name: String, text: String) throws -> URL {
        try write(name, Array(text.utf8))
    }

    /// 稀疏文件:只占元数据,不真写 2 MB。
    private func writeSparse(_ name: String, size: Int64) throws -> URL {
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
        return url
    }

    func testMarkdownAndCode() throws {
        XCTAssertEqual(FilePreviewKind.classify(try write("notes.md", text: "# 标题\n")), .markdown)
        XCTAssertEqual(FilePreviewKind.classify(try write("main.swift", text: "let a = 1\n")),
                       .code(language: "swift"))
        XCTAssertEqual(FilePreviewKind.classify(try write("Makefile", text: "all:\n\techo hi\n")),
                       .code(language: "makefile"))
        XCTAssertEqual(FilePreviewKind.classify(try write("notes.txt", text: "hi")),
                       .code(language: "plaintext"))
    }

    func testImageAndPDFGoToQuickLook() throws {
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D]
        XCTAssertEqual(FilePreviewKind.classify(try write("shot.png", png)), .image)
        XCTAssertEqual(FilePreviewKind.classify(try write("paper.pdf", text: "%PDF-1.4\n%%EOF\n")), .pdf)
        XCTAssertEqual(FilePreviewKind.classify(try writeSparse("huge.png", size: 5 * 1024 * 1024)), .image,
                       "大图交给 QuickLook,不套文本的体积上限")
    }

    func testOfficeFormatsClassifyToWebPreview() throws {
        let zipMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
        XCTAssertEqual(FilePreviewKind.classify(try write("report.docx", zipMagic)), .office(.docx))
        XCTAssertEqual(FilePreviewKind.classify(try write("sheet.xlsx", zipMagic)), .office(.xlsx))
        XCTAssertEqual(FilePreviewKind.classify(try write("deck.pptx", zipMagic)), .office(.pptx))
        XCTAssertTrue(FilePreviewKind.office(.pptx).allowsMarquee)
        let overOfficeLimit = FilePreviewKind.officeSizeLimit + 1
        XCTAssertEqual(FilePreviewKind.classify(try writeSparse("huge.pptx", size: overOfficeLimit)), .quickLook)
    }

    func testBinaryDetection() throws {
        XCTAssertEqual(FilePreviewKind.classify(try write("blob.bin", [0x7F, 0x45, 0x4C, 0x46, 0x00, 0x01])),
                       .binary)
        XCTAssertEqual(FilePreviewKind.classify(try write("weird.swift", [0x6C, 0x65, 0x74, 0x00, 0x00])),
                       .binary)
        let utf16: [UInt8] = [0xFF, 0xFE, 0x68, 0x00, 0x69, 0x00]
        XCTAssertEqual(FilePreviewKind.classify(try write("wide.txt", utf16)), .code(language: "plaintext"),
                       "UTF-16 带 BOM 的 NUL 不算二进制")
    }

    func testOversizeText() throws {
        let limit = FilePreviewKind.textSizeLimit
        XCTAssertEqual(FilePreviewKind.classify(try writeSparse("big.log", size: limit + 1)),
                       .tooLarge(bytes: limit + 1))
        XCTAssertEqual(FilePreviewKind.classify(try writeSparse("big.md", size: limit + 1)),
                       .tooLarge(bytes: limit + 1))
        XCTAssertEqual(FilePreviewKind.classify(try writeSparse("edge.txt", size: limit)),
                       .binary, "恰好 2 MB 不算超大;稀疏文件全是 NUL,按二进制")
    }

    func testMissingFile() {
        XCTAssertEqual(FilePreviewKind.classify(dir.appendingPathComponent("nope.swift")), .missing)
    }

    func testDecodeEncodingsAndLineCount() {
        let utf8 = FilePreviewText.decode(Data([0xEF, 0xBB, 0xBF] + Array("a\r\nb\r\n".utf8)))
        XCTAssertEqual(utf8, .init(text: "a\nb\n", encodingName: "UTF-8", lineCount: 2, bom: true, crlf: true))

        let gbk: [UInt8] = [0xC4, 0xE3, 0xBA, 0xC3]   // 「你好」的 GB18030 编码
        XCTAssertEqual(FilePreviewText.decode(Data(gbk))?.text, "你好")
        XCTAssertEqual(FilePreviewText.decode(Data(gbk))?.encodingName, "GB18030")

        let utf16 = FilePreviewText.decode(Data([0xFF, 0xFE, 0x68, 0x00, 0x0A, 0x00, 0x69, 0x00]))
        XCTAssertEqual(utf16, .init(text: "h\ni", encodingName: "UTF-16", lineCount: 2,
                                    encoding: .utf16LittleEndian, bom: true))

        XCTAssertEqual(FilePreviewText.lineCount(""), 0)
        XCTAssertEqual(FilePreviewText.lineCount("one"), 1)
        XCTAssertEqual(FilePreviewText.lineCount("one\n"), 1)
        XCTAssertEqual(FilePreviewText.lineCount("one\n\nthree"), 3)
    }

    /// 编辑器存回去:不改内容时与原文件逐字节相同(编码、BOM、换行都照原样)
    func testEncodeRoundTripsOriginalBytes() {
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let text = "第一行 😀\n第二行\n"
        let samples: [Data] = [
            Data(text.utf8),
            Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8),
            Data([0xFF, 0xFE]) + text.data(using: .utf16LittleEndian)!,
            Data([0xFE, 0xFF]) + text.data(using: .utf16BigEndian)!,
            text.data(using: gb18030)!,
            Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8),
            Data("a\r\nb\nc\r\n".utf8),
        ]
        for data in samples {
            let decoded = FilePreviewText.decode(data)!
            XCTAssertEqual(FilePreviewText.encode(decoded.text, like: decoded), data)
        }
    }

    func testDocumentLoadKeepsDecodedText() throws {
        let url = try write("main.py", text: "print('你好')\n")
        let document = FilePreviewDocument.load(url)
        XCTAssertEqual(document.kind, .code(language: "python"))
        XCTAssertEqual(document.decoded?.text, "print('你好')\n")
        XCTAssertEqual(FileLanguage.forFile(url)?.displayName, "Python")
    }

    func testPreviewWebBridgeParsesPlainAndRangeSelections() {
        let box: [String: Any] = ["x": 10.0, "y": 20.0, "width": 120.0, "height": 16.0]
        let plain = PreviewWebBridge.parseAnchor(["selection": ["text": "hello", "first": box, "last": box]])
        XCTAssertEqual(plain?.target, .text("hello"))
        XCTAssertEqual(plain?.first, CGRect(x: 10, y: 20, width: 120, height: 16))

        let ranged = PreviewWebBridge.parseAnchor([
            "selection": ["text": "def build():", "label": "第 12–15 行", "first": box, "last": box],
        ])
        XCTAssertEqual(ranged?.target, .range(label: "第 12–15 行", text: "def build():"))
        XCTAssertNil(PreviewWebBridge.parseAnchor(["selection": NSNull()]))
    }
}
