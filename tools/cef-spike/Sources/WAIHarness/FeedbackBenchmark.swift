import AppKit
import CEFBridge

private enum Site: String, CaseIterable {
    case form = "https://www.selenium.dev/selenium/web/web-form.html"
    case todos = "https://todomvc.com/examples/react/dist/"
    case languages = "https://www.wikipedia.org/"
    case news = "https://news.ycombinator.com/"
}

private func now() -> Double { ProcessInfo.processInfo.systemUptime }
private func require(_ ok: Bool, _ message: String) throws {
    if !ok { throw BrowserDriver.Failure(message: message) }
}

// 对齐桌面端已创建标签的 settle 与 settleForRead，范围限主标签、无人工确认。
@MainActor
private func settle(_ tab: Tab, oldURL: String?, read: Bool) async {
    let start = now()
    if read {
        guard tab.loading else { return }
        while tab.loading && now() - start < 3 { await sleep(0.1) }
        if !tab.loading { await sleep(0.3) }
    } else {
        await sleep(0.35)
        if oldURL == tab.url { return }
        while tab.loading && now() - start < (oldURL == nil ? 12 : 3) { await sleep(0.1) }
        if now() - start > 0.5 { await sleep(0.3) }
    }
}

@MainActor
private func measure(_ site: Site, events: Bool, round: Int, frames: Int) async throws -> [String: Any] {
    let tab = Tab()
    tab.browser = WAICEFBrowser(url: "about:blank", delegate: tab)
    defer { tab.browser.close() }
    let created = await waitUntil(5) { tab.cdp.page.subscribed }
    try require(created, "标签创建超时")
    // 独立实验缓存中重置站点偏好，确保语言列表和待办项从相同状态开始。
    if site == .languages || site == .todos {
        _ = try await tab.cdp.call("Storage.clearDataForOrigin", ["origin": site.rawValue, "storageTypes": "local_storage"])
    }
    tab.browser.loadURL(site.rawValue)
    let ready = await waitUntil(30) { tab.browser.isCreated && !tab.loading && tab.url == site.rawValue }
    try require(ready, "打开站点超时")
    let driver = BrowserDriver(cdp: tab.cdp)
    let initial = try await driver.snapshot()
    var actions = 0.0, waits = 0.0, snapshots = 0.0, count = 0, bytes = 0
    var lastReport = ""
    var steps: [[String: Any]] = []
    let start = now()

    func snapshot() async throws -> String {
        let at = now()
        let value = try await driver.snapshot()
        snapshots += now() - at
        bytes += value.utf8.count
        count += 1
        return value
    }

    func step(_ kind: String, _ name: String, text: String = "") async throws {
        let oldURL = kind == "click" && tab.loading ? tab.url : nil
        var sent = now()
        let at = now()
        func input() async throws -> String {
            defer { sent = now() }
            if kind == "press" { return try await driver.press(name) }
            guard let line = initial.split(separator: "\n").first(where: { $0.contains("- " + name + " [ref=") }),
                  let id = line.components(separatedBy: "[ref=").last?.dropLast() else {
                throw BrowserDriver.Failure(message: "找不到 \(name)")
            }
            if kind == "fill" {
                _ = try await driver.field(String(id), allowedHosts: nil)
                return try await driver.fill(String(id), text: text, allowedHosts: nil)
            }
            return try await driver.click(String(id))
        }
        if events {
            let receipt = try await driver.perform(action: input)
            try require(!receipt.contains("勿重复操作"), receipt)
        } else {
            _ = try await input()
            await settle(tab, oldURL: oldURL, read: false)
        }
        actions += sent - at
        let observed = now()
        waits += observed - sent
        if !events { lastReport = try await snapshot() }
        steps.append(["kind": kind, "actionMS": (sent-at)*1000, "waitMS": (observed-sent)*1000,
                      "snapshotMS": (now()-observed)*1000])
    }

    let token = "wai\(round)"
    let check: String
    let expected: [String]
    switch site {
    case .form:
        try await step("fill", #"textbox "Text input""#, text: token)
        try await step("fill", #"textbox "Textarea""#, text: "second")
        try await step("click", #"checkbox "Default checkbox""#)
        check = "document.querySelector('#my-text-id').value === '\(token)' && document.querySelector('textarea').value === 'second' && document.querySelector('#my-check-2').checked"
        expected = [token, "second", "Default checkbox\" [checked]"]
    case .todos:
        try await step("fill", #"textbox "New Todo Input""#, text: token)
        try await step("press", "Enter")
        check = "Array.from(document.querySelectorAll('li')).some(el => el.innerText.trim() === '\(token)')"
        expected = [token, "left"]
    case .languages:
        let language = initial.contains("以您的语言阅读维基百科") ? "以您的语言阅读维基百科" : "Read Wikipedia in your language"
        try await step("click", "button \"\(language)\"")
        check = "document.querySelector('#js-lang-list-button').getAttribute('aria-expanded') === 'true'"
        expected = ["ar.wikipedia.org/"]
    case .news:
        try await step("click", #"link "new" url="news.ycombinator.com/newest""#)
        check = "location.pathname === '/newest' && !!document.querySelector('.athing')"
        expected = ["New Links | Hacker News"]
    }
    let frameStart = now()
    if frames == 2 {
        try await tab.cdp.waitForRender()
    } else if frames == 1 {
        _ = try await tab.cdp.call("Runtime.evaluate", [
            "expression": "new Promise(resolve => requestAnimationFrame(() => resolve(1)))", "awaitPromise": true
        ], timeout: 0.1)
    }
    let frameMS = (now() - frameStart) * 1000
    waits += frameMS / 1000
    let read = now()
    if events { try await tab.cdp.page.wait(seconds: 3) }
    else { await settle(tab, oldURL: nil, read: true) }
    waits += now() - read
    var final = try await snapshot()
    let first = now()
    let firstHit = expected.allSatisfy { (events ? final : lastReport).contains($0) }
    // 仅基准模拟调用方重读，计入每次等待和快照。
    while !expected.allSatisfy({ final.contains($0) }) && now() - first < 3 {
        let retry = now()
        await sleep(0.1)
        waits += now() - retry
        final = try await snapshot()
    }
    let elapsed = now() - start
    let result = try await tab.cdp.call("Runtime.evaluate", ["expression": check, "returnByValue": true])
    let domOK = (result["result"] as? [String: Any])?["value"] as? Bool == true
    let axOK = expected.allSatisfy { final.contains($0) }
    return ["frameMS": frameMS, "feedbackMS": ((events ? first : read) - start)*1000,
            "feedbackAX": firstHit,
            "ok": domOK && axOK, "dom": domOK, "ax": axOK, "steps": steps,
            "totalMS": elapsed*1000, "actionMS": actions*1000, "waitMS": waits*1000,
            "snapshotMS": snapshots*1000, "snapshots": count, "bytes": bytes]
}

/// 每轮交换 A/B 顺序，结果含显式最终读取，站点首次打开和断言在计时外。
@MainActor
func runFeedbackBenchmark(rounds: Int) async -> Bool {
    var ok = true
    let compareFrames = ProcessInfo.processInfo.environment["WAI_COMPARE_FRAMES"] == "1"
    for round in 1...rounds {
        for site in Site.allCases {
            if compareFrames && site == .news { continue }
            let variants = compareFrames ? (0..<3).map { ($0 + round - 1) % 3 } : (round.isMultiple(of: 2) ? [0, -1] : [-1, 0])
            for frames in variants {
                let events = frames >= 0
                var row: [String: Any]
                do { row = try await measure(site, events: events, round: round, frames: frames) }
                catch { row = ["ok": false, "error": error.localizedDescription] }
                row["site"] = site.rawValue
                row["round"] = round
                row["events"] = events
                row["frames"] = frames
                emit("feedback", row)
                if row["ok"] as? Bool != true { ok = false }
            }
        }
    }
    return ok
}

/// 用窗口内的原生事件检查命中范围，不向系统发送按键。
@MainActor
private func checkInputOwnership() throws {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                          styleMask: .borderless, backing: .buffered, defer: false)
    let host = WAICEFHostView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
    host.addSubview(NSView(frame: host.bounds))
    window.contentView?.addSubview(host)
    var count = 0
    host.onUserInput = { count += 1 }
    for x in [150, 50] {
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: CGFloat(x), y: 50), modifierFlags: [],
                                       timestamp: now(), windowNumber: window.windowNumber, context: nil,
                                       eventNumber: 1, clickCount: 1, pressure: 1)!
        NSApp.sendEvent(event)
        try require(count == (x == 50 ? 1 : 0), "网页输入归属错误")
    }
}

/// 回归用例只核对可观察结果，异步业务状态由测试调用方显式重读。
@MainActor
func checkFeedback(origin: String) async -> Bool {
    let tab = Tab()
    let page = tab.cdp.page
    let driver = BrowserDriver(cdp: tab.cdp)
    var children: [Tab] = []
    tab.onPopup = { _, _ in
        let child = Tab()
        let id = UUID()
        child.onClose = { page.popupClosed(id, byPage: true) }
        child.browser = WAICEFBrowser(popupDelegate: child)
        children.append(child)
        page.popupOpened(id)
        return child.browser
    }
    tab.browser = WAICEFBrowser(url: "about:blank", delegate: tab)
    func load(_ path: String) {
        page.requested(origin + path)
        tab.browser.loadURL(origin + path)
    }
    func click(_ name: String) async throws {
        guard let id = ref(in: try await driver.snapshot(), name) else {
            throw BrowserDriver.Failure(message: "缺少按钮 " + name)
        }
        let start = now()
        let receipt = try await driver.perform(snapshot: true) { try await driver.click(id) }
        emit("click", ["button": name, "receipt": receipt, "ms": (now() - start) * 1000])
        try require(!receipt.contains("勿重复操作"), receipt)
    }
    do {
        try checkInputOwnership()
        try await page.wait(seconds: 10, for: .subscription)
        load("/old")
        try await page.wait(seconds: 20, for: .opening)
        try require(tab.loading, "慢资源阻塞了主文档")
        guard let field = ref(in: try await driver.snapshot(), "Name") else {
            throw BrowserDriver.Failure(message: "缺少输入框")
        }
        _ = try await driver.perform { try await driver.fill(field, text: "sample", allowedHosts: nil) }
        _ = try await driver.perform { try await driver.press("Tab") }
        _ = try await driver.perform { try await driver.scroll(dy: -800) }
        let filled = try await driver.snapshot()
        try require(tab.loading && filled.contains("sample"), "输入等待了旧资源或填写失败")
        let old = page.document
        load("/next")
        try await page.wait(seconds: 0.05, for: .partialRead)
        try require(!page.readable, "旧页面提前放行")
        let png = try await driver.screenshot()
        try require(!png.isEmpty, "导航中截图为空")
        // 提交可与 AX 返回交错。只允许读取同一文档，或明确拒绝跨文档结果。
        do {
            let partial = try await driver.snapshot()
            try require(partial.contains("sample") || partial.contains("Destination"), "当前画面内容不匹配")
        } catch let error as BrowserDriver.Failure {
            try require(page.document != old && error.localizedDescription.contains("读取期间页面已切换"), error.localizedDescription)
        }
        try await page.wait(seconds: 5)
        let next = try await driver.snapshot()
        try require(page.document != old && next.contains("Destination"), "目标文档不匹配")
        let document = page.document
        load("/next#anchor")
        try await page.wait(seconds: 3)
        try require(page.document == document, "页内跳转改写了文档")
        load("/next#anchor")
        try await page.wait(seconds: 3, for: .opening)
        try require(page.document == document, "重复锚点改写了文档")
        let start = now()
        try await click("Expand")
        try require(now() - start < 0.9, "空菜单等待超时")
        try await click("Cancel")
        let stopped = await waitUntil(3) { page.cancelled && page.readable }
        try require(stopped && page.document == document, "204 后原文档不可操作")
        try await click("Immediate")
        try require(page.popupCount == 1, "即时弹窗在回执时未挂载")
        let firstClosed = await waitUntil(5) { page.selfClosedPopup && page.popups.isEmpty }
        try require(firstClosed && page.takeClosedPopup() && !page.takeClosedPopup(), "弹窗关闭通知异常")
        try await click("Later")
        let closed = await waitUntil(5) { page.selfClosedPopup && page.popups.isEmpty }
        try require(closed && children.count == 2, "未识别延迟弹窗自关")
        try await click("Fetch")
        let deadline = now() + 3
        var result = try await driver.snapshot()
        while !result.contains("Updated") && now() < deadline {
            await sleep(0.05)
            result = try await driver.snapshot()
        }
        try require(result.contains("Updated"), "异步结果缺失")
        page.requested()
        tab.browser.reload()
        try await page.wait(seconds: 5)
        try require(page.document != document, "同址刷新未更新文档")
        for (button, expected) in [("Write", "Written"), ("Forward", "Destination")] {
            let count = children.count
            try await click(button)
            try require(children.count == count + 1, "空白弹窗未挂载")
            let child = children[count]
            try await child.cdp.prepareRead(isPopup: true)
            let content = try await BrowserDriver(cdp: child.cdp).snapshot()
            try require(content.contains(expected), "弹窗首读缺少 " + expected)
            child.browser.close()
        }
        load("/early")
        try await page.wait(seconds: 5, for: .opening)
        let early = page.document
        load("/redirect")
        try await page.wait(seconds: 5, for: .opening)
        try require(page.document != early && tab.url.hasSuffix("/next"), "旧资源提前放行重定向")
        let started = page.navigation + 1
        load("/next?first")
        let pending = await waitUntil(2) { page.navigation > started }
        try require(pending && !page.readable, "未形成重叠导航")
        load("/next")
        try await page.wait(seconds: 5, for: .opening)
        try require(tab.url.hasSuffix("/next"), "重叠导航返回错误页面")
        // 提前在旧页排入历史更新，跨页请求开始后再发 evaluate 可能落入目标页。
        _ = try await tab.cdp.call("Runtime.evaluate", [
            "expression": "setTimeout(() => history.replaceState(null, '', '#leaving'), 100)"
        ])
        let oldDocument = page.document
        load("/next?first")
        let changed = await waitUntil(2) { tab.url.hasSuffix("#leaving") }
        try require(changed && page.document == oldDocument && !page.readable, "旧页改写历史记录提前放行")
        try await page.wait(seconds: 5, for: .opening)
        try require(tab.url.hasSuffix("/next?first"), "跨页导航未到目标")
        load("/broken")
        let failureStart = now()
        do {
            try await page.wait(seconds: 5, for: .opening)
            throw BrowserDriver.Failure(message: "失败页被报告为成功")
        } catch {
            try require(now() - failureStart < 4 && page.loadError == "ERR_EMPTY_RESPONSE" && error.localizedDescription == page.loadError, "重定向失败原因丢失 " + error.localizedDescription)
        }
        tab.browser.close()
        let didClose = await waitUntil(5) { tab.closed }
        try require(didClose && page.closed, "标签未关闭")
        emit("regression", ["ok": true])
        return true
    } catch {
        emit("regression", ["ok": false, "error": error.localizedDescription])
        return false
    }
}
