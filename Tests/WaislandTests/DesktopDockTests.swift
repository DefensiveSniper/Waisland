import XCTest
import AppKit
@testable import Waisland

/// 主窗口右侧面板停靠:会话里链接与路径的去处、宽度夹取、栅栏在宽版的显示。
@MainActor
final class DesktopDockTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-dock-tests-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("tools"), withIntermediateDirectories: true)
        for name in ["tools/ww-smoke.py", "Package.swift", "README", "page.html"] {
            try Data("x".utf8).write(to: root.appendingPathComponent(name))
        }
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func file(_ name: String) -> URL { root.appendingPathComponent(name).standardizedFileURL }

    // MARK: - 链接分类

    func testLinkClassification() {
        let bases = [root!]
        let web = URL(string: "https://example.com/a")!
        XCTAssertEqual(TranscriptLinkRouter.target(forLink: web, bases: bases), .web(web))
        XCTAssertEqual(TranscriptLinkRouter.target(forLink: URL(string: "HTTP://example.com")!, bases: bases),
                       .web(URL(string: "HTTP://example.com")!))
        XCTAssertNil(TranscriptLinkRouter.target(forLink: URL(string: "mailto:a@b.c")!, bases: bases),
                     "别的协议交还系统")

        XCTAssertEqual(TranscriptLinkRouter.target(forLink: file("tools/ww-smoke.py"), bases: bases),
                       .file(file("tools/ww-smoke.py")))
        XCTAssertEqual(TranscriptLinkRouter.target(forLink: file("page.html"), bases: bases),
                       .web(file("page.html")), "本地 HTML 进浏览器")
        XCTAssertEqual(TranscriptLinkRouter.target(forLink: URL(string: "tools/ww-smoke.py")!, bases: bases),
                       .file(file("tools/ww-smoke.py")), "Markdown 里的相对链接按工作目录解析,不当网址")
        XCTAssertEqual(TranscriptLinkRouter.target(forLink: URL(string: "tools/ww-smoke.py#L12")!, bases: bases),
                       .file(file("tools/ww-smoke.py")))
        XCTAssertEqual(TranscriptLinkRouter.target(forLink: "tools/ww-smoke.py", bases: bases),
                       .file(file("tools/ww-smoke.py")), "拼不成 URL 的原串也认")
        XCTAssertNil(TranscriptLinkRouter.target(forLink: file("missing.py"), bases: bases))
        XCTAssertEqual(TranscriptLinkRouter.target(forLink: root.appendingPathComponent("tools"), bases: bases),
                       .file(root.appendingPathComponent("tools").standardizedFileURL), "文件夹开成文件标签浏览")
    }

    func testInlineCodeMustLookLikeAnExistingPath() {
        let bases = [root!]
        func target(_ code: String) -> RightPanelTab.Kind? {
            TranscriptLinkRouter.target(forInlineCode: code, bases: bases)
        }
        XCTAssertEqual(target("tools/ww-smoke.py"), .file(file("tools/ww-smoke.py")))
        XCTAssertEqual(target("tools/ww-smoke.py:42"), .file(file("tools/ww-smoke.py")), "带行号也认")
        XCTAssertEqual(target("./tools/../Package.swift"), .file(file("Package.swift")))
        XCTAssertEqual(target("Package.swift"), .file(file("Package.swift")), "带扩展名的文件名不算裸词")
        XCTAssertEqual(target(file("tools/ww-smoke.py").path), .file(file("tools/ww-smoke.py")), "绝对路径")
        XCTAssertEqual(target("page.html"), .web(file("page.html")))

        XCTAssertNil(target("README"), "裸词即便有同名文件也不算")
        XCTAssertNil(target("tools"), "裸词")
        XCTAssertEqual(target("tools/"), .file(root.appendingPathComponent("tools/").standardizedFileURL),
                       "文件夹也认,开成文件标签")
        XCTAssertNil(target("tools/missing.py"), "文件不存在")
        XCTAssertNil(target("git commit -m x"), "命令")
        XCTAssertNil(target("https://example.com/a.py"), "行内代码里的网址不当路径")
        XCTAssertNil(target("chat.isBusy"), "像属性访问、又没有这个文件")
        XCTAssertNil(target(""))
    }

    func testTildePathResolvesUnderHome() throws {
        let fm = FileManager.default
        let dir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/wai-dock-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let note = dir.appendingPathComponent("note.md")
        try Data("# x".utf8).write(to: note)
        let tilde = "~/" + String(note.path.dropFirst(fm.homeDirectoryForCurrentUser.path.count + 1))

        XCTAssertEqual(TranscriptLinkRouter.target(forInlineCode: tilde, bases: []), .file(note.standardizedFileURL))
        XCTAssertEqual(TranscriptLinkRouter.target(forLink: URL(string: tilde)!, bases: []),
                       .file(note.standardizedFileURL))
    }

    func testRelativePathsTryCwdThenHome() throws {
        let cwd = root.appendingPathComponent("tools").path
        let bases = TranscriptLinkRouter.baseDirectories(cwd: cwd, home: root)
        XCTAssertEqual(bases.map(\.standardizedFileURL.path), [file("tools").path, root.standardizedFileURL.path],
                       "按会话 cwd、主目录排,重复的只留一个")
        XCTAssertEqual(TranscriptLinkRouter.target(forInlineCode: "ww-smoke.py", bases: bases),
                       .file(file("tools/ww-smoke.py")), "先找会话 cwd")
        XCTAssertEqual(TranscriptLinkRouter.target(forInlineCode: "tools/ww-smoke.py", bases: bases),
                       .file(file("tools/ww-smoke.py")), "cwd 下没有就退到主目录")

        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(TranscriptLinkRouter.baseDirectories(cwd: nil, home: home), [home])
    }

    func testRouterOpensIntoPanelAndExpandsIt() {
        let panel = RightPanelModel()
        panel.isCollapsed = true
        let router = TranscriptLinkRouter(baseDirectories: [root], panel: panel)

        XCTAssertFalse(router.openLink(URL(string: "mailto:a@b.c")!))
        XCTAssertTrue(panel.isCollapsed, "没接手的链接不动面板")
        XCTAssertTrue(router.openInlineCode("tools/ww-smoke.py"))
        XCTAssertFalse(panel.isCollapsed)
        XCTAssertEqual(panel.selectedTab?.kind, .file(file("tools/ww-smoke.py")))

        let textView = SelectableMarkdownTextView()
        textView.linkRouter = router
        textView.clicked(onLink: URL(string: "https://example.com")!, at: 0)
        XCTAssertEqual(panel.selectedTab?.kind, .web(URL(string: "https://example.com")!),
                       "主窗口里点链接进内置浏览器")
        XCTAssertEqual(panel.tabs.count, 2)
    }

    func testInlineCodeIsMarkedWithoutChangingVisibleText() {
        let raw = "看一眼 `tools/ww-smoke.py` 再说 dock-inline-\(UUID().uuidString)"
        let rendered = MarkdownNSRenderer.render(raw, cacheResult: false)
        let full = NSRange(location: 0, length: rendered.length)
        var marked: [String] = []
        rendered.enumerateAttribute(.mdInlineCode, in: full) { value, range, _ in
            if value != nil { marked.append((rendered.string as NSString).substring(with: range)) }
        }
        XCTAssertEqual(marked, ["tools/ww-smoke.py"])
        XCTAssertTrue(rendered.string.hasPrefix("看一眼 tools/ww-smoke.py 再说"))
    }

    func testRightPanelMotionSymmetricEaseAndSyncOffsets() {
        XCTAssertEqual(RightPanelMotion.eased(0), 0, accuracy: 1e-6)
        XCTAssertEqual(RightPanelMotion.eased(0.5), 0.5, accuracy: 1e-6)
        XCTAssertEqual(RightPanelMotion.eased(1), 1, accuracy: 1e-6)
        XCTAssertEqual(RightPanelMotion.eased(-0.4), 0, accuracy: 1e-6)
        XCTAssertEqual(RightPanelMotion.eased(1.4), 1, accuracy: 1e-6)
        for sample in [CGFloat(0.1), 0.25, 0.35, 0.45] {
            XCTAssertEqual(RightPanelMotion.eased(sample) + RightPanelMotion.eased(1 - sample), 1, accuracy: 1e-6,
                           "对称缓入缓出曲线应满足 f(t) + f(1 - t) == 1")
        }

        let mid = RightPanelMotion(progress: 0.5, settled: false, width: 460)
        XCTAssertEqual(mid.slideOffset, 230, accuracy: 1e-6)
        XCTAssertEqual(mid.centerShift, 115, accuracy: 1e-6)
        XCTAssertEqual(mid.trailingBleed, -230, accuracy: 1e-6)

        let settled = RightPanelMotion(progress: 1, settled: true, width: 460)
        XCTAssertEqual(settled.slideOffset, 0, accuracy: 1e-6)
        XCTAssertEqual(settled.centerShift, 0, accuracy: 1e-6)
        XCTAssertEqual(settled.trailingBleed, 0, accuracy: 1e-6)
    }
}
