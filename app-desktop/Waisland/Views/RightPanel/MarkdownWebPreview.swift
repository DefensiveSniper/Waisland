import AppKit
import WebKit

/// 纯 AppKit Markdown 预览：纯 Swift 转成暗色主题 HTML 后走 `wai-page://` 沙箱加载。
@MainActor
final class MarkdownWebPreviewNSView: FlippedNSView, WKNavigationDelegate, WKScriptMessageHandler {
    private static let previewCSP =
        "default-src 'none'; img-src wai-page: https: http: data:; style-src 'unsafe-inline'; script-src 'none';"

    private let files = HTMLPageFiles()
    private let webView: WKWebView
    private var loadedURL: URL?
    private var loadedMarkdown: String?
    private var loadedFrontMatter: [MarkdownFrontMatter.Field] = []
    private var openWeb: ((URL) -> Void)?
    private var openFile: ((URL) -> Void)?
    private weak var reply: PageReply?
    private weak var findState: PreviewFindState?
    private var wasVisible = true

    override init(frame frameRect: NSRect) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // WKWebView 构造时会拷贝 configuration，scheme handler 与初始脚本必须在构造前挂载
        configuration.setURLSchemeHandler(files, forURLScheme: HTMLPageFiles.scheme)
        if let script = Self.cachedHighlightUserScript {
            configuration.userContentController.addUserScript(script)
        }
        configuration.userContentController.addUserScript(Self.cachedBridgeUserScript)
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(frame: frameRect)

        webView.configuration.userContentController.add(WeakScriptHandler(self),
                                                        contentWorld: .defaultClient,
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

    func update(url: URL, markdown: String, frontMatter: [MarkdownFrontMatter.Field], visible: Bool,
                openWeb: ((URL) -> Void)?, openFile: ((URL) -> Void)?,
                reply: PageReply?, findState: PreviewFindState?) {
        self.openWeb = openWeb
        self.openFile = openFile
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

        let standardized = url.standardizedFileURL
        guard loadedURL != standardized || loadedMarkdown != markdown || loadedFrontMatter != frontMatter else {
            return
        }
        loadedURL = standardized
        loadedMarkdown = markdown
        loadedFrontMatter = frontMatter
        let html = MarkdownHTMLRenderer.renderDocument(markdown: markdown, frontMatter: frontMatter)
        let address = files.show(standardized, buffer: html, mime: "text/html", csp: Self.previewCSP)
        webView.load(URLRequest(url: address))
    }

    func tearDown() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: PreviewWebBridge.selectionChannel, contentWorld: .defaultClient
        )
    }

    /// 代码高亮脚本注入在隔离的 `.defaultClient` 世界，静态缓存避免每次新建预览同步读盘。
    private static let cachedHighlightUserScript: WKUserScript? = {
        guard let root = AppPaths.highlightRoot(),
              let hljs = try? String(contentsOf: root.appendingPathComponent("highlight.min.js"), encoding: .utf8)
        else { return nil }
        let source = hljs + """
        ;(function(){
          if (typeof hljs === 'undefined') return;
          document.querySelectorAll('pre code[class*="language-"]').forEach(function(el) {
            hljs.highlightElement(el);
          });
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentEnd,
                            forMainFrameOnly: true, in: .defaultClient)
    }()

    private static let cachedBridgeUserScript = PreviewWebBridge.userScript(includeSelection: true)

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
        case HTMLPageFiles.scheme?:
            let targetFile = URL(fileURLWithPath: target.path).standardizedFileURL
            if targetFile == loadedURL {
                if navigationAction.navigationType == .linkActivated, (target.fragment ?? "").isEmpty {
                    decisionHandler(.cancel)
                } else {
                    decisionHandler(.allow)
                }
                return
            }
            if navigationAction.navigationType == .linkActivated {
                if FileManager.default.fileExists(atPath: targetFile.path) { openFile?(targetFile) }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(files.allows(target) ? .allow : .cancel)
        case "http", "https":
            if mainFrame, navigationAction.navigationType == .linkActivated {
                openWeb?(target)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        case "about", "data", "blob":
            decisionHandler(mainFrame && navigationAction.navigationType == .linkActivated ? .cancel : .allow)
        default:
            decisionHandler(.cancel)
        }
    }
}

/// 纯 Swift Markdown → 暗色 HTML 渲染器：支持 GFM、代码块、YamlFrontMatter 与清洗后的内嵌 HTML。
enum MarkdownHTMLRenderer {
    private static let allowedTags: Set<String> = [
        "a", "img", "p", "div", "span", "br", "hr", "h1", "h2", "h3", "h4", "h5", "h6",
        "strong", "b", "em", "i", "u", "s", "del", "ins", "mark", "code", "pre", "kbd",
        "sub", "sup", "small", "blockquote", "ul", "ol", "li", "dl", "dt", "dd",
        "table", "thead", "tbody", "tfoot", "tr", "th", "td",
        "details", "summary", "figure", "figcaption", "picture", "source",
        "center", "section", "article", "header", "footer", "abbr", "q", "cite", "var", "samp",
        "ruby", "rt", "rp",
    ]
    private static let blockTags: Set<String> = [
        "p", "div", "details", "summary", "center", "section", "article", "header", "footer",
        "figure", "figcaption", "picture", "source", "h1", "h2", "h3", "h4", "h5", "h6",
        "hr", "br", "a", "img", "table", "thead", "tbody", "tfoot", "tr", "th", "td",
        "ul", "ol", "li", "dl", "dt", "dd", "blockquote", "pre",
    ]
    private static let containerWrapperTags: Set<String> = [
        "details", "p", "div", "center", "section", "article", "header", "footer",
        "figure", "figcaption", "picture", "blockquote", "ul", "ol", "li", "dl",
        "table", "thead", "tbody", "tfoot", "tr",
    ]
    private static let dangerousBlockTags: Set<String> = [
        "script", "style", "iframe", "object", "embed", "form", "noscript",
    ]
    private static let allowedAttributes: Set<String> = [
        "href", "src", "alt", "title", "width", "height", "align", "id", "name", "open",
        "colspan", "rowspan", "loading", "decoding", "media", "srcset", "start", "type",
    ]

    static func renderDocument(markdown: String, frontMatter: [MarkdownFrontMatter.Field] = []) -> String {
        let fmHTML = renderFrontMatter(frontMatter)
        let bodyHTML = renderBody(markdown)
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>\(stylesheet)</style>
        </head>
        <body>
        \(fmHTML)<article class="md">
        \(bodyHTML)
        </article>
        </body>
        </html>
        """
    }

    static func renderBody(_ markdown: String) -> String {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let fenceKinds = CodeFences.classify(lines)

        var chunks: [String] = []
        var paragraph: [String] = []
        var openParagraphDepth = 0
        var i = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            let joined = paragraph.map(renderInline).joined(separator: "\n")
            chunks.append(openParagraphDepth > 0 ? joined : "<p>\(joined)</p>")
            paragraph.removeAll()
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if fenceKinds[i] == .open, let fence = CodeFences.fence(line) {
                flushParagraph()
                let language = fence.info
                let indent = indentColumns(line)
                i += 1
                var code: [String] = []
                while i < lines.count, fenceKinds[i] == .code {
                    code.append(stripIndent(lines[i], upTo: indent))
                    i += 1
                }
                if i < lines.count, fenceKinds[i] == .close { i += 1 }
                let body = escapeHTML(code.joined(separator: "\n"))
                if language.isEmpty {
                    chunks.append("<pre><code>\(body)</code></pre>")
                } else {
                    chunks.append("<pre><code class=\"language-\(escapeAttr(language))\">\(body)</code></pre>")
                }
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            // 剥除单行或多行 HTML 注释
            if trimmed.hasPrefix("<!--") {
                flushParagraph()
                if let endIdx = findClosingCommentLine(lines: lines, start: i) {
                    i = endIdx + 1
                } else {
                    i += 1
                }
                continue
            }

            // 剥除危险标签块
            if let dangerTag = leadingTagName(in: trimmed, closing: false), dangerousBlockTags.contains(dangerTag) {
                flushParagraph()
                i = skipDangerousBlock(tag: dangerTag, lines: lines, start: i)
                continue
            }

            // 独立 HTML 块或容器开闭行
            if let htmlChunk = parseStandaloneHTMLLine(trimmed, openParagraphDepth: &openParagraphDepth) {
                flushParagraph()
                if !htmlChunk.isEmpty { chunks.append(htmlChunk) }
                i += 1
                continue
            }

            if isThematicBreak(trimmed) {
                flushParagraph()
                chunks.append("<hr>")
                i += 1
                continue
            }

            if !paragraph.isEmpty, let level = setextLevel(trimmed) {
                let title = paragraph.removeLast()
                flushParagraph()
                chunks.append(headingHTML(level: level, text: title))
                i += 1
                continue
            }

            if let h = heading(trimmed) {
                flushParagraph()
                chunks.append(headingHTML(level: h.level, text: h.text))
                i += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var innerParagraphs: [[String]] = [[]]
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    let content = String(t.dropFirst()).trimmingCharacters(in: .whitespaces)
                    if content.isEmpty {
                        if !innerParagraphs[innerParagraphs.count - 1].isEmpty {
                            innerParagraphs.append([])
                        }
                    } else {
                        innerParagraphs[innerParagraphs.count - 1].append(content)
                    }
                    i += 1
                }
                let innerHTML = innerParagraphs
                    .filter { !$0.isEmpty }
                    .map { "<p>\($0.map(renderInline).joined(separator: "\n"))</p>" }
                    .joined()
                chunks.append("<blockquote>\(innerHTML)</blockquote>")
                continue
            }

            if line.contains("|"), i + 1 < lines.count {
                let header = tableCells(line)
                if !header.isEmpty, let aligns = tableAlignments(lines[i + 1]), aligns.count == header.count {
                    flushParagraph()
                    i += 2
                    var rows: [[String]] = []
                    while i < lines.count {
                        let l = lines[i]
                        guard !l.trimmingCharacters(in: .whitespaces).isEmpty, l.contains("|") else { break }
                        rows.append(tableCells(l))
                        i += 1
                    }
                    chunks.append(renderTable(header: header, rows: rows, aligns: aligns))
                    continue
                }
            }

            if listItem(line) != nil {
                flushParagraph()
                var items: [HTMLListItem] = []
                while i < lines.count {
                    if let item = listItem(lines[i]) {
                        items.append(item)
                        i += 1
                        continue
                    }
                    let raw = lines[i]
                    let t = raw.trimmingCharacters(in: .whitespaces)
                    guard !t.isEmpty, leadingSpaces(raw) >= 2, !items.isEmpty,
                          CodeFences.fence(t) == nil, heading(t) == nil else { break }
                    items[items.count - 1].text += " " + t
                    i += 1
                }
                chunks.append(renderList(items))
                continue
            }

            paragraph.append(trimmed)
            i += 1
        }
        flushParagraph()
        return chunks.joined(separator: "\n")
    }

    // MARK: - Block HTML Helpers

    private static func findClosingCommentLine(lines: [String], start: Int) -> Int? {
        for idx in start..<lines.count {
            if lines[idx].contains("-->") { return idx }
        }
        return nil
    }

    private static func skipDangerousBlock(tag: String, lines: [String], start: Int) -> Int {
        let close = "</\(tag)"
        for idx in start..<lines.count {
            if lines[idx].lowercased().contains(close) { return idx + 1 }
        }
        return start + 1
    }

    private static func parseStandaloneHTMLLine(_ trimmed: String, openParagraphDepth: inout Int) -> String? {
        guard trimmed.hasPrefix("<") else { return nil }
        let isClosing = trimmed.hasPrefix("</")
        guard let tag = leadingTagName(in: trimmed, closing: isClosing), blockTags.contains(tag) else {
            return nil
        }
        // 纯开标签或纯闭标签（如 <details>、</details>、<p align="center">、</p>）
        if let end = findTagEnd(in: trimmed, from: trimmed.startIndex),
           trimmed.index(after: end) == trimmed.endIndex {
            if tag == "p" {
                if isClosing {
                    openParagraphDepth = max(0, openParagraphDepth - 1)
                } else if !trimmed.hasSuffix("/>") {
                    openParagraphDepth += 1
                }
            }
            return sanitizeHTMLFragments(in: trimmed)
        }
        // 容器开闭成对在同一行或整行以块级 HTML 标签起头
        if containerWrapperTags.contains(tag) || tag.hasPrefix("h") || tag == "summary"
            || tag == "a" || tag == "img" || tag == "hr" || tag == "br" {
            return renderInline(trimmed)
        }
        return nil
    }

    private static func leadingTagName(in trimmed: String, closing: Bool) -> String? {
        var idx = trimmed.startIndex
        guard idx < trimmed.endIndex, trimmed[idx] == "<" else { return nil }
        idx = trimmed.index(after: idx)
        if closing {
            guard idx < trimmed.endIndex, trimmed[idx] == "/" else { return nil }
            idx = trimmed.index(after: idx)
        }
        let start = idx
        while idx < trimmed.endIndex, trimmed[idx].isLetter || trimmed[idx].isNumber {
            idx = trimmed.index(after: idx)
        }
        guard idx > start else { return nil }
        if idx < trimmed.endIndex {
            let next = trimmed[idx]
            guard next == ">" || next == "/" || next.isWhitespace else { return nil }
        }
        return String(trimmed[start..<idx]).lowercased()
    }

    // MARK: - Inline Rendering & Sanitization

    static func renderInline(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            let ch = s[i]

            if ch == "`" {
                var ticks = 0
                var j = i
                while j < s.endIndex, s[j] == "`" { ticks += 1; j = s.index(after: j) }
                let fence = String(repeating: "`", count: ticks)
                if let r = s.range(of: fence, range: j..<s.endIndex) {
                    var code = String(s[j..<r.lowerBound])
                    if code.count >= 2, code.first == " ", code.last == " ", code.contains(where: { $0 != " " }) {
                        code = String(code.dropFirst().dropLast())
                    }
                    out += "<code>\(escapeHTML(code))</code>"
                    i = r.upperBound
                    continue
                }
            }

            if ch == "<" {
                if s[i...].hasPrefix("<!--"), let close = s.range(of: "-->", range: s.index(i, offsetBy: 4)..<s.endIndex) {
                    i = close.upperBound
                    continue
                }
                if let strippedEnd = stripInlineDangerousTag(in: s, at: i) {
                    i = strippedEnd
                    continue
                }
                if let tag = parseHTMLTag(in: s, at: i), allowedTags.contains(tag.name) {
                    out += tag.sanitized
                    i = tag.end
                    continue
                }
                if let auto = matchAutoLink(in: s, at: i) {
                    let safe = sanitizeURL(auto.url, isImage: false) ?? ""
                    out += safe.isEmpty ? escapeHTML(auto.url)
                        : "<a href=\"\(escapeAttr(safe))\">\(escapeHTML(auto.url))</a>"
                    i = auto.end
                    continue
                }
                out += "&lt;"
                i = s.index(after: i)
                continue
            }

            if ch == "!", let img = matchMarkdownImage(in: s, at: i) {
                let safe = sanitizeURL(img.src, isImage: true)
                if let safe {
                    let titleAttr = img.title.map { " title=\"\(escapeAttr($0))\"" } ?? ""
                    out += "<img src=\"\(escapeAttr(safe))\" alt=\"\(escapeAttr(img.alt))\"\(titleAttr)>"
                } else {
                    out += escapeHTML(img.alt)
                }
                i = img.end
                continue
            }

            if ch == "[", let link = matchMarkdownLink(in: s, at: i) {
                let inner = renderInline(link.label)
                if let safe = sanitizeURL(link.url, isImage: false) {
                    let titleAttr = link.title.map { " title=\"\(escapeAttr($0))\"" } ?? ""
                    out += "<a href=\"\(escapeAttr(safe))\"\(titleAttr)>\(inner)</a>"
                } else {
                    out += inner
                }
                i = link.end
                continue
            }

            if ch == "\\", let next = s.index(i, offsetBy: 1, limitedBy: s.endIndex), next < s.endIndex {
                let escaped = s[next]
                if escaped.isASCII && (escaped.isPunctuation || escaped.isSymbol) {
                    out += escapeHTML(String(escaped))
                    i = s.index(after: next)
                    continue
                }
            }

            if (ch == "*" || ch == "_"), let strong = matchDelimited(in: s, at: i, delimiter: String(repeating: ch, count: 2)) {
                out += "<strong>\(renderInline(strong.inner))</strong>"
                i = strong.end
                continue
            }
            if ch == "~", let strike = matchDelimited(in: s, at: i, delimiter: "~~") {
                out += "<del>\(renderInline(strike.inner))</del>"
                i = strike.end
                continue
            }
            if (ch == "*" || ch == "_"),
               canOpenEmphasis(in: s, at: i, marker: ch),
               let em = matchSingleEmphasis(in: s, at: i, marker: ch) {
                out += "<em>\(renderInline(em.inner))</em>"
                i = em.end
                continue
            }

            if ch == "&" {
                out += "&amp;"
            } else if ch == ">" {
                out += "&gt;"
            } else {
                out.append(ch)
            }
            i = s.index(after: i)
        }
        return out
    }

    private static func stripInlineDangerousTag(in s: String, at start: String.Index) -> String.Index? {
        guard let end = findTagEnd(in: s, from: start) else { return nil }
        let raw = String(s[start...end])
        let closing = raw.hasPrefix("</")
        guard let name = leadingTagName(in: raw, closing: closing), dangerousBlockTags.contains(name) else {
            return nil
        }
        let afterOpen = s.index(after: end)
        if !closing, let closeRange = s.range(of: "</\(name)>", options: .caseInsensitive, range: afterOpen..<s.endIndex) {
            return closeRange.upperBound
        }
        return afterOpen
    }

    private static func sanitizeHTMLFragments(in s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "<", let tag = parseHTMLTag(in: s, at: i) {
                if allowedTags.contains(tag.name) {
                    out += tag.sanitized
                }
                i = tag.end
            } else {
                out += escapeHTML(String(s[i]))
                i = s.index(after: i)
            }
        }
        return out
    }

    private struct ParsedTag {
        let name: String
        let sanitized: String
        let end: String.Index
    }

    private static func parseHTMLTag(in s: String, at start: String.Index) -> ParsedTag? {
        guard let closeBracket = findTagEnd(in: s, from: start) else { return nil }
        let inner = String(s[s.index(after: start)..<closeBracket]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty else { return nil }
        let isClosing = inner.hasPrefix("/")
        var cursor = isClosing ? inner.index(after: inner.startIndex) : inner.startIndex
        while cursor < inner.endIndex, inner[cursor].isWhitespace { cursor = inner.index(after: cursor) }
        let nameStart = cursor
        while cursor < inner.endIndex, inner[cursor].isLetter || inner[cursor].isNumber {
            cursor = inner.index(after: cursor)
        }
        guard cursor > nameStart else { return nil }
        let name = String(inner[nameStart..<cursor]).lowercased()
        if cursor < inner.endIndex {
            let boundary = inner[cursor]
            guard boundary.isWhitespace || boundary == "/" else { return nil }
        }
        let end = s.index(after: closeBracket)
        if isClosing {
            return ParsedTag(name: name, sanitized: "</\(name)>", end: end)
        }
        let attrSlice = inner.hasSuffix("/") ? String(inner[cursor..<inner.index(before: inner.endIndex)]) : String(inner[cursor...])
        let attrs = parseAttributes(attrSlice)
        var renderedAttrs = ""
        for (k, v) in attrs {
            guard allowedAttributes.contains(k) else { continue }
            if k == "href" || k == "src" {
                guard let safe = sanitizeURL(v, isImage: k == "src") else { continue }
                renderedAttrs += " \(k)=\"\(escapeAttr(safe))\""
            } else if k == "srcset" {
                let parts = v.split(separator: ",").compactMap { entry -> String? in
                    let trimmed = entry.trimmingCharacters(in: .whitespaces)
                    let pieces = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                    guard let first = pieces.first, let safe = sanitizeURL(String(first), isImage: true) else { return nil }
                    return pieces.count > 1 ? "\(safe) \(pieces[1])" : safe
                }
                if !parts.isEmpty { renderedAttrs += " srcset=\"\(escapeAttr(parts.joined(separator: ", ")))\"" }
            } else if v.isEmpty && k == "open" {
                renderedAttrs += " open"
            } else {
                renderedAttrs += " \(k)=\"\(escapeAttr(v))\""
            }
        }
        return ParsedTag(name: name, sanitized: "<\(name)\(renderedAttrs)>", end: end)
    }

    private static func findTagEnd(in s: String, from start: String.Index) -> String.Index? {
        var idx = s.index(after: start)
        var quote: Character?
        while idx < s.endIndex {
            let ch = s[idx]
            if let q = quote {
                if ch == q { quote = nil }
            } else {
                if ch == "\"" || ch == "'" { quote = ch }
                else if ch == ">" { return idx }
                else if ch == "\n" { return nil }
            }
            idx = s.index(after: idx)
        }
        return nil
    }

    private static func parseAttributes(_ raw: String) -> [(String, String)] {
        var attrs: [(String, String)] = []
        var i = raw.startIndex
        while i < raw.endIndex {
            while i < raw.endIndex, raw[i].isWhitespace || raw[i] == "/" { i = raw.index(after: i) }
            guard i < raw.endIndex else { break }
            let kStart = i
            while i < raw.endIndex, !raw[i].isWhitespace, raw[i] != "=", raw[i] != "/" {
                i = raw.index(after: i)
            }
            let key = String(raw[kStart..<i]).lowercased()
            while i < raw.endIndex, raw[i].isWhitespace { i = raw.index(after: i) }
            guard i < raw.endIndex, raw[i] == "=" else {
                if !key.isEmpty { attrs.append((key, "")) }
                continue
            }
            i = raw.index(after: i)
            while i < raw.endIndex, raw[i].isWhitespace { i = raw.index(after: i) }
            guard i < raw.endIndex else { break }
            let val: String
            if raw[i] == "\"" || raw[i] == "'" {
                let q = raw[i]
                i = raw.index(after: i)
                let vStart = i
                while i < raw.endIndex, raw[i] != q { i = raw.index(after: i) }
                val = decodeBasicEntities(String(raw[vStart..<i]))
                if i < raw.endIndex { i = raw.index(after: i) }
            } else {
                let vStart = i
                while i < raw.endIndex, !raw[i].isWhitespace { i = raw.index(after: i) }
                val = decodeBasicEntities(String(raw[vStart..<i]))
            }
            if !key.isEmpty { attrs.append((key, val)) }
        }
        return attrs
    }

    private static func decodeBasicEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    private static func sanitizeURL(_ raw: String, isImage: Bool) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = String(trimmed.unicodeScalars.filter { $0.value > 0x20 && $0.value != 0x7F }).lowercased()
        if normalized.hasPrefix("javascript:") || normalized.hasPrefix("vbscript:") { return nil }
        if normalized.hasPrefix("data:") {
            return isImage && normalized.hasPrefix("data:image/") ? trimmed : nil
        }
        return trimmed
    }

    // MARK: - Inline Markdown Matchers

    private static func matchAutoLink(in s: String, at start: String.Index) -> (url: String, end: String.Index)? {
        guard let close = s.range(of: ">", range: s.index(after: start)..<s.endIndex) else { return nil }
        let inner = String(s[s.index(after: start)..<close.lowerBound])
        guard inner.hasPrefix("http://") || inner.hasPrefix("https://"),
              !inner.contains(where: \.isWhitespace) else { return nil }
        return (inner, close.upperBound)
    }

    private static func matchMarkdownImage(in s: String, at start: String.Index) -> (alt: String, src: String, title: String?, end: String.Index)? {
        let bracket = s.index(after: start)
        guard bracket < s.endIndex, s[bracket] == "[" else { return nil }
        guard let link = matchMarkdownLink(in: s, at: bracket) else { return nil }
        return (link.label, link.url, link.title, link.end)
    }

    private static func matchMarkdownLink(in s: String, at start: String.Index) -> (label: String, url: String, title: String?, end: String.Index)? {
        guard s[start] == "[" else { return nil }
        var idx = s.index(after: start)
        var depth = 1
        while idx < s.endIndex, depth > 0 {
            let ch = s[idx]
            if ch == "\\" {
                idx = s.index(idx, offsetBy: 2, limitedBy: s.endIndex) ?? s.endIndex
                continue
            }
            if ch == "[" { depth += 1 }
            else if ch == "]" { depth -= 1; if depth == 0 { break } }
            else if ch == "\n" { return nil }
            idx = s.index(after: idx)
        }
        guard depth == 0 else { return nil }
        let label = String(s[s.index(after: start)..<idx])
        let afterLabel = s.index(after: idx)
        guard afterLabel < s.endIndex, s[afterLabel] == "(" else { return nil }
        var p = s.index(after: afterLabel)
        var parenDepth = 1
        while p < s.endIndex, parenDepth > 0 {
            let ch = s[p]
            if ch == "\\" {
                p = s.index(p, offsetBy: 2, limitedBy: s.endIndex) ?? s.endIndex
                continue
            }
            if ch == "(" { parenDepth += 1 }
            else if ch == ")" { parenDepth -= 1; if parenDepth == 0 { break } }
            else if ch == "\n" { return nil }
            p = s.index(after: p)
        }
        guard parenDepth == 0 else { return nil }
        let targetRaw = String(s[s.index(after: afterLabel)..<p]).trimmingCharacters(in: .whitespaces)
        guard !targetRaw.isEmpty else { return nil }
        let (dest, title) = splitLinkDestinationAndTitle(targetRaw)
        return (label, dest, title, s.index(after: p))
    }

    private static func splitLinkDestinationAndTitle(_ raw: String) -> (String, String?) {
        if raw.hasPrefix("<"), let close = raw.firstIndex(of: ">") {
            let dest = String(raw[raw.index(after: raw.startIndex)..<close])
            return (dest, nil)
        }
        if let quoteStart = raw.firstIndex(where: { $0 == "\"" || $0 == "'" }),
           quoteStart > raw.startIndex,
           raw[raw.index(before: quoteStart)].isWhitespace {
            let quote = raw[quoteStart]
            let afterQuote = raw.index(after: quoteStart)
            if let quoteEnd = raw[afterQuote...].lastIndex(of: quote) {
                let dest = String(raw[..<quoteStart]).trimmingCharacters(in: .whitespaces)
                let title = String(raw[afterQuote..<quoteEnd])
                return (dest, title)
            }
        }
        return (raw, nil)
    }

    private static func matchDelimited(in s: String, at start: String.Index, delimiter: String) -> (inner: String, end: String.Index)? {
        guard s[start...].hasPrefix(delimiter) else { return nil }
        let bodyStart = s.index(start, offsetBy: delimiter.count)
        guard bodyStart < s.endIndex, !s[bodyStart].isWhitespace else { return nil }
        var search = bodyStart
        while let close = s.range(of: delimiter, range: search..<s.endIndex) {
            let before = s.index(before: close.lowerBound)
            if !s[before].isWhitespace, close.lowerBound > bodyStart {
                return (String(s[bodyStart..<close.lowerBound]), close.upperBound)
            }
            search = close.upperBound
        }
        return nil
    }

    private static func canOpenEmphasis(in s: String, at start: String.Index, marker: Character) -> Bool {
        let next = s.index(after: start)
        guard next < s.endIndex, !s[next].isWhitespace, s[next] != marker else { return false }
        if marker == "_", start > s.startIndex {
            let prev = s[s.index(before: start)]
            if prev.isLetter || prev.isNumber { return false }
        }
        return true
    }

    private static func matchSingleEmphasis(in s: String, at start: String.Index, marker: Character) -> (inner: String, end: String.Index)? {
        var idx = s.index(after: start)
        while idx < s.endIndex {
            if s[idx] == "\\" {
                idx = s.index(idx, offsetBy: 2, limitedBy: s.endIndex) ?? s.endIndex
                continue
            }
            if s[idx] == marker {
                let next = s.index(after: idx)
                let prev = s[s.index(before: idx)]
                let doubleMarker = next < s.endIndex && s[next] == marker
                let wordMiddle = marker == "_" && next < s.endIndex && (s[next].isLetter || s[next].isNumber)
                if !doubleMarker, !wordMiddle, !prev.isWhitespace, idx > s.index(after: start) {
                    return (String(s[s.index(after: start)..<idx]), next)
                }
            }
            idx = s.index(after: idx)
        }
        return nil
    }

    // MARK: - Block Helpers

    private struct HTMLListItem {
        let marker: String
        var text: String
        let indent: Int
        let ordered: Bool
        let taskChecked: Bool?
    }

    private static func headingHTML(level: Int, text: String) -> String {
        let slug = headingSlug(text)
        return "<h\(level) id=\"\(escapeAttr(slug))\">\(renderInline(text))</h\(level)>"
    }

    private static func headingSlug(_ text: String) -> String {
        var out = ""
        for ch in text.lowercased() {
            if ch.isLetter || ch.isNumber || ch == "_" || ch == "-" {
                out.append(ch)
            } else if ch.isWhitespace {
                if out.last != "-" { out.append("-") }
            }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private static func renderTable(header: [String], rows: [[String]], aligns: [MarkdownTableAlign]) -> String {
        func alignAttr(_ idx: Int) -> String {
            guard idx < aligns.count else { return "" }
            switch aligns[idx] {
            case .center: return " align=\"center\""
            case .trailing: return " align=\"right\""
            case .leading, .auto: return ""
            }
        }
        let headCells = header.enumerated().map { idx, cell in
            "<th\(alignAttr(idx))>\(renderInline(cell))</th>"
        }.joined()
        let bodyRows = rows.map { row in
            let cells = (0..<header.count).map { idx in
                let text = idx < row.count ? row[idx] : ""
                return "<td\(alignAttr(idx))>\(renderInline(text))</td>"
            }.joined()
            return "<tr>\(cells)</tr>"
        }.joined()
        return "<table><thead><tr>\(headCells)</tr></thead><tbody>\(bodyRows)</tbody></table>"
    }

    private static func renderList(_ items: [HTMLListItem]) -> String {
        var html = ""
        var stack: [(tag: String, indent: Int)] = []

        func closeTop() {
            guard let top = stack.popLast() else { return }
            html += "</\(top.tag)>"
        }

        for item in items {
            let tag = item.ordered ? "ol" : "ul"
            while let top = stack.last, item.indent < top.indent { closeTop() }
            if stack.last?.indent != item.indent || stack.last?.tag != tag {
                if stack.last?.indent == item.indent { closeTop() }
                html += "<\(tag)>"
                stack.append((tag, item.indent))
            }
            if let checked = item.taskChecked {
                let attr = checked ? " checked" : ""
                html += "<li class=\"task-item\"><input type=\"checkbox\" disabled\(attr)> \(renderInline(item.text))</li>"
            } else {
                html += "<li>\(renderInline(item.text))</li>"
            }
        }
        while !stack.isEmpty { closeTop() }
        return html
    }

    private static func renderFrontMatter(_ fields: [MarkdownFrontMatter.Field]) -> String {
        guard !fields.isEmpty else { return "" }
        let rows = fields.map { field in
            "<div class=\"fm-row\"><span class=\"fm-key\">\(escapeHTML(field.key))</span><span class=\"fm-val\">\(escapeHTML(field.value))</span></div>"
        }.joined()
        return "<section class=\"front-matter\">\(rows)</section>"
    }

    private static func indentColumns(_ line: String) -> Int {
        var cols = 0
        for ch in line {
            if ch == " " { cols += 1 }
            else if ch == "\t" { cols += 4 - (cols % 4) }
            else { break }
        }
        return cols
    }

    private static func stripIndent(_ line: String, upTo columns: Int) -> String {
        guard columns > 0 else { return line }
        var cols = 0
        var idx = line.startIndex
        while idx < line.endIndex, cols < columns {
            let ch = line[idx]
            if ch == " " { cols += 1 }
            else if ch == "\t" { cols += 4 - (cols % 4) }
            else { break }
            idx = line.index(after: idx)
        }
        return String(repeating: " ", count: max(0, cols - columns)) + String(line[idx...])
    }

    private static func heading(_ s: String) -> (level: Int, text: String)? {
        var level = 0
        var idx = s.startIndex
        while idx < s.endIndex, s[idx] == "#", level < 6 {
            level += 1
            idx = s.index(after: idx)
        }
        guard level > 0, idx < s.endIndex, s[idx] == " " else { return nil }
        return (level, String(s[idx...]).trimmingCharacters(in: .whitespaces))
    }

    private static func tableCells(_ line: String) -> [String] {
        let t = line.trimmingCharacters(in: .whitespaces)
        let guarded = t.replacingOccurrences(of: "\\|", with: "\u{0}")
        var cells = guarded.components(separatedBy: "|").map {
            $0.replacingOccurrences(of: "\u{0}", with: "|").trimmingCharacters(in: .whitespaces)
        }
        if cells.first == "" { cells.removeFirst() }
        if cells.last == "" { cells.removeLast() }
        return cells
    }

    private static func tableAlignments(_ line: String) -> [MarkdownTableAlign]? {
        let cells = tableCells(line)
        guard !cells.isEmpty else { return nil }
        var aligns: [MarkdownTableAlign] = []
        for c in cells {
            guard c.contains("-"), c.allSatisfy({ $0 == "-" || $0 == ":" }) else { return nil }
            let left = c.hasPrefix(":"), right = c.hasSuffix(":")
            aligns.append(left && right ? .center : right ? .trailing : left ? .leading : .auto)
        }
        return aligns
    }

    private static func setextLevel(_ trimmed: String) -> Int? {
        guard trimmed.count >= 2, let f = trimmed.first, f == "=" || f == "-",
              trimmed.allSatisfy({ $0 == f }) else { return nil }
        return f == "=" ? 1 : 2
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func leadingSpaces(_ line: String) -> Int {
        var n = 0
        for ch in line {
            if ch == " " { n += 1 }
            else if ch == "\t" { n += 4 }
            else { break }
        }
        return n
    }

    private static func listItem(_ line: String) -> HTMLListItem? {
        let t = line.trimmingCharacters(in: .whitespaces)
        let indent = leadingSpaces(line) / 2
        if let first = t.first, first == "-" || first == "*" || first == "+" {
            let afterMarker = t.index(after: t.startIndex)
            if afterMarker < t.endIndex, t[afterMarker] == " " {
                var text = String(t[t.index(after: afterMarker)...]).trimmingCharacters(in: .whitespaces)
                var checked: Bool?
                if text.hasPrefix("[ ] ") { text = String(text.dropFirst(4)); checked = false }
                else if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") { text = String(text.dropFirst(4)); checked = true }
                else if text == "[ ]" { text = ""; checked = false }
                else if text == "[x]" || text == "[X]" { text = ""; checked = true }
                return HTMLListItem(marker: "•", text: text, indent: indent, ordered: false, taskChecked: checked)
            }
            return nil
        }
        if let sep = t.firstIndex(where: { $0 == "." || $0 == ")" }) {
            let num = t[t.startIndex..<sep]
            let afterSep = t.index(after: sep)
            if !num.isEmpty, num.allSatisfy(\.isNumber), afterSep < t.endIndex, t[afterSep] == " " {
                let text = String(t[afterSep...]).trimmingCharacters(in: .whitespaces)
                return HTMLListItem(marker: num + ".", text: text, indent: indent, ordered: true, taskChecked: nil)
            }
        }
        return nil
    }

    private static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func escapeAttr(_ s: String) -> String {
        escapeHTML(s).replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static let stylesheet = """
    :root { color-scheme: dark; }
    * { box-sizing: border-box; }
    html, body { margin: 0; padding: 0; background: #191919; }
    body {
      font: 14px/1.65 -apple-system, BlinkMacSystemFont, "PingFang SC", "Helvetica Neue", sans-serif;
      color: rgba(255, 255, 255, 0.88);
      padding: 18px 24px 28px;
      -webkit-font-smoothing: antialiased;
      word-wrap: break-word;
    }
    ::selection { background: rgba(65, 143, 222, 0.35); }
    .front-matter {
      display: grid; gap: 4px;
      margin-bottom: 16px; padding: 10px 12px;
      font: 11.5px/1.5 "SF Mono", ui-monospace, Menlo, monospace;
      background: rgba(255, 255, 255, 0.04);
      border: 1px solid rgba(255, 255, 255, 0.08);
      border-radius: 8px;
    }
    .fm-row { display: grid; grid-template-columns: auto 1fr; gap: 12px; align-items: baseline; }
    .fm-key { color: rgba(255, 255, 255, 0.46); }
    .fm-val { color: rgba(255, 255, 255, 0.72); }
    .md > :first-child { margin-top: 0; }
    .md > :last-child { margin-bottom: 0; }
    h1, h2, h3, h4, h5, h6 {
      margin: 18px 0 8px; font-weight: 600; line-height: 1.35;
      color: rgba(255, 255, 255, 0.96);
    }
    h1 { font-size: 20px; padding-bottom: 6px; border-bottom: 1px solid rgba(255, 255, 255, 0.08); }
    h2 { font-size: 17px; padding-bottom: 4px; border-bottom: 1px solid rgba(255, 255, 255, 0.06); }
    h3 { font-size: 15px; }
    h4, h5, h6 { font-size: 14px; }
    p { margin: 0 0 10px; }
    [align="center"] { text-align: center; }
    [align="right"] { text-align: right; }
    center { display: block; text-align: center; }
    a { color: #5EB3E4; text-decoration: none; }
    a:hover { text-decoration: underline; }
    img { max-width: 100%; height: auto; vertical-align: middle; border-radius: 4px; }
    p[align="center"] img, a img { display: inline-block; margin: 2px 3px; border-radius: 3px; }
    hr { border: 0; height: 1px; background: rgba(255, 255, 255, 0.12); margin: 16px 0; }
    blockquote {
      margin: 10px 0; padding: 2px 0 2px 12px;
      border-left: 3px solid rgba(255, 255, 255, 0.22);
      color: rgba(255, 255, 255, 0.72);
    }
    blockquote > :last-child { margin-bottom: 0; }
    ul, ol { margin: 8px 0 10px; padding-left: 22px; }
    li { margin: 3px 0; }
    li.task-item { list-style: none; margin-left: -18px; }
    li.task-item input { margin-right: 6px; vertical-align: middle; }
    code {
      font: 12.5px/1.5 "SF Mono", ui-monospace, Menlo, monospace;
      background: rgba(255, 255, 255, 0.08);
      padding: 1.5px 5px; border-radius: 4px;
      color: rgba(255, 255, 255, 0.92);
    }
    pre {
      margin: 10px 0; padding: 11px 13px; overflow-x: auto;
      background: rgba(0, 0, 0, 0.34);
      border: 1px solid rgba(255, 255, 255, 0.08);
      border-radius: 8px;
    }
    pre code {
      display: block; padding: 0; background: transparent;
      font: 12px/1.6 "SF Mono", ui-monospace, Menlo, monospace;
      color: rgba(255, 255, 255, 0.88);
    }
    kbd {
      font: 11.5px/1.4 "SF Mono", ui-monospace, Menlo, monospace;
      padding: 1px 5px; border-radius: 4px;
      background: rgba(255, 255, 255, 0.08);
      border: 1px solid rgba(255, 255, 255, 0.18);
    }
    table {
      width: 100%; border-collapse: collapse; margin: 12px 0;
      font-size: 13px;
    }
    th, td {
      padding: 7px 10px; text-align: left;
      border: 1px solid rgba(255, 255, 255, 0.1);
    }
    th { background: rgba(255, 255, 255, 0.05); font-weight: 600; color: rgba(255, 255, 255, 0.94); }
    td[align="center"], th[align="center"] { text-align: center; }
    td[align="right"], th[align="right"] { text-align: right; }
    details {
      margin: 10px 0; padding: 8px 12px;
      background: rgba(255, 255, 255, 0.03);
      border: 1px solid rgba(255, 255, 255, 0.1);
      border-radius: 8px;
    }
    summary { cursor: pointer; font-weight: 500; color: rgba(255, 255, 255, 0.92); }
    details[open] > summary { margin-bottom: 8px; }
    .hljs { display: block; padding: 0; background: transparent; color: inherit; }
    .hljs-comment, .hljs-quote { color: rgba(255, 255, 255, 0.5); }
    .hljs-keyword, .hljs-literal, .hljs-variable.language_, .hljs-selector-pseudo { color: #C5B4E3; }
    .hljs-string, .hljs-regexp, .hljs-char.escape_, .hljs-symbol, .hljs-addition { color: #A2D9AE; }
    .hljs-title, .hljs-title.class_, .hljs-title.function_, .hljs-type, .hljs-built_in,
    .hljs-section, .hljs-name, .hljs-selector-tag, .hljs-selector-class, .hljs-selector-id { color: #5EB3E4; }
    .hljs-number, .hljs-meta, .hljs-attr, .hljs-attribute, .hljs-bullet { color: #FFB990; }
    .hljs-meta .hljs-string { color: #A2D9AE; }
    .hljs-deletion { color: #FF5A5F; }
    .hljs-link { color: #5EB3E4; text-decoration: underline; }
    .hljs-emphasis { font-style: italic; }
    .hljs-strong { font-weight: 600; }
    mark.wai-find-hit { background: rgba(255, 200, 70, 0.28); color: inherit; border-radius: 2px; }
    mark.wai-find-hit.wai-find-active { background: rgba(255, 196, 52, 0.85); color: #141414; }
    """
}
