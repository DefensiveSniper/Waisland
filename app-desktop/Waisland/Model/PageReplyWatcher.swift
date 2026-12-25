import AppKit

/// 隔离世界逐帧上报主页面和同源框的文字选区，回报口只对对应的隔离上下文开放。
/// AppKit 接收选取手势，浏览器按坐标提供节点与区域截图。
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
    /// 页面滚动或改了大小:点选的元素要重新量位置
    var onMoved: (() -> Void)?
    /// 网页上按下了鼠标:点选元素后的「回复」据此收起(文字选区由选区变化自己收)
    var onPointerDown: (() -> Void)?
    var onControlClick: ((String, Bool) -> Void)?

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
            case "control":
                if let label = message["label"] as? String {
                    onControlClick?(String(label.prefix(64)), message["action"] as? Bool == true)
                }
                return
            default: break
            }
            guard let text = message["text"] as? String, !text.isEmpty,
                  let first = Self.rect(message["first"]), let last = Self.rect(message["last"]) else {
                onSelection?(nil)
                return
            }
            onSelection?(Selection(text: text, first: first, last: last, url: message["url"] as? String ?? ""))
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

    /// 命中用页面坐标，节点四边形相对布局视口，AppKit 相对可视视口。
    private struct Viewport {
        let origin: CGPoint
        let offset: CGPoint
        let scale: CGFloat

        func pagePoint(_ point: CGPoint) -> CGPoint {
            CGPoint(x: origin.x + point.x / scale, y: origin.y + point.y / scale)
        }
    }

    private func viewport() async -> Viewport? {
        guard let metrics = try? await cdp.call("Page.getLayoutMetrics"),
              let view = metrics["cssVisualViewport"] as? [String: Any],
              let x = view["pageX"] as? Double, let y = view["pageY"] as? Double,
              !Task.isCancelled else { return nil }
        return Viewport(origin: CGPoint(x: x, y: y),
                        offset: CGPoint(x: view["offsetX"] as? Double ?? 0, y: view["offsetY"] as? Double ?? 0),
                        scale: (view["zoom"] as? Double ?? 1) * (view["scale"] as? Double ?? 1))
    }

    func hit(at point: CGPoint) async -> (node: Int, rect: CGRect)? {
        guard let view = await viewport() else { return nil }
        let page = view.pagePoint(point)
        guard let result = try? await cdp.call("DOM.getNodeForLocation", ["x": Int(page.x), "y": Int(page.y)]),
              let node = result["backendNodeId"] as? Int, !Task.isCancelled,
              let box = await rect(of: node, in: view) else { return nil }
        return (node, box)
    }

    /// Chromium 按 clip 截图会临时缩放渲染视图，引起闪烁。只读当前视口，在后台按实际像素裁剪。
    func capture(_ rect: CGRect, in size: CGSize) async -> Data? {
        guard size.width > 0, size.height > 0, !rect.isEmpty,
              let png = try? await BrowserDriver(cdp: cdp).screenshot(), !Task.isCancelled else { return nil }
        return await Self.crop(png, rect: rect, size: size)
    }

    private nonisolated static func crop(_ png: Data, rect: CGRect, size: CGSize) async -> Data? {
        guard let image = NSBitmapImageRep(data: png)?.cgImage else { return nil }
        let scale = CGAffineTransform(scaleX: CGFloat(image.width) / size.width, y: CGFloat(image.height) / size.height)
        guard let cropped = image.cropping(to: rect.applying(scale).integral) else { return nil }
        return NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:])
    }

    func rect(of node: Int) async -> CGRect? {
        guard let view = await viewport() else { return nil }
        return await rect(of: node, in: view)
    }

    private func rect(of node: Int, in view: Viewport) async -> CGRect? {
        guard let r = try? await cdp.call("DOM.getContentQuads", ["backendNodeId": node]),
              let quads = r["quads"] as? [[Double]], !quads.isEmpty else { return nil }
        var box = CGRect.null
        for q in quads where q.count == 8 {
            let xs = [q[0], q[2], q[4], q[6]], ys = [q[1], q[3], q[5], q[7]]
            box = box.union(CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!))
        }
        guard !box.isEmpty else { return nil }
        return box.offsetBy(dx: -view.offset.x, dy: -view.offset.y)
            .applying(CGAffineTransform(scaleX: view.scale, y: view.scale))
    }

    func describe(_ node: Int) async -> Element? {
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
      addEventListener('click', e => {
        if (!e.isTrusted) return;
        const el = e.composedPath().find(n => n.matches?.('button,input[type=submit],a[href],[role=button],[role=menuitem],[role=tab]'));
        if (!el || el.isContentEditable || el.querySelector('input,textarea,[contenteditable]')) return;
        const label = (el.getAttribute('aria-label') || el.innerText || '').trim().slice(0,64);
        const action = el.matches('button,input[type=submit],[role=button],[role=menuitem]') && !el.matches('[role=tab]');
        if (label || el.type === 'submit') post({kind:'control', label:label || '提交表单', action});
      }, true);
      addEventListener('submit', e => {
        if (e.isTrusted) post({kind:'control', label:'提交表单', action:true});
      }, true);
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
