import Foundation

/// 只比较当前会话在这个标签里读到的完整快照。旧页只保留行指纹，摘录始终取自本次脱敏结果。
struct BrowserSnapshotHistory {
    enum State: String, Encodable {
        case initial, changed, unchanged, partial, omitted, unavailable

        var label: String {
            switch self {
            case .initial: return "已读取当前文档"
            case .changed: return "无障碍树文本有变化"
            case .unchanged: return "无障碍树文本与上次相同"
            case .partial: return "内容可能不完整，未比较"
            case .omitted: return "未请求"
            case .unavailable: return "未取得"
            }
        }
    }

    private var previous: (caller: UUID, document: Int, hashes: [Int])?

    mutating func compare(_ lines: [String], caller: UUID, document: Int, complete: Bool)
        -> (state: State, highlights: [String]) {
        guard complete else {
            previous = nil
            return (.partial, [])
        }
        let hashes = lines.map(\.hashValue)
        defer { previous = (caller, document, hashes) }
        guard let old = previous, old.caller == caller, old.document == document else { return (.initial, []) }
        if hashes == old.hashes { return (.unchanged, []) }

        // 按出现次数抵消旧行，插入一行不会使后续整段都被摘录。删除或重排也算变化。
        var counts: [Int: Int] = [:]
        for hash in old.hashes { counts[hash, default: 0] += 1 }
        var highlights: [String] = []
        for (line, hash) in zip(lines, hashes) {
            if counts[hash, default: 0] > 0 {
                counts[hash, default: 0] -= 1
            } else if line.count <= 160 {
                let excerpt = line.trimmingCharacters(in: .whitespaces)
                if highlights.contains(excerpt) { continue }
                highlights.append(excerpt)
                if highlights.count == 3 { break }
            }
        }
        return (.changed, highlights)
    }
}

/// 主文档的瞬时几何信息，不能据此判断嵌套容器的位置或后续异步加载。
struct BrowserScrollPosition: Encodable {
    let y: Int
    let remaining: Int
    let atBottom: Bool

    init?(_ metrics: [String: Any]) {
        guard let view = metrics["cssLayoutViewport"] as? [String: Any],
              let size = metrics["cssContentSize"] as? [String: Any],
              let top = view["pageY"] as? Double, let height = view["clientHeight"] as? Double,
              let total = size["height"] as? Double, height > 0, total >= 0,
              let y = Int(exactly: max(0, top).rounded()),
              let remaining = Int(exactly: max(0, total - height - top).rounded(.up)) else { return nil }
        self.y = y
        self.remaining = remaining
        atBottom = remaining <= 1
    }
}

/// 一个标签只有一个主框架。请求中的加载器与已提交的文档分开，取消导航保留原文档。
@MainActor
final class BrowserPageState {
    private enum Pending {
        case requested(superseding: String?)
        case started(String?)
    }

    private var pending: Pending?
    private var pendingURL: String?
    private var unreachableAddress: String?
    private var deferredError: (address: String, message: String)?
    private var mainFrame: String?
    private var loader: String?
    private var domReady = true
    private var needsFirstPaint = false
    private var blankDocument = true
    private var changes: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var attached = false
    private(set) var subscribed = false
    private(set) var startupError: String?
    private(set) var hasReadableDocument = false
    private(set) var closed = false
    private(set) var popupRequests = 0
    private(set) var popupCount = 0
    private(set) var popups: [UUID] = []
    private(set) var selfClosedPopup = false
    var interruptRender: (() -> Void)?
    var cancelConfirmation: (() -> Void)?
    private(set) var document = 0
    private(set) var navigation = 0
    private(set) var cancelled = false
    private(set) var loadError: String?
    var isBlank: Bool { blankDocument && pending == nil }
    func readTimeout(isPopup: Bool) -> Double { isPopup && !hasReadableDocument ? 20 : 3 }

    var readable: Bool { subscribed && !closed && pending == nil && domReady }

    func didAttach() {
        attached = true
        notify()
    }

    func waitForBrowser() async throws {
        try await until(seconds: 10) { self.attached }
        if !attached { throw BrowserDriver.Failure(message: "浏览器创建超时") }
    }

    func didSubscribe() {
        guard !closed else { return }
        startupError = nil
        subscribed = true
        notify()
    }

    func startupFailed(_ message: String) {
        guard !closed else { return }
        startupError = message
        subscribed = false
        notify()
    }

    func retryStartup() {
        guard startupError != nil, !closed else { return }
        startupError = nil
        mainFrame = nil
    }

    func requested(_ url: String? = nil) {
        guard !closed else { return }
        navigation += 1
        interruptRender?()
        // 新请求发出到收到 start 之间，上一加载器仍可能提交。
        let previous: String?
        switch pending {
        case .started(let id), .requested(let id): previous = id
        case nil: previous = nil
        }
        pending = .requested(superseding: previous)
        pendingURL = url
        deferredError = nil
        unreachableAddress = nil
        loadError = nil
        cancelled = false
    }

    func close() {
        closed = true
        cancelConfirmation?()
        cancelConfirmation = nil
        notify()
    }

    func popupOpened(_ id: UUID) {
        popupCount += 1
        popups.append(id)
        selfClosedPopup = false
        notify()
    }

    func takeClosedPopup() -> Bool {
        defer { selfClosedPopup = false }
        return selfClosedPopup
    }

    func popupClosed(_ id: UUID, byPage: Bool) {
        guard popups.contains(id) else { return }
        popups.removeAll { $0 == id }
        if byPage { selfClosedPopup = true }
    }

    // 弹窗初始文档的地址可以为空字符串。它的生命周期事件不能提前放行目标页。
    private static func isBlankURL(_ url: String?) -> Bool {
        url == "" || url == "about:blank"
    }

    /// 订阅时页面可能已提交。只补齐首次状态，不能用迟到的树覆盖导航事件。
    func seed(_ frame: [String: Any]) {
        guard mainFrame == nil, !closed else { return }
        mainFrame = frame["id"] as? String
        if !Self.isBlankURL(frame["url"] as? String) { commit(frame, restored: false) }
    }

    private func commit(_ frame: [String: Any], restored: Bool) {
        guard let id = frame["id"] as? String, let next = frame["loaderId"] as? String else { return }
        mainFrame = id
        let blank = Self.isBlankURL(frame["url"] as? String)
        if blank, loader == nil, pending != nil { return }
        // 已提交文档决定引用有效性，即使另一次导航仍在途中也必须更新。
        if next != loader {
            document += 1
            domReady = false
            needsFirstPaint = !restored && !blank
        }
        loader = next
        navigation += 1
        blankDocument = blank
        domReady = domReady || restored || blankDocument
        if restored && !blankDocument { hasReadableDocument = true }
        if !restored {
            switch pending {
            case .started(let expected?) where expected != next,
                 .requested(let expected?) where expected == next:
                notify()
                return
            default: break
            }
        }
        pending = nil
        pendingURL = nil
        cancelled = false
        // 错误文档与 CEF 失败回调可先后到达，按失败地址配对后再通知工具。
        unreachableAddress = nil
        if let failed = frame["unreachableUrl"] as? String, !failed.isEmpty {
            unreachableAddress = Self.address(failed)
            if let error = deferredError, error.address == unreachableAddress {
                loadError = error.message
            }
        } else {
            loadError = nil
        }
        deferredError = nil
        notify()
    }

    func handle(_ method: String, _ params: [String: Any]) {
        guard !closed else { return }
        if method == "Page.windowOpen" {
            popupRequests += 1
            interruptRender?()
            return
        }
        if method == "Page.frameNavigated" {
            guard let frame = params["frame"] as? [String: Any], frame["parentId"] == nil else { return }
            commit(frame, restored: params["type"] as? String == "BackForwardCacheRestore")
            return
        }
        guard let id = params["frameId"] as? String, id == mainFrame else { return }
        switch method {
        case "Page.frameStartedNavigating":
            if Self.isBlankURL(params["url"] as? String), loader == nil { return }
            navigation += 1
            cancelled = false
            loadError = nil
            deferredError = nil
            unreachableAddress = nil
            pendingURL = params["url"] as? String
            pending = .started(params["loaderId"] as? String)
            interruptRender?()
        case "Page.lifecycleEvent":
            guard let current = params["loaderId"] as? String, current == loader,
                  let name = params["name"] as? String else { return }
            if needsFirstPaint && (name == "firstPaint" || name == "firstContentfulPaint") {
                needsFirstPaint = false
                for stream in changes.values { stream.yield(()) }
                return
            }
            guard !domReady, name == "DOMContentLoaded" || name == "load" else { return }
            domReady = true
            if loadError == nil && unreachableAddress == nil { hasReadableDocument = true }
            notify()
        case "Page.navigatedWithinDocument":
            navigation += 1
            // 旧页可在新文档等待响应时改写历史记录，不能据此结束跨页请求。
            if let pendingURL {
                guard let url = params["url"] as? String, Self.address(pendingURL) == Self.address(url) else { return }
            }
            deferredError = nil
            unreachableAddress = nil
            pending = nil
            pendingURL = nil
            loadError = nil
            cancelled = false
            notify()
        case "Page.frameStoppedLoading":
            // 204、下载、取消不会提交文档。新请求尚未启动时的 stop 属于旧导航。
            if case .started = pending { cancelPending() }
            if unreachableAddress != nil && loadError == nil {
                loadError = "目标网页加载失败"
                notify()
            }
        default: break
        }
    }

    // CEF 错误没有加载器标识。只接收当前目标的错误，重定向失败也由 CDP 错误文档或停止事件结束。
    @discardableResult
    func failed(url: String, message: String) -> Bool {
        guard !closed else { return false }
        if pending != nil {
            if let target = pendingURL, Self.address(target) != Self.address(url) {
                // 重定向与过期错误都可能来自其他地址，待提交的错误文档确认归属。
                deferredError = (Self.address(url), message)
                return false
            }
            pending = nil
            pendingURL = nil
        } else if let unreachableAddress {
            guard unreachableAddress == Self.address(url) else { return false }
        } else if !cancelled && loadError == nil {
            return false
        }
        deferredError = nil
        loadError = message
        notify()
        return true
    }

    private static func address(_ value: String) -> String {
        guard var parts = URLComponents(string: value) else { return value }
        if parts.path.isEmpty { parts.path = "/" }
        parts.fragment = nil
        return parts.string ?? value
    }

    private func cancelPending() {
        guard pending != nil else { return }
        pending = nil
        pendingURL = nil
        deferredError = nil
        cancelled = true
        notify()
    }

    private func notify() {
        interruptRender?()
        for stream in changes.values { stream.yield(()) }
    }

    enum WaitTarget { case subscription, opening, input, partialRead }

    /// 超时只结束本次等待。读取可取当前画面，输入仍需确认主文档已就绪。
    func wait(seconds: Double, for target: WaitTarget = .input) async throws {
        let ready = {
            if self.startupError != nil { return true }
            switch target {
            case .subscription: return self.subscribed
            case .opening: return self.loadError != nil || self.cancelled || (self.readable && self.unreachableAddress == nil)
            case .input, .partialRead: return self.readable
            }
        }
        try await until(seconds: seconds, ready: ready)
        if let startupError { throw BrowserDriver.Failure(message: startupError) }
        if target == .opening {
            if let loadError { throw BrowserDriver.Failure(message: loadError) }
            if cancelled { throw BrowserDriver.Failure(message: "导航未提交，原页面仍保留") }
        }
        if !ready() && target != .partialRead { throw BrowserDriver.Failure(message: "主文档尚未就绪，请稍后读取此标签") }
    }

    func waitForPopup(after count: Int) async throws {
        try await until(seconds: 1) { self.popupCount > count }
    }

    // 新文档可读时首帧可能还没绘制，过早派发的鼠标按下事件可能丢失。
    func prepareClick() async throws {
        guard needsFirstPaint else { return }
        let start = navigation
        try await until(seconds: 0.1) { !self.needsFirstPaint || self.navigation != start }
        guard navigation == start, readable else { throw BrowserDriver.Failure(message: "页面已切换，请重新取快照") }
        needsFirstPaint = false
    }

    private func until(seconds: Double, ready: () -> Bool) async throws {
        if !ready() && !closed {
            let id = UUID()
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            changes[id] = continuation
            let timeout = Task {
                try? await Task.sleep(for: .seconds(seconds))
                continuation.finish()
            }
            defer {
                timeout.cancel()
                changes[id] = nil
                continuation.finish()
            }
            for await _ in events {
                if ready() || closed { break }
            }
        }
        try Task.checkCancellation()
        if closed { throw BrowserDriver.Failure(message: "标签已关闭") }
    }
}

extension CDPChannel {
    // 帧只提供一次渲染机会。后台页面可能停帧，超时后直接读取当前内容。
    func waitForRender() async throws {
        try Task.checkCancellation()
        guard !page.closed else { return }
        _ = try? await call("Runtime.evaluate", [
            "expression": "new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => r(1))))",
            "awaitPromise": true
        ], timeout: 0.1, interruptOnChange: true)
        try Task.checkCancellation()
    }

    func prepareRead(isPopup: Bool) async throws {
        try await page.wait(seconds: 10, for: .subscription)
        if isPopup && page.isBlank && !page.hasReadableDocument { try await waitForRender() }
        try await page.wait(seconds: page.readTimeout(isPopup: isPopup), for: .partialRead)
    }

    /// 先订阅主框架，再启用按加载器回放的生命周期事件，覆盖已打开的弹窗与缓存页。
    func startPage() async throws {
        _ = try await call("Page.enable")
        let tree = try await call("Page.getFrameTree")
        guard let root = tree["frameTree"] as? [String: Any], let frame = root["frame"] as? [String: Any] else {
            throw Failure(message: "无法识别主框架")
        }
        page.seed(frame)
        _ = try await call("Page.setLifecycleEventsEnabled", ["enabled": true])
    }
}

extension BrowserDriver {
    /// 输入已派发后，导航超时也保留回执，避免调用方误判为需要重新提交。
    func perform(snapshot: Bool = false, action: () async throws -> String) async throws -> String {
        let page = cdp.page
        guard page.readable else { throw Failure(message: "页面已切换，请重新取快照") }
        let navigation = page.navigation
        let requests = page.popupRequests
        let popups = page.popupCount
        try Task.checkCancellation()
        let done = try await action()
        try Task.checkCancellation()
        if snapshot, page.navigation == navigation, page.popupRequests == requests, page.popupCount == popups {
            try await cdp.waitForRender()
        }
        // 仅当渲染器已经声明要开窗才等 CEF 的挂载回调。
        if page.popupRequests != requests && page.popupCount == popups {
            do { try await page.waitForPopup(after: popups) }
            catch { try Task.checkCancellation() }
        }
        if !page.closed, page.navigation != navigation {
            do { try await page.wait(seconds: 12) }
            catch {
                try Task.checkCancellation()
                return done + "（请核对标签和页面，勿重复操作）"
            }
        }
        return done
    }
}

extension BrowserDriver {
    // 同进程跨源子框也有独立脚本上下文，按实际框架树检查，避免跨来源读取父页面。
    func containsVisibleText(_ text: String) async throws -> Bool {
        let encoded = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
        let script = """
        (() => {
          const roots=[document], text=\(encoded);
          for(const root of roots) {
            if(root.body?.innerText.includes(text))return true;
            for(const el of root.querySelectorAll('*')){
              if(el.shadowRoot && el.checkVisibility())roots.push(el.shadowRoot);
              if(root.host && el.innerText?.includes(text) && el.checkVisibility())return true;
            }
          }
          return false;
        })()
        """
        for session in [nil] + frameSessions.values.map(Optional.some) {
            let tree = try await cdp.call("Page.getFrameTree", session: session)
            guard let root = tree["frameTree"] as? [String: Any] else { throw Failure(message: "无法核验框架树") }
            var frames = [root]
            while let frame = frames.popLast() {
                guard let data = frame["frame"] as? [String: Any], let id = data["id"] as? String else { continue }
                if data["parentId"] != nil, frameSessions[id] == nil {
                    let owner = try await cdp.call("DOM.getFrameOwner", ["frameId": id], session: session)
                    guard let backend = owner["backendNodeId"] as? Int,
                          let box = try? await cdp.call("DOM.getBoxModel", ["backendNodeId": backend], session: session),
                          let model = box["model"] as? [String: Any], (model["width"] as? Int ?? 0) > 0,
                          (model["height"] as? Int ?? 0) > 0 else { continue }
                }
                let context = try await world(frame: id, session: session, main: session == nil && data["parentId"] == nil)
                let reply = try await cdp.call("Runtime.evaluate", ["expression": script, "returnByValue": true,
                                                                     "contextId": context], session: session)
                guard let hit = (reply["result"] as? [String: Any])?["value"] as? Bool else {
                    throw Failure(message: "页面变化，未能核对等待条件")
                }
                if hit { return true }
                frames += frame["childFrames"] as? [[String: Any]] ?? []
            }
        }
        return false
    }

    // 等待只观察页面，命中后才生成完整快照，避免轮询改写编号和历史。
    func wait(until condition: [String: String], timeout: Int) async throws {
        guard let state = condition["state"], condition.count == 2, (1...20000).contains(timeout),
              condition.values.allSatisfy({ !$0.isEmpty }) else { throw Failure(message: "等待条件或超时参数无效") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.observe(condition, state: state) }
            group.addTask {
                try await Task.sleep(for: .milliseconds(timeout))
                throw Failure(message: "等待条件超时，勿重复提交")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func observe(_ condition: [String: String], state: String) async throws {
        let target = try condition["ref"].map(ref)
        let document = cdp.page.document
        repeat {
            try Task.checkCancellation()
            if cdp.page.closed { throw Failure(message: "标签已关闭") }
            if cdp.page.readable {
                if let original = condition["url"], state == "urlChanged" {
                    if try await href(session: nil) != original { return }
                } else if let target, ["visible","hidden","enabled","checked"].contains(state) {
                    guard cdp.page.document == document else { throw Failure(message: "文档已更换，请重新观察") }
                    let object = try? await objectID(of: target)
                    if let object {
                        let result = try await callOn(object, session: target.session, """
                            function(){
                              const c=this.control||this, visible=this.isConnected && this.getClientRects().length>0 &&
                                this.checkVisibility({opacityProperty:true,visibilityProperty:true});
                              return {visible,hidden:!visible,enabled:visible&&!c.matches(':disabled,[aria-disabled=true]'),
                                checked:this.isConnected&&(c.checked||c.getAttribute('aria-checked')==='true')};
                            }
                            """)
                        if result[state] as? Bool == true { return }
                    } else if state == "hidden" { return }
                } else if let text = condition["text"], ["visible","hidden"].contains(state) {
                    if try await containsVisibleText(text) == (state == "visible") { return }
                } else { throw Failure(message: "等待条件与目标不匹配") }
            }
            try await Task.sleep(for: .milliseconds(100))
        } while true
    }
}
