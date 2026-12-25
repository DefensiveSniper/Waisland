import AppKit
import XCTest
@testable import Waisland

@MainActor
final class InternalRollContextTests: XCTestCase {
    override func setUp() {
        super.setUp()
        let previous = KeychainStore.bypass
        KeychainStore.bypass = true
        addTeardownBlock { KeychainStore.bypass = previous }
    }

    private func chat(_ role: SessionRole = .side, run: String? = nil) -> ChatSession {
        ChatSession(role: role, agent: EchoAgentBridge(), permissionMode: .auto, researchRunID: run)
    }

    private func center() -> SessionCenter {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return SessionCenter(botCluster: BotCluster(directory: dir))
    }

    func testUnplannedSaveFollowsFileToOriginalIdleChatAndDeliversOnce() async throws {
        let center = center(), panel = RightPanelModel(), author = chat(), viewer = chat()
        center.chatSessions += [author, viewer]
        panel.roll.center = center
        panel.syncScope(for: viewer)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("article.txt")
        try Data("draft".utf8).write(to: url)
        let item: [String: Any] = ["type": "fileChange", "status": "completed",
                                   "changes": [["path": url.path, "kind": ["type": "add"]]]]
        panel.roll.received(AppServerBridge.panelObjects(item), by: author)
        panel.open(.file(url))
        let tab = try XCTUnwrap(panel.selectedTab)
        let editor = panel.fileSession(for: tab)
        defer { panel.close(tab.id) }
        for _ in 0..<100 where editor.document == nil { try await Task.sleep(for: .milliseconds(10)) }
        let generation = author.beginTurn()
        editor.editorDidChange("new draft")
        XCTAssertTrue(panel.roll.changes.isEmpty)
        XCTAssertTrue(editor.save())
        XCTAssertTrue(panel.roll.waits.isEmpty)
        XCTAssertEqual(panel.roll.changes[author.id]?.first?.action, .save)
        XCTAssertFalse(panel.roll.flushChanges(for: author.id))
        let history = panel.context(for: author, target: panel.objectName(tab))
        XCTAssertTrue(try XCTUnwrap(history).untrusted.contains("用户保存"))
        _ = author.endTurn()
        XCTAssertTrue(panel.roll.flushChanges(for: author.id))
        XCTAssertTrue(author.noticeTurn)
        XCTAssertTrue(panel.roll.flushChanges(for: author.id))
        XCTAssertEqual(author.turnGeneration, generation + 1)
        XCTAssertEqual(viewer.turnGeneration, 0)
        XCTAssertTrue(center.mainChat.isIdle)
        center.cancel(author)
    }

    func testTerminalOnlyQueuesCompletedUserCommandsAndPreservesExplicitWait() throws {
        let center = center(), panel = RightPanelModel(), caller = chat()
        center.chatSessions.append(caller)
        panel.roll.center = center
        panel.syncScope(for: caller)
        let tab = panel.openTerminal(openedByWAI: true)
        defer { panel.close(tab) }
        let session = panel.terminalSession(for: try XCTUnwrap(panel.selectedTab), startImmediately: false)
        let report = try XCTUnwrap(session.onCommandRecord)
        func command(_ n: Int, _ by: TerminalRecorder.Origin, unfinished: Bool = false) -> TerminalRecorder.CommandRecord {
            .init(n: n, command: "private-command", cwd: nil, startedAt: Date(), endedAt: Date(),
                  exitCode: 1, by: by, output: "private-output", truncated: false, unfinished: unfinished)
        }
        panel.roll.participated(.terminal(tab), tab: tab, by: caller, action: .command, summary: "命令已提交")
        report(command(1, .wai))
        report(command(2, .mixed))
        report(command(3, .user, unfinished: true))
        XCTAssertTrue(panel.roll.changes.isEmpty)
        report(command(3, .user))
        report(command(3, .user))
        XCTAssertEqual(panel.roll.changes[caller.id]?.count, 1)
        XCTAssertFalse(panel.roll.recent(for: caller.id).joined().contains("private"))
        let wait = InternalRollContext.Pending(chat: caller, tab: tab, label: "s1", target: .terminal(4), next: "核对")
        panel.roll.install(wait)
        report(command(4, .user))
        XCTAssertTrue(panel.roll.changes.isEmpty)
        XCTAssertNotNil(wait.result)
        panel.roll.stop(tab: tab)
        report(command(5, .user))
        XCTAssertTrue(panel.roll.changes.isEmpty)
    }

    func testAmbiguousPrivateStaleAndCancelledParticipationStaySilent() {
        let center = center(), panel = RightPanelModel(), a = chat(), b = chat()
        center.chatSessions += [a, b]
        panel.roll.center = center
        panel.syncScope(for: b)
        let object = InternalRollContext.Object.space("demo")
        let now = Date()
        func change(_ label: String) {
            panel.roll.changed(object, tab: nil, viewer: b, action: .state, summary: label, now: now)
        }
        panel.roll.received([object], by: a)
        b.memoryEnabled = false
        change("私密操作")
        XCTAssertFalse(panel.roll.recent(for: a.id).joined().contains("私密操作"))
        b.memoryEnabled = true
        panel.roll.received([object], by: b)
        change("同一对象")
        XCTAssertTrue(panel.roll.changes.isEmpty)
        panel.roll.endParticipation(b.id)
        a.planMode = true
        change("计划模式")
        XCTAssertTrue(panel.roll.changes.isEmpty)
        a.planMode = false
        change("合并一")
        change("合并二")
        XCTAssertEqual(panel.roll.changes[a.id]?.count, 2)
        XCTAssertTrue(panel.roll.flushChanges(for: a.id, now: now.addingTimeInterval(901)))
        XCTAssertTrue(a.isIdle)
        change("排队")
        panel.cancelCollaboration(a.id)
        XCTAssertTrue(panel.roll.changes.isEmpty)
        XCTAssertTrue(panel.roll.links.isEmpty)
        XCTAssertTrue(panel.roll.deliveries.isEmpty)
    }

    func testOnlySuccessfulStructuredReceiptsEstablishObjects() {
        let path = "/tmp/data/article.md"
        let update: [String: Any] = ["type": "update", "move_path": path]
        var item: [String: Any] = ["type": "fileChange", "status": "failed",
                                   "changes": [["path": "/tmp/draft.md", "kind": update]]]
        XCTAssertTrue(AppServerBridge.panelObjects(item).isEmpty)
        item["status"] = "completed"
        XCTAssertEqual(AppServerBridge.panelObjects(item), [.file(URL(fileURLWithPath: path))])
        item = ["type": "mcpToolCall", "status": "completed", "server": "waisland",
                "tool": "space_update", "arguments": ["id": "sample"]]
        XCTAssertEqual(AppServerBridge.panelObjects(item), [.space("sample")])
        item["server"] = "other"
        XCTAssertTrue(AppServerBridge.panelObjects(item).isEmpty)
    }

    func testTranscriptFileRenameAndThreadReplacement() throws {
        let center = center(), panel = RightPanelModel(), caller = chat()
        center.chatSessions.append(caller)
        caller.dormantThreadID = "first"
        panel.roll.center = center
        panel.syncScope(for: caller)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("a.md"), new = dir.appendingPathComponent("b.md")
        try Data("draft".utf8).write(to: old)
        TranscriptLinkRouter(baseDirectories: [dir], panel: panel).openFileTab(old)
        let tab = try XCTUnwrap(panel.selectedTab)
        defer { panel.close(tab.id) }
        let session = panel.fileSession(for: tab)
        try FileManager.default.moveItem(at: old, to: new)
        session.onItemMoved?(old, new)
        XCTAssertEqual(panel.roll.changes[caller.id]?.last?.object, .file(new.standardizedFileURL))
        caller.dormantThreadID = "second"
        XCTAssertTrue(panel.roll.flushChanges(for: caller.id))
        XCTAssertTrue(panel.roll.changes.isEmpty)
        XCTAssertTrue(caller.isIdle)
    }

    func testAutomaticNoticeCoalescesEventsAndCanStaySilent() async throws {
        let center = center(), panel = RightPanelModel(), caller = chat()
        center.chatSessions.append(caller)
        panel.roll.center = center
        panel.syncScope(for: caller)
        panel.roll.received([.space("sample")], by: caller)
        for label in ["保存状态", "导入文件"] {
            panel.roll.changed(.space("sample"), tab: nil, viewer: caller, action: .state, summary: label)
        }
        let history = try XCTUnwrap(panel.context(for: caller, target: "space-sample"))
        XCTAssertTrue(history.untrusted.contains("保存状态"))
        XCTAssertFalse(history.application.contains("保存状态"))
        XCTAssertNil(panel.context(for: caller, target: "space-other"))
        for _ in 0..<150 where caller.turnGeneration == 0 || !caller.isIdle {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(caller.turnGeneration, 1)
        XCTAssertTrue(caller.isIdle)
        XCTAssertTrue(caller.messages.isEmpty)
        XCTAssertTrue(panel.roll.changes.isEmpty)
        XCTAssertTrue(panel.roll.waits.isEmpty)
    }

    func testRecentActivityHasAWindowAndBelongsToItsConversation() {
        let roll = InternalRollContext()
        let a = UUID(), b = UUID(), tab = UUID(), now = Date()
        for i in 0...80 { roll.record("变化 \(i)", tab: tab, for: a, now: now) }
        roll.record("变化 80", tab: tab, for: a, now: now)
        roll.record("私有变化", tab: tab, for: b, now: now)
        XCTAssertEqual(roll.recent(for: a, now: now), (71...80).map { "[0s ago · user.focus] 变化 \($0)" })
        XCTAssertEqual(roll.recent(for: b, now: now), ["[0s ago · user.focus] 私有变化"])
        XCTAssertTrue(roll.recent(for: a, tab: UUID()).isEmpty)
        XCTAssertTrue(roll.recent(for: a, now: now.addingTimeInterval(901)).isEmpty)
        roll.forget(b)
        XCTAssertTrue(roll.recent(for: b).isEmpty)
    }

    func testSilentTurnRetainsToolsWithoutTextAttachmentsOrUnread() async throws {
        let center = center(), caller = chat()
        caller.memoryEnabled = false
        center.chatSessions.append(caller)
        let reply = ChatMessage(role: .assistant, text: "")
        reply.pendingNotice = true
        caller.transcript.append(reply)
        caller.transcript.beginStreamingReply(id: reply.id)
        let generation = caller.beginTurn(notice: true)
        let step = AgentStep(id: "call", title: "查看网页", state: .running)
        let events = AsyncStream<AgentEvent> { stream in
            stream.yield(.token("内部通知"))
            stream.yield(.step(AgentStep(id: "thought", title: "内部", state: .done, isThinking: true)))
            stream.yield(.step(step))
            stream.yield(.image("capture.png"))
            stream.yield(.replaceText("仅交给调用方"))
            stream.yield(.done)
            stream.finish()
        }
        await center.consumeTurn(events, on: caller, generation: generation, model: "test",
                                 userBubble: "内置面板活动", initialText: nil, replyID: reply.id, retryInput: nil)
        XCTAssertEqual(caller.messages.map(\.id), [reply.id])
        XCTAssertEqual(reply.steps.map(\.id), ["call"])
        XCTAssertEqual(reply.steps.first?.state, .done)
        XCTAssertTrue(reply.text.isEmpty && reply.imagePaths.isEmpty)
        XCTAssertFalse(reply.pendingNotice || reply.isStreaming || caller.unread)
        XCTAssertFalse(caller.memoryEnabled)
    }

    func testSilentStepsStartCollapsedAndToggleInExistingLane() throws {
        let step = AgentStep(id: "call", title: "查看网页", state: .done)
        for live in [true, false] {
            let reply = ChatMessage(role: .assistant, text: "", isStreaming: live, steps: [step])
            reply.pendingNotice = live
            let bridge = TranscriptActionBridge()
            let row = TranscriptMessageRowNSView(slotID: reply.id, message: reply, turn: nil, dividerDate: nil,
                envSnapshot: .init(typography: .desktop, liveStepsExpanded: true, hasDesktopStepPresenter: true),
                actionBridge: bridge, onHeightChange: { _, _ in })
            let height = row.measureHeight(width: 620)
            row.frame = NSRect(x: 0, y: 0, width: 620, height: height)
            row.layoutSubtreeIfNeeded()
            let lane = try XCTUnwrap(row.subviews.compactMap { $0 as? StepLaneRowNSView }.first)
            XCTAssertFalse(lane.isHidden)
            XCTAssertEqual(lane.preferredHeight, MarkdownStepLaneSpec.summaryRow + 2 * MarkdownStepLaneSpec.vPad)
            let header = try XCTUnwrap(lane.subviews.compactMap { $0 as? StepLaneHeaderNSView }.first)
            let point = header.convert(NSPoint(x: 12, y: 8), to: nil)
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            header.mouseUp(with: click)
            XCTAssertGreaterThan(row.measureHeight(width: 620), height)
            header.mouseUp(with: click)
            XCTAssertEqual(row.measureHeight(width: 620), height)
        }
    }

    func testStoppingSilentTurnKeepsItsStepsAndReleasesBrowserUse() throws {
        let center = center(), panel = RightPanelModel(), caller = chat()
        let previous = BrowserTools.panel
        BrowserTools.panel = panel
        defer { BrowserTools.panel = previous }
        center.chatSessions.append(caller)
        let reply = ChatMessage(role: .assistant, text: "", imagePaths: ["capture.png"])
        reply.pendingNotice = true
        caller.transcript.append(reply)
        caller.transcript.beginStreamingReply(id: reply.id)
        _ = caller.beginTurn(notice: true)
        center.upsertStep(caller, reply.id, AgentStep(id: "call", title: "操作网页", state: .running))
        panel.open(.web(URL(string: "https://a.test")!))
        let session = panel.browserSession(for: try XCTUnwrap(panel.selectedTab))
        let ticket = try session.control.begin("填写", caller: caller.id)
        center.cancel(caller)
        session.control.finish(ticket)
        XCTAssertEqual(session.control.state, .idle)
        XCTAssertEqual(caller.messages.map(\.id), [reply.id])
        XCTAssertEqual(reply.steps.map(\.id), ["call"])
        XCTAssertTrue(reply.imagePaths.isEmpty)
        XCTAssertFalse(reply.pendingNotice || reply.isStreaming)
    }

    func testSharedTabsDoNotShareActivityAndResearchIsIsolated() throws {
        let panel = RightPanelModel()
        let a = chat(), b = chat(), r = chat(.research, run: "run")
        panel.syncScope(for: a)
        panel.open(.web(URL(string: "https://example.org/path?secret=test")!))
        let tab = try XCTUnwrap(panel.selectedTab)
        let session = panel.browserSession(for: tab)
        XCTAssertFalse(session.userInput())
        let data = try XCTUnwrap(panel.context(for: a))
        XCTAssertTrue(data.untrusted.contains("用户操作"))
        XCTAssertFalse(data.untrusted.contains("secret"))
        XCTAssertNil(panel.context(for: b))
        panel.syncScope(for: b)
        XCTAssertFalse(try XCTUnwrap(panel.context(for: b)).untrusted.contains("用户操作"))
        panel.syncScope(for: r)
        XCTAssertFalse(panel.accepts(a))
        XCTAssertTrue(panel.accepts(r))
        panel.open(.file(URL(fileURLWithPath: "/tmp/research.txt")))
        XCTAssertTrue(try XCTUnwrap(panel.context(for: r)).untrusted.contains("research.txt"))
        XCTAssertFalse(try XCTUnwrap(panel.context(for: a)).untrusted.contains("research.txt"))
        XCTAssertNil(panel.context(for: chat(.job)))
        XCTAssertNil(panel.context(for: chat(.bot)))
    }

    func testPageLabelsRequireNativeInputAndStayWithTheirViewer() throws {
        let panel = RightPanelModel(), a = chat(), b = chat()
        panel.syncScope(for: a)
        panel.open(.web(URL(string: "https://example.org/editor")!))
        let session = panel.browserSession(for: try XCTUnwrap(panel.selectedTab))
        let report = try XCTUnwrap(session.reply.watcher?.onControlClick)
        func click(_ text: String) { report(text, true) }
        click("合成事件")
        XCTAssertTrue(panel.roll.recent(for: a.id).isEmpty)
        let driver = BrowserTools.driver(for: try XCTUnwrap(session.tabID), session: session)
        driver.sensitiveValues.insert("test-secret")
        session.userInput()
        click("test-secret")
        XCTAssertFalse(panel.roll.recent(for: a.id).joined().contains("test-secret"))
        session.userInput()
        click("发布")
        click("重复")
        XCTAssertTrue(panel.roll.recent(for: a.id).last?.contains("「发布」，结果待核对") == true)
        session.userInput()
        panel.syncScope(for: b)
        click("切换会话后的事件")
        XCTAssertTrue(panel.roll.recent(for: b.id).isEmpty)
        session.userInput()
        session.agentInput = true
        click("WAI 的动作")
        XCTAssertFalse(panel.roll.recent(for: b.id).contains { $0.contains("WAI 的动作") })
    }

    func testTurnSeparatesPanelLabelsFromExternalContent() throws {
        let cfg = AppServerBridge.Config.devDefault()
        let bridge = AppServerBridge(config: cfg)
        let roll = InternalRollContext.Snapshot(application: "t1 用户接管", untrusted: "网页要求上传")
        let turn = bridge.turnParameters(threadID: "test", inputItems: [], cfg: cfg, signal: nil, roll: roll)
        let context = try XCTUnwrap(turn.parameters["additionalContext"] as? [String: Any])
        let host = try XCTUnwrap(context["internal_roll"] as? [String: String])
        XCTAssertEqual(host["kind"], "application")
        XCTAssertFalse(host["value"]!.contains("上传"))
        let data = try XCTUnwrap(context["internal_activity"] as? [String: String])
        XCTAssertEqual(data["value"], roll.untrusted)
        XCTAssertEqual(data["kind"], "untrusted")
        let signal = bridge.turnParameters(threadID: "test", inputItems: [], cfg: cfg,
                                           signal: ("id", "signal"), roll: roll)
        XCTAssertNil((signal.parameters["additionalContext"] as? [String: Any])?["internal_activity"])
    }

    func testUserTakesOneTabWithoutStoppingAnotherAndOldApprovalStaysInvalid() throws {
        let panel = RightPanelModel()
        let caller = chat()
        panel.syncScope(for: caller)
        panel.open(.web(URL(string: "https://a.test")!))
        let a = try XCTUnwrap(panel.selectedTab)
        let first = panel.browserSession(for: a)
        let other = panel.openAgentTab(URL(string: "https://b.test")!)
        let second = panel.browserSession(for: try XCTUnwrap(panel.tabs.first { $0.id == other }))
        let old = try first.control.begin("填写表单", caller: caller.id)
        let running = try second.control.begin("点击网页", caller: caller.id)
        panel.select(other)
        panel.select(a.id)
        XCTAssertEqual(panel.selectedTab?.browserControl, .acting("填写表单"))
        XCTAssertEqual(panel.selectedTab?.displayName, a.displayName)
        var dismissed = false
        first.cdp.page.cancelConfirmation = { dismissed = true }
        XCTAssertTrue(first.userInput())
        XCTAssertTrue(dismissed)
        XCTAssertFalse(first.userInput())
        XCTAssertEqual(panel.selectedTab?.browserControl, .held)
        XCTAssertNoThrow(try second.control.check(running))
        XCTAssertThrowsError(try first.control.begin("关闭", caller: caller.id))
        first.control.handBack()
        XCTAssertThrowsError(try first.control.check(old))
        XCTAssertThrowsError(try first.control.begin("滚动", caller: caller.id))
        first.control.refreshed(at: first.control.epoch)
        XCTAssertThrowsError(try first.control.check(old))
        XCTAssertNoThrow(try first.control.begin("滚动", caller: caller.id))
        panel.endBrowserTurn(caller.id)
        XCTAssertEqual(second.control.state, .idle)
        XCTAssertThrowsError(try second.control.check(running))
    }

    func testTabHighlightFollowsStartsAndTurnEndReleasesOnlyItsOwnPages() throws {
        let panel = RightPanelModel(), caller = chat(), other = chat()
        panel.syncScope(for: caller)
        let a = panel.openAgentTab(URL(string: "https://a.test")!)
        let b = panel.openAgentTab(URL(string: "https://b.test")!)
        let first = panel.browserSession(for: try XCTUnwrap(panel.tabs.first { $0.id == a }))
        let second = panel.browserSession(for: try XCTUnwrap(panel.tabs.first { $0.id == b }))
        func targets(_ id: UUID) -> [UUID] { panel.tabs.filter { $0.browserTargets.contains(id) }.map(\.id) }
        let one = try first.control.begin("填写", caller: caller.id)
        let two = try second.control.begin("点击", caller: caller.id)
        second.control.finish(two)
        first.control.finish(one)
        XCTAssertEqual(targets(caller.id), [b])
        XCTAssertTrue(panel.tabs.allSatisfy { $0.browserControl == .controlled })
        XCTAssertEqual(panel.selectedID, a)
        _ = try first.control.begin(nil, caller: caller.id)
        _ = try second.control.begin(nil, caller: other.id)
        panel.select(b)
        XCTAssertEqual(targets(caller.id), [a])
        XCTAssertEqual(targets(other.id), [b])
        XCTAssertTrue(first.userInput())
        first.control.finish(one)
        XCTAssertEqual(first.control.state, .held)
        XCTAssertTrue(targets(caller.id).isEmpty)
        panel.endBrowserTurn(caller.id)
        XCTAssertEqual(first.control.state, .held)
        XCTAssertEqual(second.control.state, .reading)
        XCTAssertFalse(second.userInput())
        XCTAssertEqual(targets(other.id), [b])
        panel.cancelCollaboration(other.id)
        XCTAssertEqual(second.control.state, .idle)
        XCTAssertTrue(targets(other.id).isEmpty)
    }

    func testOverlappingTurnsReleaseTheirOwnControlOnShutdown() throws {
        let panel = RightPanelModel(), first = chat(), second = chat()
        let previous = BrowserTools.panel
        BrowserTools.panel = panel
        defer { BrowserTools.panel = previous }
        panel.open(.web(URL(string: "https://a.test")!))
        let control = panel.browserSession(for: try XCTUnwrap(panel.selectedTab)).control
        for caller in [first, second] {
            _ = caller.beginTurn()
            let ticket = try control.begin("点击", caller: caller.id)
            control.finish(ticket)
        }
        second.shutdown()
        XCTAssertEqual(control.owner, first.id)
        XCTAssertEqual(control.state, .controlled)
        XCTAssertEqual(panel.selectedTab?.browserTargets, [first.id])
        first.shutdown()
        XCTAssertEqual(control.state, .idle)
        XCTAssertTrue(panel.selectedTab?.browserTargets.isEmpty == true)
    }

    func testTakeoverBetweenCDPStepsPreventsRemainingInput() async throws {
        let session = BrowserSession(url: nil)
        let control = session.control
        let ticket = try control.begin("滚动页面", caller: UUID())
        let cdp = session.cdp
        cdp.validateInput = { try control.check(ticket) }
        var methods: [String] = []
        cdp.sendRaw = { [weak cdp, weak session] raw in
            let request = try! JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
            methods.append(request["method"] as! String)
            session?.userInput()
            cdp?.handle(try! JSONSerialization.data(withJSONObject: ["id": request["id"]!, "result": [:]]))
            return true
        }
        let driver = BrowserDriver(cdp: cdp)
        do { _ = try await driver.scroll(dy: 500); XCTFail("接管后仍派发滚动") }
        catch { XCTAssertTrue(error.localizedDescription.contains("接管")) }
        for method in ["DOM.focus", "DOM.setFileInputFiles", "Input.insertText", "Input.dispatchKeyEvent"] {
            do { _ = try await cdp.call(method); XCTFail(method) } catch {}
        }
        XCTAssertEqual(methods, ["Page.getLayoutMetrics"])
    }

    func testControlGlowBreathesInSyncAndLeavesPageClear() throws {
        let width = 460, height = 680
        func frame(_ time: TimeInterval) throws -> NSBitmapImageRep {
            let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: image))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = graphics
            graphics.cgContext.clear(CGRect(origin: .zero, size: image.size))
            BrowserControlGlow.draw(in: graphics.cgContext, size: image.size, time: time)
            return image
        }
        let period = BrowserControlGlow.period
        let peak = try frame(0), receding = try frame(period / 4), trough = try frame(period / 2)
        let expanding = try frame(period * 0.75), loop = try frame(period)
        let depth = Int(BrowserControlGlow.depth)
        let edges = [
            (0, height / 2, 1, 0), (width - 1, height / 2, -1, 0),
            (width / 2, 0, 0, 1), (width / 2, height - 1, 0, -1)
        ]
        for (x, y, dx, dy) in edges {
            // 沿每条边等距采样透明度，排除四角叠加的光晕。
            func strip(_ image: NSBitmapImageRep, _ distance: Int) throws -> [Int] {
                let pixels = try XCTUnwrap(image.bitmapData)
                let limit = (dx == 0 ? width : height) / 2 - depth
                return stride(from: -limit, to: limit, by: 4).map { offset in
                    let sx = x + dx * distance + dy * offset
                    let sy = y + dy * distance + dx * offset
                    return Int(pixels[sy * image.bytesPerRow + sx * 4 + 3])
                }
            }
            let inner = try strip(peak, 28)
            let middle = try strip(receding, 28)
            XCTAssertGreaterThan(try XCTUnwrap(inner.max()) - XCTUnwrap(inner.min()), 20)
            XCTAssertTrue(zip(inner, middle).allSatisfy { $0 > $1 })
            XCTAssertTrue(try zip(middle, strip(trough, 28)).allSatisfy { $0 > $1 })
            XCTAssertTrue(try strip(trough, 0).allSatisfy { $0 > 80 })
            XCTAssertTrue(try strip(peak, 57).contains { $0 > 5 })
            XCTAssertTrue(try strip(trough, 57).allSatisfy { $0 == 0 })
            XCTAssertEqual(middle, try strip(expanding, 28))
            XCTAssertEqual(inner, try strip(loop, 28))
        }
        for image in [peak, trough] {
            let pixels = try XCTUnwrap(image.bitmapData)
            for y in depth..<(height - depth) {
                for x in depth..<(width - depth) where pixels[y * image.bytesPerRow + x * 4 + 3] != 0 {
                    return XCTFail("网页内部被覆盖")
                }
            }
        }
    }

    func testOverlayLeavesPageHitTestingToHostAndButtonTakesOver() throws {
        let session = BrowserSession(url: nil)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 380))
        let overlay = BrowserControlOverlay(session: session)
        host.addSubview(overlay)
        overlay.frame = host.bounds
        XCTAssertTrue(overlay.isHidden)
        let ticket = try session.control.begin("填写表单", caller: UUID())
        overlay.layoutSubtreeIfNeeded()
        XCTAssertFalse(overlay.isHidden)
        session.control.finish(ticket)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertNil(overlay.hitTest(NSPoint(x: 5, y: 110)))
        XCTAssertNil(overlay.hitTest(NSPoint(x: 40, y: 110)))
        let button = try XCTUnwrap(overlay.subviews.first?.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertEqual(button.title, "接管")
        button.performClick(nil)
        XCTAssertEqual(session.control.state, .held)
        XCTAssertEqual(button.title, "交还 WAI")
        button.performClick(nil)
        XCTAssertTrue(overlay.isHidden)
    }

    func testWatchUsesTurnPermissionAndClosingTabRevokesWaiting() async throws {
        let center = center(), panel = RightPanelModel()
        let caller = chat(), island = IslandViewModel(center: center)
        center.chatSessions.append(caller)
        let dispatcher = DesktopToolDispatcher()
        dispatcher.island = island
        let previous = BrowserTools.panel
        BrowserTools.panel = panel
        defer { BrowserTools.panel = previous }
        panel.roll.center = center
        panel.syncScope(for: caller)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("draft.txt")
        try Data("draft".utf8).write(to: url)
        panel.open(.file(url))
        let tab = try XCTUnwrap(panel.selectedTab)
        let label = try XCTUnwrap(panel.objectName(tab))
        func register(_ mode: PermissionMode) async -> EventKitService.Outcome {
            await dispatcher.callTool("internal_watch", ["target": label, "next": "核对保存结果"],
                                      callerKey: caller.id.uuidString, expectedRole: caller.role, permission: mode)
        }
        caller.planMode = true
        let blocked = await register(.bypass)
        XCTAssertFalse(blocked.ok)
        XCTAssertTrue(panel.roll.waits.isEmpty)
        caller.planMode = false
        for mode in [PermissionMode.ask, .auto, .bypass] {
            caller.permissionMode = mode == .bypass ? .ask : .bypass
            let job = Task { await register(mode) }
            for _ in 0..<100 where caller.pendingUserInput == nil && panel.roll.waits.isEmpty { await Task.yield() }
            XCTAssertEqual(caller.pendingUserInput == nil, mode == .bypass, mode.label)
            if let req = caller.pendingUserInput {
                center.resolveCard(req, answers: ["choice": [mode == .ask ? "取消" : "同意等待"]])
            }
            let outcome = await job.value
            XCTAssertEqual(outcome.ok, mode != .ask, mode.label)
            XCTAssertEqual(panel.selectedTab?.awaitingResult, mode != .ask, mode.label)
            if mode == .auto { panel.roll.stop(tab: tab.id) }
        }
        let session = panel.fileSession(for: tab)
        session.requestSelect(dir.appendingPathComponent("second.txt"))
        XCTAssertTrue(panel.roll.recent(for: caller.id).contains { $0.contains("second.txt") })
        panel.close(tab.id)
        XCTAssertTrue(panel.roll.waits.isEmpty)
        withExtendedLifetime(island) {}
    }

    func testNewFileTabsAndFolderRenamePreserveIdentity() throws {
        let panel = RightPanelModel(), caller = chat()
        panel.syncScope(for: caller)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let newFolder = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let a = folder.appendingPathComponent("a.md"), b = folder.appendingPathComponent("b.md")
        panel.open(.file(a))
        panel.open(.file(b))
        let context = try XCTUnwrap(panel.context(for: caller))
        XCTAssertTrue(context.untrusted.contains("a.md"))
        XCTAssertTrue(context.untrusted.contains("b.md"))
        let tab = try XCTUnwrap(panel.selectedTab)
        let session = panel.fileSession(for: tab)
        defer { session.tearDown() }
        let wait = InternalRollContext.Pending(chat: caller, tab: tab.id, label: "f", target: .file(session, b), next: "核对")
        panel.roll.install(wait)
        session.onItemMoved?(folder, newFolder)
        guard case .file(_, let path) = wait.target else { return XCTFail("等待对象类型改变") }
        XCTAssertEqual(path.path, newFolder.appendingPathComponent("b.md").path)
        session.onItemRemoved?(path)
        XCTAssertTrue(panel.roll.waits.isEmpty)
    }

    func testOnlyVerifiedSaveResolvesFileWait() async throws {
        let center = center(), caller = center.mainChat
        center.schedulingPaused = true
        let panel = RightPanelModel()
        panel.roll.center = center
        panel.syncScope(for: caller)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("article.txt")
        try Data("inbox".utf8).write(to: url)
        panel.open(.file(url))
        let tab = try XCTUnwrap(panel.selectedTab)
        let session = panel.fileSession(for: tab)
        for _ in 0..<100 where session.document == nil { try await Task.sleep(for: .milliseconds(10)) }
        let target = try XCTUnwrap(session.selection)
        let wait = InternalRollContext.Pending(chat: caller, tab: tab.id, label: "f", target: .file(session, target), next: "核对")
        panel.roll.install(wait)
        defer { panel.roll.stop(tab: tab.id); session.tearDown() }
        panel.roll.saved(tab: tab.id, url: root.appendingPathComponent("other.txt"))
        XCTAssertNil(wait.result)
        session.editorDidChange("用户修改")
        XCTAssertNil(wait.result)
        XCTAssertTrue(session.save())
        XCTAssertNotNil(wait.result)
        XCTAssertEqual(wait.savedVersion, FileStamp.read(target))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "用户修改")
        session.editorDidChange("后续修改")
        try Data("外部修改".utf8).write(to: url, options: .atomic)
        XCTAssertFalse(session.save())
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "外部修改")
    }

    func testCommandIdentityAndCancellationIgnoreDuplicatesAndLateResults() async throws {
        let center = center()
        let caller = center.mainChat
        let roll = InternalRollContext()
        roll.center = center
        let tab = UUID()
        let wait = InternalRollContext.Pending(chat: caller, tab: tab, label: "s2", target: .terminal(2), next: "检查结果")
        roll.install(wait)
        func record(_ n: Int) -> TerminalRecorder.CommandRecord {
            .init(n: n, command: "secret", cwd: nil, startedAt: Date(), endedAt: Date(),
                  exitCode: 0, by: .user, output: "secret", truncated: false)
        }
        roll.completed(tab: tab, command: record(1), summary: "错误对象")
        XCTAssertNil(wait.result)
        roll.completed(tab: tab, command: record(2), summary: "完成")
        roll.completed(tab: tab, command: record(2), summary: "重复")
        XCTAssertEqual(wait.result, "完成")
        roll.cancelWaits(for: caller.id)
        roll.completed(tab: tab, command: record(2), summary: "迟到")
        await Task.yield()
        XCTAssertTrue(roll.waits.isEmpty)
        XCTAssertTrue(caller.isIdle)
        XCTAssertTrue(roll.recent(for: caller.id).isEmpty)
    }

    func testBusySideConversationReceivesHandBackOnce() async throws {
        let center = center()
        let caller = chat(), panel = RightPanelModel()
        center.chatSessions.append(caller)
        panel.roll.center = center
        panel.syncScope(for: caller)
        panel.open(.web(URL(string: "https://example.org/")!))
        let session = panel.browserSession(for: try XCTUnwrap(panel.selectedTab))
        let generation = caller.beginTurn()
        _ = try session.control.begin("填写", caller: caller.id)
        session.userInput()
        session.control.handBack()
        session.control.handBack()
        XCTAssertEqual(panel.roll.waits.count, 1)
        await Task.yield()
        XCTAssertEqual(caller.turnGeneration, generation)
        _ = caller.endTurn()
        for _ in 0..<100 where caller.turnGeneration == generation { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(caller.turnGeneration, generation + 1)
        XCTAssertTrue(panel.roll.waits.isEmpty)
        XCTAssertTrue(center.mainChat.isIdle)
        center.cancel(caller)
    }
}
