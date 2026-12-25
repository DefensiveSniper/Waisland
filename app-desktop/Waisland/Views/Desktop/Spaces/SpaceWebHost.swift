import AppKit
import UniformTypeIdentifiers
import WebKit

/// 空间网页常驻的地方。打开过的空间各留一个网页视图:显示时挂进空间页,切走时停到一个不显示的窗口里,
/// 不卸载,音乐播放器切走后接着放。删空间或退出应用才释放。
@MainActor
final class SpaceWebHost {
    private weak var model: SpacesModel?
    private var views: [String: SpaceWebView] = [:]
    /// 切走的网页停在这里:留在一个窗口里,布局与脚本照常跑
    private lazy var parking: NSWindow = {
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1024, height: 768),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1024, height: 768))
        return window
    }()

    init(model: SpacesModel) {
        self.model = model
    }

    func view(for space: SpaceInfo) -> SpaceWebView {
        if let view = views[space.id] { return view }
        let view = SpaceWebView(spaceID: space.id, folder: space.folder) { [weak model] message in
            model?.reportError(space.id, message)
        }
        views[space.id] = view
        view.loadEntry()
        return view
    }

    func park(_ view: SpaceWebView) {
        guard views[view.spaceID] === view, view.superview !== parking.contentView else { return }
        view.removeFromSuperview()
        view.frame = parking.contentView?.bounds ?? .zero
        parking.contentView?.addSubview(view)
    }

    func reload(_ id: String) {
        views[id]?.loadEntry()
    }

    func notifyData(_ id: String, path: String) {
        views[id]?.notifyData(path)
    }

    func release(_ id: String) {
        guard let view = views.removeValue(forKey: id) else { return }
        view.teardown()
        view.removeFromSuperview()
    }

    /// 列表里没有了的(被内核删掉、移走)一并释放
    func retain(_ ids: Set<String>) {
        for id in views.keys where !ids.contains(id) { release(id) }
    }
}

/// 一个空间的网页:自家协议供文件、注入 `window.wai`、外链进右侧内置浏览器、记下报错。
@MainActor
final class SpaceWebView: WKWebView {
    let spaceID: String
    let folder: URL
    private let bridge: SpaceBridge
    private nonisolated(unsafe) var inputMonitor: Any?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    /// 最近一次载入以来的报错与 wai.fetch 失败(space_inspect 回给 WAI)
    var pageErrors: [String] { bridge.pageErrors }
    var consoleErrors: [String] { bridge.consoleErrors }
    var fetchFailures: [String] { bridge.fetchFailures }
    var finishedLoading: Bool { bridge.finished }

    init(spaceID: String, folder: URL, onError: @escaping (String) -> Void) {
        self.spaceID = spaceID
        self.folder = folder
        let bridge = SpaceBridge(spaceID: spaceID, folder: folder, onError: onError)
        self.bridge = bridge
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(SpaceFiles(spaceID: spaceID, folder: folder), forURLScheme: SpaceFiles.scheme)
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.isElementFullscreenEnabled = true
        let content = configuration.userContentController
        content.addUserScript(WKUserScript(source: SpaceBridge.script, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: true))
        let initialThemeJS = SpaceBridge.themeVariablesScript(ThemeStore.shared.active.webCSSVariables)
        if !initialThemeJS.isEmpty {
            content.addUserScript(WKUserScript(source: initialThemeJS, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true))
        }
        content.addScriptMessageHandler(WeakReplyHandler(bridge), contentWorld: .page, name: "wai")
        super.init(frame: .zero, configuration: configuration)
        bridge.webView = self
        // 空间脚本可自行写状态，只有能对应到本窗口原生输入的成功保存才属于人工操作。
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
            guard let self, let window = self.window, window.isKeyWindow, event.window === window,
                  let content = window.contentView else { return event }
            let target = event.type == .keyDown ? window.firstResponder as? NSView
                : content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
            if target === self || target?.isDescendant(of: self) == true { self.bridge.lastInput = .now }
            return event
        }
        navigationDelegate = bridge
        uiDelegate = bridge
        isInspectable = true
        setValue(false, forKey: "drawsBackground")   // 载入前不闪白
        autoresizingMask = [.width, .height]
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: ThemeStore.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyThemeCSSVariables() }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    /// 实时同步主题 CSS 变量到已加载的空间网页 :root。
    func applyThemeCSSVariables() {
        let js = SpaceBridge.themeVariablesScript(ThemeStore.shared.active.webCSSVariables)
        guard !js.isEmpty else { return }
        evaluateJavaScript(js)
    }

    /// 空间里右键不弹菜单(页面自己的 contextmenu 照常收到)
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        menu.removeAllItems()
        super.willOpenMenu(menu, with: event)
    }

    func loadEntry() {
        bridge.reset()
        load(URLRequest(url: SpaceFiles.address(spaceID, path: "index.html")))
    }

    func notifyData(_ path: String) {
        guard let encoded = try? JSONSerialization.data(withJSONObject: [path], options: [.fragmentsAllowed]),
              let list = String(data: encoded, encoding: .utf8) else { return }
        evaluateJavaScript("window.dispatchEvent(new CustomEvent('wai:data', {detail: {path: \(list)[0]}}))")
    }

    func teardown() {
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
            themeObserver = nil
        }
        stopLoading()
        configuration.userContentController.removeAllScriptMessageHandlers()
        loadHTMLString("", baseURL: nil)
    }
}

/// 脚本消息处理器会被 WKUserContentController 强持有;转一道弱引用
final class WeakReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    private weak var target: WKScriptMessageHandlerWithReply?

    init(_ target: WKScriptMessageHandlerWithReply) {
        self.target = target
    }

    @MainActor
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard let target else { return replyHandler(nil, "空间已关闭") }
        target.userContentController(userContentController, didReceive: message, replyHandler: replyHandler)
    }
}

// MARK: - 文件

/// `wai-space://<编号>/<路径>`:每个空间各自一个来源,只供它自己文件夹里的文件,`state.json` 不供。
/// 页面要和自己的文件夹同源(`fetch('data/x.json')`),所以不加沙箱;内容安全策略不放行 http,
/// 页面直接请求摸不到本机的 HTTP 服务,要抓无 CORS 的网址走 `wai.fetch`。
@MainActor
final class SpaceFiles: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "wai-space"
    nonisolated static let csp = "default-src 'self' wai-space: https: data: blob: 'unsafe-inline' 'unsafe-eval'; "
        + "connect-src 'self' wai-space: https: wss: data: blob:; frame-src https:"

    let spaceID: String
    private let root: URL
    private var running: Set<ObjectIdentifier> = []

    init(spaceID: String, folder: URL) {
        self.spaceID = spaceID
        root = folder.resolvingSymlinksInPath()
    }

    static func address(_ id: String, path: String) -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = id
        parts.path = "/" + path
        return parts.url ?? URL(string: "\(scheme)://\(id)/")!
    }

    /// 解开符号链接后仍在空间文件夹里的文件;`state.json` 与隐藏文件不给
    func file(for address: URL) -> URL? {
        guard address.host?.lowercased() == spaceID else { return nil }
        var path = address.path
        if path.isEmpty || path == "/" { path = "/index.html" }
        let rel = String(path.dropFirst())
        guard rel != "state.json", !rel.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return nil }
        let file = root.appendingPathComponent(rel).standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/") else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir) else { return nil }
        return isDir.boolValue ? file.appendingPathComponent("index.html") : file
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let address = task.request.url, let file = file(for: address) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let range = task.request.value(forHTTPHeaderField: "Range")
        let id = ObjectIdentifier(task)
        running.insert(id)
        Task { @MainActor [weak self] in
            let reply = await Task.detached {
                HTMLPageFiles.read(file, buffer: nil, cspOverride: SpaceFiles.csp, range: range)
            }.value
            guard let self, self.running.remove(id) != nil else { return }
            // 自家协议的页面来源在 WebKit 看来是不透明的,fetch 自己的文件也按跨域算,要放行;
            // 这个处理器只挂在这一个空间的网页上,别的页面请求不到
            var headers = reply?.headers ?? [:]
            headers["Access-Control-Allow-Origin"] = "*"
            guard let reply,
                  let response = HTTPURLResponse(url: address, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                                 headerFields: headers) else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            task.didReceive(response)
            task.didReceive(reply.data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        running.remove(ObjectIdentifier(task))
    }
}

// MARK: - 页面桥

/// `window.wai` 的原生一侧,外加导航与报错。消息只认这个空间自己主框架发来的;限制都在这里做,不靠注入脚本自查。
@MainActor
final class SpaceBridge: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate, WKUIDelegate {
    var lastInput: ContinuousClock.Instant?
    let spaceID: String
    let folder: URL
    weak var webView: WKWebView?
    private let onError: (String) -> Void

    private(set) var pageErrors: [String] = []
    private(set) var consoleErrors: [String] = []
    private(set) var fetchFailures: [String] = []
    private(set) var finished = false

    /// 页面里点到的 http(s) 链接:主窗口挂上右侧面板的内置浏览器
    static var openExternal: (URL) -> Void = { NSWorkspace.shared.open($0) }

    nonisolated static let stateLimit = 1_000_000
    /// 串行后台队列：保证 state.json 读写与文件导入顺序一致且不阻塞主线程
    private let ioQueue: DispatchQueue

    init(spaceID: String, folder: URL, onError: @escaping (String) -> Void) {
        self.spaceID = spaceID
        self.folder = folder
        self.onError = onError
        self.ioQueue = DispatchQueue(label: "wai.space.io.\(spaceID)", qos: .userInitiated)
    }

    func reset() {
        pageErrors = []
        consoleErrors = []
        fetchFailures = []
        finished = false
    }

    private func record(_ list: inout [String], _ text: String) {
        if list.count < 20 { list.append(String(text.prefix(2000))) }
    }

    // MARK: 消息

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        // 自家协议的 securityOrigin 是空的:认主框架当前载入的地址(主框架只能停在本空间,见导航策略)
        let frame = message.frameInfo.request.url
        guard message.frameInfo.isMainFrame, message.webView === webView,
              frame?.scheme?.lowercased() == SpaceFiles.scheme, frame?.host?.lowercased() == spaceID,
              let body = message.body as? [String: Any], let op = body["op"] as? String else {
            return replyHandler(nil, "不认这条消息")
        }
        switch op {
        case "error":
            let text = (body["message"] as? String) ?? "未知错误"
            record(&pageErrors, text)
            onError(text)
            replyHandler(nil, nil)
        case "console":
            record(&consoleErrors, (body["message"] as? String) ?? "")
            replyHandler(nil, nil)
        case "fetch":
            Task { @MainActor in
                do {
                    replyHandler(try await SpaceFetcher.fetch(body), nil)
                } catch {
                    let text = "\(body["url"] as? String ?? ""):\(error.localizedDescription)"
                    self.record(&self.fetchFailures, text)
                    replyHandler(nil, error.localizedDescription)
                }
            }
        case "state.get":
            let key = body["key"] as? String ?? ""
            let url = stateURL
            ioQueue.async {
                let state = Self.loadState(at: url)
                let result: Any = {
                    guard let value = state[key],
                          let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
                          let text = String(data: data, encoding: .utf8) else {
                        return NSNull()
                    }
                    return text
                }()
                DispatchQueue.main.async { replyHandler(result, nil) }
            }
        case "state.set":
            let key = body["key"] as? String ?? ""
            guard !key.isEmpty else { return replyHandler(nil, "key 不能为空") }
            let raw = body["value"] as? String
            let url = stateURL
            let manual = lastInput.map { $0.duration(to: .now) < .seconds(2) } == true
            lastInput = nil
            ioQueue.async { [weak self] in
                var state = Self.loadState(at: url)
                if let raw,
                   let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed]),
                   !(value is NSNull) {
                    state[key] = value
                } else {
                    state.removeValue(forKey: key)
                }
                do {
                    try Self.saveState(state, to: url)
                    DispatchQueue.main.async { [weak self] in
                        if manual { self?.recordChange("保存状态") }
                        replyHandler(true, nil)
                    }
                } catch {
                    let message = error.localizedDescription
                    DispatchQueue.main.async { replyHandler(nil, message) }
                }
            }
        case "linkMenu":
            if let raw = body["href"] as? String, let url = URL(string: raw) { showLinkMenu(url) }
            replyHandler(nil, nil)
        case "importFiles":
            importFiles(types: body["types"] as? [String] ?? [], reply: replyHandler)
        default:
            replyHandler(nil, "没有这个功能:\(op)")
        }
    }

    /// 链接上的右键菜单:http(s) 在右侧内置浏览器打开,其它(空间里的相对链接)只给复制
    private func showLinkMenu(_ url: URL) {
        guard let window = webView?.window else { return }
        var items: [DeskMenuItem] = []
        if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            items.append(DeskMenuItem(title: "打开链接", icon: "arrow.up.right.square") { Self.openExternal(url) })
        }
        items.append(DeskMenuItem(title: "复制链接", icon: "link") {
            ContextMenuRouter.copyToPasteboard(url.absoluteString)
        })
        FloatingMenu.present(items, anchor: NSRect(origin: ContextMenuRouter.takePressPoint(), size: .zero), host: window)
    }

    private var stateURL: URL { folder.appendingPathComponent("state.json") }

    nonisolated private static func loadState(at url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return state
    }

    nonisolated private static func saveState(_ state: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys])
        guard data.count <= Self.stateLimit else {
            throw NSError(domain: "wai.state", code: 1, userInfo: [NSLocalizedDescriptionKey: "state 超过 1MB 上限"])
        }
        try data.write(to: url, options: .atomic)
    }

    /// 弹系统选文件框,选中的复制进 `files/`,回相对路径。弹框本身就是用户确认。
    private func recordChange(_ action: String) {
        guard let panel = BrowserTools.panel, panel.activeScope == .shared,
              let viewer = panel.roll.viewer(in: .shared) else { return }
        panel.roll.changed(.space(spaceID), tab: nil, viewer: viewer, action: .state,
                           summary: "用户在空间 space-\(spaceID) \(action)")
    }

    private func importFiles(types: [String], reply: @escaping (Any?, String?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "导入"
        let kinds = types.compactMap { UTType(filenameExtension: $0.trimmingCharacters(in: CharacterSet(charactersIn: ". "))) }
        if !kinds.isEmpty { panel.allowedContentTypes = kinds }
        let folder = folder
        let ioQueue = ioQueue
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return reply([String](), nil) }
            let urls = panel.urls
            let target = folder.appendingPathComponent("files", isDirectory: true)
            ioQueue.async { [weak self] in
                try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                var paths: [String] = []
                for source in urls {
                    let dest = Self.uniqueDestination(for: source.lastPathComponent, in: target)
                    do {
                        try FileManager.default.copyItem(at: source, to: dest)
                        paths.append("files/" + dest.lastPathComponent)
                    } catch {
                        continue
                    }
                }
                let imported = paths
                DispatchQueue.main.async { [weak self] in
                    if !imported.isEmpty { self?.recordChange("导入文件") }
                    reply(imported, nil)
                }
            }
        }
        if let window = webView?.window, window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    nonisolated private static func uniqueDestination(for name: String, in folder: URL) -> URL {
        var dest = folder.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return dest
    }

    // MARK: 导航

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        let scheme = url.scheme?.lowercased() ?? ""
        let mainFrame = action.targetFrame?.isMainFrame ?? true
        switch scheme {
        case SpaceFiles.scheme:
            decisionHandler(url.host?.lowercased() == spaceID ? .allow : .cancel)
        case "http", "https":
            if mainFrame {
                Self.openExternal(url)
                decisionHandler(.cancel)
            } else {
                decisionHandler(scheme == "https" ? .allow : .cancel)   // 页面里嵌的 https 小窗照常
            }
        case "about", "data", "blob":
            decisionHandler(.allow)
        default:
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            Self.openExternal(url)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished = true
        (webView as? SpaceWebView)?.applyThemeCSSVariables()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finished = true
        let text = "页面没能载入:\(error.localizedDescription)"
        record(&pageErrors, text)
        onError(text)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        (webView as? SpaceWebView)?.loadEntry()
    }

    // MARK: 注入脚本

    static func themeVariablesScript(_ variables: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: variables, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return "(() => { const r = document.documentElement; if (!r) return; for (const [k, v] of Object.entries(\(json))) r.style.setProperty(k, v); })();"
    }

    static let script = """
    (() => {
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.wai;
      if (!handler) return;
      const post = (message) => handler.postMessage(message);
      const quiet = (message) => { try { post(message).catch(() => {}); } catch (_) {} };
      const describe = (value) => {
        if (value && value.message) {
          const head = `${value.name || 'Error'}: ${value.message}`;
          const stack = value.stack ? String(value.stack).split('\\n').filter((l) => !l.includes('user-script:')).slice(0, 3) : [];
          return [head, ...stack].join('\\n');
        }
        try { return typeof value === 'string' ? value : JSON.stringify(value); } catch (_) { return String(value); }
      };
      // 自家协议的页面在 WebKit 看来来源不透明,未捕获的错误只剩「Script error.」。
      // 把定时器与事件回调包一层,先把原文报上来再照常抛出;紧跟着的那条无内容报错不再重复报。
      let reportedAt = -1;
      const reportError = (error) => { reportedAt = performance.now(); quiet({op: 'error', message: describe(error)}); };
      const guarded = new WeakMap();
      const guard = (fn) => {
        if (typeof fn !== 'function') return fn;
        let g = guarded.get(fn);
        if (!g) {
          g = function (...args) { try { return fn.apply(this, args); } catch (e) { reportError(e); throw e; } };
          guarded.set(fn, g);
        }
        return g;
      };
      for (const name of ['setTimeout', 'setInterval', 'requestAnimationFrame', 'queueMicrotask']) {
        const original = window[name];
        if (typeof original === 'function') window[name] = function (fn, ...rest) { return original.call(window, guard(fn), ...rest); };
      }
      const add = EventTarget.prototype.addEventListener, remove = EventTarget.prototype.removeEventListener;
      EventTarget.prototype.addEventListener = function (type, fn, options) { return add.call(this, type, guard(fn), options); };
      EventTarget.prototype.removeEventListener = function (type, fn, options) { return remove.call(this, type, guarded.get(fn) || fn, options); };
      add.call(window, 'error', (event) => {
        if (event.error) return reportError(event.error);
        if (performance.now() - reportedAt < 100) return;
        const where = event.filename ? ` (${event.filename.split('/').pop()}:${event.lineno})` : '';
        const text = String(event.message || '');
        quiet({op: 'error', message: text === 'Script error.' || !text
          ? '页面脚本出错，浏览器没给出原文（多半在页面载入时直接执行的代码里）' : text + where});
      });
      window.addEventListener('unhandledrejection', (event) => quiet({op: 'error', message: describe(event.reason)}));
      const consoleError = console.error.bind(console);
      console.error = (...args) => { quiet({op: 'console', message: args.map(describe).join(' ')}); consoleError(...args); };
      const vars = {
        '--wai-bg': '#191919', '--wai-fg': 'rgba(255,255,255,0.92)', '--wai-muted': 'rgba(255,255,255,0.58)',
        '--wai-accent': '#FFA300',
        '--wai-font': '-apple-system, BlinkMacSystemFont, "PingFang SC", "Helvetica Neue", sans-serif'
      };
      const root = document.documentElement;
      if (root) { for (const [k, v] of Object.entries(vars)) root.style.setProperty(k, v); root.style.colorScheme = 'dark'; }
      const plain = (headers) => {
        if (!headers) return {};
        if (typeof headers.forEach === 'function' && !Array.isArray(headers)) {
          const out = {}; headers.forEach((v, k) => { out[k] = String(v); }); return out;
        }
        if (Array.isArray(headers)) return Object.fromEntries(headers.map(([k, v]) => [String(k), String(v)]));
        return Object.fromEntries(Object.entries(headers).map(([k, v]) => [k, String(v)]));
      };
      const state = Object.freeze({
        get: (key) => post({op: 'state.get', key: String(key)}).then((raw) => raw == null ? null : JSON.parse(raw)),
        set: (key, value) => post({op: 'state.set', key: String(key),
                                   value: value === undefined ? null : JSON.stringify(value)}).then(() => undefined)
      });
      const wai = Object.freeze({
        fetch: (url, init = {}) => post({op: 'fetch', url: String(url), method: String(init.method || 'GET'),
                                         headers: plain(init.headers), body: init.body == null ? null : String(init.body)}),
        state,
        importFiles: (options = {}) => post({op: 'importFiles', types: (options.types || []).map(String)})
      });
      Object.defineProperty(window, 'wai', {value: wai, writable: false, configurable: false});
      // 右键:页面自己没接 contextmenu 时不弹系统菜单;点在链接上由应用弹「打开链接」「复制链接」
      add.call(window, 'contextmenu', (event) => {
        if (event.defaultPrevented) return;
        event.preventDefault();
        const link = event.target && event.target.closest ? event.target.closest('a[href]') : null;
        if (link) quiet({op: 'linkMenu', href: link.href});
      });
    })();
    """
}

// MARK: - 抓网页

/// `wai.fetch`:经 App 发请求,绕开 CORS。只许 http(s),拒绝回环、局域网与链路本地地址(解析后的 IP 也查,
/// 跳转的去处也查);不带 cookie;回应最多 5MB。
enum SpaceFetcher {
    struct Refusal: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let maxBytes = 5 * 1024 * 1024

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        return URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    static func fetch(_ body: [String: Any]) async throws -> [String: Any] {
        guard let raw = body["url"] as? String, let url = URL(string: raw) else { throw Refusal(message: "网址不对") }
        try await check(url)
        var request = URLRequest(url: url)
        request.httpMethod = ((body["method"] as? String) ?? "GET").uppercased()
        for (key, value) in body["headers"] as? [String: String] ?? [:] {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let text = body["body"] as? String { request.httpBody = Data(text.utf8) }
        let (data, response) = try await session.data(for: request)
        guard data.count <= maxBytes else { throw Refusal(message: "回应超过 5MB") }
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (key, value) in http?.allHeaderFields ?? [:] {
            headers[String(describing: key).lowercased()] = String(describing: value)
        }
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        return ["status": http?.statusCode ?? 0, "headers": headers, "text": text]
    }

    static func check(_ url: URL) async throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw Refusal(message: "只能抓 http(s) 网址")
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else { throw Refusal(message: "网址没有主机名") }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            throw Refusal(message: "不能访问本机或局域网地址")
        }
        let addresses = await Task.detached { resolve(host) }.value
        guard !addresses.isEmpty else { throw Refusal(message: "解析不到 \(host)") }
        if addresses.contains(where: isPrivate) { throw Refusal(message: "不能访问本机或局域网地址") }
    }

    /// 解析出的全部地址(原始字节:IPv4 4 字节,IPv6 16 字节)
    private static func resolve(_ host: String) -> [[UInt8]] {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(first) }
        var out: [[UInt8]] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            if let addr = info.pointee.ai_addr {
                switch Int32(addr.pointee.sa_family) {
                case AF_INET:
                    addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        var raw = $0.pointee.sin_addr
                        out.append(withUnsafeBytes(of: &raw) { Array($0) })
                    }
                case AF_INET6:
                    addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        var raw = $0.pointee.sin6_addr
                        out.append(withUnsafeBytes(of: &raw) { Array($0) })
                    }
                default: break
                }
            }
            cursor = info.pointee.ai_next
        }
        return out
    }

    static func isPrivate(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 16 {
            if bytes.allSatisfy({ $0 == 0 }) { return true }                            // ::
            if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true } // ::1
            if bytes[0] & 0xFE == 0xFC { return true }                                  // fc00::/7
            if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 { return true }              // fe80::/10
            if bytes[0] == 0xFF { return true }                                         // 组播
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                return isPrivate(Array(bytes[12..<16]))                                 // ::ffff:a.b.c.d
            }
            return false
        }
        guard bytes.count == 4 else { return true }
        let (a, b) = (bytes[0], bytes[1])
        return a == 0 || a == 10 || a == 127 || (a == 169 && b == 254) || (a == 172 && (16...31).contains(b))
            || (a == 192 && b == 168) || (a == 100 && (64...127).contains(b)) || a >= 224
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, (try? await SpaceFetcher.check(url)) != nil else { return nil }
            return request
        }
    }
}
