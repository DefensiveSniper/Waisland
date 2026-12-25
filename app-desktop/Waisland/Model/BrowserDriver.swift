import Foundation
import os

/// 一个网页标签的进程内 DevTools 通道:发 CDP 命令等结果,收事件。全在主线程。
@MainActor
final class CDPChannel {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    var validateInput: (() throws -> Void)?
    /// 把一条 JSON 交给浏览器;浏览器还没建好时返回 false。
    var sendRaw: (String) -> Bool = { _ in false }
    let page = BrowserPageState()
    private let captureLog = Logger(subsystem: "Waisland", category: "BrowserCapture")
    var capturing = false
    private var captureID: Int?
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var listeners: [UUID: (String, String?, [String: Any]) -> Void] = [:]

    func call(_ method: String, _ params: [String: Any] = [:], session: String? = nil,
              timeout: TimeInterval = 15, interruptOnChange: Bool = false) async throws -> [String: Any] {
        // 多步点击、编辑选区与上传都可能在 await 期间被用户接管。
        if method.hasPrefix("Input.") || method == "Runtime.callFunctionOn" ||
            ["DOM.focus", "DOM.scrollIntoViewIfNeeded", "DOM.setFileInputFiles"].contains(method) {
            try validateInput?()
        }
        nextID += 1
        let id = nextID
        var message: [String: Any] = ["id": id, "method": method, "params": params]
        if let session { message["sessionId"] = session }
        let data = try JSONSerialization.data(withJSONObject: message)
        let json = String(decoding: data, as: UTF8.self)
        // 导航或弹窗到达即可结束渲染等待，迟到的 CDP 回包按已完成请求丢弃。
        if interruptOnChange {
            page.interruptRender = { [weak self] in self?.pending.removeValue(forKey: id)?.resume(returning: [:]) }
        }
        defer { if interruptOnChange { page.interruptRender = nil } }
        let screenshot = method == "Page.captureScreenshot"
        if screenshot {
            captureID = id
            captureLog.debug("capture request=\(id) pending=\(self.pending.count)")
        }
        defer { if screenshot { captureID = nil } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                guard sendRaw(json) else {
                    pending.removeValue(forKey: id)
                    continuation.resume(throwing: Failure(message: "浏览器还没准备好"))
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.pending.removeValue(forKey: id)?.resume(throwing: Failure(message: "\(method) 超时"))
                }
            }
        } onCancel: {
            Task { @MainActor in self.pending.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    func handle(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let id = object["id"] as? Int {
            if captureID == id { captureLog.debug("capture reply=\(id) bytes=\(data.count)") }
            guard let continuation = pending.removeValue(forKey: id) else { return }
            if let error = object["error"] as? [String: Any] {
                continuation.resume(throwing: Failure(message: error["message"] as? String ?? "浏览器返回了错误"))
            } else {
                continuation.resume(returning: object["result"] as? [String: Any] ?? [:])
            }
            return
        }
        guard let method = object["method"] as? String else { return }
        let params = object["params"] as? [String: Any] ?? [:]
        let session = object["sessionId"] as? String
        if session == nil {
            let previous = page.document
            page.handle(method, params)
            if page.document != previous, let captureID {
                pending.removeValue(forKey: captureID)?.resume(throwing: Failure(message: "截图期间页面已切换"))
            }
        }
        for listener in listeners.values { listener(method, session, params) }
    }

    @discardableResult
    func subscribe(_ listener: @escaping (String, String?, [String: Any]) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = listener
        return id
    }

    func unsubscribe(_ id: UUID) { listeners.removeValue(forKey: id) }

    /// 浏览器关了:还在等的调用全部失败返回。
    func failAll(_ message: String) {
        page.close()
        let waiting = pending
        pending.removeAll()
        for continuation in waiting.values { continuation.resume(throwing: Failure(message: message)) }
    }
}

/// WAI 驱动一个网页标签:取快照(带编号)、按编号点击与填写、按键、滚动、读正文、截图。
/// 输入都走 CDP 的 Input 域:网页认作用户的真实输入,不动真实光标,应用不在前台也行。
/// 跨域 iframe 在 Chromium 里是独立进程,经 Target.setAutoAttach(flatten)挂上各自的 session,
/// 快照把它们的无障碍树并进父页面那一行下面;点击坐标从框里一路加到主页面。
@MainActor
final class BrowserDriver {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 快照里的一个编号指向哪里:所在 session(nil=主页面)、节点,以及从外到里套着它的 iframe 元素。
    /// 角色与名字留着给确认卡说人话。
    struct Ref {
        let session: String?
        let backendNodeId: Int
        let owners: [Owner]
        let role: String
        let name: String
    }

    struct Owner: Hashable {
        let session: String?
        let backendNodeId: Int
    }

    let cdp: CDPChannel
    /// 填进过这个标签的凭证真值:快照与正文里一律遮成圆点(内核也会把输出里的原文换回占位符,这里先遮一道)。
    var sensitiveValues: Set<String> = []
    private var prepared = false
    /// 跨域框的 session:frameId(= 目标 id) → sessionId
    private(set) var frameSessions: [String: String] = [:]
    private var snapshotDocument: Int?
    private var history = BrowserSnapshotHistory()
    private var nextRef = 0
    private var identifiers: [Owner: String] = [:]
    var contexts: [Owner: Int] = [:]
    private var mainWorld: (document: Int, frame: String, context: Int)?
    var shot: Shot?
    private var objectGroup = UUID().uuidString
    var effect: Effect?
    private var refs: [String: Ref] = [:]

    init(cdp: CDPChannel) {
        self.cdp = cdp
    }

    func invalidateTargets() {
        snapshotDocument = nil
        identifiers.removeAll()
        refs.removeAll()
        shot = nil
    }

    private func prepare() async throws {
        guard !prepared else { return }
        cdp.subscribe { [weak self] method, _, params in
            self?.onEvent(method, params)
        }
        try await autoAttach(session: nil)
        prepared = true
    }

    // 主文档连续读取复用隔离环境，子框可独立导航，按当前框架重新获取。
    func world(frame: String, session: String?, main: Bool) async throws -> Int {
        let document = cdp.page.document
        if main, let mainWorld, mainWorld.document == document, mainWorld.frame == frame { return mainWorld.context }
        let result = try await cdp.call("Page.createIsolatedWorld", ["frameId": frame, "worldName": "wai.snapshot"], session: session)
        guard let context = result["executionContextId"] as? Int else { throw Failure(message: "框架上下文已变化") }
        if main { mainWorld = (document, frame, context) }
        return context
    }

    private func autoAttach(session: String?) async throws {
        _ = try await cdp.call("Target.setAutoAttach",
                               ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true],
                               session: session)
    }

    private func onEvent(_ method: String, _ params: [String: Any]) {
        switch method {
        case "Target.attachedToTarget":
            guard let info = params["targetInfo"] as? [String: Any], info["type"] as? String == "iframe",
                  let target = info["targetId"] as? String, let session = params["sessionId"] as? String else { return }
            frameSessions[target] = session
            Task { try? await self.autoAttach(session: session) }   // 框里再套的跨域框
        case "Target.detachedFromTarget":
            guard let session = params["sessionId"] as? String else { return }
            frameSessions = frameSessions.filter { $0.value != session }
        default:
            break
        }
    }

    // 编号在标签内单调增长，快照只保留当前仍可操作的引用。
    func register(_ target: Ref) -> String {
        let key = Owner(session: target.session, backendNodeId: target.backendNodeId)
        if identifiers[key] == nil {
            nextRef += 1
            identifiers[key] = "e\(nextRef)"
        }
        let id = identifiers[key]!
        refs[id] = target
        return id
    }

    // MARK: 快照

    /// 无障碍树压成一行一个元素:`- 角色 "名字" [ref=e12]`,可操作的带编号。超长截断。
    func snapshot(maxChars: Int = 16000) async throws -> String {
        try await snapshotReport(maxChars: maxChars, caller: nil).text
    }

    func snapshotReport(maxChars: Int, caller: UUID?) async throws
        -> (text: String, state: BrowserSnapshotHistory.State, highlights: [String]) {
        try await prepare()
        let document = cdp.page.document
        if snapshotDocument != document { identifiers.removeAll() }
        snapshotDocument = nil
        refs.removeAll()
        contexts.removeAll()
        var lines: [String] = []
        try await render(session: nil, depth: 0, owners: [], lines: &lines)
        guard document == cdp.page.document else { throw Failure(message: "读取期间页面已切换，请重新取快照") }
        snapshotDocument = document
        var used = 0
        var out = ""
        var truncated = false
        for (index, line) in lines.enumerated() {
            used += line.count + 1
            if used > maxChars {
                truncated = true
                out += "[后面还有 \(lines.count - index) 行没列出;要找的元素不在上面时,先滚动或读正文]\n"
                break
            }
            out += line + "\n"
        }
        if out.isEmpty { out = "(页面是空的)\n" }
        guard let caller else { return (out, .initial, []) }
        let change = history.compare(lines, caller: caller, document: document, complete: !truncated && cdp.page.readable)
        return (out, change.state, change.highlights)
    }

    // MARK: 操作

    func ref(_ id: String) throws -> Ref {
        let key = id.hasPrefix("@") ? String(id.dropFirst()) : id
        guard snapshotDocument == cdp.page.document, let ref = refs[key] ?? refs["e" + key] else {
            throw Failure(message: "没有编号 \(id):页面可能变了,先重新取一次快照")
        }
        return ref
    }

    /// 网页里 location.href(主页面或某个框)。
    func href(session: String?) async throws -> String {
        let r = try await cdp.call("Runtime.evaluate", ["expression": "location.href", "returnByValue": true],
                                   session: session)
        return ((r["result"] as? [String: Any])?["value"] as? String) ?? ""
    }

    /// 确认卡上怎么称呼这个元素,如「按钮「登录」」。
    func describe(_ id: String) throws -> String {
        let target = try ref(id)
        let role = Self.roleNames[target.role] ?? target.role
        return target.name.isEmpty ? role : "\(role)「\(target.name)」"
    }

    /// 无障碍角色的中文叫法;确认卡与网页「回复」的引用共用
    static let roleNames = [
        "button": "按钮", "link": "链接", "textbox": "输入框", "searchbox": "搜索框", "combobox": "下拉框",
        "checkbox": "勾选框", "radio": "单选项", "switch": "开关", "menuitem": "菜单项", "tab": "标签页",
        "option": "选项", "listbox": "列表", "slider": "滑块", "spinbutton": "数字框",
        "heading": "标题", "image": "图片", "img": "图片", "paragraph": "段落", "list": "列表",
        "listitem": "列表项", "table": "表格", "row": "表格行", "cell": "单元格", "navigation": "导航",
        "article": "文章", "iframe": "内嵌网页",
    ]

    /// 要填的输入框:名字、所在网站,以及判断涉不涉及隐私用的类型与属性。
    struct Field: Equatable {
        let name: String
        let site: String
        let type: String
        let autocomplete: String
        /// name、id、placeholder、aria-label 与标签文字,小写拼在一起
        let hints: String

        /// 这次填写涉及哪种隐私(密码、银行卡、证件号、验证码),不涉及返回 nil。看框的类型与名字,也看要填的内容。
        func privacy(of text: String) -> String? {
            if type == "password" { return "密码" }
            let tokens = autocomplete.split(separator: " ")
            if tokens.contains(where: { $0.hasSuffix("password") }) { return "密码" }
            if tokens.contains("cc-csc") { return "银行卡安全码" }
            if tokens.contains(where: { $0.hasPrefix("cc-") }) { return "银行卡信息" }
            if tokens.contains("one-time-code") { return "验证码" }
            for (words, kind) in Self.hintWords where words.contains(where: { hints.contains($0) }) { return kind }
            if Self.isCardNumber(text) { return "银行卡号" }
            if Self.isChineseID(text) { return "身份证号" }
            return nil
        }

        private static let hintWords: [([String], String)] = [
            (["password", "passwd", "pwd", "密码"], "密码"),
            (["cvv", "cvc", "安全码"], "银行卡安全码"),
            (["cardnumber", "card-number", "card_number", "ccnumber", "卡号", "银行卡", "信用卡"], "银行卡号"),
            (["idcard", "id-card", "id_card", "身份证", "证件号", "passport", "护照"], "证件号码"),
            (["短信验证码", "动态码", "one-time", "onetime"], "验证码"),
        ]

        /// 13 到 19 位数字(可带空格、横线)且过 Luhn 校验
        static func isCardNumber(_ text: String) -> Bool {
            let digits = text.filter { $0 != " " && $0 != "-" }
            guard (13...19).contains(digits.count), digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else {
                return false
            }
            var sum = 0
            for (i, ch) in digits.reversed().enumerated() {
                var d = ch.wholeNumberValue ?? 0
                if i % 2 == 1 { d = d * 2 > 9 ? d * 2 - 9 : d * 2 }
                sum += d
            }
            return sum % 10 == 0
        }

        /// 18 位居民身份证号,末位校验码对得上
        static func isChineseID(_ text: String) -> Bool {
            let s = Array(text.trimmingCharacters(in: .whitespaces).uppercased())
            guard s.count == 18, s.prefix(17).allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
            let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
            let sum = zip(s.prefix(17), weights).reduce(0) { $0 + ($1.0.wholeNumberValue ?? 0) * $1.1 }
            return s[17] == Array("10X98765432")[sum % 11]
        }
    }

    /// 看一眼要填的输入框:不是可输入的框、或(带 allowedHosts 时)网站对不上就直接报错,用不着再问用户。
    func field(_ id: String, allowedHosts: [String]?) async throws -> Field {
        let target = try ref(id)
        let info = try await callOn(try await objectID(of: target), session: target.session, """
            function() {
              const tag = this.tagName, type = (this.type || '').toLowerCase();
              const textInput = tag === 'INPUT' && !['button', 'submit', 'reset', 'checkbox', 'radio', 'file',
                'image', 'range', 'color', 'hidden'].includes(type);
              const editable = (textInput || tag === 'TEXTAREA') ? !this.disabled && !this.readOnly : this.isContentEditable;
              const labels = Array.from(this.labels || []).map(l => l.innerText).join(' ');
              const attr = n => this.getAttribute(n) || '';
              return {editable, type: tag === 'INPUT' ? type : tag.toLowerCase(),
                      autocomplete: attr('autocomplete').toLowerCase(),
                      hints: [attr('name'), attr('id'), attr('placeholder'), attr('aria-label'), labels].join(' ').toLowerCase(),
                      placeholder: attr('placeholder'), href: this.ownerDocument.location.href};
            }
            """)
        guard info["editable"] as? Bool == true else { throw Failure(message: "\(id) 不是可输入的框,没有输入") }
        let frameURL = info["href"] as? String ?? ""
        if let hosts = allowedHosts { try await checkHosts(frameURL: frameURL, hosts) }
        let placeholder = info["placeholder"] as? String ?? ""
        return Field(name: target.name.isEmpty ? (placeholder.isEmpty ? id : placeholder) : target.name,
                     site: URL(string: frameURL)?.host ?? frameURL,
                     type: info["type"] as? String ?? "", autocomplete: info["autocomplete"] as? String ?? "",
                     hints: info["hints"] as? String ?? "")
    }

    // 每次调用结束就释放对网页节点的强引用，避免长期持有已移除的编辑器。
    func releaseObjects() {
        let group = objectGroup
        objectGroup = UUID().uuidString
        for session in [nil] + frameSessions.values.map(Optional.some) {
            Task { _ = try? await cdp.call("Runtime.releaseObjectGroup", ["objectGroup": group], session: session) }
        }
    }

    func objectID(of target: Ref) async throws -> String {
        try await objectID(of: Owner(session: target.session, backendNodeId: target.backendNodeId))
    }

    func objectID(of key: Owner) async throws -> String {
        var params: [String: Any] = ["backendNodeId": key.backendNodeId, "objectGroup": objectGroup]
        if let context = contexts[key] { params["executionContextId"] = context }
        let resolved = try await cdp.call("DOM.resolveNode", params, session: key.session)
        guard let objectID = (resolved["object"] as? [String: Any])?["objectId"] as? String else {
            throw Failure(message: "目标节点已失效，请重新读取快照")
        }
        return objectID
    }

    /// 输入框所在框与顶层页面的网址都要属于这些网站。
    private func checkHosts(frameURL: String, _ hosts: [String]) async throws {
        let topURL = try await href(session: nil)
        for url in Set([frameURL, topURL]) where !Self.urlMatches(url, hosts: hosts) {
            let shown = URL(string: url)?.host ?? url
            throw Failure(message: "输入框所在的网页是 \(shown),不是这条凭证绑定的 \(hosts.joined(separator: "、")),没有填入")
        }
    }

    /// 在节点上调一段页面里的函数,返回它的结果对象。
    func callOn(_ objectID: String, session: String?, _ function: String, arguments: [Any] = []) async throws -> [String: Any] {
        let r = try await cdp.call("Runtime.callFunctionOn", [
            "objectId": objectID, "returnByValue": true, "functionDeclaration": function,
            "arguments": arguments.map { ["value": $0] },
        ], session: session)
        if let exception = r["exceptionDetails"] as? [String: Any] {
            throw Failure(message: "页面脚本出错:\(exception["text"] as? String ?? "")")
        }
        return (r["result"] as? [String: Any])?["value"] as? [String: Any] ?? [:]
    }

    /// 网址的主机等于名单里某个网站,或是它的子域名。只认 https:凭证不往明文 http 的网页里填,
    /// 本机的开发服务器(localhost、127.0.0.1)除外。
    static func urlMatches(_ url: String, hosts: [String]) -> Bool {
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              let host = parsed.host?.lowercased() else { return false }
        let local = host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".localhost")
        guard scheme == "https" || (scheme == "http" && local) else { return false }
        return hosts.contains { allowed in
            let a = allowed.lowercased()
            return host == a || host.hasSuffix("." + a)
        }
    }

    static let keys: [String: (code: String, keyCode: Int, text: String?)] = [
        "Enter": ("Enter", 13, "\r"), "Tab": ("Tab", 9, nil), "Escape": ("Escape", 27, nil),
        "Backspace": ("Backspace", 8, nil), "Delete": ("Delete", 46, nil), "Space": ("Space", 32, " "),
        "ArrowUp": ("ArrowUp", 38, nil), "ArrowDown": ("ArrowDown", 40, nil),
        "ArrowLeft": ("ArrowLeft", 37, nil), "ArrowRight": ("ArrowRight", 39, nil),
        "PageUp": ("PageUp", 33, nil), "PageDown": ("PageDown", 34, nil), "Home": ("Home", 36, nil),
        "End": ("End", 35, nil),
    ]

    /// 按一个键(落在当前焦点上)。key 是 Enter、Tab、Escape、Backspace、方向键等。
    func press(_ key: String) async throws -> String {
        guard let spec = Self.keys[key] else {
            throw Failure(message: "不认识的键 \(key);可用:\(Self.keys.keys.sorted().joined(separator: "、"))")
        }
        var down: [String: Any] = ["type": spec.text == nil ? "rawKeyDown" : "keyDown", "key": key == "Space" ? " " : key,
                                   "code": spec.code, "windowsVirtualKeyCode": spec.keyCode]
        if let text = spec.text { down["text"] = text }
        _ = try await cdp.call("Input.dispatchKeyEvent", down)
        _ = try await cdp.call("Input.dispatchKeyEvent", ["type": "keyUp", "key": key == "Space" ? " " : key,
                                                          "code": spec.code, "windowsVirtualKeyCode": spec.keyCode])
        return "已按 \(key)"
    }

    /// 在视口中间滚动 dy 个像素(正数向下)。
    func scroll(dy: Double) async throws -> (receipt: String, start: BrowserScrollPosition?) {
        let metrics = try await cdp.call("Page.getLayoutMetrics")
        let viewport = metrics["cssLayoutViewport"] as? [String: Any] ?? [:]
        let x = ((viewport["clientWidth"] as? Double) ?? 800) / 2
        let y = ((viewport["clientHeight"] as? Double) ?? 600) / 2
        _ = try await cdp.call("Input.dispatchMouseEvent", ["type": "mouseWheel", "x": x, "y": y, "deltaX": 0, "deltaY": dy])
        return ("已发送滚动输入（\(dy) 像素）", BrowserScrollPosition(metrics))
    }

    /// 页面的可见文字,超长截断;末尾列出图片、视频、音频的地址。
    /// 不用 body.innerText:它不进 shadow DOM,也不进任何内嵌页(有的网站整篇正文都在一个内嵌页里)。
    /// 这里沿着显示出来的结构自己走:钻进开放的 shadow DOM 与同源内嵌页;跨域内嵌页在页面里够不着,
    /// 留一个占位,再到它自己那一路里读,放回原位。
    func text(maxChars: Int = 20000) async throws -> String {
        try await prepare()
        let main = try await frameText(session: nil, limit: maxChars)
        var text = main.text
        var media = main.media
        // 跨域内嵌页逐个读;框里还套着跨域框时,先读到的可能找不到占位,多走几遍
        var pending: [(url: String, text: String)] = []
        for session in Set(frameSessions.values) {
            guard let inner = try? await frameText(session: session, limit: maxChars) else { continue }
            pending.append(((try? await href(session: session)) ?? "", inner.text))
            media += inner.media
        }
        for _ in 0..<4 where !pending.isEmpty {
            pending.removeAll { frame in
                guard let range = text.range(of: Self.frameMark(frame.url)) else { return false }
                text.replaceSubrange(range, with: frame.text)
                return true
            }
        }
        for frame in pending where !frame.text.isEmpty { text += "\n\n[内嵌网页 \(frame.url)]\n" + frame.text }
        // 还没挂上的跨域框(刚插进来、或被浏览器拦了)
        text = text.replacingOccurrences(of: "\u{E000}([^\u{E001}]*)\u{E001}", with: "[内嵌网页 $1,内容没取到]",
                                         options: .regularExpression)
        text = mask(text)
        if text.count > maxChars { text = String(text.prefix(maxChars)) + "\n[已截断,共 \(text.count) 字]" }
        var seen = Set<String>()
        let rows = media.filter { seen.insert($0.url).inserted }.prefix(40).map { item in
            "\(item.kind)  \(item.url)" + (item.note.isEmpty ? "" : "  \(Self.clip(mask(item.note), 80))")
        }
        if !rows.isEmpty { text += "\n\n页面里的媒体:\n" + rows.joined(separator: "\n") }
        return text.isEmpty ? "(页面上没有文字)" : text
    }

    private struct FrameText {
        let text: String
        let media: [(kind: String, url: String, note: String)]
    }

    private static func frameMark(_ url: String) -> String { "\u{E000}\(url)\u{E001}" }

    /// 一个框(连同它里面的同源框)的可见文字与媒体
    private func frameText(session: String?, limit: Int) async throws -> FrameText {
        let r = try await cdp.call("Runtime.evaluate", [
            "expression": Self.textScript.replacingOccurrences(of: "__LIMIT__", with: String(limit * 2))
                .replacingOccurrences(of: "__SOURCE__", with: Self.sourceFunction),
            "returnByValue": true,
        ], session: session)
        let value = (r["result"] as? [String: Any])?["value"] as? [String: Any] ?? [:]
        let media = (value["media"] as? [[String: Any]] ?? []).compactMap { item -> (String, String, String)? in
            guard let kind = item["kind"] as? String, let url = item["url"] as? String else { return nil }
            return (kind, url, item["note"] as? String ?? "")
        }
        return FrameText(text: value["text"] as? String ?? "", media: media.map { (kind: $0.0, url: $0.1, note: $0.2) })
    }

    /// 走页面显示出来的结构取字:display:none、visibility:hidden 的跳过;块级元素换行、表格单元格用制表符;
    /// 输入框给值(密码框不给);图片给说明文字;跨域框留占位 U+E000 网址 U+E001。
    private static let textScript = """
    (() => {
      const LIMIT = __LIMIT__, out = [], media = [];
      let size = 0;
      const push = (t) => { out.push(t); size += t.length; };
      const atom = (t) => push((out.length && !/\\s$/.test(out[out.length - 1]) ? ' ' : '') + t + ' ');
      const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'HEAD', 'META', 'LINK', 'TITLE']);
      const source = __SOURCE__;
      const addMedia = (kind, url, note) => {
        if (url && /^https?:/.test(url) && media.length < 60) media.push({kind, url, note: note || ''});
      };
      const shown = (el) => !el.checkVisibility || el.checkVisibility({visibilityProperty: true, checkVisibilityCSS: true});
      const walk = (node, pre) => {
        if (size > LIMIT) return;
        if (node.nodeType === 3) {
          let t = pre ? node.data : node.data.replace(/\\s+/g, ' ');
          // 前面已是空白(行首、空格)就不再补空格;保留原样的段落(pre)不动
          if (!pre && (!out.length || /\\s$/.test(out[out.length - 1]))) t = t.replace(/^ /, '');
          if (t) push(t);
          return;
        }
        if (node.nodeType === 11) { for (const c of node.childNodes) walk(c, pre); return; }
        if (node.nodeType !== 1) return;
        const el = node, tag = el.tagName;
        if (SKIP.has(tag) || !shown(el)) return;
        if (tag === 'BR') { push('\\n'); return; }
        if (tag === 'IMG') {
          if (el.width >= 48 && el.height >= 48) addMedia('图片', source(el), el.alt);
          if (el.alt && el.alt.trim()) atom('[图片:' + el.alt.trim() + ']');
          return;
        }
        if (tag === 'VIDEO' || tag === 'AUDIO') {
          addMedia(tag === 'VIDEO' ? '视频' : '音频', source(el), el.poster ? '封面 ' + el.poster : '');
          push(tag === 'VIDEO' ? '\\n[视频]\\n' : '\\n[音频]\\n');
          return;
        }
        if (tag === 'CANVAS') {
          if (el.width * el.height >= 10000) push('\\n[画布:里面画的字读不到,要看用截图]\\n');
          return;
        }
        if (tag === 'INPUT') {
          const type = (el.type || 'text').toLowerCase();
          if (!['hidden', 'password', 'checkbox', 'radio', 'file', 'image', 'range', 'color'].includes(type) && el.value) atom(el.value);
          return;
        }
        if (tag === 'TEXTAREA') { if (el.value) push('\\n' + el.value + '\\n'); return; }
        if (tag === 'SELECT') { const o = el.selectedOptions && el.selectedOptions[0]; if (o) atom(o.text); return; }
        if (tag === 'IFRAME' || tag === 'FRAME') {
          if (el.clientWidth * el.clientHeight < 16) return;   // 统计、广告用的看不见的框
          let doc = null;
          try { doc = el.contentDocument; } catch (e) {}
          if (doc && (doc.body || doc.documentElement)) { push('\\n'); walk(doc.body || doc.documentElement, false); push('\\n'); }
          else push('\\n\\uE000' + el.src + '\\uE001\\n');
          return;
        }
        const cs = el.ownerDocument.defaultView.getComputedStyle(el);
        const display = cs.display;
        const block = display !== 'contents' && !display.startsWith('inline') && display !== 'table-cell';
        const keep = pre || cs.whiteSpace.startsWith('pre') || cs.whiteSpace === 'break-spaces';
        if (block) push('\\n');
        if (tag === 'SLOT') { for (const c of el.assignedNodes({flatten: true})) walk(c, keep); }
        else if (tag === 'DETAILS' && !el.open) { const s = el.querySelector(':scope > summary'); if (s) walk(s, keep); }
        else for (const c of (el.shadowRoot || el).childNodes) walk(c, keep);
        if (display === 'table-cell') push('\\t');
        if (block) push('\\n');
      };
      walk(document.body || document.documentElement, false);
      const text = out.join('').replace(/[ \\t]+\\n/g, '\\n').replace(/\\n{3,}/g, '\\n\\n').trim();
      return {text, media};
    })()
    """
}
