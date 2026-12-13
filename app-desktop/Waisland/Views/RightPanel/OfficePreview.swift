import AppKit
import Quartz
import UniformTypeIdentifiers
import WebKit

/// 纯 AppKit docx / xlsx / pptx 预览：WKWebView 渲染 + 选区回复浮层，解析失败时自动退回 QuickLook。
@MainActor
final class OfficePreviewNSView: FlippedNSView, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private static let channel = "waiOffice"

    private let files = OfficePreviewFiles()
    private let reply = PageReply()
    private let webView: WKWebView
    private var replyOverlay: PageReplyOverlayNSView?
    private var fallbackQuickLook: QuickLookPreviewNSView?

    private var ready = false
    private var shown: (url: URL, revision: Int)?
    private var wanted: (url: URL, format: OfficeFormat, revision: Int)?
    private var failedKey: String?
    private var openWeb: ((URL) -> Void)?
    private weak var findState: PreviewFindState?

    init(surface: SurfaceState?) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(files, forURLScheme: OfficePreviewFiles.scheme)
        configuration.userContentController.addUserScript(PreviewWebBridge.userScript(includeSelection: false))
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(frame: .zero)

        webView.configuration.userContentController.add(WeakScriptHandler(self), name: Self.channel)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        addSubview(webView)

        reply.clearsDocumentSelection = { [weak webView] in
            webView?.evaluateJavaScript("WAIOffice.clearSelection()", completionHandler: nil)
        }

        if let surface {
            let overlay = PageReplyOverlayNSView(reply: reply, source: { [weak self] in
                "来自文件预览 \(self?.wanted?.url.path ?? "")"
            }, surface: surface)
            addSubview(overlay)
            replyOverlay = overlay
        }

        webView.load(URLRequest(url: OfficePreviewFiles.pageURL))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        webView.frame = bounds
        replyOverlay?.frame = bounds
        fallbackQuickLook?.frame = bounds
    }

    func update(url: URL, format: OfficeFormat, revision: Int,
                openWeb: ((URL) -> Void)?, findState: PreviewFindState?) {
        self.openWeb = openWeb
        self.findState = findState
        if wanted?.url != url {
            reply.close()
        }
        wanted = (url, format, revision)

        let key = "\(url.path)#\(revision)"
        if failedKey == key {
            showFallback(url: url)
            return
        }
        hideFallback()
        findState?.attach(webView)
        openIfNeeded()
    }

    func tearDown() {
        reply.viewHidden()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.channel)
        fallbackQuickLook?.tearDown()
    }

    private func showFallback(url: URL) {
        webView.isHidden = true
        replyOverlay?.isHidden = true
        if let ql = fallbackQuickLook {
            ql.update(url: url)
            ql.isHidden = false
        } else {
            let ql = QuickLookPreviewNSView(url: url)
            addSubview(ql)
            fallbackQuickLook = ql
        }
        needsLayout = true
    }

    private func hideFallback() {
        fallbackQuickLook?.tearDown()
        fallbackQuickLook?.removeFromSuperview()
        fallbackQuickLook = nil
        webView.isHidden = false
        replyOverlay?.isHidden = false
    }

    private func openIfNeeded() {
        guard ready, let wanted else { return }
        if let shown, shown.url == wanted.url, shown.revision == wanted.revision { return }
        let keep = shown?.url == wanted.url
        if !keep { reply.pageChanged() }
        shown = (wanted.url, wanted.revision)
        files.document = wanted.url
        let script = "WAIOffice.open({format:'\(wanted.format.rawValue)',revision:\(wanted.revision),keep:\(keep)})"
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            shown = nil
            openIfNeeded()
        case "failed":
            if let wanted {
                failedKey = "\(wanted.url.path)#\(wanted.revision)"
                showFallback(url: wanted.url)
            }
        case "selection":
            guard let selection = body["selection"] as? [String: Any],
                  let text = selection["text"] as? String,
                  let first = Self.rect(selection["first"]), let last = Self.rect(selection["last"]) else {
                reply.documentSelected(nil)
                return
            }
            let target: PageReply.Target = (selection["label"] as? String).map { .range(label: $0, text: text) }
                ?? .text(text)
            reply.documentSelected(PageReply.Anchor(target: target, first: first, last: last))
        default:
            break
        }
    }

    private static func rect(_ value: Any?) -> CGRect? {
        guard let box = value as? [String: Any], let x = box["x"] as? Double, let y = box["y"] as? Double,
              let width = box["width"] as? Double, let height = box["height"] as? Double else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let target = navigationAction.request.url else { return decisionHandler(.cancel) }
        let mainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        switch target.scheme?.lowercased() {
        case OfficePreviewFiles.scheme?:
            let samePage = target.path == OfficePreviewFiles.pageURL.path
            decisionHandler(samePage ? .allow : .cancel)
        case "about", "blob", "data":
            decisionHandler(mainFrame ? .cancel : .allow)
        case "http", "https":
            if mainFrame, navigationAction.navigationType == .linkActivated { openWeb?(target) }
            decisionHandler(.cancel)
        default:
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let target = navigationAction.request.url,
           let scheme = target.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            openWeb?(target)
        }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        shown = nil
        webView.load(URLRequest(url: OfficePreviewFiles.pageURL))
    }
}

/// 给预览页供文件：页面自身的资源来自应用包，`document` 是此刻要看的文档，其余路径一律拒绝。
@MainActor
final class OfficePreviewFiles: NSObject, WKURLSchemeHandler {
    static let scheme = "wai-office"
    static let pageURL = URL(string: "\(scheme)://app/preview.html")!

    private nonisolated static let policy = "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
        + "img-src 'self' blob: data:; font-src 'self' blob: data:; connect-src 'self'; media-src blob:; "
        + "base-uri 'none'; form-action 'none'"

    var document: URL?
    private var running: Set<ObjectIdentifier> = []

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        running.insert(id)
        let address = task.request.url
        let file = address.flatMap { Self.file(for: $0, document: document) }
        Task { @MainActor in
            let reply = await Task.detached(priority: .userInitiated) { () -> Reply? in
                guard let address, let file, let data = try? Data(contentsOf: file) else { return nil }
                return Self.reply(for: address, file: file, data: data)
            }.value
            guard running.remove(id) != nil else { return }
            guard let reply, let response = HTTPURLResponse(url: reply.url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                           headerFields: reply.headers) else {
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

    private struct Reply: Sendable {
        let url: URL
        let headers: [String: String]
        let data: Data
    }

    private static func file(for address: URL, document: URL?) -> URL? {
        guard address.host == "app" else { return nil }
        let name = address.lastPathComponent
        if name == "document" { return document }
        guard address.pathComponents.count == 2, !name.hasPrefix("."), let root = AppPaths.officeRoot() else { return nil }
        return root.appendingPathComponent(name)
    }

    private nonisolated static func reply(for address: URL, file: URL, data: Data) -> Reply {
        let isDocument = address.lastPathComponent == "document"
        let mime = isDocument ? "application/octet-stream"
            : UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let text = mime.hasPrefix("text/") || mime.contains("javascript")
        return Reply(url: address, headers: [
            "Content-Type": text ? mime + "; charset=utf-8" : mime,
            "Content-Length": String(data.count),
            "Cache-Control": "no-store",
            "Access-Control-Allow-Origin": "*",
            "Content-Security-Policy": policy,
        ], data: data)
    }
}
