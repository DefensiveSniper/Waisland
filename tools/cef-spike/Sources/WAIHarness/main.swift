// 对着 WAI 真正的 CEFBridge 与 BrowserDriver 跑一遍(都是链到 app-desktop 的源码):
// 起内核不动应用代理与主菜单、浏览器一直停放在不显示的窗口里也能驱动、快照并入跨域框、
// 按编号点击、填写前核对输入框所在框与顶层页面的网址、关浏览器不碰宿主窗口、干净退出。
// 每一步输出一行 `@@<步骤> <json>`;测试页要先起在 127.0.0.1:18761 与 localhost:18762。
import AppKit
import Combine
import SwiftUI
import CEFBridge
import Security

func emit(_ step: String, _ obj: Any) {
    let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    print("@@\(step) \(String(decoding: data, as: UTF8.self))")
    fflush(stdout)
}

@MainActor
final class Tab: NSObject, WAICEFBrowserDelegate {
    let cdp = CDPChannel()
    var browser: WAICEFBrowser!
    var url = ""
    var loading = true
    var closed = false
    var favicons: [Data] = []
    var onPopup: ((String, Bool) -> WAICEFBrowser?)?
    var onClose: (() -> Void)?

    override init() {
        super.init()
        cdp.sendRaw = { [weak self] json in self?.browser?.sendDevTools(json) ?? false }
    }

    nonisolated func cefBrowserDidCreate(_ browser: WAICEFBrowser) {
        Task { @MainActor in
            cdp.page.didAttach()
            do {
                try await cdp.startPage()
                cdp.page.didSubscribe()
            } catch {
                cdp.page.startupFailed(error.localizedDescription)
                emit("page.start", ["ok": false, "error": error.localizedDescription])
            }
        }
    }
    nonisolated func cefBrowser(_ browser: WAICEFBrowser, addressChanged url: String) {
        MainActor.assumeIsolated {
            self.url = url
        }
    }
    nonisolated func cefBrowser(_ browser: WAICEFBrowser, titleChanged title: String) {}
    nonisolated func cefBrowser(_ browser: WAICEFBrowser, loadingChanged isLoading: Bool, canGoBack: Bool,
                                canGoForward: Bool) {
        MainActor.assumeIsolated { self.loading = isLoading }
    }
    nonisolated func cefBrowser(_ browser: WAICEFBrowser, loadFailed url: String, code: Int32, text: String) {
        MainActor.assumeIsolated { _ = cdp.page.failed(url: url, message: text) }
        emit("loadFailed", ["url": url, "code": code, "text": text])
    }
    nonisolated func cefBrowser(_ browser: WAICEFBrowser, devToolsMessage json: Data) {
        MainActor.assumeIsolated { cdp.handle(json) }
    }
    nonisolated func cefBrowser(_ browser: WAICEFBrowser, faviconChanged png: Data) {
        MainActor.assumeIsolated { favicons.append(png) }
    }
    nonisolated func cefBrowser(_ browser: WAICEFBrowser, createPopupWithURL targetURL: String,
                                inBackground: Bool) -> WAICEFBrowser? {
        MainActor.assumeIsolated { onPopup?(targetURL, inBackground) }
    }
    nonisolated func cefBrowserDidClose(_ browser: WAICEFBrowser) {
        MainActor.assumeIsolated {
            cdp.failAll("标签已关闭")
            closed = true
            onClose?()
        }
    }
}

func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

@MainActor
func waitUntil(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        await sleep(0.05)
    }
    return condition()
}

/// 快照里第一个名字以 prefix 开头的元素的编号。
func ref(in snapshot: String, _ prefix: String) -> String? {
    for line in snapshot.split(separator: "\n") where line.contains("\"\(prefix)") {
        if let r = line.range(of: "[ref=") {
            return String(line[r.upperBound...].prefix { $0 != "]" })
        }
    }
    return nil
}

@MainActor
func attempt(_ step: String, _ body: () async throws -> String) async {
    do { emit(step, ["ok": true, "result": try await body()]) } catch {
        emit(step, ["ok": false, "error": error.localizedDescription])
    }
}

@MainActor
func fillField(_ driver: BrowserDriver, _ id: String, text: String, hosts: [String]? = nil) async throws -> String {
    let field = try await driver.field(id, allowedHosts: hosts)
    return try await driver.fill(id, text: text, allowedHosts: hosts, insert: false, approved: field)
}

@MainActor
func run(cache: String) async {
    let delegateBefore = NSApp.delegate.map { ObjectIdentifier($0) }
    let menuBefore = NSApp.mainMenu.map { ObjectIdentifier($0) }
    let config = WAICEFRuntimeConfig()
    // 反馈实验会重置站点偏好，只使用本次进程专属的临时缓存。
    let rounds = ProcessInfo.processInfo.environment["WAI_FEEDBACK_ROUNDS"].flatMap(Int.init)
    let origin = ProcessInfo.processInfo.environment["WAI_FEEDBACK_ORIGIN"]
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    config.rootCachePath = rounds == nil && origin == nil ? cache : scratch.path
    config.keychainService = "WAIHarness Safe Storage"
    config.keychainAccount = "WAIHarness"
    config.locale = "zh-CN"
    var error: NSString?
    let started = WAICEFRuntime.start(with: config, error: &error)
    emit("start", ["ok": started, "error": (error as String?) ?? "",
                   "delegateSame": NSApp.delegate.map { ObjectIdentifier($0) } == delegateBefore,
                   "mainMenuSame": NSApp.mainMenu.map { ObjectIdentifier($0) } == menuBefore])
    guard started else { exit(2) }

    if origin != nil || rounds != nil {
        let ok: Bool
        if let origin { ok = await checkFeedback(origin: origin) }
        else if let rounds, rounds > 0 { ok = await runFeedbackBenchmark(rounds: rounds) }
        else { ok = false }
        WAICEFRuntime.shutdown(withDeadline: 3) {
            try? FileManager.default.removeItem(at: scratch)
            exit(ok ? 0 : 1)
        }
        return
    }

    // WAI_HARNESS_READ=<网址>:打开真实网页,看 browser_text / browser_snapshot 拿到了什么,并查页面结构(框、shadow DOM、正文在哪)
    if let target = ProcessInfo.processInfo.environment["WAI_HARNESS_READ"] {
        let t = Tab()
        t.browser = WAICEFBrowser(url: "about:blank", delegate: t)
        _ = await waitUntil(5) { t.browser.isCreated }
        t.browser.loadURL(target)
        await sleep(1)
        _ = await waitUntil(25) { !t.loading }
        await sleep(Double(ProcessInfo.processInfo.environment["WAI_HARNESS_SETTLE"] ?? "4") ?? 4)
        let driver = BrowserDriver(cdp: t.cdp)
        let text = (try? await driver.text(maxChars: 100_000)) ?? "<error>"
        let snap = (try? await driver.snapshot(maxChars: 100_000)) ?? "<error>"
        func eval(_ js: String) async -> Any? {
            let r = try? await t.cdp.call("Runtime.evaluate", ["expression": js, "returnByValue": true])
            return (r?["result"] as? [String: Any])?["value"]
        }
        let probe = await eval("""
            (() => {
              const b = document.body;
              const all = Array.from(document.querySelectorAll('*'));
              const shadows = all.filter(e => e.shadowRoot);
              const iframes = Array.from(document.querySelectorAll('iframe,frame')).map(f => ({src: f.src, w: f.clientWidth, h: f.clientHeight}));
              const big = all.filter(e => (e.innerText || '').length > 200).slice(-3).map(e => e.tagName + '#' + e.id + '.' + (e.className || '').toString().slice(0, 40));
              return {href: location.href, title: document.title, bodyTag: b ? b.tagName : null,
                      bodyDisplay: b ? getComputedStyle(b).display : null,
                      bodyInner: b ? b.innerText.length : -1, docInner: document.documentElement.innerText.length,
                      bodyContent: b ? b.textContent.length : -1, elements: all.length, shadows: shadows.length,
                      shadowHosts: shadows.slice(0, 5).map(e => e.tagName), iframes, canvases: document.querySelectorAll('canvas').length,
                      imgs: document.images.length, videos: document.querySelectorAll('video').length, big};
            })()
            """)
        // WAI_HARNESS_EVAL=<脚本>:在主页面跑一段脚本,结果原样输出(查页面结构用)
        if let js = ProcessInfo.processInfo.environment["WAI_HARNESS_EVAL"] {
            let r = try? await t.cdp.call("Runtime.evaluate", ["expression": js, "returnByValue": true])
            emit("eval", ["value": (r?["result"] as? [String: Any])?["value"] ?? "nil"])
        }
        // WAI_HARNESS_CLICK=<名字开头>:按快照里的编号点这个元素,再取一次快照看点没点到(同源框里的坐标)
        if let name = ProcessInfo.processInfo.environment["WAI_HARNESS_CLICK"], let r = ref(in: snap, name) {
            let done = (try? await driver.click(r)) ?? "click failed"
            await sleep(0.4)
            let after = (try? await driver.snapshot(maxChars: 100_000)) ?? ""
            emit("click", ["ref": r, "result": done, "clicked": after.contains(name + " clicked") || after.contains(name + " · clicked")])
        }
        let tree = try? await t.cdp.call("Page.getFrameTree")
        let targets = try? await t.cdp.call("Target.getTargets")
        let shot = try? await driver.screenshot()
        let dir = CommandLine.arguments.dropFirst().first ?? NSTemporaryDirectory()
        try? shot?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("read.png"))
        try? text.write(to: URL(fileURLWithPath: dir).appendingPathComponent("text.txt"), atomically: true, encoding: .utf8)
        try? snap.write(to: URL(fileURLWithPath: dir).appendingPathComponent("snapshot.txt"), atomically: true, encoding: .utf8)
        let types = ((targets?["targetInfos"] as? [[String: Any]]) ?? []).map { "\($0["type"] ?? "")|\(($0["url"] as? String ?? "").prefix(80))" }
        emit("read", ["textChars": text.count, "snapshotChars": snap.count, "probe": probe ?? "nil",
                      "frames": String(describing: tree).count, "targets": types])
        WAICEFRuntime.shutdown(withDeadline: 3) { exit(0) }
        return
    }

    // WAI_HARNESS_WEBAUTHN=<秒>:打开一个要二次验证的网页,看浏览器进程挺不挺得住这么久
    if let seconds = ProcessInfo.processInfo.environment["WAI_HARNESS_WEBAUTHN"].flatMap(Double.init) {
        let t = Tab()
        t.browser = WAICEFBrowser(url: ProcessInfo.processInfo.environment["WAI_HARNESS_URL"] ?? "http://localhost:18762/webauthn.html", delegate: t)
        emit("webauthnOpened", ["pid": ProcessInfo.processInfo.processIdentifier])
        await sleep(seconds)
        let r = try? await t.cdp.call("Runtime.evaluate", ["expression": "document.title", "returnByValue": true])
        emit("webauthnAlive", ["title": (r?["result"] as? [String: Any])?["value"] as? String ?? "?"])
        WAICEFRuntime.shutdown(withDeadline: 3) { exit(0) }
        return
    }

    // WAI_HARNESS_OVERLAY=1:和 WAI 一样把浏览器视图挂在 SwiftUI 里、上面盖一个按钮,
    // 发真实鼠标事件:点按钮时按钮收到、点别处时网页收到(叠层的空白处不吞点击)
    if ProcessInfo.processInfo.environment["WAI_HARNESS_OVERLAY"] != nil {
        let t = Tab()
        t.browser = WAICEFBrowser(url: "about:blank", delegate: t)
        _ = await waitUntil(5) { t.browser.isCreated }
        t.browser.loadURL("http://127.0.0.1:18761/main.html")
        _ = await waitUntil(10) { t.url.contains("main.html") && !t.loading }
        final class Flag: ObservableObject { var pressed = 0 }
        let flag = Flag()
        struct Host: NSViewRepresentable {
            let view: NSView
            func makeNSView(context: Context) -> NSView {
                let c = NSView()
                view.removeFromSuperview()
                view.frame = c.bounds
                view.autoresizingMask = [.width, .height]
                c.addSubview(view)
                return c
            }
            func updateNSView(_ nsView: NSView, context: Context) {}
        }
        let size = CGSize(width: 700, height: 500)
        let root = ZStack(alignment: .topLeading) {
            Host(view: t.browser.hostView)
            GeometryReader { _ in
                Button { flag.pressed += 1 } label: { Text("回复").frame(width: 66, height: 28).background(Color.gray) }
                    .buttonStyle(.plain)
                    .offset(x: 300, y: 40)
            }
        }.frame(width: size.width, height: size.height)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -3000, y: -3000))
        window.orderFrontRegardless()
        await sleep(1.0)
        func click(_ x: CGFloat, _ y: CGFloat) async {
            let p = NSPoint(x: x, y: size.height - y)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    window.sendEvent(e)
                }
            }
            await sleep(0.4)
        }
        func isBrowser(_ v: NSView?) -> Bool { var x = v; while let c = x { if c === t.browser.hostView { return true }; x = c.superview }; return false }
        let onPill = hosting.hitTest(NSPoint(x: 333, y: size.height - 54))
        let onPage = hosting.hitTest(NSPoint(x: 120, y: size.height - 60))
        emit("overlayHitTest", ["pillGoesToBrowser": isBrowser(onPill), "pageGoesToBrowser": isBrowser(onPage),
                                "pillView": onPill.map { String(describing: type(of: $0)) } ?? "nil"])
        await click(333, 54)
        await click(120, 60)
        let r = try? await t.cdp.call("Runtime.evaluate", ["expression": "document.getElementById('btn').textContent", "returnByValue": true])
        let label = (r?["result"] as? [String: Any])?["value"] as? String ?? ""
        emit("overlayClicks", ["pillPressed": flag.pressed, "pageButton": label])
        window.orderOut(nil)
        WAICEFRuntime.shutdown(withDeadline: 3) { exit(0) }
        return
    }

    // WAI_HARNESS_REPLY=1:网页「回复」那一侧——选区经隔离世界的回报口报上来(不开 Runtime 域)、
    // 页面自己的脚本看不到回报口、点选元素与框选区域、退出点选后正常点击照旧
    if ProcessInfo.processInfo.environment["WAI_HARNESS_REPLY"] != nil {
        let t = Tab()
        t.browser = WAICEFBrowser(url: "about:blank", delegate: t)
        _ = await waitUntil(5) { t.browser.isCreated }
        let watcher = PageReplyWatcher(cdp: t.cdp)
        var selections: [PageReplyWatcher.Selection?] = []
        var moved = 0
        watcher.onSelection = { selections.append($0) }
        watcher.onMoved = { moved += 1 }
        t.browser.loadURL("http://127.0.0.1:18761/main.html")
        _ = await waitUntil(10) { t.url.contains("main.html") && !t.loading }
        await sleep(0.5)
        await watcher.install()   // 页面已经载入后才装:要能装进当前页面
        func mouse(_ type: String, _ x: Double, _ y: Double, buttons: Int = 0) async {
            var p: [String: Any] = ["type": type, "x": x, "y": y, "buttons": buttons]
            if type != "mouseMoved" { p["button"] = "left"; p["clickCount"] = 1 } else if buttons == 1 { p["button"] = "left" }
            _ = try? await t.cdp.call("Input.dispatchMouseEvent", p)
        }
        func eval(_ js: String) async -> Any? {
            let r = try? await t.cdp.call("Runtime.evaluate", ["expression": js, "returnByValue": true])
            return (r?["result"] as? [String: Any])?["value"]
        }
        // 拖选段落里的字
        await mouse("mouseMoved", 262, 50)
        await mouse("mousePressed", 262, 50, buttons: 1)
        await mouse("mouseMoved", 420, 50, buttons: 1)
        await mouse("mouseReleased", 420, 50)
        let gotSelection = await waitUntil(3) { !selections.isEmpty }
        if ProcessInfo.processInfo.environment["WAI_HARNESS_REPLY_DEBUG"] != nil {
            let mainSel = await eval("getSelection().toString()") as? String ?? "?"
            let tree = try? await t.cdp.call("Page.getFrameTree")
            let frameID = ((tree?["frameTree"] as? [String: Any])?["frame"] as? [String: Any])?["id"] as? String ?? ""
            let world = try? await t.cdp.call("Page.createIsolatedWorld", ["frameId": frameID, "worldName": "wai-reply"])
            let ctx = world?["executionContextId"] as? Int ?? 0
            let r = try? await t.cdp.call("Runtime.evaluate", ["expression": "JSON.stringify([typeof __waiReply, !!window.__waiReplyInstalled])", "contextId": ctx, "returnByValue": true])
            emit("replyDebug", ["mainSelection": mainSel, "ctx": ctx, "isolated": ((r?["result"] as? [String: Any])?["value"] as? String) ?? "?"])
        }
        let sel = selections.last.flatMap { $0 }
        let pageSees = await eval("typeof __waiReply") as? String ?? "?"
        emit("replySelection", ["ok": gotSelection && sel != nil, "text": sel?.text ?? "",
                                "first": sel.map { "\($0.first)" } ?? "", "pageSeesBinding": pageSees])
        // 点空白处收掉选区
        await mouse("mousePressed", 700, 500, buttons: 1)
        await mouse("mouseReleased", 700, 500)
        let cleared = await waitUntil(3) { selections.count >= 2 && selections.last! == nil }
        emit("replySelectionCleared", ["ok": cleared, "reports": selections.count])
        // 行距大的段落:报的是行框(选中高亮铺满的那一行),不是字形那一截
        _ = await eval("const p = document.getElementById('para'); p.style.lineHeight = '40px'; p.style.top = '30px'; 1")
        selections.removeAll()
        await mouse("mouseMoved", 262, 50)
        await mouse("mousePressed", 262, 50, buttons: 1)
        await mouse("mouseMoved", 420, 50, buttons: 1)
        await mouse("mouseReleased", 420, 50)
        _ = await waitUntil(3) { selections.contains { $0 != nil } }
        let tall = selections.compactMap { $0 }.last
        let glyph = await eval("const r = getSelection().getRangeAt(0).getClientRects()[0]; JSON.stringify([r.top, r.height])") as? String ?? "?"
        emit("replyLineBox", ["ok": tall.map { abs($0.first.height - 40) < 1 && abs($0.first.minY - 30) < 1 } ?? false,
                              "first": tall.map { "\($0.first)" } ?? "", "glyphTopHeight": glyph])
        _ = await eval("const p = document.getElementById('para'); p.style.lineHeight = ''; p.style.top = '40px'; getSelection().removeAllRanges(); 1")
        await sleep(0.2)
        // 输入框里拖选:在打字,不弹「回复」;按下鼠标要报一声(点选元素后据此收起)
        var downs = 0
        watcher.onPointerDown = { downs += 1 }
        _ = await eval("document.getElementById('user').value = 'hello world typing here'; 1")
        selections.removeAll()
        await mouse("mouseMoved", 45, 115)
        await mouse("mousePressed", 45, 115, buttons: 1)
        await mouse("mouseMoved", 200, 115, buttons: 1)
        await mouse("mouseReleased", 200, 115)
        await sleep(0.5)
        let inputSel = await eval("const u = document.getElementById('user'); u.value.slice(u.selectionStart, u.selectionEnd)") as? String ?? "?"
        emit("replyInputSkipped", ["ok": !selections.contains { $0 != nil } && !inputSel.isEmpty,
                                   "inputSelection": inputSel, "reports": selections.count, "pointerDowns": downs])
        await mouse("mousePressed", 700, 500, buttons: 1)
        await mouse("mouseReleased", 700, 500)
        await sleep(0.2)
        // 滚动报一声
        _ = await eval("document.body.style.height='3000px'; scrollTo(0, 120); 1")
        let gotMoved = await waitUntil(3) { moved > 0 }
        _ = await eval("scrollTo(0, 0); 1")
        emit("replyMoved", ["ok": gotMoved, "count": moved])
        // 对照:没点选过,第二次拖选行不行
        await mouse("mouseMoved", 262, 50)
        await mouse("mousePressed", 262, 50, buttons: 1)
        await mouse("mouseMoved", 330, 50, buttons: 1)
        await mouse("mouseMoved", 395, 50, buttons: 1)
        await mouse("mouseReleased", 395, 50)
        await sleep(0.3)
        let secondDrag = await eval("getSelection().toString()") as? String ?? "?"
        emit("replySecondDrag", ["mainSelection": secondDrag])
        // 对照:没点选过,点一下按钮再拖选
        await mouse("mousePressed", 120, 60, buttons: 1)
        await mouse("mouseReleased", 120, 60)
        await sleep(0.3)
        await mouse("mouseMoved", 262, 50)
        await mouse("mousePressed", 262, 50, buttons: 1)
        await mouse("mouseMoved", 330, 50, buttons: 1)
        await mouse("mouseMoved", 410, 50, buttons: 1)
        await mouse("mouseReleased", 410, 50)
        await sleep(0.3)
        let afterButton = await eval("getSelection().toString()") as? String ?? "?"
        let activeAfterButton = await eval("document.activeElement && document.activeElement.id") as? String ?? "?"
        emit("replyDragAfterButtonNoPick", ["mainSelection": afterButton, "active": activeAfterButton])
        await mouse("mousePressed", 700, 500, buttons: 1)
        await mouse("mouseReleased", 700, 500)
        await sleep(0.2)
        // 滚动后按视口坐标命中按钮，截取同一块区域。
        _ = await eval("document.body.style.height='3000px'; scrollTo(0,30)")
        await sleep(0.1)
        if let hit = await watcher.hit(at: CGPoint(x: 120, y: 30)),
           let picked = await watcher.describe(hit.node) {
            let host = t.browser.hostView
            var resized = false
            let token = NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification)
                .sink { note in
                    guard let view = note.object as? NSView, view.isDescendant(of: host) else { return }
                    resized = true
                    emit("captureResize", ["view": String(describing: type(of: view)), "frame": "\(view.frame)"])
                }
            let png = await watcher.capture(hit.rect, in: host.bounds.size)
            token.cancel()
            let size = png.flatMap { NSImage(data: $0)?.size }
            let label = await eval("document.getElementById('btn').textContent") as? String ?? ""
            emit("replyPick", ["ok": picked.label.contains("Main Button") && hit.rect.minY == 10 && size != nil && !resized,
                               "label": picked.label, "rect": "\(hit.rect)", "buttonText": label,
                               "capture": size.map { "\($0)" } ?? ""])
            _ = await eval("scrollTo(0,0)")
            await sleep(0.1)
            // 点选刚结束就拖选
            await mouse("mouseMoved", 262, 50)
            await mouse("mousePressed", 262, 50, buttons: 1)
            await mouse("mouseMoved", 330, 50, buttons: 1)
            await mouse("mouseMoved", 405, 50, buttons: 1)
            await mouse("mouseReleased", 405, 50)
            await sleep(0.3)
            let rightAfterPick = await eval("getSelection().toString()") as? String ?? "?"
            let active = await eval("document.activeElement && document.activeElement.id") as? String ?? "?"
            emit("replyDragRightAfterPick", ["mainSelection": rightAfterPick, "active": active])
            // 退出点选后,正常点击照旧落到网页
            await mouse("mousePressed", 120, 60, buttons: 1)
            await mouse("mouseReleased", 120, 60)
            await sleep(0.3)
            let after = await eval("document.getElementById('btn').textContent") as? String ?? ""
            emit("replyAfterPick", ["ok": after.contains("clicked 2"), "buttonText": after])
        } else {
            emit("replyPick", ["ok": false])
        }
        // 点选之后、换页之前再拖选一次
        selections.removeAll()
        await mouse("mouseMoved", 262, 50)
        await mouse("mousePressed", 262, 50, buttons: 1)
        await mouse("mouseMoved", 330, 50, buttons: 1)
        await mouse("mouseMoved", 410, 50, buttons: 1)
        await mouse("mouseReleased", 410, 50)
        let beforeReload = await waitUntil(3) { selections.contains { $0 != nil } }
        let mainSel1 = await eval("getSelection().toString()") as? String ?? "?"
        emit("replyAfterPickSelect", ["ok": beforeReload, "mainSelection": mainSel1])
        // 换页(重新载入)后脚本自动重装:再拖选一次还能报上来
        selections.removeAll()
        t.browser.reload()
        await sleep(0.3)
        _ = await waitUntil(10) { !t.loading }
        await sleep(1.5)
        await mouse("mouseMoved", 262, 50)
        await mouse("mousePressed", 262, 50, buttons: 1)
        await mouse("mouseMoved", 400, 50, buttons: 1)
        await mouse("mouseReleased", 400, 50)
        let again = await waitUntil(3) { selections.contains { $0 != nil } }
        let mainSel2 = await eval("getSelection().toString()") as? String ?? "?"
        let tree2 = try? await t.cdp.call("Page.getFrameTree")
        let frame2 = (tree2?["frameTree"] as? [String: Any])?["frame"] as? [String: Any]
        let world2 = try? await t.cdp.call("Page.createIsolatedWorld", ["frameId": frame2?["id"] as? String ?? "", "worldName": "wai-reply"])
        let r2 = try? await t.cdp.call("Runtime.evaluate", ["expression": "JSON.stringify([typeof __waiReply, !!window.__waiReplyInstalled])", "contextId": world2?["executionContextId"] as? Int ?? 0, "returnByValue": true])
        emit("replyAfterReload", ["ok": again, "reports": selections.count, "mainSelection": mainSel2,
                                  "isolated": ((r2?["result"] as? [String: Any])?["value"] as? String) ?? "?",
                                  "loader": frame2?["loaderId"] as? String ?? ""])
        // WAI 的快照照常(没被点选搅乱)
        let driver = BrowserDriver(cdp: t.cdp)
        let snap = (try? await driver.snapshot()) ?? ""
        emit("replySnapshot", ["ok": snap.contains("Main Button"), "chars": snap.count])
        WAICEFRuntime.shutdown(withDeadline: 3) { exit(0) }
        return
    }

    // WAI_HARNESS_FAVICON=<网址,逗号分隔>:逐个打开,看站点图标有没有回来
    if let list = ProcessInfo.processInfo.environment["WAI_HARNESS_FAVICON"] {
        for site in list.split(separator: ",").map(String.init) {
            let t = Tab()
            t.browser = WAICEFBrowser(url: site, delegate: t)
            let got = await waitUntil(20) { !t.favicons.isEmpty }
            let image = t.favicons.last.flatMap { NSImage(data: $0) }
            let px = image?.representations.first.map { "\($0.pixelsWide)x\($0.pixelsHigh)" } ?? ""
            emit("favicon", ["site": site, "ok": got, "count": t.favicons.count, "bytes": t.favicons.last?.count ?? 0, "pixels": px])
            if let data = t.favicons.last {
                let name = (URL(string: site)?.host ?? "x") + ".png"
                try? data.write(to: URL(fileURLWithPath: cache).appendingPathComponent(name))
            }
            t.browser.close()
            _ = await waitUntil(5) { t.closed }
        }
        WAICEFRuntime.shutdown(withDeadline: 3) { exit(0) }
        return
    }

    // WAI_HARNESS_POPUP=1:验证 target="_blank"、window.open、window.opener 与 window.close() 收编进独立标签
    if ProcessInfo.processInfo.environment["WAI_HARNESS_POPUP"] != nil {
        let origin = ProcessInfo.processInfo.environment["WAI_HARNESS_POPUP_ORIGIN"] ?? "http://127.0.0.1:18761"
        let opener = Tab()
        var popups: [Tab] = []
        opener.onPopup = { _, _ in
            let child = Tab()
            child.browser = WAICEFBrowser(popupDelegate: child)
            popups.append(child)
            return child.browser
        }
        opener.browser = WAICEFBrowser(url: "about:blank", delegate: opener)
        _ = await waitUntil(5) { opener.browser.isCreated }
        opener.browser.loadURL("\(origin)/opener.html")
        _ = await waitUntil(10) { opener.url.contains("opener.html") && !opener.loading }
        await sleep(0.5)
        let blockedUnsolicited = popups.isEmpty

        let driver = BrowserDriver(cdp: opener.cdp)
        let snap1 = (try? await driver.snapshot()) ?? ""
        let linkRef = ref(in: snap1, "Open Child") ?? ""
        _ = try? await driver.click(linkRef)
        let gotChild = await waitUntil(5) { popups.count == 1 && popups[0].browser.isCreated && !popups[0].loading }
        await sleep(0.3)
        let childDriver = BrowserDriver(cdp: popups[0].cdp)
        let childSnap = (try? await childDriver.snapshot()) ?? ""
        emit("popupLink", [
            "ok": blockedUnsolicited && gotChild && opener.url.contains("opener.html") && childSnap.contains("Child Page"),
            "blockedUnsolicited": blockedUnsolicited,
            "openerURL": opener.url,
            "childURL": popups[0].url,
            "hasChildText": childSnap.contains("Child Page"),
        ])

        let oauthRef = ref(in: snap1, "OAuth Login") ?? ""
        _ = try? await driver.click(oauthRef)
        let oauthClosed = await waitUntil(8) { popups.count == 2 && popups[1].closed }
        await sleep(0.3)
        let r = try? await opener.cdp.call("Runtime.evaluate",
                                            ["expression": "document.getElementById('token').textContent",
                                             "returnByValue": true])
        let token = (r?["result"] as? [String: Any])?["value"] as? String ?? ""
        emit("popupOAuth", [
            "ok": oauthClosed && opener.url.contains("opener.html") && token == "ok-123",
            "oauthClosed": oauthClosed,
            "openerURL": opener.url,
            "token": token,
        ])

        WAICEFRuntime.shutdown(withDeadline: 3) {
            emit("shutdown", ["ok": true, "running": WAICEFRuntime.isRunning])
            exit(0)
        }
        return
    }

    // 宿主窗口:浏览器不挂进来,一直停放;最后看它有没有被 CEF 关掉
    let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable],
                        backing: .buffered, defer: false)
    host.isReleasedWhenClosed = false

    let tab = Tab()
    tab.browser = WAICEFBrowser(url: "about:blank", delegate: tab)
    tab.browser.loadURL("http://127.0.0.1:18761/main.html")
    let loaded = await waitUntil(20) { tab.url.contains("main.html") && !tab.loading }
    await sleep(1.0)
    emit("load", ["ok": loaded, "url": tab.url, "parked": tab.browser.hostView.window != nil])

    let driver = BrowserDriver(cdp: tab.cdp)
    var snap = ""
    await attempt("snapshot") {
        let t0 = Date()
        snap = try await driver.snapshot()
        return "\(Int(Date().timeIntervalSince(t0) * 1000))ms\n" + snap
    }
    guard let mainButton = ref(in: snap, "Main Button"), let frameButton = ref(in: snap, "Frame Button"),
          let user = ref(in: snap, "用户名"), let pass = ref(in: snap, "密码"),
          let frameInput = ref(in: snap, "跨域框里的输入框") else {
        emit("refs", ["ok": false]); exit(3)
    }
    emit("refs", ["ok": true, "main": mainButton, "frame": frameButton, "user": user, "pass": pass, "frameInput": frameInput])


    func values(_ tag: String) async {
        let r = try? await tab.cdp.call("Runtime.evaluate", ["expression": "JSON.stringify({user: document.getElementById('user').value, passLen: document.getElementById('pass').value.length, active: document.activeElement && document.activeElement.id})", "returnByValue": true])
        emit("values." + tag, ["v": ((r?["result"] as? [String: Any])?["value"] as? String) ?? "?"])
    }
    await attempt("click.main") { try await driver.click(mainButton) }
    await attempt("click.frame") { try await driver.click(frameButton) }
    await attempt("fill.user") { try await fillField(driver, user, text: "alice") }
    await values("fill.user")
    await attempt("fill.pass.rightHost") { try await fillField(driver, pass, text: "s3cr!t", hosts: ["127.0.0.1"]) }
    await values("fill.pass.rightHost")
    await attempt("fill.pass.wrongHost") { try await fillField(driver, pass, text: "LEAK", hosts: ["example.com"]) }
    await values("fill.pass.wrongHost")
    await attempt("fill.frame.frameHostOnly") {
        try await fillField(driver, frameInput, text: "LEAK", hosts: ["localhost"])
    }
    await values("fill.frame.frameHostOnly")
    await attempt("fill.frame.bothHosts") {
        try await fillField(driver, frameInput, text: "bob", hosts: ["localhost", "127.0.0.1"])
    }
    await values("fill.frame.bothHosts")
    await attempt("fill.notAnInput") { try await fillField(driver, mainButton, text: "x") }
    await values("fill.notAnInput")
    await attempt("press.tab") { try await driver.press("Tab") }
    await values("press.tab")
    await attempt("scroll") { try await driver.scroll(dy: 200).receipt }
    await attempt("snapshot.after") { try await driver.snapshot() }
    await attempt("text") { String(try await driver.text().prefix(200)) }
    await attempt("screenshot") { "\(try await driver.screenshot().count) bytes" }
    await attempt("staleRef") { try await driver.click("e999") }

    // 关一个标签:浏览器关掉、宿主窗口不受影响
    tab.browser.close()
    let closed = await waitUntil(5) { tab.closed }
    emit("closeTab", ["ok": closed, "hostWindowStillOpen": host.isVisible || !host.isReleasedWhenClosed && host.contentView != nil])

    // 再开一个标签,退出时由运行时自己关
    let tab2 = Tab()
    tab2.browser = WAICEFBrowser(url: "about:blank", delegate: tab2)
    _ = await waitUntil(5) { tab2.browser.isCreated }
    // WAI_HARNESS_IDLE=<秒>:空白页闲置这么久再退出,用来看 Chromium 自己会不会在后台联网
    if let idle = ProcessInfo.processInfo.environment["WAI_HARNESS_IDLE"].flatMap(Double.init) {
        emit("idle", ["seconds": idle, "pid": ProcessInfo.processInfo.processIdentifier])
        await sleep(idle)
    }
    WAICEFRuntime.shutdown(withDeadline: 3) {
        emit("shutdown", ["ok": true, "tab2Closed": tab2.closed, "running": WAICEFRuntime.isRunning])
        exit(0)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let cache = CommandLine.arguments.dropFirst().first ?? NSTemporaryDirectory() + "wai-harness"
        Task { @MainActor in await run(cache: cache) }
    }
}

WAICEFRuntime.loadFramework()
let app = WAICEFApplication.shared
app.setActivationPolicy(.accessory)
SecKeychainSetUserInteractionAllowed(false)   // 试验不弹钥匙串框:要弹框的读取直接失败
let menu = NSMenu()
menu.addItem(NSMenuItem(title: "Edit", action: nil, keyEquivalent: ""))
app.mainMenu = menu
let delegate = Delegate()
app.delegate = delegate
app.run()
