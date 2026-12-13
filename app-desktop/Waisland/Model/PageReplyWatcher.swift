import CoreGraphics
import Foundation

/// 网页「回复」在页面这一侧要的东西:选中的文字在哪、用户点选了哪个元素。
///
/// 选区:每个页面(主页面与同源框)载入时给它建一个隔离世界,装上回报口再跑一段脚本
/// (网页自己的脚本看不到它、也调不到回报口);松开鼠标或用键盘改了选区时把文字与位置报上来,滚动、改大小也报一声。
/// 不开 Runtime 域:它是自动化程序最常被网站认出来的痕迹,这个资料目录里有用户真实的登录。
/// 也因为不开它,回报口不会自动跟进新建的世界,只能按世界逐个装(实测)。
/// 点选元素:用 Chromium 自带的 DevTools 选取(悬停高亮,点击不落到网页上)。
/// 坐标都是主页面视口里的 CSS 像素(= 浏览器视图里的点,不缩放时);只管主页面与同源的框,跨域框里的选区不报。
@MainActor
final class PageReplyWatcher {
    struct Selection: Equatable {
        let text: String
        /// 第一行与最后一行
        let first: CGRect
        let last: CGRect
        let url: String
    }

    struct Element: Equatable {
        let backendNodeId: Int
        /// 如「按钮「登录」」
        let label: String
        /// 元素里的文字(和名字重复时为空)
        let text: String
    }

    var onSelection: ((Selection?) -> Void)?
    var onPicked: ((Element) -> Void)?
    /// 页面滚动或改了大小:点选的元素要重新量位置
    var onMoved: (() -> Void)?
    /// 网页上按下了鼠标:点选元素后的「回复」据此收起(文字选区由选区变化自己收)
    var onPointerDown: (() -> Void)?

    private let cdp: CDPChannel
    private var installed = false
    /// 装过脚本的页面(框 id + 这次载入的 id),同一个页面不装两遍
    private var injected: Set<String> = []
    private static let world = "wai-reply"
    private static let binding = "__waiReply"

    init(cdp: CDPChannel) {
        self.cdp = cdp
    }

    /// 浏览器建好后调一次:给已经载入的页面补装,之后每次载入新页面时装上。
    func install() async {
        guard !installed else { return }
        installed = true
        cdp.subscribe { [weak self] method, session, params in
            guard session == nil else { return }
            MainActor.assumeIsolated { self?.handle(method, params) }
        }
        guard (try? await cdp.call("Page.enable")) != nil,
              let tree = try? await cdp.call("Page.getFrameTree"),
              let root = tree["frameTree"] as? [String: Any] else {
            installed = false
            return
        }
        var frames: [[String: Any]] = []
        func collect(_ node: [String: Any]) {
            if let frame = node["frame"] as? [String: Any] { frames.append(frame) }
            (node["childFrames"] as? [[String: Any]] ?? []).forEach(collect)
        }
        collect(root)
        for frame in frames { await inject(frame) }
    }

    private func inject(_ frame: [String: Any]) async {
        guard let id = frame["id"] as? String,
              injected.insert(id + "|" + (frame["loaderId"] as? String ?? "")).inserted,
              let world = try? await cdp.call("Page.createIsolatedWorld", ["frameId": id, "worldName": Self.world]),
              let context = world["executionContextId"] as? Int else { return }
        _ = try? await cdp.call("Runtime.addBinding", ["name": Self.binding, "executionContextId": context])
        _ = try? await cdp.call("Runtime.evaluate", ["expression": Self.script, "contextId": context])
    }

    private func handle(_ method: String, _ params: [String: Any]) {
        switch method {
        case "Page.frameNavigated":
            guard let frame = params["frame"] as? [String: Any] else { return }
            Task { @MainActor in await inject(frame) }
        case "Runtime.bindingCalled":
            guard params["name"] as? String == Self.binding,
                  let payload = (params["payload"] as? String)?.data(using: .utf8),
                  let message = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return }
            switch message["kind"] as? String {
            case "moved": onMoved?(); return
            case "down": onPointerDown?(); return
            default: break
            }
            guard let text = message["text"] as? String, !text.isEmpty,
                  let first = Self.rect(message["first"]), let last = Self.rect(message["last"]) else {
                onSelection?(nil)
                return
            }
            onSelection?(Selection(text: text, first: first, last: last, url: message["url"] as? String ?? ""))
        case "Overlay.inspectNodeRequested":
            guard let node = params["backendNodeId"] as? Int else { return }
            Task { @MainActor in
                await stopPicking()
                if let element = await describe(node) { onPicked?(element) }
            }
        default:
            break
        }
    }

    private static func rect(_ any: Any?) -> CGRect? {
        guard let r = any as? [String: Any], let x = r["x"] as? Double, let y = r["y"] as? Double,
              let w = r["w"] as? Double, let h = r["h"] as? Double else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: 点选元素

    private static let highlight: [String: Any] = [
        "showInfo": true,
        "contentColor": ["r": 65, "g": 143, "b": 222, "a": 0.12],
        "borderColor": ["r": 65, "g": 143, "b": 222, "a": 0.95],
    ]

    func startPicking() async throws {
        _ = try await cdp.call("DOM.enable")
        _ = try await cdp.call("Overlay.enable")
        _ = try await cdp.call("Overlay.setInspectMode", ["mode": "searchForNode", "highlightConfig": Self.highlight])
    }

    /// 连 Overlay 一起关:只退出选取模式的话,之后在网页上拖选与点击会失灵(实测)。
    /// 所以选中后的框由界面自己画,不用 Overlay.highlightNode。
    func stopPicking() async {
        _ = try? await cdp.call("Overlay.setInspectMode", ["mode": "none"])
        _ = try? await cdp.call("Overlay.disable")
    }

    /// 元素在视口里的外框;滚出页面或已被删掉时 nil
    func rect(of node: Int) async -> CGRect? {
        guard let r = try? await cdp.call("DOM.getContentQuads", ["backendNodeId": node]),
              let quads = r["quads"] as? [[Double]], !quads.isEmpty else { return nil }
        var box = CGRect.null
        for q in quads where q.count == 8 {
            let xs = [q[0], q[2], q[4], q[6]], ys = [q[1], q[3], q[5], q[7]]
            box = box.union(CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!))
        }
        return box.isNull ? nil : box
    }

    private func describe(_ node: Int) async -> Element? {
        var role = "", name = ""
        if let tree = try? await cdp.call("Accessibility.getPartialAXTree", ["backendNodeId": node, "fetchRelatives": false]),
           let ax = (tree["nodes"] as? [[String: Any]])?.first {
            role = ((ax["role"] as? [String: Any])?["value"] as? String) ?? ""
            name = (((ax["name"] as? [String: Any])?["value"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var text = "", tag = ""
        if let resolved = try? await cdp.call("DOM.resolveNode", ["backendNodeId": node]),
           let objectID = (resolved["object"] as? [String: Any])?["objectId"] as? String,
           let r = try? await cdp.call("Runtime.callFunctionOn", [
               "objectId": objectID, "returnByValue": true,
               "functionDeclaration": "function() { return {tag: this.tagName || '', text: (this.innerText || this.value || '').trim().slice(0, 400)}; }",
           ]),
           let value = (r["result"] as? [String: Any])?["value"] as? [String: Any] {
            text = (value["text"] as? String ?? "").replacingOccurrences(of: "\n\n", with: "\n")
            tag = (value["tag"] as? String ?? "").lowercased()
        }
        let kind = BrowserDriver.roleNames[role] ?? (tag.isEmpty ? "元素" : "<\(tag)> 元素")
        let shownName = name.isEmpty ? String(text.prefix(40)) : String(name.prefix(60))
        let label = shownName.isEmpty ? kind : "\(kind)「\(shownName)」"
        let extra = text == name || text == shownName ? "" : text
        return Element(backendNodeId: node, label: label, text: extra)
    }

    // MARK: 选区

    /// 回复发出去之后收掉页面上的选区(只管主页面)
    func clearSelection() async {
        _ = try? await cdp.call("Runtime.evaluate", ["expression": "getSelection().removeAllRanges()"])
    }

    /// 隔离世界里的脚本。框里的选区加上框在顶层视口里的偏移;跨域框量不到偏移,不报。
    /// 输入框、可编辑区里的选区不报(那是在打字,不是要回复)。
    /// 报的是行框:选中高亮按行高铺满,Range 量出来的只是字形那一截,行距大的页面上差出好几点。
    private static let script = """
    (() => {
      if (window.__waiReplyInstalled) return;
      window.__waiReplyInstalled = true;
      const post = (o) => { try { __waiReply(JSON.stringify(o)); } catch (e) {} };
      const offset = () => {
        let x = 0, y = 0, w = window;
        try {
          while (w !== w.top) {
            const el = w.frameElement;
            if (!el) return null;
            const r = el.getBoundingClientRect(), cs = w.parent.getComputedStyle(el);
            x += r.left + el.clientLeft + parseFloat(cs.paddingLeft);
            y += r.top + el.clientTop + parseFloat(cs.paddingTop);
            w = w.parent;
          }
        } catch (e) { return null; }
        return {x, y};
      };
      const box = (r, o) => ({x: r.left + o.x, y: r.top + o.y, w: r.width, h: r.height});
      const lineBox = (r, node) => {
        const el = node && (node.nodeType === 1 ? node : node.parentElement);
        const lh = el ? parseFloat(getComputedStyle(el).lineHeight) : NaN;
        const pad = isFinite(lh) && lh > r.height ? (lh - r.height) / 2 : 0;
        return {left: r.left, top: r.top - pad, width: r.width, height: r.height + 2 * pad};
      };
      const typing = (s) => {
        const a = document.activeElement;
        if (a && (a.tagName === 'INPUT' || a.tagName === 'TEXTAREA' || a.isContentEditable)) return true;
        const n = s.anchorNode, el = n && (n.nodeType === 1 ? n : n.parentElement);
        return !!(el && el.isContentEditable);
      };
      let shown = false;
      const report = () => {
        const s = getSelection();
        const text = s && s.rangeCount && !s.isCollapsed && !typing(s) ? s.toString().trim() : '';
        const o = text ? offset() : null;
        const range = o ? s.getRangeAt(0) : null;
        const rects = range ? Array.from(range.getClientRects()).filter(r => r.width > 0 && r.height > 0) : [];
        if (!rects.length) {
          if (shown) { shown = false; post({kind: 'selection'}); }
          return;
        }
        shown = true;
        post({kind: 'selection', text: text.slice(0, 4000), first: box(lineBox(rects[0], range.startContainer), o),
              last: box(lineBox(rects[rects.length - 1], range.endContainer), o), url: location.href});
      };
      addEventListener('pointerdown', () => post({kind: 'down'}), true);
      addEventListener('mouseup', () => setTimeout(report, 0), true);
      addEventListener('keyup', (e) => { if (e.shiftKey || e.key === 'Shift' || e.metaKey) report(); }, true);
      document.addEventListener('selectionchange', () => {
        const s = getSelection();
        if (shown && (!s || s.isCollapsed)) report();
      });
      let ticking = false;
      const moved = () => {
        if (ticking) return;
        ticking = true;
        requestAnimationFrame(() => { ticking = false; if (shown) report(); post({kind: 'moved'}); });
      };
      addEventListener('scroll', moved, true);
      addEventListener('resize', moved);
    })();
    """
}
