import AppKit
import SwiftUI
import XCTest
@testable import Waisland

@MainActor
final class DesktopPolishTests: XCTestCase {
    /// 桌面版栅栏卡片:每条问题带上它之后第一段非空回答的开头,去掉 Markdown 记号
    func testFenceItemsCarryFirstNonEmptyReply() {
        let messages = [
            ChatMessage(role: .user, text: "第一问"),
            ChatMessage(role: .assistant, text: ""),
            ChatMessage(role: .assistant, text: "**结论先说:** 用 `swift test`\n\n## 细节"),
            ChatMessage(role: .assistant, text: "第二段回答不该覆盖第一段"),
            ChatMessage(role: .user, text: "第二问"),
        ]
        let items = UserFenceRail.items(from: messages)
        XCTAssertEqual(items.map(\.preview), ["第一问", "第二问"])
        XCTAssertEqual(items[0].reply, "结论先说: 用 swift test 细节")
        XCTAssertEqual(items[1].reply, "")
    }

    /// 空输入框占位文字与主窗口容器不得拦截点击;失焦后点击占位文字或输入区空白可重新聚焦到 SubmittableTextView。
    func testComposerEmptyInputHitTestAndRefocus() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-composer-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let surface = SurfaceState(center: center)
        let navigation = DesktopNavigation()
        let root = DesktopWindowContentView(surface: surface, navigation: navigation, openInIsland: { _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        root.frame = NSRect(x: 0, y: 0, width: 1100, height: 720)
        window.contentView = root
        root.layoutSubtreeIfNeeded()

        func findTextView(in view: NSView) -> SubmittableTextView? {
            if let tv = view as? SubmittableTextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(in: sub) { return found }
            }
            return nil
        }

        guard let textView = findTextView(in: root) else {
            return XCTFail("未找到 SubmittableTextView")
        }
        XCTAssertGreaterThan(textView.bounds.width, 100, "输入框宽度异常: \(textView.frame)")
        XCTAssertGreaterThan(textView.bounds.height, 14, "输入框高度异常: \(textView.frame)")
        XCTAssertTrue(textView.isEditable, "输入框应可编辑")

        // 用真实窗口坐标反推 hitTest(点在占位文字中央),确认没有任何遮挡层吞点击
        let centerInWindow = textView.convert(NSPoint(x: 24, y: textView.bounds.midY), to: nil)
        let hit = root.superview.map { root.hitTest($0.convert(centerInWindow, from: nil)) } ?? root.hitTest(centerInWindow)
        XCTAssertTrue(hit === textView, "点击空输入框占位文字应命中 SubmittableTextView, 实际命中: \(String(describing: hit))")

        // 失焦后点击占位文字区与输入栏空白区均能重新成为 firstResponder
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertTrue(window.firstResponder !== textView)
        if let composer = textView.enclosingScrollView?.superview as? ComposerBarNSView {
            composer.focusInput()
        }
        XCTAssertTrue(window.firstResponder === textView, "失焦后点击输入框未能重新聚焦")
    }

    /// 含换行符的单行标签不得把 fittedHeight 撑成多行高度，侧边栏会话行标题应与单行标题保持一致的垂直居中。
    func testSingleLineFittedHeightIgnoresNewlinesAndAlignsSidebarRows() {
        let single = NSTextField(labelWithString: "为什么 openclaw 可以被允许")
        single.font = .systemFont(ofSize: 13.5)
        single.configureSingleLine()

        let multiline = NSTextField(labelWithString: "为什么 openclaw 可以被允许\n第二行内容\r第三行")
        multiline.font = .systemFont(ofSize: 13.5)
        multiline.configureSingleLine()

        XCTAssertEqual(multiline.fittedHeight, single.fittedHeight)
        XCTAssertEqual(DesktopSidebarNSView.singleLineTitle("第一行\n  第二行\r\n第三行"), "第一行 第二行 第三行")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-sidebar-align-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let entries = [
            SideChatHistory.Entry(id: "t-single", title: "正常单行标题", lastActivityAt: now),
            SideChatHistory.Entry(id: "t-multi", title: "这个锁买来还没做初始化，\n后面还有第二行", lastActivityAt: now.addingTimeInterval(-60)),
            SideChatHistory.Entry(id: "t-triple", title: "第一行\n第二行\n第三行", lastActivityAt: now.addingTimeInterval(-120)),
        ]
        let suite = "wai.test.pins.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let surface = SurfaceState(center: center)
        let navigation = DesktopNavigation()
        let services = DesktopServices(sideChats: .fixed(entries))
        let sidebar = DesktopSidebarNSView(
            surface: surface,
            navigation: navigation,
            services: services,
            rootView: nil,
            pins: SideChatPins(defaults: defaults),
            archive: SideChatArchive(defaults: defaults),
            openInIsland: { _ in }
        )
        sidebar.frame = NSRect(x: 0, y: 0, width: DesktopSidebar.width - DesktopSidebar.margin * 2, height: 640)
        sidebar.refreshHistory()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        sidebar.layoutSubtreeIfNeeded()

        let frames = sidebar.scrollableTitleFramesForTesting()
        XCTAssertEqual(frames.count, 3)
        let baselineY = frames[0].titleFrame.minY
        let baselineH = frames[0].titleFrame.height
        for item in frames {
            XCTAssertEqual(item.titleFrame.minY, baselineY, accuracy: 0.5, "行 \(item.key) 标题纵向错位")
            XCTAssertEqual(item.titleFrame.height, baselineH, accuracy: 0.5, "行 \(item.key) 标题高度异常")
            XCTAssertLessThanOrEqual(abs(item.titleFrame.midY - item.timeFrame.midY), 1.5, "行 \(item.key) 标题与时间未对齐")
        }
    }

    /// 置顶区（含「置顶」标题、置顶会话与「侧聊」标题）必须固定在滚动区之上，仅未置顶侧聊进入滚动区。
    func testSidebarPinnedSectionStaysOutsideSideChatScrollArea() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-sidebar-pin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let entries = [
            SideChatHistory.Entry(id: "pin-1", title: "阿里云函数 gpu", lastActivityAt: now),
            SideChatHistory.Entry(id: "pin-2", title: "第二个置顶会话", lastActivityAt: now.addingTimeInterval(-30)),
            SideChatHistory.Entry(id: "side-1", title: "普通侧聊 1", lastActivityAt: now.addingTimeInterval(-60)),
            SideChatHistory.Entry(id: "side-2", title: "普通侧聊 2", lastActivityAt: now.addingTimeInterval(-120)),
            SideChatHistory.Entry(id: "side-3", title: "普通侧聊 3", lastActivityAt: now.addingTimeInterval(-180)),
        ]
        let suite = "wai.test.pins.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pins = SideChatPins(defaults: defaults)
        pins.pin("pin-2")
        pins.pin("pin-1")

        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let surface = SurfaceState(center: center)
        let navigation = DesktopNavigation()
        let services = DesktopServices(sideChats: .fixed(entries))
        let sidebar = DesktopSidebarNSView(
            surface: surface,
            navigation: navigation,
            services: services,
            rootView: nil,
            pins: pins,
            archive: SideChatArchive(defaults: defaults),
            openInIsland: { _ in }
        )
        sidebar.frame = NSRect(x: 0, y: 0, width: DesktopSidebar.width - DesktopSidebar.margin * 2, height: 680)
        sidebar.refreshHistory()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        sidebar.layoutSubtreeIfNeeded()

        XCTAssertEqual(sidebar.pinnedRowCountForTesting, 2)
        XCTAssertEqual(sidebar.scrollableRowCountForTesting, 3)

        let pinnedHeader = sidebar.pinnedHeaderFrameForTesting
        let pinnedArea = sidebar.pinnedAreaFrameForTesting
        let sideHeader = sidebar.sideChatHeaderFrameForTesting
        let scrollArea = sidebar.scrollAreaFrameForTesting

        XCTAssertGreaterThan(pinnedHeader.height, 0)
        XCTAssertGreaterThan(pinnedArea.height, 0)
        XCTAssertGreaterThan(sideHeader.height, 0)
        XCTAssertLessThanOrEqual(pinnedHeader.maxY, pinnedArea.minY)
        XCTAssertLessThanOrEqual(pinnedArea.maxY, sideHeader.minY)
        XCTAssertLessThanOrEqual(sideHeader.maxY, scrollArea.minY)
        for (_, frame) in sidebar.pinnedRowFramesForTesting {
            XCTAssertFalse(frame.intersects(scrollArea), "置顶会话不应落入侧聊滚动区")
        }

        // 收起置顶后，置顶列表隐藏且侧聊滚动区自动上移扩展
        let expandedScrollTop = scrollArea.minY
        pins.collapsed = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        sidebar.layoutSubtreeIfNeeded()

        XCTAssertEqual(sidebar.pinnedAreaFrameForTesting, .zero)
        XCTAssertLessThan(sidebar.scrollAreaFrameForTesting.minY, expandedScrollTop)
    }

    /// 「@」候选浮层必须保持固定宽度（无 .inset 缩进溢出），且鼠标单击行可提交选中并插入输入框、不抢焦点。
    func testTabMentionPanelFixedWidthAndMouseClickCommits() {
        let panelModel = RightPanelModel()
        let url1 = URL(string: "https://linux.do/t/topic/123456")!
        let url2 = URL(string: "https://x.com/home")!
        panelModel.open(.web(url1))
        panelModel.open(.web(url2))

        let picker = TabMentionPicker(panel: panelModel)
        var committed: TabMention?
        picker.insert = { committed = $0 }
        picker.update((location: 0, query: ""))
        XCTAssertGreaterThanOrEqual(picker.items.count, 2)

        let mentionPanel = TabMentionPanelNSView()
        mentionPanel.bind(picker: picker)
        let size = mentionPanel.preferredSize
        XCTAssertEqual(size.width, TabMentionPanelNSView.panelWidth)
        XCTAssertEqual(mentionPanel.tableStyleForTesting, .plain)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let host = FlippedNSView(frame: NSRect(x: 0, y: 0, width: 600, height: 480))
        let focusInput = NSTextView(frame: NSRect(x: 20, y: 400, width: 300, height: 40))
        host.addSubview(focusInput)
        mentionPanel.frame = NSRect(x: 20, y: 40, width: size.width, height: size.height)
        host.addSubview(mentionPanel)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(focusInput))

        guard let cell = mentionPanel.itemCellForTesting(itemIndex: 1) else {
            return XCTFail("未找到第 2 条 @ 候选行")
        }
        cell.layoutSubtreeIfNeeded()
        // 宽度应等于 panelWidth - 2*padding(10)，不应出现 inset 偏移或右溢出
        XCTAssertEqual(cell.bounds.width, TabMentionPanelNSView.panelWidth - 10, accuracy: 1.0)
        for sub in cell.subviews where !sub.isHidden {
            XCTAssertGreaterThanOrEqual(sub.frame.minX, 0)
            XCTAssertLessThanOrEqual(sub.frame.maxX, cell.bounds.width + 0.5)
        }

        // 模拟真实鼠标左键点击该行（down + up），确认命中该行、提交选中且输入框不失焦
        let centerInWindow = cell.convert(NSPoint(x: cell.bounds.midX, y: cell.bounds.midY), to: nil)
        let hit = host.superview.map { host.hitTest($0.convert(centerInWindow, from: nil)) } ?? host.hitTest(centerInWindow)
        XCTAssertTrue(hit === cell, "点击候选行应直接命中行视图，实际命中: \(String(describing: hit))")

        let down = NSEvent.mouseEvent(
            with: .leftMouseDown, location: centerInWindow, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1
        )!
        let up = NSEvent.mouseEvent(
            with: .leftMouseUp, location: centerInWindow, modifierFlags: [],
            timestamp: 0.05, windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, clickCount: 1, pressure: 0
        )!
        hit?.mouseDown(with: down)
        hit?.mouseUp(with: up)

        XCTAssertNotNil(committed, "鼠标点击 @ 候选行后未触发提交")
        XCTAssertEqual(committed?.url, url2)
        XCTAssertFalse(picker.isOpen, "提交后候选面板应收起")
        XCTAssertTrue(window.firstResponder === focusInput, "点击 @ 候选行不应抢走输入框焦点")
    }

    /// 跨会话往返切换时，输入栏模型胶囊必须与下拉菜单同步，不能残留上一个会话的模型名。
    func testSwitchingSessionsKeepsComposerModelPillSyncedWithDroplist() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-model-pill-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let chat1 = center.mainChat
        let providerID = UUID()
        chat1.posture = ModelPosture(model: "model-alpha", effort: "medium", wireApi: "responses", providerID: providerID)
        chat1.isBusy = true

        let surface = SurfaceState(center: center)
        let navigation = DesktopNavigation()
        let root = DesktopWindowContentView(surface: surface, navigation: navigation, openInIsland: { _ in })
        root.frame = NSRect(x: 0, y: 0, width: 1100, height: 720)
        root.layoutSubtreeIfNeeded()

        func findComposer(in view: NSView) -> ComposerBarNSView? {
            if let bar = view as? ComposerBarNSView { return bar }
            for sub in view.subviews {
                if let found = findComposer(in: sub) { return found }
            }
            return nil
        }

        let chat2 = ChatSession(
            role: .side,
            agent: EchoAgentBridge(),
            permissionMode: chat1.permissionMode,
            posture: ModelPosture(model: "model-beta", effort: "high", wireApi: "responses", providerID: providerID)
        )
        chat2.messages = [ChatMessage(role: .user, text: "turn in chat2")]
        chat2.isBusy = true
        center.chatSessions.append(chat2)

        let islandComposer = ComposerBarNSView(vm: surface, slashPalette: true)
        XCTAssertEqual(islandComposer.displayedModelTitleForTesting, "model-alpha")

        // 切到会话 2 → 切回会话 1 → 再切回会话 2，验证桌面端与岛端胶囊标题及下拉菜单始终一致。
        surface.switchTo(chat2)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        guard let bar2a = findComposer(in: root) else { return XCTFail("切到会话 2 后未找到 ComposerBarNSView") }
        XCTAssertEqual(bar2a.displayedModelTitleForTesting, "model-beta")
        XCTAssertEqual(islandComposer.displayedModelTitleForTesting, "model-beta")

        surface.switchTo(chat1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        guard let bar1 = findComposer(in: root) else { return XCTFail("切回会话 1 后未找到 ComposerBarNSView") }
        XCTAssertEqual(bar1.displayedModelTitleForTesting, "model-alpha")
        XCTAssertEqual(islandComposer.displayedModelTitleForTesting, "model-alpha")

        surface.switchTo(chat2)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        guard let bar2b = findComposer(in: root) else { return XCTFail("再切回会话 2 后未找到 ComposerBarNSView") }
        XCTAssertEqual(bar2b.displayedModelTitleForTesting, "model-beta")
        XCTAssertEqual(islandComposer.displayedModelTitleForTesting, "model-beta")
        let checked = bar2b.modelMenuItemsForTesting().filter { $0.icon == "checkmark" }.map(\.title)
        if !checked.isEmpty {
            XCTAssertEqual(checked, ["model-beta"])
        }

        // 从非会话页同帧切回会话页并切换会话，合并重建后仍应展示目标会话模型。
        navigation.page = .home
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        navigation.page = .session
        surface.switchTo(chat1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        guard let bar1b = findComposer(in: root) else { return XCTFail("从首页切回会话 1 后未找到 ComposerBarNSView") }
        XCTAssertEqual(bar1b.displayedModelTitleForTesting, "model-alpha")
    }

    /// 「@」候选列表应包含「空间」页面，位于右侧面板标签之后、系统应用窗口之前，并支持按名称/编号过滤与引用还原。
    func testTabMentionIncludesSpacesAboveSystemAppsAndRoundTrips() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-mention-spaces-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let spacesRoot = root.appendingPathComponent("spaces")
        SnapshotRenderer.writeSpacesFixture(root: spacesRoot)

        let spacesModel = SpacesModel(root: spacesRoot)
        spacesModel.refreshNow()
        XCTAssertEqual(spacesModel.spaces.count, 3)

        let panelModel = RightPanelModel()
        let url = URL(string: "https://example.com/docs")!
        panelModel.open(.web(url))

        let picker = TabMentionPicker(panel: panelModel, spaces: spacesModel)
        var committed: TabMention?
        picker.insert = { committed = $0 }
        picker.update((location: 0, query: ""))

        let kinds = picker.items.map(\.kind)
        guard let firstSpace = kinds.firstIndex(of: .space),
              let lastSpace = kinds.lastIndex(of: .space) else {
            return XCTFail("「@」候选列表中未包含空间项")
        }
        if let lastWeb = kinds.lastIndex(of: .web) {
            XCTAssertGreaterThan(firstSpace, lastWeb, "空间分组应位于右侧面板标签之后")
        }
        if let firstWindow = kinds.firstIndex(of: .window) {
            XCTAssertLessThan(lastSpace, firstWindow, "空间分组应位于系统应用上一层")
        }

        // 支持按空间编号、名称与说明过滤
        picker.update((location: 0, query: "news-board"))
        XCTAssertEqual(picker.items.count, 1)
        XCTAssertEqual(picker.items[0].kind, .space)
        XCTAssertEqual(picker.items[0].title, "科技新闻")

        let plain = picker.plainText(of: picker.items[0])
        XCTAssertTrue(plain.hasPrefix("@空间 news-board「科技新闻」 "))
        let matches = TabReference.matches(in: "改一下 \(plain) 的布局")
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].title, "科技新闻")
        XCTAssertEqual(matches[0].target, .space(id: "news-board"))

        // 消息气泡装饰将空间引用转为可点击的 wai-space:// 链接
        let storage = NSTextStorage(string: "改一下 \(plain) 的布局",
                                    attributes: [.font: NSFont.systemFont(ofSize: 13)])
        TextSlugs.decorate(storage)
        var foundLink: URL?
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { val, _, _ in
            if let u = val as? URL { foundLink = u }
        }
        XCTAssertEqual(foundLink, URL(string: "wai-space://news-board"))

        // 鼠标点击空间候选提交且不抢输入框焦点
        let mentionPanel = TabMentionPanelNSView()
        mentionPanel.bind(picker: picker)
        let size = mentionPanel.preferredSize

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let host = FlippedNSView(frame: NSRect(x: 0, y: 0, width: 600, height: 480))
        let focusInput = NSTextView(frame: NSRect(x: 20, y: 400, width: 300, height: 40))
        host.addSubview(focusInput)
        mentionPanel.frame = NSRect(x: 20, y: 40, width: size.width, height: size.height)
        host.addSubview(mentionPanel)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(focusInput))

        guard let cell = mentionPanel.itemCellForTesting(itemIndex: 0) else {
            return XCTFail("未找到空间候选行")
        }
        cell.layoutSubtreeIfNeeded()
        let pt = cell.convert(NSPoint(x: cell.bounds.midX, y: cell.bounds.midY), to: nil)
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: pt, modifierFlags: [],
                                      timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                      eventNumber: 1, clickCount: 1, pressure: 1)!
        let up = NSEvent.mouseEvent(with: .leftMouseUp, location: pt, modifierFlags: [],
                                    timestamp: 0.05, windowNumber: window.windowNumber, context: nil,
                                    eventNumber: 2, clickCount: 1, pressure: 1)!
        cell.mouseDown(with: down)
        cell.mouseUp(with: up)
        XCTAssertEqual(committed?.kind, .space)
        XCTAssertEqual(committed?.space?.id, "news-board")
        XCTAssertTrue(window.firstResponder === focusInput)
    }

    /// 非岛侧「/」候选面板应采用「@」样式、动态宽度且严格不超过当前输入框宽度，并支持点击补全与「@」互斥。
    func testDesktopSlashDroplistDynamicWidthClampedToComposerAndMouseClickCompletes() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-desktop-slash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let surface = SurfaceState(center: center)
        let rightPanel = RightPanelModel()
        let pane = DesktopSessionPaneNSView(
            surface: surface,
            chat: center.mainChat,
            rightPanel: rightPanel,
            stepPresenter: { _ in },
            openInIsland: { _ in }
        )

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        pane.frame = NSRect(x: 0, y: 0, width: 920, height: 640)
        window.contentView = pane
        pane.layoutSubtreeIfNeeded()

        let slashPanel = pane.slashPanelForTesting
        XCTAssertEqual(slashPanel.tableStyleForTesting, .plain)
        XCTAssertTrue(slashPanel.isHidden)

        // 1. 窄匹配（/fork）宽度小于完整列表（/），且均不超过当前输入卡宽度
        surface.input = "/fork"
        surface.slashUpdate(for: "/fork")
        pane.layoutSubtreeIfNeeded()
        XCTAssertFalse(slashPanel.isHidden)
        let composerW = pane.composerCardFrameForTesting.width
        let narrowW = slashPanel.frame.width
        XCTAssertGreaterThanOrEqual(narrowW, DesktopSlashPanelNSView.minWidth)
        XCTAssertLessThanOrEqual(narrowW, composerW)

        surface.input = "/"
        surface.slashUpdate(for: "/")
        pane.layoutSubtreeIfNeeded()
        let fullW = slashPanel.frame.width
        XCTAssertGreaterThan(fullW, narrowW, "完整指令列表应比单项过滤动态展宽")
        XCTAssertLessThanOrEqual(fullW, composerW, "动态宽度不得超过当前输入框宽度")

        // 2. 超长技能文案与窄窗口下均不得超过当前输入卡宽度，且行内子视图无溢出
        let longSkill = LearnedSkill(
            slug: "very-long-skill-slug",
            title: "一个标题特别特别长的自定义技能名称用于测试动态宽度上限",
            subtitle: String(repeating: "这是一段非常长非常长的技能说明文案用于验证最大宽度限制不会超出输入框边界", count: 3),
            sourceGoal: "", source: "", ts: "2026-12-09T00:00:00Z",
            path: "/tmp/very-long-skill/SKILL.md", status: "adopted", confidence: "high",
            version: 1, execRate: nil, needsRefine: false, thumbsUp: 0, thumbsDown: 0,
            origin: .installed, body: "body", active: true
        )
        surface.slashItems = [.skill(longSkill)]
        surface.composerOverlay = .slash
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(slashPanel.frame.width, composerW, accuracy: 1.0,
                       "超长候选应封顶于当前输入卡宽度")

        pane.frame = NSRect(x: 0, y: 0, width: 380, height: 640)
        pane.layoutSubtreeIfNeeded()
        let narrowComposerW = pane.composerCardFrameForTesting.width
        XCTAssertLessThanOrEqual(slashPanel.frame.width, narrowComposerW + 0.5,
                                 "窄栏时「/」浮层宽度仍不得超过输入卡宽度")

        guard let cell = slashPanel.itemCellForTesting(itemIndex: 0) else {
            return XCTFail("未找到「/」候选行")
        }
        cell.layoutSubtreeIfNeeded()
        for sub in cell.subviews where !sub.isHidden {
            XCTAssertGreaterThanOrEqual(sub.frame.minX, 0)
            XCTAssertLessThanOrEqual(sub.frame.maxX, cell.bounds.width + 0.5)
        }

        // 3. 「@」开启时「/」浮层自动让位隐藏，避免重叠
        rightPanel.open(.web(URL(string: "https://example.com")!))
        pane.tabMentionsForTesting.update((location: 0, query: ""))
        XCTAssertTrue(pane.tabMentionsForTesting.isOpen)
        XCTAssertTrue(slashPanel.isHidden)
        pane.tabMentionsForTesting.update(nil)
        XCTAssertFalse(slashPanel.isHidden)

        // 4. 鼠标点击候选行仅补全到输入框、收起面板，且不抢焦点
        pane.frame = NSRect(x: 0, y: 0, width: 920, height: 640)
        surface.input = "/comp"
        surface.slashUpdate(for: "/comp")
        pane.layoutSubtreeIfNeeded()

        func findTextView(in view: NSView) -> SubmittableTextView? {
            if let tv = view as? SubmittableTextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(in: sub) { return found }
            }
            return nil
        }
        let tv = try XCTUnwrap(findTextView(in: pane))
        XCTAssertTrue(window.makeFirstResponder(tv))

        guard let compactCell = slashPanel.itemCellForTesting(itemIndex: 0) else {
            return XCTFail("未找到 /compact 候选行")
        }
        compactCell.layoutSubtreeIfNeeded()
        let pt = compactCell.convert(NSPoint(x: compactCell.bounds.midX, y: compactCell.bounds.midY), to: nil)
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: pt, modifierFlags: [],
                                      timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                      eventNumber: 10, clickCount: 1, pressure: 1)!
        let up = NSEvent.mouseEvent(with: .leftMouseUp, location: pt, modifierFlags: [],
                                    timestamp: 0.05, windowNumber: window.windowNumber, context: nil,
                                    eventNumber: 11, clickCount: 1, pressure: 1)!
        compactCell.mouseDown(with: down)
        compactCell.mouseUp(with: up)

        XCTAssertEqual(surface.input, "/compact")
        XCTAssertFalse(surface.slashOpen)
        XCTAssertTrue(slashPanel.isHidden)
        XCTAssertTrue(window.firstResponder === tv, "点击「/」候选行不应抢走输入框焦点")
    }

    /// 桌面端「@」与「/」浮层应响应 .chatSlashAndSkeleton 主题槽位与 .waiThemeDidChange 实时刷新。
    func testDesktopDroplistsAdaptToThemeAndRevertToDefault() throws {
        let bundled = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("app-desktop/Resources/Themes", isDirectory: true)
        let suite = "DesktopDroplistThemeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let tempUser = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-droplist-theme-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempUser)
        }

        let isolated = ThemeStore(
            defaults: defaults, bundledRoot: bundled, userRoot: tempUser,
            environment: [:], watchUserDirectory: false
        )
        let defaultPalette = ComposerDroplistStyle.currentPalette(store: isolated)
        XCTAssertFalse(defaultPalette.isThemed)
        XCTAssertEqual(defaultPalette.panelBorderWidth, ComposerDroplistStyle.borderWidth)
        XCTAssertEqual(defaultPalette.selectedBorderWidth, 0)

        isolated.select("christmas-sleigh")
        let christmasPalette = ComposerDroplistStyle.currentPalette(store: isolated)
        XCTAssertTrue(christmasPalette.isThemed)
        XCTAssertEqual(christmasPalette.panelBorderWidth, 1)
        XCTAssertEqual(christmasPalette.selectedBorderWidth, 0.5)
        XCTAssertEqual(christmasPalette.panelBackground.alpha, 1.0, accuracy: 0.001)
        XCTAssertEqual(christmasPalette.panelBorder, isolated.active.tokens.userBubbleBorder.cgColor)

        // 验证 TabMentionPanelNSView 与 DesktopSlashPanelNSView 实时响应 ThemeStore.shared 切换
        let prevSaved = UserDefaults.standard.object(forKey: SettingsKeys.themeID)
        let prevID = ThemeStore.shared.active.id
        defer {
            ThemeStore.shared.select(prevID)
            if let prevSaved {
                UserDefaults.standard.set(prevSaved, forKey: SettingsKeys.themeID)
            } else {
                UserDefaults.standard.removeObject(forKey: SettingsKeys.themeID)
            }
        }
        guard ThemeStore.shared.theme(for: "christmas-sleigh") != nil else { return }

        let dir = tempUser.appendingPathComponent("tickets")
        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let surface = SurfaceState(center: center)
        let rightPanel = RightPanelModel()
        rightPanel.open(.web(URL(string: "https://example.com")!))

        let picker = TabMentionPicker(panel: rightPanel)
        picker.update((location: 0, query: ""))
        let mentionPanel = TabMentionPanelNSView()
        mentionPanel.bind(picker: picker)

        let slashPanel = DesktopSlashPanelNSView()
        slashPanel.bind(surface: surface)
        surface.input = "/"
        surface.slashUpdate(for: "/")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let host = FlippedNSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        mentionPanel.frame = NSRect(x: 10, y: 10, width: 300, height: 180)
        slashPanel.frame = NSRect(x: 10, y: 200, width: 360, height: 220)
        host.addSubview(mentionPanel)
        host.addSubview(slashPanel)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        ThemeStore.shared.select(ResolvedTheme.defaultID)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(mentionPanel.panelBorderColorForTesting, ComposerDroplistStyle.borderColor.cgColor)
        XCTAssertEqual(slashPanel.panelBorderColorForTesting, ComposerDroplistStyle.borderColor.cgColor)

        ThemeStore.shared.select("christmas-sleigh")
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        let expectedBorder = ThemeStore.shared.active.tokens.userBubbleBorder.cgColor
        XCTAssertEqual(mentionPanel.panelBorderColorForTesting, expectedBorder)
        XCTAssertEqual(slashPanel.panelBorderColorForTesting, expectedBorder)
        XCTAssertEqual(mentionPanel.panelBackgroundColorForTesting, slashPanel.panelBackgroundColorForTesting)

        let mentionCell = try XCTUnwrap(mentionPanel.itemCellForTesting(itemIndex: 0))
        let slashCell = try XCTUnwrap(slashPanel.itemCellForTesting(itemIndex: 0))
        XCTAssertEqual(mentionCell.layer?.borderWidth, 0.5)
        XCTAssertEqual(slashCell.layer?.borderWidth, 0.5)

        ThemeStore.shared.select(ResolvedTheme.defaultID)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(mentionPanel.panelBorderColorForTesting, ComposerDroplistStyle.borderColor.cgColor)
        XCTAssertEqual(slashPanel.panelBorderColorForTesting, ComposerDroplistStyle.borderColor.cgColor)
        XCTAssertEqual(mentionCell.layer?.borderWidth, 0)
        XCTAssertEqual(slashCell.layer?.borderWidth, 0)
    }

    /// 验证新建旁聊点击 Hero 小精灵切换无痕模式：顶栏胶囊、Hero 提示、输入栏胶囊/占位词与侧边栏帽标四端联动，主会话不可点。
    func testDesktopIncognitoHeroToggleHeaderComposerAndSidebar() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-incognito-ui-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let surface = SurfaceState(center: center)
        let nav = DesktopNavigation()
        nav.page = .session

        let mainPane = DesktopSessionPaneNSView(
            surface: surface, chat: center.mainChat, rightPanel: nav.rightPanel,
            stepPresenter: { _ in }, openInIsland: { _ in }
        )
        XCTAssertFalse(mainPane.isHeroSpriteInteractiveForTesting)

        let side = ChatSession(role: .side, agent: EchoAgentBridge(), permissionMode: .auto)
        center.chatSessions.append(side)
        surface.switchTo(side)

        let services = DesktopServices(sideChats: .fixed([]))
        let sidebar = DesktopSidebarNSView(
            surface: surface, navigation: nav, services: services, rootView: nil,
            openInIsland: { _ in }
        )
        let pane = DesktopSessionPaneNSView(
            surface: surface, chat: side, rightPanel: nav.rightPanel,
            stepPresenter: { _ in }, openInIsland: { _ in }
        )

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let host = FlippedNSView(frame: NSRect(x: 0, y: 0, width: 1120, height: 720))
        sidebar.frame = NSRect(x: 0, y: 0, width: DesktopSidebar.width, height: 720)
        pane.frame = NSRect(x: DesktopSidebar.width, y: 0, width: 1120 - DesktopSidebar.width, height: 720)
        host.addSubview(sidebar)
        host.addSubview(pane)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(pane.isHeroSpriteInteractiveForTesting)
        XCTAssertTrue(side.memoryEnabled)
        XCTAssertEqual(side.displayTitle, "新会话")
        XCTAssertFalse(pane.isIncognitoHeaderPillVisibleForTesting)
        XCTAssertFalse(pane.isIncognitoHintVisibleForTesting)
        XCTAssertFalse(pane.composerBarForTesting.isIncognitoPillVisibleForTesting)
        XCTAssertTrue(sidebar.scrollableIncognitoKeysForTesting().isEmpty)

        // 点击 Hero 小精灵切入无痕模式
        pane.clickHeroSpriteForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        host.layoutSubtreeIfNeeded()

        XCTAssertFalse(side.memoryEnabled)
        XCTAssertEqual(side.displayTitle, "无痕会话")
        XCTAssertTrue(pane.isIncognitoHeaderPillVisibleForTesting)
        XCTAssertTrue(pane.isIncognitoHintVisibleForTesting)
        XCTAssertTrue(pane.composerBarForTesting.isIncognitoPillVisibleForTesting)
        XCTAssertTrue(pane.composerBarForTesting.isIncognitoPillDismissibleForTesting)
        XCTAssertEqual(pane.composerBarForTesting.placeholderForTesting, "无痕提问，不会被记住")
        XCTAssertEqual(sidebar.scrollableIncognitoKeysForTesting(), ["open:" + side.id.uuidString])

        // 发送消息前再次点击切回普通模式
        pane.clickHeroSpriteForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        host.layoutSubtreeIfNeeded()

        XCTAssertTrue(side.memoryEnabled)
        XCTAssertEqual(side.displayTitle, "新会话")
        XCTAssertFalse(pane.isIncognitoHeaderPillVisibleForTesting)
        XCTAssertFalse(pane.isIncognitoHintVisibleForTesting)
        XCTAssertFalse(pane.composerBarForTesting.isIncognitoPillVisibleForTesting)
        XCTAssertTrue(sidebar.scrollableIncognitoKeysForTesting().isEmpty)

        // 重新切入无痕并发出首条消息后，输入栏胶囊转为不可点关闭状态
        pane.clickHeroSpriteForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        side.messages.append(ChatMessage(role: .user, text: "第一条无痕消息", isPrivateMessage: true))
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(pane.composerBarForTesting.isIncognitoPillVisibleForTesting)
        XCTAssertFalse(pane.composerBarForTesting.isIncognitoPillDismissibleForTesting)
    }

    func testMarqueeCatcherKeepsNonZeroLayerFillForRemotePreviewHitTest() {
        let catcher = MarqueeCatcherView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        XCTAssertTrue(catcher.wantsLayer)
        XCTAssertTrue(catcher.wantsUpdateLayer)
        let initialAlpha = catcher.layer?.backgroundColor?.alpha ?? 0
        XCTAssertGreaterThan(initialAlpha, 0)
        XCTAssertLessThan(initialAlpha, 0.01)

        catcher.layer?.backgroundColor = nil
        catcher.updateLayer()
        let updatedAlpha = catcher.layer?.backgroundColor?.alpha ?? 0
        XCTAssertGreaterThan(updatedAlpha, 0)
        XCTAssertLessThan(updatedAlpha, 0.01)
    }

    func testQuickLookPreviewSurvivesPanelCollapseExpandAndDoubleTearDown() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-ql-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileA = dir.appendingPathComponent("a.txt")
        let fileB = dir.appendingPathComponent("b.txt")
        try Data("a".utf8).write(to: fileA)
        try Data("b".utf8).write(to: fileB)

        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 240),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        window.contentView = root

        let preview = QuickLookPreviewNSView(url: fileA)
        preview.frame = root.bounds
        root.addSubview(preview)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // 模拟右侧面板收起：缓存视图从窗口移出，再展开时先在未挂载的 RightPanelNSView.init 里 update
        preview.removeFromSuperview()
        let unmountedPanel = NSView(frame: root.bounds)
        unmountedPanel.addSubview(preview)
        preview.update(url: fileA)
        preview.update(url: fileB)
        root.addSubview(unmountedPanel)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        preview.tearDown()
        preview.tearDown()
        preview.update(url: fileA)
        preview.removeFromSuperview()
    }
}
