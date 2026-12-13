import AppKit
import XCTest
@testable import Waisland

@MainActor
final class PathSlugTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-pathslug-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func touch(_ rel: String) -> URL {
        let url = tempDir.appendingPathComponent(rel)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data())
        return url
    }

    private func mkdir(_ rel: String) -> URL {
        let url = tempDir.appendingPathComponent(rel, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testScannerMatchesGluedChineseAndPunctuation() {
        let dir = mkdir("mac-helper-migration-backup-20261110")
        let md = touch("README.md")
        let cjk = touch("测试报告")

        let glued = "\(dir.path)这个目录是存在的目的是什么？"
        let gluedMatches = PathSlugScanner.matches(in: glued)
        XCTAssertEqual(gluedMatches.map(\.text), [dir.path])
        XCTAssertEqual(gluedMatches.map(\.url), [dir.standardizedFileURL])

        let surrounded = "看看\(md.path)怎么样，顺便看\(md.path)，请看。"
        let surroundedMatches = PathSlugScanner.matches(in: surrounded)
        XCTAssertEqual(surroundedMatches.map(\.text), [md.path, md.path])

        let cjkGlued = "\(cjk.path)帮我看下"
        let cjkMatches = PathSlugScanner.matches(in: cjkGlued)
        XCTAssertEqual(cjkMatches.map(\.text), [cjk.path])
        XCTAssertEqual(cjkMatches.map(\.url), [cjk.standardizedFileURL])
    }

    func testScannerIgnoresURLsAndNonExistentSiblings() {
        _ = mkdir("mac-helper")
        let urlText = "https://example.com\(tempDir.path)/mac-helper 和 file://\(tempDir.path)/mac-helper"
        XCTAssertTrue(PathSlugScanner.matches(in: urlText).isEmpty)

        let missingAscii = "\(tempDir.path)/mac-helper-nonexistent"
        XCTAssertTrue(PathSlugScanner.matches(in: missingAscii).isEmpty)

        let missingCjk = "\(tempDir.path)/不存在的中文文件"
        XCTAssertTrue(PathSlugScanner.matches(in: missingCjk).isEmpty)
    }

    func testIconMappingCoversTypesAndSymbolsExist() {
        let folder = mkdir("docs-folder")
        let cases: [(url: URL, dir: Bool?, expected: String)] = [
            (folder, true, "folder"),
            (URL(fileURLWithPath: "/tmp/notes.md"), false, "doc.text"),
            (URL(fileURLWithPath: "/tmp/paper.pdf"), false, "doc.text.image"),
            (URL(fileURLWithPath: "/tmp/spec.docx"), false, "doc.richtext"),
            (URL(fileURLWithPath: "/tmp/legacy.doc"), false, "doc.richtext"),
            (URL(fileURLWithPath: "/tmp/sheet.xlsx"), false, "tablecells"),
            (URL(fileURLWithPath: "/tmp/data.csv"), false, "tablecells"),
            (URL(fileURLWithPath: "/tmp/slides.pptx"), false, "play.rectangle"),
            (URL(fileURLWithPath: "/tmp/readme.txt"), false, "doc.plaintext"),
            (URL(fileURLWithPath: "/tmp/main.swift"), false, "chevron.left.forwardslash.chevron.right"),
            (URL(fileURLWithPath: "/tmp/run.sh"), false, "terminal"),
            (URL(fileURLWithPath: "/tmp/config.json"), false, "curlybraces"),
            (URL(fileURLWithPath: "/tmp/index.html"), false, "globe"),
            (URL(fileURLWithPath: "/tmp/pic.png"), false, "photo"),
            (URL(fileURLWithPath: "/tmp/clip.mp4"), false, "film"),
            (URL(fileURLWithPath: "/tmp/voice.mp3"), false, "waveform"),
            (URL(fileURLWithPath: "/tmp/archive.zip"), false, "doc.zipper"),
            (URL(fileURLWithPath: "/tmp/cache.sqlite"), false, "cylinder"),
            (URL(fileURLWithPath: "/Applications/WAI.app"), false, "macwindow"),
            (URL(fileURLWithPath: "/tmp/unknown.binxyz"), false, "doc"),
        ]
        for item in cases {
            let symbol = PathSlugIcon.symbol(for: item.url, isDirectory: item.dir)
            XCTAssertEqual(symbol, item.expected, "file: \(item.url.lastPathComponent)")
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
                            "SF Symbol \(symbol) missing")
        }
    }

    func testVisibleSlugRangeStripsDirectoryAndTrailingSlash() {
        func visible(_ s: String) -> String {
            let r = SelectableMarkdownTextView.visibleSlugRange(in: s)
            return (s as NSString).substring(with: r)
        }
        XCTAssertEqual(visible(".agents/"), ".agents")
        XCTAssertEqual(visible("/a/b/dir/"), "dir")
        XCTAssertEqual(visible("a/b/c.swift:12"), "c.swift:12")
        XCTAssertEqual(visible("README.md"), "README.md")
    }

    func testUserBubbleDecoratesGluedPathWithIconAndCopiesOriginal() {
        let dir = mkdir("mac-helper-migration-backup-20261110")
        let original = "\(dir.path)这个目录是存在的目的是什么？"
        let storage = NSTextStorage(string: original, attributes: [.font: NSFont.systemFont(ofSize: 13)])
        TextSlugs.decorate(storage)

        let slugURL = storage.attribute(.mdPathSlug, at: 0, effectiveRange: nil) as? URL
        XCTAssertEqual(slugURL, dir.standardizedFileURL)
        let attachment = storage.attribute(.attachment, at: 0, effectiveRange: nil) as? PathSlugIconAttachment
        XCTAssertEqual(attachment?.symbol, "folder")

        let copied = SelectableMarkdownTextView.plainText(from: storage, in: NSRange(location: 0, length: storage.length))
        XCTAssertEqual(copied, original)
        XCTAssertFalse(copied.contains("\u{FFFC}"))
    }

    func testAssistantReplyStreamingWithPathSlugKeepsComposerInSyncAndRevertsCleanly() {
        let dir = mkdir("sub-dir")
        let pdf = touch("sub-dir/report.pdf")
        let panel = RightPanelModel()
        let router = TranscriptLinkRouter(baseDirectories: [tempDir], panel: panel)

        let tv = SelectableMarkdownTextView()
        let composer = MarkdownSegmentComposer()
        tv.onStorageLengthChanged = { [weak composer] edits in
            composer?.applyLengthEdits(edits)
        }
        tv.linkRouter = router
        guard let storage = tv.textStorage else { return XCTFail("missing storage") }

        let stableText = "查看 `sub-dir/` 和 `\(pdf.lastPathComponent)`。"
        let tail1 = "正在读取"
        _ = composer.update(storage: storage, stable: [.text(stableText)], tail: tail1,
                            cacheResult: false, width: 520, typography: .desktop)
        tv.refreshPathSlugs()

        XCTAssertNotNil(storage.attribute(.attachment, at: storage.string.utf16.distance(from: storage.string.startIndex, to: storage.string.range(of: "sub-dir/")!.lowerBound) - 1, effectiveRange: nil) as? PathSlugIconAttachment)

        let copiedBefore = SelectableMarkdownTextView.plainText(from: storage, in: NSRange(location: 0, length: storage.length))
        XCTAssertTrue(copiedBefore.contains("sub-dir/"))
        XCTAssertFalse(copiedBefore.contains("\u{FFFC}"))

        // 流式尾巴追加后，前缀内的路径图标占位符不应破坏段长定位
        let tail2 = "正在读取并整理结果"
        let update2 = composer.update(storage: storage, stable: [.text(stableText)], tail: tail2,
                                      cacheResult: false, width: 520, typography: .desktop)
        XCTAssertNotNil(update2)
        tv.refreshPathSlugs()
        let copiedAfter = SelectableMarkdownTextView.plainText(from: storage, in: NSRange(location: 0, length: storage.length))
        XCTAssertTrue(copiedAfter.contains("sub-dir/"))
        XCTAssertTrue(copiedAfter.contains(tail2))
        XCTAssertFalse(copiedAfter.contains("\u{FFFC}"))

        // 摘掉 router 时应干净退回普通行内代码并恢复原长度
        let lenWithIcons = storage.length
        tv.linkRouter = nil
        XCTAssertLessThan(storage.length, lenWithIcons)
        let copiedReverted = SelectableMarkdownTextView.plainText(from: storage, in: NSRange(location: 0, length: storage.length))
        XCTAssertEqual(copiedReverted, copiedAfter)
    }
}
