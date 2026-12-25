import AppKit
import XCTest
@testable import Waisland

@MainActor
final class BrowserFeedbackTests: XCTestCase {
    func testBrowserPickerClickDragAndCancellation() async throws {
        let channel = CDPChannel()
        let reply = PageReply(cdp: channel)
        let watcher = try XCTUnwrap(reply.watcher)
        let picker = BrowserPickerView(reply: reply, watcher: watcher)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = picker
        defer { reply.cancelPicking() }
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 200 - y), modifierFlags: [],
                               timestamp: 0, windowNumber: window.windowNumber, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        // 以两倍像素标出反向框选的上下边界，验证裁剪方向和偏移。
        let screen = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 400,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        var red = [255, 0, 0], blue = [0, 0, 255]
        screen.setPixel(&red, atX: 0, y: 40)
        screen.setPixel(&blue, atX: 239, y: 159)
        let png = try XCTUnwrap(screen.representation(using: .png, properties: [:]))
        var captures = 0
        channel.sendRaw = { [weak channel] raw in
            let request = try! JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
            let params = request["params"] as! [String: Any]
            var result: [String: Any] = [:]
            switch request["method"] as! String {
            case "DOM.getNodeForLocation":
                XCTAssertEqual(params["x"] as? Int, 70)
                XCTAssertEqual(params["y"] as? Int, 440)
                result["backendNodeId"] = 7
            case "DOM.getContentQuads": result["quads"] = [[50, 35, 75, 35, 75, 45, 50, 45]]
            case "Page.getLayoutMetrics": result["cssVisualViewport"] = ["pageX": 10, "pageY": 400, "zoom": 2, "clientWidth": 300, "clientHeight": 200]
            case "Page.captureScreenshot":
                captures += 1
                XCTAssertNil(params["clip"])
                result["data"] = png.base64EncodedString()
            case "Runtime.evaluate", "DOM.resolveNode", "Accessibility.getPartialAXTree": break
            default: XCTFail(raw)
            }
            channel?.handle(try! JSONSerialization.data(withJSONObject: ["id": request["id"]!, "result": result]))
            return true
        }
        reply.togglePicking()
        picker.mouseDown(with: event(.leftMouseDown, 120, 80))
        picker.mouseUp(with: event(.leftMouseUp, 121, 81))
        for _ in 0..<100 where reply.picking { try await Task.sleep(for: .milliseconds(5)) }
        guard case .element(let element)? = reply.anchor?.target else { return XCTFail("点选元素") }
        XCTAssertEqual(element.backendNodeId, 7)
        XCTAssertEqual(reply.anchor?.first, CGRect(x: 100, y: 70, width: 50, height: 20))
        XCTAssertEqual(captures, 0)

        reply.togglePicking()
        picker.mouseDown(with: event(.leftMouseDown, 120, 80))
        picker.mouseDragged(with: event(.leftMouseDragged, -10, 20))
        picker.mouseUp(with: event(.leftMouseUp, -10, 20))
        for _ in 0..<100 where reply.picking { try await Task.sleep(for: .milliseconds(5)) }
        guard case .region(_, _, let image)? = reply.anchor?.target else { return XCTFail("反向框选") }
        defer { try? FileManager.default.removeItem(at: image) }
        let crop = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: image)))
        XCTAssertEqual(crop.pixelsWide, 240)
        XCTAssertEqual(crop.pixelsHigh, 120)
        XCTAssertGreaterThan(try XCTUnwrap(crop.colorAt(x: 0, y: 0)?.redComponent), 0.9)
        XCTAssertGreaterThan(try XCTUnwrap(crop.colorAt(x: 239, y: 119)?.blueComponent), 0.9)
        XCTAssertEqual(reply.anchor?.first, CGRect(x: 0, y: 20, width: 120, height: 60))
        XCTAssertEqual(captures, 1)
        watcher.onMoved?()
        XCTAssertNil(reply.anchor)

        reply.togglePicking()
        picker.mouseDown(with: event(.leftMouseDown, 120, 80))
        picker.mouseUp(with: event(.leftMouseUp, 120, 80))
        reply.pageChanged()
        await Task.yield()
        XCTAssertFalse(reply.picking)
        XCTAssertNil(reply.anchor)
    }

    func testBlankAndSubframeCannotCompleteRequestedPage() async throws {
        let page = BrowserPageState()
        page.requested()
        page.didSubscribe()
        page.handle("Page.frameNavigated", ["frame": ["id": "root", "url": "about:blank", "loaderId": "blank"]])
        page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "new", "name": "DOMContentLoaded"])
        XCTAssertFalse(page.readable)
        page.handle("Page.frameNavigated", ["frame": ["id": "child", "parentId": "root"]])
        page.handle("Page.navigatedWithinDocument", ["frameId": "child"])
        XCTAssertFalse(page.readable)
        page.handle("Page.frameNavigated", ["frame": ["id": "root", "url": "https://example.com", "loaderId": "new"]])
        XCTAssertFalse(page.readable)
        page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "new", "name": "DOMContentLoaded"])
        try await page.wait(seconds: 0)
        XCTAssertTrue(page.readable)
    }

    func testPopupInitialDocumentCannotReleaseTargetRead() async throws {
        let target = "https://example.com/child"
        for url in ["", "about:blank"] {
            let page = BrowserPageState()
            page.requested(target)
            page.handle("Page.frameStartedNavigating", ["frameId": "root", "url": target])
            let initial = ["id": "root", "url": url, "loaderId": "initial"]
            page.seed(initial)
            page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "initial", "name": "DOMContentLoaded"])
            page.didSubscribe()
            XCTAssertFalse(page.readable)
            page.handle("Page.frameNavigated", ["frame": initial])
            page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "initial", "name": "load"])
            XCTAssertFalse(page.readable)
            XCTAssertEqual(page.document, 0)
            XCTAssertEqual(page.readTimeout(isPopup: true), 20)
            page.handle("Page.frameNavigated", ["frame": ["id": "root", "url": target, "loaderId": "child"]])
            page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "child", "name": "DOMContentLoaded"])
            try await page.wait(seconds: 0)
            XCTAssertEqual(page.document, 1)
            XCTAssertEqual(page.readTimeout(isPopup: true), 3)

            let blank = BrowserPageState()
            blank.seed(initial)
            blank.didSubscribe()
            XCTAssertTrue(blank.isBlank && blank.readable)
        }
    }

    func testSameURLReloadAndHistoryRestore() async throws {
        let page = BrowserPageState()
        page.didSubscribe()
        let root = ["id": "root", "url": "https://example.com", "loaderId": "new"]
        page.handle("Page.frameNavigated", ["frame": root])
        page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "new", "name": "DOMContentLoaded"])
        let old = page.document
        page.handle("Page.frameStartedNavigating", ["frameId": "root", "url": "https://example.com", "loaderId": "new"])
        page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "new", "name": "DOMContentLoaded"])
        XCTAssertFalse(page.readable)
        page.handle("Page.frameNavigated", ["frame": ["id": "root", "loaderId": "restored"], "type": "BackForwardCacheRestore"])
        XCTAssertTrue(page.readable)
        XCTAssertNotEqual(page.document, old)
        page.requested()
        page.handle("Page.navigatedWithinDocument", ["frameId": "root"])
        XCTAssertTrue(page.readable)
    }

    func testInterruptedLoadAndUncommittedNavigation() async throws {
        let page = BrowserPageState()
        page.seed(["id": "main", "loaderId": "old", "url": "https://example.com"])
        page.didSubscribe()
        page.requested()
        page.handle("Page.frameStoppedLoading", ["frameId": "main"])
        page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "old", "name": "load"])
        try await page.wait(seconds: 0, for: .partialRead)
        XCTAssertFalse(page.readable)
        let document = page.document
        page.handle("Page.frameStartedNavigating", ["frameId": "main", "loaderId": "next"])
        page.handle("Page.frameStoppedLoading", ["frameId": "main"])
        XCTAssertTrue(page.cancelled && page.readable)
        XCTAssertEqual(page.document, document)
        page.requested()
        page.handle("Page.navigatedWithinDocument", ["frameId": "main"])
        XCTAssertTrue(page.readable && !page.cancelled)
    }

    func testIntermediateCommitInvalidatesOldRefsWithoutCompletingNewNavigation() async throws {
        let page = BrowserPageState()
        page.didSubscribe()
        page.seed(["id": "main", "loaderId": "old"])
        page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "old", "name": "load"])
        let old = page.document
        for id in ["middle", "latest"] {
            page.handle("Page.frameStartedNavigating", ["frameId": "main", "loaderId": id])
        }
        page.handle("Page.frameNavigated", ["frame": ["id": "main", "loaderId": "middle"]])
        XCTAssertEqual(page.document, old + 1)
        page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "old", "name": "load"])
        XCTAssertFalse(page.readable)
        page.handle("Page.frameStoppedLoading", ["frameId": "main"])
        XCTAssertTrue(page.cancelled)
        XCTAssertFalse(page.readable)
        page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "middle", "name": "DOMContentLoaded"])
        XCTAssertTrue(page.readable)
    }

    func testSupersededCommitBeforeStartDoesNotReleaseNextRequest() async throws {
        let page = BrowserPageState()
        page.didSubscribe()
        page.seed(["id": "root", "url": "about:blank"])
        page.handle("Page.frameStartedNavigating", ["frameId": "root", "loaderId": "old"])
        page.requested()
        page.handle("Page.frameNavigated", ["frame": ["id": "root", "loaderId": "old"]])
        page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "old", "name": "load"])
        page.handle("Page.frameStoppedLoading", ["frameId": "root"])
        XCTAssertEqual(page.document, 1)
        XCTAssertFalse(page.readable || page.cancelled)
        page.handle("Page.frameStartedNavigating", ["frameId": "root", "loaderId": "new"])
        page.handle("Page.frameNavigated", ["frame": ["id": "root", "loaderId": "new"]])
        page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "new", "name": "DOMContentLoaded"])
        XCTAssertEqual(page.document, 2)
        XCTAssertTrue(page.readable)
    }

    func testOpeningTimeoutAndCancellationPreserveNavigation() async throws {
        let page = BrowserPageState()
        page.didSubscribe()
        page.seed(["id": "root", "url": "about:blank"])
        page.requested()
        page.handle("Page.frameStartedNavigating", ["frameId": "root", "loaderId": "slow"])
        do { try await page.wait(seconds: 0, for: .opening); XCTFail() } catch is BrowserDriver.Failure {}
        let task = Task { try await page.wait(seconds: 10, for: .opening) }
        await Task.yield()
        task.cancel()
        do { try await task.value; XCTFail() } catch is CancellationError {}
        XCTAssertFalse(page.readable || page.cancelled)
        page.handle("Page.frameNavigated", ["frame": ["id": "root", "loaderId": "slow"]])
        page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "slow", "name": "load"])
        XCTAssertTrue(page.readable)
    }

    func testStartupErrorAndRetry() async throws {
        let page = BrowserPageState()
        page.seed(["id": "old", "url": "about:blank"])
        let opening = Task { try await page.wait(seconds: 10, for: .opening) }
        await Task.yield()
        page.startupFailed("Page.enable failed")
        do { try await opening.value; XCTFail() } catch { XCTAssertEqual(error.localizedDescription, "Page.enable failed") }
        XCTAssertFalse(page.subscribed || page.readable)
        page.retryStartup()
        page.seed(["id": "new", "loaderId": "doc"])
        page.didSubscribe()
        XCTAssertEqual(page.readTimeout(isPopup: true), 20)
        page.handle("Page.lifecycleEvent", ["frameId": "new", "loaderId": "doc", "name": "load"])
        XCTAssertTrue(page.readable)
        page.requested()
        XCTAssertEqual(page.readTimeout(isPopup: true), 3)
    }

    func testLoadErrorOnlyEndsCurrentRequest() async throws {
        let page = BrowserPageState()
        page.didSubscribe()
        page.seed(["id": "root", "loaderId": "old"])
        page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "old", "name": "load"])
        page.requested("https://next.invalid")
        XCTAssertFalse(page.failed(url: "https://old.invalid/", message: "old"))
        XCTAssertFalse(page.readable)
        XCTAssertTrue(page.failed(url: "https://next.invalid/", message: "failed"))
        do { try await page.wait(seconds: 0, for: .opening); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "failed") }
        XCTAssertTrue(page.readable)
        page.requested()
        XCTAssertNil(page.loadError)
    }

    func testOldHistoryUpdateCannotCompleteAnotherPage() async throws {
        let page = BrowserPageState()
        page.didSubscribe()
        page.seed(["id": "root", "loaderId": "old"])
        page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "old", "name": "load"])
        page.requested("https://site.test/next")
        page.handle("Page.frameStartedNavigating", ["frameId": "root", "loaderId": "new", "url": "https://site.test/next"])
        page.handle("Page.navigatedWithinDocument", ["frameId": "root", "url": "https://site.test/old#leaving"])
        XCTAssertFalse(page.readable)
        page.handle("Page.frameNavigated", ["frame": ["id": "root", "loaderId": "new"]])
        page.handle("Page.lifecycleEvent", ["frameId": "root", "loaderId": "new", "name": "DOMContentLoaded"])
        XCTAssertTrue(page.readable)
        page.requested("https://site.test/next#anchor")
        page.handle("Page.navigatedWithinDocument", ["frameId": "root", "url": "https://site.test/next#anchor"])
        XCTAssertTrue(page.readable)
    }

    func testHistoryAndRedirectErrorsKeepReason() async throws {
        let page = BrowserPageState()
        page.didSubscribe()
        page.requested()
        XCTAssertTrue(page.failed(url: "https://site.test/history", message: "history failed"))
        XCTAssertEqual(page.loadError, "history failed")
        page.requested("https://site.test/start")
        XCTAssertFalse(page.failed(url: "https://site.test/end", message: "connection refused"))
        XCTAssertFalse(page.readable)
        page.handle("Page.frameNavigated", ["frame": ["id": "root", "loaderId": "redirect", "unreachableUrl": "https://site.test/end"]])
        XCTAssertEqual(page.loadError, "connection refused")
        page.requested("https://site.test/other")
        page.handle("Page.frameNavigated", ["frame": ["id": "root", "loaderId": "error", "unreachableUrl": "https://site.test/other"]])
        XCTAssertNil(page.loadError)
        XCTAssertFalse(page.failed(url: "https://site.test/end", message: "late"))
        XCTAssertTrue(page.failed(url: "https://site.test/other", message: "DNS failed"))
        XCTAssertEqual(page.loadError, "DNS failed")
        page.requested()
        page.handle("Page.frameNavigated", ["frame": ["id": "root", "loaderId": "fallback", "unreachableUrl": "https://site.test/failed"]])
        page.handle("Page.frameStoppedLoading", ["frameId": "root"])
        XCTAssertEqual(page.loadError, "目标网页加载失败")
    }

    func testAddressAndToolbarTakeOverAgentTab() {
        let session = BrowserSession(url: nil)
        session.agentInput = true
        session.address = "https://site.test"
        session.submitAddress()
        XCTAssertFalse(session.agentInput)
        session.agentInput = true
        session.reloadOrStop()
        XCTAssertFalse(session.agentInput)
    }

    func testUploadUsesTurnPermissionAndApprovalCard() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let chat = center.mainChat
        let page = BrowserPageState()
        try await BrowserTools.approveUpload("file", permission: .bypass, center: nil, chat: chat, page: page)
        XCTAssertNil(page.cancelConfirmation)
        for mode in [PermissionMode.ask, .auto] {
            for allow in [true, false] {
                let upload = Task {
                    try await BrowserTools.approveUpload("file", permission: mode, center: center, chat: chat, page: page)
                }
                for _ in 0..<100 where chat.pendingApproval == nil { await Task.yield() }
                defer { if chat.pendingApproval != nil { page.close() } }
                let card = try XCTUnwrap(chat.pendingApproval)
                XCTAssertNil(chat.pendingUserInput)
                XCTAssertEqual(ApprovalBanner.title(for: card), "WAI 想向网页提供文件")
                XCTAssertTrue(card.showsFullCommand)
                XCTAssertEqual(card.command, "file")
                center.resolveCard(card, approve: allow)
                do {
                    try await upload.value
                    XCTAssertTrue(allow)
                } catch {
                    XCTAssertFalse(allow)
                    XCTAssertTrue(error.localizedDescription.contains("拒绝"))
                }
                XCTAssertNil(chat.pendingApproval)
                XCTAssertNil(page.cancelConfirmation)
            }
        }
    }

    func testCloseWithdrawsQueuedUploadApproval() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let chat = center.mainChat
        let page = BrowserPageState()
        let first = ApprovalRequest(command: "first", cwd: nil) { _ in }
        chat.present(first)
        let upload = Task {
            try await BrowserTools.approveUpload("file", permission: .auto, center: center, chat: chat, page: page)
        }
        for _ in 0..<100 where page.cancelConfirmation == nil { await Task.yield() }
        XCTAssertEqual(chat.queuedApprovals.count, 1)
        page.close()
        do { try await upload.value; XCTFail("标签关闭后应停止上传") }
        catch { XCTAssertTrue(error.localizedDescription.contains("关闭")) }
        XCTAssertTrue(chat.queuedApprovals.isEmpty)
        XCTAssertTrue(chat.pendingApproval === first)
        center.resolveCard(first, approve: false)
    }

    func testAnsweredConfirmationReleasesTimerAndCard() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let chat = center.mainChat
        chat.present(UserInputRequest(questions: []) { _ in })
        weak var card: UserInputRequest?
        let approved = await center.askLocalConfirm(in: chat, header: "Browser", question: "Continue?",
            confirm: "Yes", cancel: "No", timeout: 300, registerCancel: { _ in
                chat.advanceUserInput()
                card = chat.pendingUserInput
                if let card { center.resolveCard(card, answers: ["choice": ["Yes"]]) }
            })
        XCTAssertTrue(approved)
        for _ in 0..<10 where card != nil { await Task.yield() }
        XCTAssertNil(card)
    }

    func testRenderOnlyWithSnapshotAndPopupInterruptsIt() async throws {
        let cdp = CDPChannel()
        cdp.page.didSubscribe()
        var calls = 0
        let id = UUID()
        cdp.sendRaw = { [weak cdp] message in
            XCTAssertTrue(message.contains("requestAnimationFrame"))
            calls += 1
            cdp?.page.popupOpened(id)
            return true
        }
        let driver = BrowserDriver(cdp: cdp)
        _ = try await driver.perform { "sent" }
        XCTAssertEqual(calls, 0)
        _ = try await driver.perform(snapshot: true) { "sent" }
        XCTAssertEqual(calls, 1)
        XCTAssertNil(cdp.page.interruptRender)
        XCTAssertEqual(cdp.page.popups, [id])
    }

    func testRenderTimeoutAndLateReplyDoNotReplayAction() async throws {
        let cdp = CDPChannel()
        cdp.page.didSubscribe()
        cdp.sendRaw = { _ in true }
        var inputs = 0
        let done = try await BrowserDriver(cdp: cdp).perform(snapshot: true) {
            inputs += 1
            return "sent"
        }
        cdp.handle(Data(#"{"id":1,"result":{}}"#.utf8))
        XCTAssertEqual(done, "sent")
        XCTAssertEqual(inputs, 1)
        XCTAssertNil(cdp.page.interruptRender)
    }

    func testRenderInterruptedByNavigationWaitsForNewDocument() async throws {
        let cdp = CDPChannel()
        let page = cdp.page
        page.didSubscribe()
        page.seed(["id": "main", "url": "about:blank"])
        cdp.sendRaw = { _ in
            page.handle("Page.frameStartedNavigating", ["frameId": "main", "loaderId": "next"])
            Task { @MainActor in
                page.handle("Page.frameNavigated", ["frame": ["id": "main", "loaderId": "next"]])
                page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "next", "name": "DOMContentLoaded"])
            }
            return true
        }
        _ = try await BrowserDriver(cdp: cdp).perform(snapshot: true) { "sent" }
        XCTAssertEqual(page.document, 1)
        XCTAssertTrue(page.readable)
    }

    func testFirstPaintMatchesDocumentWithoutInterruptingRender() async throws {
        let page = BrowserPageState()
        page.didSubscribe()
        page.seed(["id": "main", "loaderId": "current"])
        page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "current", "name": "DOMContentLoaded"])
        XCTAssertTrue(page.readable)
        page.interruptRender = { XCTFail("首帧不应打断操作后的渲染同步") }
        page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "old", "name": "firstPaint"])
        page.handle("Page.lifecycleEvent", ["frameId": "sub", "loaderId": "current", "name": "firstPaint"])
        var painted = false
        let first = Task { @MainActor in
            painted = true
            page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "current", "name": "firstContentfulPaint"])
        }
        try await page.prepareClick()
        XCTAssertTrue(painted)
        await first.value
    }

    func testNavigationDuringFirstPaintBlocksTheOriginalClick() async throws {
        let page = BrowserPageState()
        page.didSubscribe()
        page.seed(["id": "main", "loaderId": "first"])
        page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "first", "name": "load"])
        let change = Task { @MainActor in
            page.handle("Page.frameNavigated", ["frame": ["id": "main", "loaderId": "second"]])
            page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "second", "name": "DOMContentLoaded"])
        }
        do {
            try await page.prepareClick()
            XCTFail("不能把旧文档的点击发给新页面")
        } catch is BrowserDriver.Failure {}
        await change.value
        XCTAssertTrue(page.readable)
        page.handle("Page.lifecycleEvent", ["frameId": "main", "loaderId": "second", "name": "firstPaint"])
        try await page.prepareClick()
    }

    func testSnapshotPolicy() async {
        for action in ["browser_click", "browser_fill", "browser_press"] {
            XCTAssertFalse(BrowserTools.wantsSnapshot(action, [:]))
            XCTAssertTrue(BrowserTools.wantsSnapshot(action, ["snapshot": true]))
        }
        XCTAssertTrue(BrowserTools.wantsSnapshot("browser_scroll", [:]))
        XCTAssertFalse(BrowserTools.wantsSnapshot("browser_scroll", ["snapshot": false]))
    }

    func testSnapshotComparisonScopesAndHighlights() async {
        var history = BrowserSnapshotHistory()
        let caller = UUID()
        func compare(_ lines: [String], _ document: Int = 1, complete: Bool = true)
            -> (state: BrowserSnapshotHistory.State, highlights: [String]) {
            history.compare(lines, caller: caller, document: document, complete: complete)
        }
        XCTAssertEqual(compare(["left", "right"]).state, .initial)
        XCTAssertEqual(compare(["left", "right"]).state, .unchanged)
        let inserted = compare(["left", "middle", "right", "right"])
        XCTAssertEqual(inserted.state, .changed)
        XCTAssertEqual(inserted.highlights, ["middle", "right"])
        let removed = compare(["left", "right"])
        XCTAssertEqual(removed.state, .changed)
        XCTAssertEqual(removed.highlights, [])
        let reordered = compare(["right", "left"])
        XCTAssertEqual(reordered.state, .changed)
        XCTAssertEqual(reordered.highlights, [])
        XCTAssertEqual(compare(["a", "b", "c", "d"]).highlights, ["a", "b", "c"])
        XCTAssertEqual(compare(["new", "  new", "new", "next", "last"]).highlights, ["new", "next", "last"])
        XCTAssertEqual(compare(["new", "  new", "new", "next", "last", "new"]).highlights, ["new"])
        XCTAssertEqual(compare(["hidden"], complete: false).state, .partial)
        XCTAssertEqual(compare(["visible"]).state, .initial)
        XCTAssertEqual(compare(["visible"], 2).state, .initial)
        XCTAssertEqual(history.compare(["visible"], caller: UUID(), document: 2, complete: true).state, .initial)
    }

    func testSnapshotHighlightsFollowMaskAndTruncation() async throws {
        let cdp = CDPChannel()
        cdp.page.didSubscribe()
        let caller = UUID()
        var name = "待更新"
        cdp.sendRaw = { [weak cdp] message in
            let request = try! JSONSerialization.jsonObject(with: Data(message.utf8)) as! [String: Any]
            let node: [String: Any] = ["nodeId": "1", "role": ["value": "StaticText"], "name": ["value": name]]
            cdp?.handle(try! JSONSerialization.data(withJSONObject: ["id": request["id"]!, "result": ["nodes": [node]]]))
            return true
        }
        let driver = BrowserDriver(cdp: cdp)
        driver.sensitiveValues = ["test-secret"]
        _ = try await driver.snapshotReport(maxChars: 16000, caller: caller)
        name = "结果 test-secret"
        let updated = try await driver.snapshotReport(maxChars: 16000, caller: caller)
        XCTAssertEqual(updated.state, .changed)
        XCTAssertEqual(updated.highlights, ["- text: 结果 ••••"])
        XCTAssertFalse(updated.text.contains("test-secret"))
        let repeated = try await driver.snapshotReport(maxChars: updated.text.count, caller: caller)
        XCTAssertEqual(repeated.text, updated.text)
        XCTAssertEqual(repeated.state, .unchanged)
        let short = try await driver.snapshotReport(maxChars: updated.text.count - 1, caller: caller)
        XCTAssertEqual(short.state, .partial)
        XCTAssertTrue(short.highlights.isEmpty)
        XCTAssertFalse(short.text.contains("结果"))
        cdp.page.requested()
        let pending = try await driver.snapshotReport(maxChars: 16000, caller: caller)
        XCTAssertEqual(pending.state, .partial)
        XCTAssertTrue(pending.highlights.isEmpty)
    }

    func testSnapshotMasksLinkBeforeClippingAndComparing() async throws {
        let cdp = CDPChannel()
        cdp.page.didSubscribe()
        let caller = UUID()
        var url = "https://example.com/start"
        cdp.sendRaw = { [weak cdp] message in
            let request = try! JSONSerialization.jsonObject(with: Data(message.utf8)) as! [String: Any]
            let node: [String: Any] = ["nodeId": "1", "role": ["value": "link"],
                                      "properties": [["name": "url", "value": ["value": url]]]]
            cdp?.handle(try! JSONSerialization.data(withJSONObject: ["id": request["id"]!, "result": ["nodes": [node]]]))
            return true
        }
        let driver = BrowserDriver(cdp: cdp)
        driver.sensitiveValues = ["test-secret"]
        _ = try await driver.snapshotReport(maxChars: 16000, caller: caller)
        url = "https://example.com/" + String(repeating: "x", count: 82) + "test-secret"
        let updated = try await driver.snapshotReport(maxChars: 16000, caller: caller)
        XCTAssertFalse(updated.text.contains("test-"))
        XCTAssertEqual(updated.highlights.count, 1)
        XCTAssertTrue(try XCTUnwrap(updated.highlights.first).contains("••••"))
    }

    func testScrollPositionUsesCurrentMainViewport() async {
        func position(_ y: Double, _ height: Double) -> BrowserScrollPosition? {
            BrowserScrollPosition(["cssLayoutViewport": ["pageY": y, "clientHeight": 600.0],
                                   "cssContentSize": ["height": height]])
        }
        XCTAssertNil(BrowserScrollPosition([:]))
        XCTAssertEqual(position(400, 1000)?.atBottom, true)
        XCTAssertEqual(position(400, 2700)?.remaining, 1700)
        XCTAssertEqual(position(400, 2700)?.atBottom, false)
        XCTAssertEqual(position(400.5, 1001)?.atBottom, true)
        XCTAssertEqual(position(0, 300)?.remaining, 0)
    }

    func testPopupAfterInputAcknowledgement() async throws {
        let cdp = CDPChannel()
        let page = cdp.page
        page.didSubscribe()
        let id = UUID()
        _ = try await BrowserDriver(cdp: cdp).perform {
            page.handle("Page.windowOpen", [:])
            Task { @MainActor in page.popupOpened(id) }
            return "sent"
        }
        XCTAssertEqual(page.popups, [id])
        page.popupClosed(id, byPage: true)
        XCTAssertTrue(page.selfClosedPopup && page.popups.isEmpty)
    }

    func testCloseCancellationAndTimeoutReleaseWaiters() async throws {
        let page = BrowserPageState()
        page.didSubscribe()
        page.requested()
        let waiting = Task { try await page.wait(seconds: 60) }
        await Task.yield()
        waiting.cancel()
        do { try await waiting.value; XCTFail("应取消") } catch is CancellationError {}
        do { try await page.wait(seconds: 0); XCTFail("应超时") } catch is BrowserDriver.Failure {}
        let closing = Task { try await page.wait(seconds: 60) }
        await Task.yield()
        var dismissed = false
        page.cancelConfirmation = { dismissed = true }
        page.close()
        XCTAssertTrue(dismissed)
        do { try await closing.value; XCTFail("关闭后不能继续") } catch is BrowserDriver.Failure {}
        XCTAssertFalse(page.readable)
    }

    func testReferencesSurviveModalAndNeverAliasNewDocuments() async throws {
        let cdp = CDPChannel()
        cdp.page.didSubscribe()
        var backend = 100
        cdp.sendRaw = { [weak cdp] message in
            let command = try! JSONSerialization.jsonObject(with: Data(message.utf8)) as! [String: Any]
            let node: [String: Any] = ["nodeId": "1", "backendDOMNodeId": backend, "role": ["value": "button"]]
            cdp?.handle(try! JSONSerialization.data(withJSONObject: ["id": command["id"]!, "result": ["nodes": [node]]]))
            return true
        }
        let driver = BrowserDriver(cdp: cdp)
        for (node, expected) in [(100, "e1"), (200, "e2"), (100, "e1")] {
            backend = node
            let snapshot = try await driver.snapshot()
            XCTAssertTrue(snapshot.contains("[ref=\(expected)]"))
            XCTAssertThrowsError(try driver.describe(expected == "e1" ? "e2" : "e1"))
        }
        cdp.handle(Data(#"{"method":"Page.frameNavigated","params":{"frame":{"id":"root","loaderId":"new"}}}"#.utf8))
        let next = try await driver.snapshot()
        XCTAssertTrue(next.contains("[ref=e3]"))
        XCTAssertThrowsError(try driver.describe("e1"))
    }

    func testCaptureInterruptedByNavigationAndLateResult() async throws {
        let cdp = CDPChannel()
        cdp.page.didSubscribe()
        cdp.sendRaw = { [weak cdp] _ in
            cdp?.handle(Data(#"{"method":"Page.frameNavigated","params":{"frame":{"id":"root","loaderId":"new"}}}"#.utf8))
            return true
        }
        do {
            _ = try await cdp.call("Page.captureScreenshot", timeout: 1)
            XCTFail("换页应立即终止截图")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("切换"))
        }
        cdp.handle(Data(#"{"id":1,"result":{"data":"late"}}"#.utf8))
        cdp.sendRaw = { _ in true }
        let pending = Task { try await cdp.call("Page.captureScreenshot") }
        await Task.yield()
        pending.cancel()
        do { _ = try await pending.value; XCTFail() } catch is CancellationError {}
        cdp.handle(Data(#"{"id":2,"result":{}}"#.utf8))
    }

    func testUploadFileIdentityAndType() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("draft.TXT")
        try Data("sample".utf8).write(to: file)
        let original = try BrowserDriver.UploadFile(file.path)
        XCTAssertTrue(original.accepts(".txt"))
        XCTAssertTrue(original.accepts("text/*"))
        XCTAssertFalse(original.accepts("image/*,.pdf"))
        XCTAssertThrowsError(try BrowserDriver.UploadFile(dir.path))
        try Data("changed".utf8).write(to: file, options: .atomic)
        XCTAssertNotEqual(try BrowserDriver.UploadFile(file.path), original)
    }

    func testReferencesExpireOnMainDocumentReplacement() async throws {
        let cdp = CDPChannel()
        cdp.page.didSubscribe()
        cdp.sendRaw = { [weak cdp] message in
            let command = try! JSONSerialization.jsonObject(with: Data(message.utf8)) as! [String: Any]
            let node: [String: Any] = ["nodeId": "1", "backendDOMNodeId": 1,
                                      "role": ["value": "button"], "name": ["value": "Next"]]
            cdp?.handle(try! JSONSerialization.data(withJSONObject: ["id": command["id"]!, "result": ["nodes": [node]]]))
            return true
        }
        let driver = BrowserDriver(cdp: cdp)
        _ = try await driver.snapshot()
        XCTAssertNoThrow(try driver.describe("e1"))
        cdp.handle(Data(#"{"method":"Page.frameNavigated","sessionId":"child","params":{"frame":{"id":"sub"}}}"#.utf8))
        XCTAssertNoThrow(try driver.describe("e1"))
        cdp.handle(Data(#"{"method":"Page.frameNavigated","params":{"frame":{"id":"root","loaderId":"fresh"}}}"#.utf8))
        XCTAssertThrowsError(try driver.describe("e1"))
    }
}
