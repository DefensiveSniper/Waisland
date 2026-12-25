import AppKit
import CEFBridge
import XCTest
@testable import Waisland

@MainActor
final class PanelHandoffTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testMenuSeparatesPointerActionFromPrimaryAndKeyboard() {
        var actions: [String] = []
        let extra = DeskMenuItem.HoverAction(icon: NSImage(size: NSSize(width: 14, height: 14)), title: "在访达中显示") { actions.append("extra") }
        let primary = DeskMenuItem(title: "Entry", icon: "checkmark.circle") { actions.append("primary") }
        var row = primary
        row.hoverAction = extra
        XCTAssertEqual(DeskMenu.width([row]), DeskMenu.width([primary]))
        for width in [DeskMenu.width, DeskMenu.maxWidth] {
            let center = width - DeskMenu.padding - DeskMenu.hoverActionWidth / 2
            actions.removeAll()
            DeskMenu.action(for: row, pointerX: center, width: width)()
            DeskMenu.action(for: row, pointerX: width / 2, width: width)()
            DeskMenu.action(for: row, pointerX: nil, width: width)()
            DeskMenu.action(for: primary, pointerX: center, width: width)()
            XCTAssertEqual(actions, ["extra", "primary", "primary", "primary"])
        }
    }

    func testDownloadRevealsExactFileAndReusesDirtyEditor() async throws {
        let root = try temporaryFolder()
        let nested = root.appendingPathComponent("A B", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("同名.html")
        let other = root.appendingPathComponent(file.lastPathComponent)
        for url in [file, other] { try Data("original".utf8).write(to: url) }
        let panel = RightPanelModel()
        panel.open(.file(other))
        panel.openNewBrowserTab()
        let web = try XCTUnwrap(panel.selectedTab)
        let browser = panel.browserSession(for: web)
        let downloads = BrowserDownloads()
        let entry = WAICEFDownload()
        entry.path = file.path
        entry.url = "https://example.invalid/"
        downloads.update(entry)
        func row() -> DeskMenuItem { BrowserToolbarMenus.downloadItems(session: browser, downloads: downloads)[1] }
        XCTAssertNil(row().hoverAction)
        entry.isCanceled = true
        XCTAssertNil(row().hoverAction)
        entry.isCanceled = false
        entry.isComplete = true
        let item = row()
        XCTAssertEqual(item.hoverAction?.title, "在访达中显示")
        XCTAssertGreaterThan(try XCTUnwrap(item.hoverAction).icon.size.width, 0)
        item.action()
        let tab = try XCTUnwrap(panel.selectedTab)
        XCTAssertEqual(tab.kind, .file(file))
        let editor = panel.fileSession(for: tab)
        defer { editor.tearDown() }
        for _ in 0..<100 where editor.document == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(editor.document)
        editor.editorDidChange("local changes")
        editor.navigate(to: root)
        panel.select(web.id)
        item.action()
        XCTAssertEqual(panel.selectedID, tab.id)
        XCTAssertEqual(panel.tabs.count, 3)
        XCTAssertEqual(editor.folder.path, nested.path)
        XCTAssertEqual(editor.pendingListReveal, file)
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(editor.text, "local changes")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")

        panel.switchScope(to: .research("other"))
        item.action()
        XCTAssertTrue(panel.tabs.isEmpty)
        panel.switchScope(to: .shared)
        panel.select(web.id)
        try FileManager.default.removeItem(at: file)
        item.action()
        XCTAssertEqual(panel.selectedID, web.id)
        XCTAssertNotNil(browser.notice)
    }

    func testFolderAndBlankMenuOpenIndependentTerminals() throws {
        let root = try temporaryFolder()
        let nested = root.appendingPathComponent("a b; $c", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let model = RightPanelModel()
        model.open(.file(root))
        let tab = try XCTUnwrap(model.selectedTab)
        let session = model.fileSession(for: tab)
        defer { model.close(tab.id) }
        func command(_ items: [DeskMenuItem]) -> DeskMenuItem? { items.first { $0.title == "在此打开终端" } }
        let child = try XCTUnwrap(command(FileListMenu.folder(nested, session: session)))
        let blank = try XCTUnwrap(command(FileListMenu.blank(session: session, readable: true)))
        XCTAssertNil(command(FileListMenu.blank(session: session, readable: false)))
        XCTAssertNil(command(FileListMenu.file(root.appendingPathComponent("a"), session: session)))
        child.action()
        let first = try XCTUnwrap(model.selectedID)
        XCTAssertEqual(model.terminalCwd(for: first), nested)
        XCTAssertEqual(model.pendingTerminalFocusID, first)
        blank.action()
        XCTAssertEqual(model.selectedID, first)
        model.select(tab.id)
        blank.action()
        let second = try XCTUnwrap(model.selectedID)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(model.terminalCwd(for: second), root)
        model.select(tab.id)
        try FileManager.default.removeItem(at: nested)
        child.action()
        XCTAssertEqual(model.selectedID, tab.id)
    }

    func testRevealWaitsForTheTableAndScrollsToTheSelectedFile() async throws {
        let root = try temporaryFolder()
        let files = (0..<51).map { root.appendingPathComponent("file-\($0).txt") }
        for (index, file) in files.enumerated() {
            try Data(repeating: 65, count: index + 1).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index))],
                                                  ofItemAtPath: file.path)
        }
        let session = FileTabSession(url: files[25])
        defer { session.tearDown() }
        session.revealInList()
        let list = FileListNSView(session: session)
        let scroll = try XCTUnwrap(list.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 250, height: 180),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = list
        list.layoutSubtreeIfNeeded()
        for _ in 0..<100 where session.pendingListReveal != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(session.pendingListReveal)
        XCTAssertEqual(table.numberOfRows, files.count)
        guard case .loaded(let entries) = session.listing.reads[session.folder] else { return XCTFail("目录应已读完") }
        XCTAssertEqual(entries[25].url, session.selection)
        let target = table.rect(ofRow: 25)
        XCTAssertTrue(table.visibleRect.intersects(target), "可见区域 \(table.visibleRect) 应包含 \(target)")
    }

    func testTerminalMenuReadsLiveLocalDirectoryWithoutSubmittingInput() async throws {
        let root = try temporaryFolder()
        let target = root.appendingPathComponent("sub dir", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let panel = RightPanelModel()
        let tab = panel.openTerminal(cwd: root)
        let session = TerminalSession(tabID: tab, sessionLabel: "s1", cwd: root, openedByWAI: false, logRoot: root)
        defer { session.tearDown(synchronous: true) }
        // 在独立 HOME 启动系统 shell，验证不依赖用户的启动脚本和目录标记。
        let env = ProcessInfo.processInfo.environment
        do {
            setenv("HOME", root.path, 1)
            setenv("SHELL", "/bin/sh", 1)
            defer {
                for key in ["HOME", "SHELL"] {
                    if let old = env[key] { setenv(key, old, 1) } else { unsetenv(key) }
                }
            }
            session.startIfNeeded()
        }
        let pane = TerminalPaneNSView(session: session, model: panel, tabID: tab, surface: nil)
        defer { pane.panelTabWillUnmount() }
        let menu = try XCTUnwrap(pane.subviews.compactMap { $0 as? ContextMenuRegion.RegionView }.first)
        let open = try XCTUnwrap(menu.items().first { $0.title == "在内置文件管理器中打开" })
        session.send(source: session.terminalView, data: Array("cd 'sub dir'\r".utf8)[...])
        let expected = target.resolvingSymlinksInPath()
        for _ in 0..<150 where session.localShellDirectory != expected { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(session.localShellDirectory, expected)
        session.send(source: session.terminalView, data: Array("pending".utf8)[...])
        XCTAssertTrue(session.recorder.hasUncommittedUserInput)
        open.action()
        let fileTab = try XCTUnwrap(panel.selectedTab)
        XCTAssertEqual(fileTab.kind, .file(expected))
        XCTAssertEqual(panel.fileSession(for: fileTab).folder.resolvingSymlinksInPath(), expected)
        XCTAssertTrue(session.recorder.hasUncommittedUserInput)
        XCTAssertEqual(session.localShellDirectory, expected)
        panel.close(fileTab.id)
    }
}
