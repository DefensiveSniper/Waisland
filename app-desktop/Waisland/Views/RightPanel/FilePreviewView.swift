import AppKit
import Quartz
import WebKit

/// 读好的预览内容；文本类在后台线程读入并识别编码，读不出文本就按二进制处理。
struct FilePreviewDocument: Equatable {
    let url: URL
    let kind: FilePreviewKind
    let decoded: FilePreviewText.Decoded?
    var frontMatter: [MarkdownFrontMatter.Field] = []
    var markdownBody: String?

    static func load(_ url: URL) -> FilePreviewDocument {
        let kind = FilePreviewKind.classify(url)
        switch kind {
        case .markdown, .code:
            guard let data = try? Data(contentsOf: url), let decoded = FilePreviewText.decode(data) else {
                return FilePreviewDocument(url: url, kind: .binary, decoded: nil)
            }
            var document = FilePreviewDocument(url: url, kind: kind, decoded: decoded)
            if kind == .markdown, let split = MarkdownFrontMatter.split(decoded.text) {
                document.frontMatter = split.fields
                document.markdownBody = split.body
            }
            return document
        default:
            return FilePreviewDocument(url: url, kind: kind, decoded: nil)
        }
    }

    var highlightLanguage: String? {
        switch kind {
        case .markdown: return "markdown"
        case .code(let language): return language == "plaintext" ? nil : language
        default: return nil
        }
    }

    var rendersAsPage: Bool {
        ["html", "htm", "xhtml"].contains(url.pathExtension.lowercased())
    }

    var languageName: String {
        switch kind {
        case .markdown: return "Markdown"
        default: return FileLanguage.forFile(url)?.displayName ?? "纯文本"
        }
    }

    static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - 纯 AppKit 预览宿主

@MainActor
final class FilePreviewHostNSView: FlippedNSView {
    private enum SlotKind: Equatable {
        case markdown
        case htmlPage
        case code
        case plainCode
        case quickLook
        case office
        case notice
    }

    weak var surface: SurfaceState?
    private var currentKind: SlotKind?
    private var currentView: NSView?

    init(surface: SurfaceState?) {
        self.surface = surface
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        currentView?.frame = bounds
    }

    func update(document: FilePreviewDocument, text: String, visible: Bool, isDirty: Bool, revision: Int,
                scrollTarget: (() -> CGFloat)?, onScroll: ((CGFloat) -> Void)?,
                openWeb: ((URL) -> Void)?, openFile: ((URL) -> Void)?,
                reply: PageReply?, findState: PreviewFindState?) {
        switch document.kind {
        case .markdown:
            let view = ensureView(kind: .markdown) { MarkdownWebPreviewNSView() }
            let split = MarkdownFrontMatter.split(text)
            view.update(url: document.url, markdown: split?.body ?? text, frontMatter: split?.fields ?? [],
                        visible: visible, openWeb: openWeb, openFile: openFile, reply: reply, findState: findState)
        case .code(let language):
            if document.rendersAsPage {
                let view = ensureView(kind: .htmlPage) { HTMLPagePreviewNSView() }
                view.update(url: document.url, text: text, isDirty: isDirty, visible: visible,
                            openWeb: openWeb, reply: reply, findState: findState)
            } else if let root = AppPaths.highlightRoot() {
                let view = ensureView(kind: .code) { CodePreviewWebView(root: root) }
                view.update(text: text, language: language, lineCount: FilePreviewText.lineCount(text),
                            visible: visible, scrollTarget: scrollTarget, onScroll: onScroll,
                            reply: reply, findState: findState)
            } else {
                let view = ensureView(kind: .plainCode) { PlainCodeFallbackNSView() }
                view.update(text: text)
            }
        case .image, .pdf, .quickLook:
            let view = ensureView(kind: .quickLook) { QuickLookPreviewNSView(url: document.url) }
            view.update(url: document.url)
        case .office(let format):
            let view = ensureView(kind: .office) { OfficePreviewNSView(surface: surface) }
            view.update(url: document.url, format: format, revision: revision, openWeb: openWeb, findState: findState)
        case .binary:
            let view = ensureView(kind: .notice) { PreviewNoticeNSView() }
            view.configure(symbol: "doc.zipper", title: "这是二进制文件，不在这里预览", url: document.url)
        case .tooLarge(let bytes):
            let view = ensureView(kind: .notice) { PreviewNoticeNSView() }
            view.configure(symbol: "doc.badge.ellipsis",
                           title: "文件有 \(FilePreviewDocument.byteText(bytes))，超过 2 MB 不在这里预览",
                           url: document.url)
        case .missing:
            let view = ensureView(kind: .notice) { PreviewNoticeNSView() }
            view.configure(symbol: "questionmark.folder", title: "找不到这个文件", url: nil)
        }
    }

    func tearDown() {
        tearDownCurrent()
    }

    private func ensureView<T: NSView>(kind: SlotKind, create: () -> T) -> T {
        if currentKind == kind, let existing = currentView as? T {
            return existing
        }
        tearDownCurrent()
        let view = create()
        view.frame = bounds
        addSubview(view)
        currentKind = kind
        currentView = view
        return view
    }

    private func tearDownCurrent() {
        if let md = currentView as? MarkdownWebPreviewNSView { md.tearDown() }
        else if let html = currentView as? HTMLPagePreviewNSView { html.tearDown() }
        else if let code = currentView as? CodePreviewWebView { code.tearDown() }
        else if let ql = currentView as? QuickLookPreviewNSView { ql.tearDown() }
        else if let office = currentView as? OfficePreviewNSView { office.tearDown() }
        currentView?.removeFromSuperview()
        currentView = nil
        currentKind = nil
    }
}

// MARK: - HTML 渲染预览

@MainActor
final class HTMLPagePreviewNSView: FlippedNSView, WKNavigationDelegate, WKScriptMessageHandler {
    private let files = HTMLPageFiles()
    private let webView: WKWebView
    private var loadedText: String?
    private var loadedURL: URL?
    private var openWeb: ((URL) -> Void)?
    private weak var reply: PageReply?
    private weak var findState: PreviewFindState?
    private var wasVisible = true

    override init(frame frameRect: NSRect) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(files, forURLScheme: HTMLPageFiles.scheme)
        configuration.userContentController.addUserScript(PreviewWebBridge.userScript(includeSelection: true))
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(frame: frameRect)

        webView.configuration.userContentController.add(WeakScriptHandler(self),
                                                        contentWorld: .defaultClient,
                                                        name: PreviewWebBridge.selectionChannel)
        webView.navigationDelegate = self
        webView.allowsMagnification = true
        addSubview(webView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        webView.frame = bounds
    }

    func update(url: URL, text: String, isDirty: Bool, visible: Bool,
                openWeb: ((URL) -> Void)?, reply: PageReply?, findState: PreviewFindState?) {
        self.openWeb = openWeb
        self.reply = reply
        self.findState = findState

        if visible {
            findState?.attach(webView)
            reply?.clearsDocumentSelection = { [weak webView] in
                webView?.callAsyncJavaScript("if (window.__waiClearSelection) window.__waiClearSelection();",
                                             in: nil, in: .defaultClient, completionHandler: nil)
            }
        } else if wasVisible {
            reply?.documentSelected(nil)
        }
        wasVisible = visible
        if webView.isHidden == visible { webView.isHidden = !visible }
        guard loadedText != text || loadedURL != url else { return }
        loadedText = text
        loadedURL = url
        let address = files.show(url, buffer: isDirty ? text : nil)
        webView.load(URLRequest(url: address))
    }

    func tearDown() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: PreviewWebBridge.selectionChannel, contentWorld: .defaultClient
        )
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if wasVisible { findState?.attach(webView) }
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard wasVisible, message.name == PreviewWebBridge.selectionChannel else { return }
        reply?.documentSelected(PreviewWebBridge.parseAnchor(message.body))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let target = navigationAction.request.url else { return decisionHandler(.cancel) }
        let mainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        switch target.scheme?.lowercased() {
        case "about", "data", "blob":
            decisionHandler(.allow)
        case HTMLPageFiles.scheme?:
            decisionHandler(files.allows(target) ? .allow : .cancel)
        case "file":
            if mainFrame, files.allows(target) {
                webView.load(URLRequest(url: HTMLPageFiles.address(of: target)))
            }
            decisionHandler(.cancel)
        case "http", "https":
            if mainFrame {
                openWeb?(target)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        default:
            decisionHandler(.cancel)
        }
    }
}

// MARK: - QuickLook / 不可预览提示 / 纯文本兜底

@MainActor
final class QuickLookPreviewNSView: FlippedNSView {
    private let qlView: QLPreviewView
    private var isClosed = false

    init(url: URL) {
        self.qlView = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        super.init(frame: .zero)
        // 面板收起或主窗口隐藏会临时移出视图树；禁止随窗停用，改由 tearDown 显式关闭。
        qlView.shouldCloseWithWindow = false
        qlView.appearance = NSAppearance(named: .darkAqua)
        qlView.autostarts = true
        qlView.previewItem = url as NSURL
        addSubview(qlView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        qlView.frame = bounds
    }

    func update(url: URL) {
        guard !isClosed else { return }
        if (qlView.previewItem as? NSURL) as URL? != url {
            qlView.previewItem = url as NSURL
        }
    }

    func tearDown() {
        guard !isClosed else { return }
        isClosed = true
        qlView.close()
    }
}

@MainActor
final class PreviewNoticeNSView: FlippedNSView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let openButton = WaiOutlineButton(title: "用其它应用打开")
    private var currentURL: URL?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)

        titleLabel.font = .systemFont(ofSize: 12.5)
        titleLabel.textColor = RightPanelNSInk.secondaryText
        titleLabel.alignment = .center
        addSubview(titleLabel)

        openButton.action = { [weak self] in
            if let url = self?.currentURL { NSWorkspace.shared.open(url) }
        }
        addSubview(openButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(symbol: String, title: String, url: URL?) {
        currentURL = url
        iconView.image = waiSymbolImage(symbol, pointSize: 26, weight: .light)
        iconView.contentTintColor = RightPanelNSInk.tertiaryText
        titleLabel.stringValue = title
        openButton.isHidden = (url == nil)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let maxTextW = max(80, bounds.width - 48)
        titleLabel.preferredMaxLayoutWidth = maxTextW
        let titleH = ceil(titleLabel.intrinsicContentSize.height)
        let btnW = openButton.intrinsicContentSize.width
        let btnH: CGFloat = openButton.isHidden ? 0 : 30
        let totalH = 30 + 12 + titleH + (btnH > 0 ? 12 + btnH : 0)
        var y = floor((bounds.height - totalH) / 2)

        iconView.frame = NSRect(x: floor((bounds.width - 36) / 2), y: y, width: 36, height: 30)
        y += 30 + 12
        titleLabel.frame = NSRect(x: 24, y: y, width: maxTextW, height: titleH)
        y += titleH + 12
        if !openButton.isHidden {
            openButton.frame = NSRect(x: floor((bounds.width - btnW) / 2), y: y, width: btnW, height: btnH)
        }
    }
}

private final class PlainCodeFallbackNSView: FlippedNSView {
    private let scrollView = NSScrollView()
    private let textView = NSTextView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = RightPanelNSInk.text
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
    }

    func update(text: String) {
        if textView.string != text {
            textView.string = text
        }
    }
}
