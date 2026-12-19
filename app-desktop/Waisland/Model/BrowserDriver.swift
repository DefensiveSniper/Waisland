import Foundation

/// 一个网页标签的进程内 DevTools 通道:发 CDP 命令等结果,收事件。全在主线程。
@MainActor
final class CDPChannel {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 把一条 JSON 交给浏览器;浏览器还没建好时返回 false。
    var sendRaw: (String) -> Bool = { _ in false }
    let page = BrowserPageState()
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var listeners: [UUID: (String, String?, [String: Any]) -> Void] = [:]

    func call(_ method: String, _ params: [String: Any] = [:], session: String? = nil,
              timeout: TimeInterval = 15, interruptOnChange: Bool = false) async throws -> [String: Any] {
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
        return try await withCheckedThrowingContinuation { continuation in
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
    }

    func handle(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let id = object["id"] as? Int {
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
        if session == nil { page.handle(method, params) }
        for listener in listeners.values { listener(method, session, params) }
    }

    @discardableResult
    func subscribe(_ listener: @escaping (String, String?, [String: Any]) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = listener
        return id
    }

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

    struct Owner {
        let session: String?
        let backendNodeId: Int
    }

    let cdp: CDPChannel
    /// 填进过这个标签的凭证真值:快照与正文里一律遮成圆点(内核也会把输出里的原文换回占位符,这里先遮一道)。
    var sensitiveValues: Set<String> = []
    private var prepared = false
    /// 跨域框的 session:frameId(= 目标 id) → sessionId
    private var frameSessions: [String: String] = [:]
    private var snapshotDocument: Int?
    private var history = BrowserSnapshotHistory()
    private var refs: [String: Ref] = [:]

    init(cdp: CDPChannel) {
        self.cdp = cdp
    }

    private func prepare() async throws {
        guard !prepared else { return }
        cdp.subscribe { [weak self] method, _, params in
            self?.onEvent(method, params)
        }
        try await autoAttach(session: nil)
        prepared = true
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

    // MARK: 快照

    /// 无障碍树压成一行一个元素:`- 角色 "名字" [ref=e12]`,可操作的带编号。超长截断。
    func snapshot(maxChars: Int = 16000) async throws -> String {
        try await snapshotReport(maxChars: maxChars, caller: nil).text
    }

    func snapshotReport(maxChars: Int, caller: UUID?) async throws
        -> (text: String, state: BrowserSnapshotHistory.State, highlights: [String]) {
        try await prepare()
        let document = cdp.page.document
        snapshotDocument = nil
        refs.removeAll()
        var lines: [String] = []
        var counter = 0
        try await render(session: nil, depth: 0, owners: [], lines: &lines, counter: &counter)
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

    private static let interactiveRoles: Set<String> = [
        "button", "link", "textbox", "searchbox", "combobox", "checkbox", "radio", "switch", "slider",
        "spinbutton", "menuitem", "menuitemcheckbox", "menuitemradio", "option", "tab", "treeitem", "listbox",
        "textField", "TextField", "PopUpButton",
    ]
    private static let skippedRoles: Set<String> = ["none", "generic", "InlineTextBox", "LineBreak", "presentation"]
    /// iframe 元素的角色。网页给 iframe 写了 role="presentation" 或 "none" 时(Azure 门户就是),
    /// Chromium 报 IframePresentational,框里的内容照样要展开。
    private static let frameRoles: Set<String> = ["Iframe", "IframePresentational"]
    private static let urlRoles: Set<String> = ["link", "image", "img"]
    /// 地址要到页面元素上读的:视频、音频,以及懒加载还没换上真图的图片
    private static let mediaRoles: Set<String> = ["image", "img", "video", "audio"]

    /// 网址去掉 https:// 头,快照里省点地方
    private static func shortURL(_ url: String) -> String {
        url.hasPrefix("https://") ? String(url.dropFirst(8)) : url
    }

    /// 图片、视频、音频的真实地址(无障碍树里没有,或只有懒加载的占位图)
    private func mediaSource(_ backend: Int, session: String?) async -> String? {
        guard let resolved = try? await cdp.call("DOM.resolveNode", ["backendNodeId": backend], session: session),
              let objectID = (resolved["object"] as? [String: Any])?["objectId"] as? String,
              let value = try? await callOn(objectID, session: session,
                                            "function() { return {src: (\(Self.sourceFunction))(this)}; }"),
              let src = value["src"] as? String, !src.isEmpty else { return nil }
        return src
    }

    /// 页面里的 JS 函数:元素的真实地址。懒加载的图片 src 是一张占位小图,真地址在 data-src 一类属性里。
    private static let sourceFunction = """
    (el) => {
      const abs = (u) => { try { const a = new URL(u, el.baseURI).href; return /^https?:/.test(a) ? a : ''; } catch (e) { return ''; } };
      const first = (list) => { for (const u of list) { const a = u && abs(u.trim()); if (a) return a; } return ''; };
      const real = (u) => u && /^https?:/.test(u) ? u : '';
      const lazy = ['data-src', 'data-original', 'data-lazy-src', 'data-lazy', 'data-url', 'data-echo', 'data-actualsrc']
        .map((n) => el.getAttribute(n));
      const set = (el.getAttribute('data-srcset') || '').split(',')[0].trim().split(' ')[0];
      return real(el.currentSrc) || real(el.src) || first(lazy) || first([set])
        || real((el.querySelector && el.querySelector('source') || {}).src) || '';
    }
    """

    /// frameID:同一个进程里的子框(同源、srcdoc)。不给时取这个 session 的主框。
    private func render(session: String?, frameID: String? = nil, depth: Int, owners: [Owner], lines: inout [String],
                        counter: inout Int) async throws {
        let tree = try await cdp.call("Accessibility.getFullAXTree", frameID.map { ["frameId": $0] } ?? [:],
                                      session: session)
        let nodes = tree["nodes"] as? [[String: Any]] ?? []
        var byID: [String: [String: Any]] = [:]
        for node in nodes { if let id = node["nodeId"] as? String { byID[id] = node } }
        guard let root = nodes.first(where: { $0["parentId"] == nil }) ?? nodes.first else { return }
        try await walk(root, byID: byID, session: session, depth: depth, owners: owners, lines: &lines,
                       counter: &counter)
    }

    private func walk(_ node: [String: Any], byID: [String: [String: Any]], session: String?, depth: Int,
                      owners: [Owner], lines: inout [String], counter: inout Int) async throws {
        let children = (node["childIds"] as? [String] ?? []).compactMap { byID[$0] }
        let ignored = node["ignored"] as? Bool ?? false
        let role = Self.axValue(node["role"]) ?? ""
        let name = mask(Self.axValue(node["name"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let backend = node["backendDOMNodeId"] as? Int

        if !ignored, Self.frameRoles.contains(role), let backend {
            // 统计、广告用的看不见的框:不列,里面的内容也不展开
            if let box = try? await cdp.call("DOM.getBoxModel", ["backendNodeId": backend], session: session),
               let model = box["model"] as? [String: Any],
               (model["width"] as? Double ?? 0) * (model["height"] as? Double ?? 0) < 16 {
                return
            }
            counter += 1
            let ref = "e\(counter)"
            refs[ref] = Ref(session: session, backendNodeId: backend, owners: owners, role: "iframe",
                            name: Self.clip(name, 40))
            lines.append(Self.indent(depth) + "- iframe\(name.isEmpty ? "" : " \"\(Self.clip(name, 80))\"") [ref=\(ref)]")
            if let frame = try? await cdp.call("DOM.describeNode", ["backendNodeId": backend], session: session),
               let frameID = (frame["node"] as? [String: Any])?["frameId"] as? String {
                // 跨域框:内容在另一个 session 里,点击坐标要加上框在父页面里的位置
                if let child = frameSessions[frameID] {
                    try await render(session: child, depth: depth + 1,
                                     owners: owners + [Owner(session: session, backendNodeId: backend)],
                                     lines: &lines, counter: &counter)
                    return
                }
                // 同一进程的框(同源、srcdoc):主框的树里只有框本身,里面的内容要按框单独取;坐标已在主页面视口里
                if children.isEmpty {
                    try await render(session: session, frameID: frameID, depth: depth + 1, owners: owners,
                                     lines: &lines, counter: &counter)
                    return
                }
            }
            for c in children {
                try await walk(c, byID: byID, session: session, depth: depth + 1, owners: owners, lines: &lines,
                               counter: &counter)
            }
            return
        }

        var nextDepth = depth
        if !ignored, !Self.skippedRoles.contains(role), role != "RootWebArea" || !name.isEmpty {
            if role == "StaticText" {
                if !name.isEmpty { lines.append(Self.indent(depth) + "- text: " + Self.clip(name, 200)) }
            } else {
                var line = Self.indent(depth) + "- " + role
                if !name.isEmpty { line += " \"\(Self.clip(name, 120))\"" }
                if let value = Self.axValue(node["value"]).map(mask), !value.isEmpty, value != name {
                    line += " value=\"\(Self.clip(value, 80))\""
                }
                // 链接与媒体带上地址:不点开也知道链到哪、图和视频在哪
                let kind = role.lowercased()
                if let url = Self.property(node, "url"), url.hasPrefix("http"), Self.urlRoles.contains(kind) {
                    line += " url=\"\(Self.clip(mask(Self.shortURL(url)), 100))\""
                } else if Self.mediaRoles.contains(kind), let backend,
                          let url = await mediaSource(backend, session: session) {
                    line += " url=\"\(Self.clip(mask(Self.shortURL(url)), 100))\""
                }
                line += Self.states(node)
                let focusable = Self.property(node, "focusable") == "true"
                if let backend, Self.interactiveRoles.contains(role) || focusable {
                    counter += 1
                    let ref = "e\(counter)"
                    refs[ref] = Ref(session: session, backendNodeId: backend, owners: owners,
                                    role: role, name: Self.clip(name, 40))
                    line += " [ref=\(ref)]"
                }
                lines.append(line)
            }
            nextDepth = depth + 1
        }
        if role == "StaticText" { return }   // 文字节点的子节点是逐行的 InlineTextBox
        for c in children {
            try await walk(c, byID: byID, session: session, depth: nextDepth, owners: owners, lines: &lines,
                           counter: &counter)
        }
    }

    private func mask(_ s: String) -> String {
        sensitiveValues.reduce(s) { text, secret in
            secret.count < 4 ? text : text.replacingOccurrences(of: secret, with: "••••")
        }
    }

    private static func axValue(_ any: Any?) -> String? {
        guard let dict = any as? [String: Any], let value = dict["value"] else { return nil }
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private static func property(_ node: [String: Any], _ name: String) -> String? {
        let props = node["properties"] as? [[String: Any]] ?? []
        guard let p = props.first(where: { $0["name"] as? String == name }) else { return nil }
        return axValue(p["value"])
    }

    private static func states(_ node: [String: Any]) -> String {
        var out = ""
        for (key, label) in [("checked", "checked"), ("selected", "selected"), ("expanded", "expanded"),
                             ("disabled", "disabled"), ("focused", "focused")] {
            if let v = property(node, key), v == "true" || v == "mixed" { out += " [\(label)\(v == "mixed" ? "=mixed" : "")]" }
        }
        if let level = property(node, "level") { out += " [level=\(level)]" }
        return out
    }

    private static func indent(_ depth: Int) -> String { String(repeating: "  ", count: min(depth, 24)) }

    private static func clip(_ s: String, _ n: Int) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
        return flat.count > n ? String(flat.prefix(n)) + "…" : flat
    }

    // MARK: 操作

    private func ref(_ id: String) throws -> Ref {
        let key = id.hasPrefix("@") ? String(id.dropFirst()) : id
        guard snapshotDocument == cdp.page.document, let ref = refs[key] ?? refs["e" + key] else {
            throw Failure(message: "没有编号 \(id):页面可能变了,先重新取一次快照")
        }
        return ref
    }

    /// 元素中心点在主页面视口里的坐标(CSS 像素)。先把套着它的框、再把它自己滚进视口。
    private func center(of ref: Ref) async throws -> (Double, Double) {
        for owner in ref.owners {
            _ = try? await cdp.call("DOM.scrollIntoViewIfNeeded", ["backendNodeId": owner.backendNodeId],
                                    session: owner.session)
        }
        _ = try? await cdp.call("DOM.scrollIntoViewIfNeeded", ["backendNodeId": ref.backendNodeId], session: ref.session)
        let quads = try await cdp.call("DOM.getContentQuads", ["backendNodeId": ref.backendNodeId], session: ref.session)
        guard let quad = (quads["quads"] as? [[Double]])?.first, quad.count == 8 else {
            throw Failure(message: "这个元素现在不可见,点不到")
        }
        var x = (quad[0] + quad[2] + quad[4] + quad[6]) / 4
        var y = (quad[1] + quad[3] + quad[5] + quad[7]) / 4
        // 框里的坐标是相对框自己的视口:加上每一层 iframe 元素内容区在它父页面里的位置
        for owner in ref.owners.reversed() {
            let box = try await cdp.call("DOM.getBoxModel", ["backendNodeId": owner.backendNodeId], session: owner.session)
            guard let content = (box["model"] as? [String: Any])?["content"] as? [Double], content.count == 8 else { break }
            x += content[0]
            y += content[1]
        }
        return (x, y)
    }

    func click(_ id: String) async throws -> String {
        let target = try ref(id)
        try await cdp.page.prepareClick()
        let (x, y) = try await center(of: target)
        for (type, extra) in [("mouseMoved", [String: Any]()),
                              ("mousePressed", ["button": "left", "clickCount": 1]),
                              ("mouseReleased", ["button": "left", "clickCount": 1])] {
            var params: [String: Any] = ["type": type, "x": x, "y": y]
            params.merge(extra) { a, _ in a }
            _ = try await cdp.call("Input.dispatchMouseEvent", params)
        }
        return "已点击 \(id)"
    }

    /// 网页里 location.href(主页面或某个框)。
    private func href(session: String?) async throws -> String {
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
    struct Field {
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

    private func objectID(of target: Ref) async throws -> String {
        let resolved = try await cdp.call("DOM.resolveNode", ["backendNodeId": target.backendNodeId],
                                          session: target.session)
        guard let objectID = (resolved["object"] as? [String: Any])?["objectId"] as? String else {
            throw Failure(message: "找不到这个输入框")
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

    /// 把焦点放进输入框,清空后输入 text。allowedHosts 非 nil(内核换了凭证真值)时,
    /// 在输入前一刻核对输入框所在框与顶层页面的网址都属于这些网站,对不上就不填。
    func fill(_ id: String, text: String, allowedHosts: [String]?) async throws -> String {
        let target = try ref(id)
        _ = try await center(of: target)   // 只为滚进视口
        _ = try await cdp.call("DOM.focus", ["backendNodeId": target.backendNodeId], session: target.session)
        let objectID = try await objectID(of: target)
        // Chromium 的输入落在框里当前的选区上,不一定是焦点元素:所以只认真正的输入框,
        // 核对网址之后才把选区放进它(选中原内容,输入时整段替换),输入前后都确认焦点还在它身上。
        let probe = try await callOn(objectID, session: target.session, """
            function() {
              const doc = this.ownerDocument, active = doc.activeElement;
              const tag = this.tagName, type = (this.type || '').toLowerCase();
              const textInput = tag === 'INPUT' && !['button', 'submit', 'reset', 'checkbox', 'radio', 'file',
                'image', 'range', 'color', 'hidden'].includes(type);
              const editable = (textInput || tag === 'TEXTAREA') ? !this.disabled && !this.readOnly : this.isContentEditable;
              return {focused: active === this || this.contains(active), editable, href: doc.location.href};
            }
            """)
        guard probe["editable"] as? Bool == true else { throw Failure(message: "\(id) 不是可输入的框,没有输入") }
        guard probe["focused"] as? Bool == true else { throw Failure(message: "没能把焦点放进 \(id),没有输入") }
        if let hosts = allowedHosts { try await checkHosts(frameURL: probe["href"] as? String ?? "", hosts) }
        let ready = try await callOn(objectID, session: target.session, """
            function() {
              const doc = this.ownerDocument;
              if (typeof this.select === 'function') this.select();
              else { const r = doc.createRange(); r.selectNodeContents(this);
                     const s = doc.getSelection(); s.removeAllRanges(); s.addRange(r); }
              return {focused: doc.activeElement === this || this.contains(doc.activeElement)};
            }
            """)
        guard ready["focused"] as? Bool == true else { throw Failure(message: "焦点离开了 \(id),没有输入") }
        _ = try await cdp.call("Input.insertText", ["text": text])
        let after = try await callOn(objectID, session: target.session,
                                     "function() { const a = this.ownerDocument.activeElement; return {focused: a === this || this.contains(a)}; }")
        guard after["focused"] as? Bool == true else {
            throw Failure(message: "输入后焦点不在 \(id) 上,文字可能落到了别处;先取快照看一下")
        }
        return "已在 \(id) 填入"
    }

    /// 在节点上调一段页面里的函数,返回它的结果对象。
    private func callOn(_ objectID: String, session: String?, _ function: String) async throws -> [String: Any] {
        let r = try await cdp.call("Runtime.callFunctionOn", [
            "objectId": objectID, "returnByValue": true, "functionDeclaration": function,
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
    func scroll(dy: Double) async throws -> String {
        let metrics = try await cdp.call("Page.getLayoutMetrics")
        let viewport = metrics["cssLayoutViewport"] as? [String: Any] ?? [:]
        let x = ((viewport["clientWidth"] as? Double) ?? 800) / 2
        let y = ((viewport["clientHeight"] as? Double) ?? 600) / 2
        _ = try await cdp.call("Input.dispatchMouseEvent", ["type": "mouseWheel", "x": x, "y": y, "deltaX": 0, "deltaY": dy])
        return "已发送滚动输入（\(dy) 像素）"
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

    /// 当前视口的截图(PNG)。
    func screenshot() async throws -> Data {
        let r = try await cdp.call("Page.captureScreenshot", ["format": "png"], timeout: 20)
        guard let b64 = r["data"] as? String, let data = Data(base64Encoded: b64) else {
            throw Failure(message: "截图失败")
        }
        return data
    }
}
