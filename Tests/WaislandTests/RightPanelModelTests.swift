import XCTest
@testable import Waisland

/// 右侧面板的标签逻辑:去重即选中、关掉选中项后的落点、收起与展开。
@MainActor
final class RightPanelModelTests: XCTestCase {
    private let swiftFile = URL(fileURLWithPath: "/tmp/wai-panel/Sources/main.swift")
    private let markdownFile = URL(fileURLWithPath: "/tmp/wai-panel/README.md")
    private let page = URL(string: "https://example.com/docs")!

    func testOpenDedupesAndSelectsExistingTab() {
        let model = RightPanelModel()
        model.open(.file(swiftFile))
        model.open(.file(markdownFile))
        XCTAssertEqual(model.selectedTab?.kind, .file(markdownFile))

        model.open(.file(URL(fileURLWithPath: "/tmp/wai-panel/Sources/../Sources/main.swift")))
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertEqual(model.selectedTab?.kind, .file(swiftFile))
    }

    func testWebDedupeIgnoresHostCaseAndEmptyPath() {
        let model = RightPanelModel()
        model.open(.web(URL(string: "https://Example.com")!))
        model.open(.web(URL(string: "https://example.com/")!))
        XCTAssertEqual(model.tabs.count, 1)
        model.open(.web(URL(string: "https://example.com/other")!))
        XCTAssertEqual(model.tabs.count, 2)
    }

    func testFileAndWebTabsOfSamePathStaySeparate() {
        let html = URL(fileURLWithPath: "/tmp/wai-panel/index.html")
        let model = RightPanelModel()
        model.open(.file(html))
        model.open(.web(html))
        XCTAssertEqual(model.tabs.count, 2)
    }

    func testClosingSelectedTabSelectsRightNeighbourThenLeft() {
        let model = RightPanelModel()
        model.open(.file(swiftFile))
        model.open(.file(markdownFile))
        model.open(.web(page))
        let ids = model.tabs.map(\.id)

        model.select(ids[1])
        model.close(ids[1])
        XCTAssertEqual(model.selectedID, ids[2], "关掉中间的选中项,落到右边")

        model.close(ids[2])
        XCTAssertEqual(model.selectedID, ids[0], "右边没有了,落到左边")

        model.close(ids[0])
        XCTAssertNil(model.selectedID)
        XCTAssertTrue(model.tabs.isEmpty)
    }

    /// 标签栏左边网页一组、右边文件一组:数组本身就按这个顺序
    func testWebTabsStayLeftOfFileTabs() {
        let model = RightPanelModel()
        model.open(.file(swiftFile))
        model.open(.web(page))
        model.open(.file(markdownFile))
        model.openNewBrowserTab()
        XCTAssertEqual(model.tabs.map(\.isFileTab), [false, false, true, true])
    }

    func testClosingUnselectedTabKeepsSelection() {
        let model = RightPanelModel()
        model.open(.file(swiftFile))
        model.open(.file(markdownFile))
        let ids = model.tabs.map(\.id)
        model.close(ids[0])
        XCTAssertEqual(model.selectedID, ids[1])
        XCTAssertEqual(model.tabs.map(\.id), [ids[1]])
    }

    func testCollapseToggleAndOpenExpands() {
        let model = RightPanelModel()
        XCTAssertFalse(model.isCollapsed)
        model.toggleCollapsed()
        XCTAssertTrue(model.isCollapsed)

        model.open(.file(swiftFile))
        XCTAssertFalse(model.isCollapsed, "点开文件或链接时面板要露出来")

        model.isCollapsed = true
        model.open(.file(swiftFile))
        XCTAssertFalse(model.isCollapsed, "去重命中已有标签也要展开")
    }

    func testNewBrowserTabReusesBlankTab() {
        let model = RightPanelModel()
        model.open(.file(swiftFile))
        model.openNewBrowserTab()
        model.select(model.tabs[0].id)
        model.openNewBrowserTab()
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertEqual(model.selectedTab?.isBlankPage, true)
        XCTAssertEqual(model.selectedTab?.displayName, "新标签页")
    }

    func testWebNavigationRetargetsTabForDedupe() {
        let model = RightPanelModel()
        model.open(.web(page))
        let id = model.tabs[0].id
        let next = URL(string: "https://example.com/next")!
        model.webTabDidNavigate(id, to: next, title: "下一页")

        XCTAssertEqual(model.tabs[0].kind, .web(next))
        XCTAssertEqual(model.tabs[0].displayName, "下一页")
        model.open(.web(next))
        XCTAssertEqual(model.tabs.count, 1)
        model.open(.web(page))
        XCTAssertEqual(model.tabs.count, 2, "离开的旧地址不再算这个标签")
    }

    func testPopupFromSelectedTabInsertsNextAndSelects() {
        let model = RightPanelModel()
        model.open(.file(swiftFile))
        model.open(.web(page))
        let openerID = model.tabs[0].id
        let child = URL(string: "https://example.com/child")!

        let popupID = model.insertPopupTab(from: openerID, targetURL: child, inBackground: false)
        XCTAssertEqual(model.tabs.map(\.id), [openerID, popupID, model.tabs[2].id])
        XCTAssertEqual(model.tabs[0].kind, .web(page), "原标签地址不动")
        XCTAssertEqual(model.tabs[1].openerID, openerID)
        XCTAssertEqual(model.selectedID, popupID)
        XCTAssertFalse(model.tabs[1].openedByWAI)
    }

    func testBackgroundPopupKeepsCurrentSelection() {
        let model = RightPanelModel()
        model.open(.web(page))
        let openerID = model.tabs[0].id
        let child = URL(string: "https://example.com/bg")!

        let popupID = model.insertPopupTab(from: openerID, targetURL: child, inBackground: true)
        XCTAssertEqual(model.tabs.map(\.id), [openerID, popupID])
        XCTAssertEqual(model.selectedID, openerID)
    }

    func testAgentPopupDoesNotStealFocusOrUncollapse() {
        let model = RightPanelModel()
        model.open(.web(page))
        let userTabID = model.tabs[0].id
        let agentTabID = model.openAgentTab(URL(string: "https://example.com/agent")!)
        model.isCollapsed = true
        model.browserSession(for: model.tabs.first { $0.id == agentTabID }!).agentInput = true

        let popupID = model.insertPopupTab(from: agentTabID,
                                           targetURL: URL(string: "https://example.com/agent-popup")!,
                                           inBackground: false)
        XCTAssertTrue(model.isCollapsed)
        XCTAssertEqual(model.selectedID, userTabID)
        XCTAssertEqual(model.tabs.first { $0.id == popupID }?.openedByWAI, true)
    }

    func testConcurrentAgentPopupsPreserveSelectedOpener() {
        let model = RightPanelModel()
        model.open(.web(page))
        let first = model.tabs[0].id
        let second = model.openAgentTab(URL(string: "https://example.com/second")!)
        model.browserSession(for: model.tabs.first { $0.id == first }!).agentInput = true
        model.browserSession(for: model.tabs.first { $0.id == second }!).agentInput = true
        for opener in [second, first] {
            let popup = model.insertPopupTab(from: opener, targetURL: nil, inBackground: false)
            XCTAssertTrue(model.tabs.first(where: { $0.id == popup })?.openedByWAI == true)
            XCTAssertEqual(model.selectedID, first)
        }
    }

    func testOnlyInputInOpenerResetsPopupOwnership() {
        let model = RightPanelModel()
        model.open(.web(page))
        let opener = model.tabs[0]
        let session = model.browserSession(for: opener)
        session.agentInput = true
        let other = model.openAgentTab(page)
        let otherTab = model.tabs.first { $0.id == other }!
        model.browserSession(for: otherTab).agentInput = false
        let first = model.insertPopupTab(from: opener.id, targetURL: nil, inBackground: false)
        XCTAssertEqual(session.cdp.page.popups, [first])
        XCTAssertEqual(model.selectedID, opener.id)
        session.agentInput = false
        let second = model.insertPopupTab(from: opener.id, targetURL: nil, inBackground: false)
        XCTAssertEqual(model.selectedID, second)
        XCTAssertEqual(model.tabs.first { $0.id == second }?.openedByWAI, false)
    }

    func testPopupSelfCloseReturnsSelectionToOpener() {
        let model = RightPanelModel()
        model.open(.file(swiftFile))
        model.open(.web(page))
        let openerID = model.tabs[0].id
        let otherWebID = model.openAgentTab(URL(string: "https://example.com/other")!)
        model.select(openerID)

        let popupID = model.insertPopupTab(from: openerID,
                                           targetURL: URL(string: "https://example.com/oauth")!,
                                           inBackground: false)
        XCTAssertEqual(model.selectedID, popupID)
        model.webTabDidCloseItself(popupID)
        XCTAssertEqual(model.selectedID, openerID, "弹窗自关后切回来源标签而不是右边邻居")

        // 来源标签已先关掉时退回邻居
        let orphanPopupID = model.insertPopupTab(from: openerID,
                                                 targetURL: URL(string: "https://example.com/oauth2")!,
                                                 inBackground: false)
        model.close(openerID)
        model.select(orphanPopupID)
        model.webTabDidCloseItself(orphanPopupID)
        XCTAssertEqual(model.selectedID, otherWebID)
    }

    func testNewBrowserTabDoesNotHijackBlankPopup() {
        let model = RightPanelModel()
        model.open(.web(page))
        let openerID = model.tabs[0].id
        let popupID = model.insertPopupTab(from: openerID, targetURL: nil, inBackground: false)

        model.openNewBrowserTab()
        XCTAssertEqual(model.tabs.count, 3)
        XCTAssertNotEqual(model.selectedID, popupID)
        XCTAssertEqual(model.selectedTab?.isBlankPage, true)
    }

    func testTerminalTabsStaySeparateInSameCwdAndNeverRouteLinks() {
        let model = RightPanelModel()
        model.isCollapsed = true
        let dir = URL(fileURLWithPath: "/tmp/wai-panel")
        let id1 = model.openTerminal(cwd: dir, openedByWAI: false)
        XCTAssertFalse(model.isCollapsed)
        XCTAssertEqual(model.pendingTerminalFocusID, id1, "用户新建终端要聚焦")
        let id2 = model.openTerminal(cwd: dir, openedByWAI: true)

        XCTAssertEqual(model.tabs.count, 2, "同目录可以开多个终端,不做去重合并")
        XCTAssertEqual(model.selectedID, id2)
        XCTAssertNil(model.pendingTerminalFocusID, "WAI 开终端不抢焦点,没兑现的旧请求也作废")
        XCTAssertEqual(model.tabs.map(\.isFileTab), [false, false])
        XCTAssertEqual(model.tabs[0].displayName, "wai-panel 终端")
        XCTAssertEqual(model.tabs[1].openedByWAI, true)

        if case .terminal = RightPanelTab.Kind(link: dir) {
            XCTFail("链接路由绝不能产生 terminal 标签")
        }
        XCTAssertTrue(model.busyTerminalSessions.isEmpty)
    }

    func testOpeningFileFromTreePreservesFolderExpandedAndScroll() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("wai-tree-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        defer { try? fm.removeItem(at: root) }
        let subA = root.appendingPathComponent("测试报告", isDirectory: true)
        let subB = root.appendingPathComponent("wai-design", isDirectory: true)
        try fm.createDirectory(at: subA, withIntermediateDirectories: true)
        try fm.createDirectory(at: subB, withIntermediateDirectories: true)
        let deck = subA.appendingPathComponent("deck.pptx")
        let script = subB.appendingPathComponent("slides_03.py")
        try Data([0x50, 0x4B, 0x03, 0x04]).write(to: deck)
        try Data("print('ok')\n".utf8).write(to: script)

        let model = RightPanelModel()
        model.open(.file(deck), pinned: true)
        let firstTab = try XCTUnwrap(model.selectedTab)
        let firstSession = model.fileSession(for: firstTab)
        firstSession.navigate(to: root)
        firstSession.toggleExpanded(subA)
        firstSession.toggleExpanded(subB)
        firstSession.listScrollY = 128

        firstSession.openFromList(script)
        XCTAssertEqual(model.tabs.count, 2)
        let secondTab = try XCTUnwrap(model.selectedTab)
        XCTAssertNotEqual(secondTab.id, firstTab.id)
        let secondSession = model.fileSession(for: secondTab)
        XCTAssertEqual(secondSession.selection, script)
        XCTAssertEqual(secondSession.folder, root, "新标签必须保持原文件树根目录,不跳进新文件所在目录")
        XCTAssertEqual(secondSession.expanded, [subA, subB], "已展开的文件夹保持原样")
        XCTAssertEqual(secondSession.listScrollY, 128)
        XCTAssertEqual(secondSession.pendingListScrollY, 128)
        firstSession.tearDown()
        secondSession.tearDown()
    }

    func testOpeningAlreadyOpenFileFromTreeKeepsSourceTreeState() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("wai-tree-existing-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        defer { try? fm.removeItem(at: root) }
        let subA = root.appendingPathComponent("a", isDirectory: true)
        let subB = root.appendingPathComponent("b", isDirectory: true)
        try fm.createDirectory(at: subA, withIntermediateDirectories: true)
        try fm.createDirectory(at: subB, withIntermediateDirectories: true)
        let fileA = subA.appendingPathComponent("a.txt")
        let fileB = subB.appendingPathComponent("b.txt")
        try Data("a\n".utf8).write(to: fileA)
        try Data("b\n".utf8).write(to: fileB)

        let model = RightPanelModel()
        model.open(.file(fileB))
        let existingTab = try XCTUnwrap(model.selectedTab)
        let existingSession = model.fileSession(for: existingTab)
        XCTAssertEqual(existingSession.folder, subB)

        model.open(.file(fileA), pinned: true)
        let sourceTab = try XCTUnwrap(model.selectedTab)
        let sourceSession = model.fileSession(for: sourceTab)
        sourceSession.navigate(to: root)
        sourceSession.toggleExpanded(subB)

        sourceSession.openFromList(fileB)
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertEqual(model.selectedID, existingTab.id)
        XCTAssertEqual(existingSession.folder, root)
        XCTAssertEqual(existingSession.expanded, [subB])

        // 文件夹右键「在新标签页打开」仍以该文件夹为根
        sourceSession.openInNewTab?(subB, true, nil)
        let folderTab = try XCTUnwrap(model.selectedTab)
        let folderSession = model.fileSession(for: folderTab)
        XCTAssertEqual(folderSession.folder, subB)
        XCTAssertNil(folderSession.selection)
        XCTAssertTrue(folderSession.expanded.isEmpty)

        existingSession.tearDown()
        sourceSession.tearDown()
        folderSession.tearDown()
    }

    func testPrepareForTerminationSuppressesWebSelfCloseAndTabMutations() throws {
        let model = RightPanelModel()
        let firstURL = URL(string: "https://example.com/first")!
        let secondURL = URL(string: "https://example.com/second")!
        model.open(.web(firstURL))
        model.open(.web(secondURL))
        let firstTab = model.tabs[0]
        let secondTab = model.tabs[1]
        model.select(firstTab.id)
        let firstSession = model.browserSession(for: firstTab)
        XCTAssertNotNil(firstSession.onSelfClose)

        model.prepareForTermination()

        XCTAssertNil(firstSession.onSelfClose, "退出前必须摘掉自关回调")
        model.webTabDidCloseItself(firstTab.id)
        model.openWebLink(URL(string: "https://example.com/third")!, after: firstTab.id)
        firstSession.onOpenInNewTab?(URL(string: "https://example.com/popup")!, false)

        XCTAssertEqual(model.tabs.map(\.id), [firstTab.id, secondTab.id], "退出期不得删改标签")
        XCTAssertEqual(model.selectedID, firstTab.id, "退出期不得切到下一个标签并拉起新浏览器")
    }
}
