import AppKit
import WebKit

/// 代码预览注入页面的脚本：文件内容编码成 JSON 字面量交给 preview.js，从不拼进 HTML。
enum CodePreviewInjection {
    private struct Payload: Encodable {
        let text: String
        let language: String?
        let lineCount: Int
    }

    static func script(text: String, language: String?, lineCount: Int) -> String {
        "window.__waiPreview = \(payload(text: text, language: language, lineCount: lineCount));"
    }

    static func payload(text: String, language: String?, lineCount: Int) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(Payload(text: text, language: language, lineCount: lineCount)))
            ?? Data("{}".utf8)
        let json = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
            .replacingOccurrences(of: "&", with: "\\u0026")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return json
    }
}

/// 纯 AppKit 只读代码预览：直挂 WKWebView + highlight.js，仅载入模板一次，内容变化走 `__waiRender` 原地更新。
@MainActor
final class CodePreviewWebView: FlippedNSView, WKNavigationDelegate, WKScriptMessageHandler {
    private static let bridgeUserScript = PreviewWebBridge.userScript(includeSelection: true, codeLines: true)

    private let root: URL
    private let webView: WKWebView
    private var shown: (text: String, language: String?)?
    private var loaded = false
    private var loading = false
    private var pendingLineCount: Int?
    private var pendingScrollTarget: (() -> CGFloat)?
    private var wasVisible = true
    private var onScroll: ((CGFloat) -> Void)?
    private weak var reply: PageReply?
    private weak var findState: PreviewFindState?

    init(root: URL) {
        self.root = root.standardizedFileURL
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(frame: .zero)

        let handler = WeakScriptHandler(self)
        webView.configuration.userContentController.add(handler, name: "waiScroll")
        webView.configuration.userContentController.add(handler, contentWorld: .defaultClient,
                                                        name: PreviewWebBridge.selectionChannel)
        webView.navigationDelegate = self
        webView.underPageBackgroundColor = RightPanelNSInk.panel
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsMagnification = true
        addSubview(webView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        webView.frame = bounds
    }

    override func viewDidHide() {
        super.viewDidHide()
        if wasVisible {
            wasVisible = false
            reply?.documentSelected(nil)
        }
    }

    func update(text: String, language: String?, lineCount: Int, visible: Bool,
                scrollTarget: (() -> CGFloat)?, onScroll: ((CGFloat) -> Void)?,
                reply: PageReply?, findState: PreviewFindState?) {
        self.onScroll = onScroll
        self.reply = reply
        self.findState = findState

        if visible {
            findState?.attach(webView)
            reply?.clearsDocumentSelection = { [weak webView] in
                webView?.callAsyncJavaScript("if (window.__waiClearSelection) window.__waiClearSelection();",
                                             in: nil, in: .defaultClient, completionHandler: nil)
            }
        }
        if webView.isHidden == visible { webView.isHidden = !visible }
        let becameVisible = visible && !wasVisible
        if !visible && wasVisible {
            reply?.documentSelected(nil)
        }
        wasVisible = visible

        if shown?.text != text || shown?.language != language {
            shown = (text, language)
            let payload = CodePreviewInjection.payload(text: text, language: language, lineCount: lineCount)
            if loaded {
                webView.evaluateJavaScript("window.__waiRender(\(payload));")
            } else if !loading {
                // 模板首次加载已通过 window.__waiPreview 完成初次高亮，不设 pendingLineCount 避免二次渲染
                loading = true
                let controller = webView.configuration.userContentController
                controller.removeAllUserScripts()
                controller.addUserScript(WKUserScript(source: "window.__waiPreview = \(payload);",
                                                      injectionTime: .atDocumentStart, forMainFrameOnly: true))
                controller.addUserScript(Self.bridgeUserScript)
                webView.loadFileURL(root.appendingPathComponent("preview.html"), allowingReadAccessTo: root)
                pendingScrollTarget = scrollTarget
            } else {
                pendingLineCount = lineCount
                pendingScrollTarget = scrollTarget
            }
        }
        if becameVisible, let target = scrollTarget?() {
            if loaded {
                webView.evaluateJavaScript("window.scrollTo(window.scrollX, \(Double(target)));")
            } else {
                pendingScrollTarget = scrollTarget
            }
        }
    }

    func tearDown() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "waiScroll")
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: PreviewWebBridge.selectionChannel, contentWorld: .defaultClient
        )
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        loading = false
        if let pendingLineCount, let shown {
            let payload = CodePreviewInjection.payload(text: shown.text, language: shown.language,
                                                       lineCount: pendingLineCount)
            webView.evaluateJavaScript("window.__waiRender(\(payload));")
        }
        if let target = pendingScrollTarget?(), target > 0 {
            webView.evaluateJavaScript("window.scrollTo(0, \(Double(target)));")
        }
        pendingLineCount = nil
        pendingScrollTarget = nil
        if wasVisible { findState?.attach(webView) }
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        if message.name == PreviewWebBridge.selectionChannel {
            guard wasVisible else { return }
            reply?.documentSelected(PreviewWebBridge.parseAnchor(message.body))
            return
        }
        guard wasVisible, let y = message.body as? Double else { return }
        onScroll?(CGFloat(y))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let allowed = Self.allowsNavigation(to: navigationAction.request.url, root: root)
        decisionHandler(allowed ? .allow : .cancel)
    }

    /// 只放行模板目录里的本地文件与空白页。
    nonisolated static func allowsNavigation(to url: URL?, root: URL) -> Bool {
        guard let url else { return false }
        if url.absoluteString == "about:blank" { return true }
        guard url.isFileURL else { return false }
        return url.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/")
    }
}

/// 脚本消息处理器会被 WKUserContentController 强持有；转一道弱引用，网页视图拆掉时协调器能放掉。
final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
