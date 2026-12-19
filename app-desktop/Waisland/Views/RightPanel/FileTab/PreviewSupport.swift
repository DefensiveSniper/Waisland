import AppKit
import Combine
import WebKit

/// 预览页内查找与文本选区回复的共享桥接（注入 `.defaultClient` 隔离世界，不受页面 `script-src 'none'` 限制）。
enum PreviewWebBridge {
    static let selectionChannel = "waiSelection"

    static func parseAnchor(_ body: Any) -> PageReply.Anchor? {
        guard let dict = body as? [String: Any],
              let selection = dict["selection"] as? [String: Any],
              let text = selection["text"] as? String, !text.isEmpty,
              let first = selectionRect(selection["first"]),
              let last = selectionRect(selection["last"]) else { return nil }
        let target: PageReply.Target = (selection["label"] as? String).map { .range(label: $0, text: text) }
            ?? .text(text)
        return PageReply.Anchor(target: target, first: first, last: last)
    }

    static func selectionRect(_ value: Any?) -> CGRect? {
        guard let box = value as? [String: Any],
              let x = box["x"] as? Double, let y = box["y"] as? Double,
              let width = box["width"] as? Double, let height = box["height"] as? Double else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    static func userScript(includeSelection: Bool, codeLines: Bool = false) -> WKUserScript {
        let source = """
        (function() {
          if (window.__waiPreviewBridgeInstalled) return;
          window.__waiPreviewBridgeInstalled = true;

          var INCLUDE_SELECTION = \(includeSelection ? "true" : "false");
          var CODE_LINES = \(codeLines ? "true" : "false");
          var HIT_CLASS = 'wai-find-hit';
          var ACTIVE_CLASS = 'wai-find-active';
          var hits = [];
          var activeIndex = -1;

          function ensureFindStyle() {
            if (document.getElementById('__wai-find-style')) return;
            try {
              var style = document.createElement('style');
              style.id = '__wai-find-style';
              style.textContent =
                'mark.' + HIT_CLASS + '{background:rgba(255,200,70,0.28);color:inherit;border-radius:2px;}' +
                'mark.' + HIT_CLASS + '.' + ACTIVE_CLASS + '{background:rgba(255,196,52,0.85);color:#141414;}';
              (document.head || document.documentElement).appendChild(style);
            } catch (_) {}
          }

          function clearHits() {
            for (var i = 0; i < hits.length; i++) {
              var mark = hits[i];
              var parent = mark.parentNode;
              if (!parent) continue;
              while (mark.firstChild) parent.insertBefore(mark.firstChild, mark);
              parent.removeChild(mark);
              parent.normalize();
            }
            hits = [];
            activeIndex = -1;
          }

          function isIgnoredNode(node) {
            var el = node.parentElement;
            if (!el) return true;
            if (el.closest('script, style, noscript, .gutter, .sheet-tabs, #status')) return true;
            var style = window.getComputedStyle(el);
            return style.display === 'none' || style.visibility === 'hidden';
          }

          function search(query) {
            clearHits();
            if (!query) return { count: 0, index: 0 };
            ensureFindStyle();
            var needle = String(query).toLowerCase();
            var len = needle.length;
            var root = document.body;
            if (!root) return { count: 0, index: 0 };

            var textNodes = [];
            var walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
            while (walker.nextNode()) {
              var n = walker.currentNode;
              if (!n.data || n.data.length < len || isIgnoredNode(n)) continue;
              if (n.data.toLowerCase().indexOf(needle) !== -1) textNodes.push(n);
            }

            var MAX_HITS = 2000;
            for (var t = 0; t < textNodes.length && hits.length < MAX_HITS; t++) {
              var node = textNodes[t];
              var lower = node.data.toLowerCase();
              var offset = 0;
              var positions = [];
              while (positions.length + hits.length < MAX_HITS) {
                var idx = lower.indexOf(needle, offset);
                if (idx === -1) break;
                positions.push(idx);
                offset = idx + len;
              }
              if (!positions.length) continue;
              var frag = document.createDocumentFragment();
              var cursor = 0;
              var raw = node.data;
              for (var p = 0; p < positions.length; p++) {
                var pos = positions[p];
                if (pos > cursor) frag.appendChild(document.createTextNode(raw.slice(cursor, pos)));
                var mark = document.createElement('mark');
                mark.className = HIT_CLASS;
                mark.textContent = raw.slice(pos, pos + len);
                frag.appendChild(mark);
                hits.push(mark);
                cursor = pos + len;
              }
              if (cursor < raw.length) frag.appendChild(document.createTextNode(raw.slice(cursor)));
              if (node.parentNode) node.parentNode.replaceChild(frag, node);
            }

            if (!hits.length) return { count: 0, index: 0 };
            var chosen = 0;
            for (var i = 0; i < hits.length; i++) {
              var r = hits[i].getBoundingClientRect();
              if (r.bottom >= 0 && r.top <= window.innerHeight) { chosen = i; break; }
              if (r.top > 0) { chosen = i; break; }
            }
            activate(chosen);
            return { count: hits.length, index: activeIndex + 1 };
          }

          function activate(index) {
            if (!hits.length) { activeIndex = -1; return; }
            if (activeIndex >= 0 && hits[activeIndex]) hits[activeIndex].classList.remove(ACTIVE_CLASS);
            activeIndex = ((index % hits.length) + hits.length) % hits.length;
            var el = hits[activeIndex];
            el.classList.add(ACTIVE_CLASS);
            el.scrollIntoView({ block: 'center', inline: 'nearest' });
          }

          function step(delta) {
            if (!hits.length) return { count: 0, index: 0 };
            activate(activeIndex + delta);
            return { count: hits.length, index: activeIndex + 1 };
          }

          function selectedText() {
            var sel = window.getSelection();
            if (!sel || sel.isCollapsed) return '';
            var text = sel.toString().replace(/\\u200B/g, '').trim();
            if (!text || text.indexOf('\\n') !== -1 || text.length > 120) return '';
            return text;
          }

          window.__waiFind = { search: search, step: step, clear: clearHits, selectedText: selectedText };
          window.__waiClearSelection = function() {
            var sel = window.getSelection();
            if (sel) sel.removeAllRanges();
          };

          if (INCLUDE_SELECTION) {
            var post = function(payload) {
              try { window.webkit.messageHandlers.\(selectionChannel).postMessage(payload); } catch (_) {}
            };
            var box = function(r) { return { x: r.left, y: r.top, width: r.width, height: r.height }; };
            var lineNumberOf = function(node) {
              var el = node && (node.nodeType === 1 ? node : node.parentElement);
              var line = el && el.closest && el.closest('.line[data-line]');
              return line ? Number(line.dataset.line) : null;
            };
            var reportSelection = function() {
              var sel = window.getSelection();
              if (!sel || sel.isCollapsed || !sel.rangeCount) {
                post({ selection: null });
                return;
              }
              var text = sel.toString().replace(/\\u200B/g, '').trim();
              var range = sel.getRangeAt(0);
              var rects = Array.prototype.slice.call(range.getClientRects()).filter(function(r) {
                return r.width > 0 && r.height > 0;
              });
              if (!text || !rects.length) {
                post({ selection: null });
                return;
              }
              var payload = { text: text, first: box(rects[0]), last: box(rects[rects.length - 1]) };
              if (CODE_LINES) {
                var a = lineNumberOf(range.startContainer);
                var b = lineNumberOf(range.endContainer);
                if (a && b) {
                  var lo = Math.min(a, b), hi = Math.max(a, b);
                  payload.label = lo === hi ? ('第 ' + lo + ' 行') : ('第 ' + lo + '–' + hi + ' 行');
                }
              }
              post({ selection: payload });
            };
            var scrollFrame = 0;
            window.addEventListener('scroll', function() {
              if (scrollFrame) return;
              scrollFrame = requestAnimationFrame(function() { scrollFrame = 0; reportSelection(); });
            }, { passive: true, capture: true });
            document.addEventListener('mouseup', function() { setTimeout(reportSelection, 0); });
            document.addEventListener('keyup', function(e) { if (e.shiftKey || e.key === 'Shift') reportSelection(); });
            document.addEventListener('selectionchange', function() {
              var sel = window.getSelection();
              if (!sel || sel.isCollapsed) post({ selection: null });
            });
          }
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentEnd,
                            forMainFrameOnly: true, in: .defaultClient)
    }
}

// MARK: - 预览内查找状态与纯 AppKit 查找条

@MainActor
final class PreviewFindState: ObservableObject {
    @Published var isOpen = false
    @Published var query = ""
    @Published private(set) var matchCount = 0
    @Published private(set) var activeIndex = 0
    @Published private(set) var focusToken = 0

    weak var webView: WKWebView?
    private var searchGeneration = 0

    func attach(_ webView: WKWebView) {
        self.webView = webView
        if isOpen, !query.isEmpty {
            runSearch(query)
        }
    }

    func open() {
        isOpen = true
        focusToken += 1
        guard let webView else { return }
        webView.callAsyncJavaScript("return window.__waiFind ? window.__waiFind.selectedText() : '';",
                                    in: nil, in: .defaultClient) { [weak self] result in
            Task { @MainActor in
                guard let self, self.isOpen else { return }
                if case .success(let value) = result, let picked = value as? String, !picked.isEmpty {
                    self.query = picked
                    self.focusToken += 1
                    self.runSearch(picked)
                } else if !self.query.isEmpty {
                    self.runSearch(self.query)
                }
            }
        }
    }

    func updateQuery(_ next: String) {
        query = next
        runSearch(next)
    }

    func step(_ delta: Int) {
        guard isOpen, matchCount > 0, let webView else { return }
        webView.callAsyncJavaScript("return window.__waiFind ? window.__waiFind.step(delta) : null;",
                                    arguments: ["delta": delta], in: nil, in: .defaultClient) { [weak self] result in
            Task { @MainActor in
                guard let self, case .success(let value) = result else { return }
                self.applyMatchResult(value)
            }
        }
    }

    func close() {
        searchGeneration += 1
        isOpen = false
        matchCount = 0
        activeIndex = 0
        clearHighlights()
    }

    func clearHighlights() {
        webView?.callAsyncJavaScript("if (window.__waiFind) window.__waiFind.clear();",
                                     in: nil, in: .defaultClient, completionHandler: nil)
    }

    private func runSearch(_ text: String) {
        searchGeneration += 1
        let gen = searchGeneration
        guard !text.isEmpty else {
            matchCount = 0
            activeIndex = 0
            clearHighlights()
            return
        }
        guard let webView else {
            matchCount = 0
            activeIndex = 0
            return
        }
        webView.callAsyncJavaScript("return window.__waiFind ? window.__waiFind.search(q) : null;",
                                    arguments: ["q": text], in: nil, in: .defaultClient) { [weak self] result in
            Task { @MainActor in
                guard let self, self.searchGeneration == gen else { return }
                if case .success(let value) = result {
                    self.applyMatchResult(value)
                }
            }
        }
    }

    private func applyMatchResult(_ value: Any?) {
        guard let dict = value as? [String: Any] else { return }
        matchCount = (dict["count"] as? NSNumber)?.intValue ?? 0
        activeIndex = (dict["index"] as? NSNumber)?.intValue ?? 0
    }
}

/// 纯 AppKit 预览页顶部查找条（34pt 高，胶囊搜索框 + 计数 + 上/下匹配 + 完成）。
@MainActor
final class PreviewFindBarNSView: FlippedNSView, NSTextFieldDelegate {
    static let height: CGFloat = 34

    let state: PreviewFindState
    private let searchCapsule = FlippedNSView()
    private let glassIcon = NSImageView()
    private let field = NSTextField(string: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let clearButton = FindClearButton()

    private let stepContainer = FlippedNSView()
    private let prevButton = FindStepButton(symbol: "chevron.left", help: "上一个匹配 ⇧⌘G")
    private let stepDivider = WaiHairlineView(color: RightPanelNSInk.fieldBorder)
    private let nextButton = FindStepButton(symbol: "chevron.right", help: "下一个匹配 ⌘G")

    private let doneButton = WaiOutlineButton(title: "完成", height: 24, cornerRadius: 6,
                                              restFillAlpha: 0.08, hoverFillAlpha: 0.14, pressFillAlpha: 0.20)
    private let bottomHairline = WaiHairlineView(color: RightPanelNSInk.hairline)

    private var focused = false
    private var lastFocusToken = -1
    private var cancellables: Set<AnyCancellable> = []

    init(state: PreviewFindState) {
        self.state = state
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = RightPanelNSInk.findBarBg.cgColor

        searchCapsule.wantsLayer = true
        searchCapsule.clipsToBounds = true
        searchCapsule.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        searchCapsule.layer?.cornerRadius = 12
        searchCapsule.layer?.borderWidth = 1
        searchCapsule.layer?.borderColor = RightPanelNSInk.fieldBorder.cgColor
        addSubview(searchCapsule)

        glassIcon.image = waiSymbolImage("magnifyingglass", pointSize: 11.5, weight: .medium)
        glassIcon.contentTintColor = RightPanelNSInk.tertiaryText
        glassIcon.imageScaling = .scaleNone
        glassIcon.imageAlignment = .alignCenter
        searchCapsule.addSubview(glassIcon)

        field.placeholderString = "查找"
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.textColor = NSColor.white.withAlphaComponent(0.92)
        field.usesSingleLineMode = true
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        searchCapsule.addSubview(field)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.alignment = .right
        countLabel.configureSingleLine(truncation: .byClipping)
        searchCapsule.addSubview(countLabel)

        clearButton.action = { [weak state] in state?.updateQuery("") }
        searchCapsule.addSubview(clearButton)

        stepContainer.wantsLayer = true
        stepContainer.clipsToBounds = true
        stepContainer.layer?.cornerRadius = 6
        stepContainer.layer?.cornerCurve = .continuous
        stepContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        stepContainer.layer?.borderWidth = 1
        stepContainer.layer?.borderColor = RightPanelNSInk.fieldBorder.cgColor
        prevButton.action = { [weak state] in state?.step(-1) }
        nextButton.action = { [weak state] in state?.step(1) }
        stepContainer.addSubview(prevButton)
        stepContainer.addSubview(stepDivider)
        stepContainer.addSubview(nextButton)
        addSubview(stepContainer)

        doneButton.action = { [weak state] in state?.close() }
        addSubview(doneButton)
        addSubview(bottomHairline)

        bindState()
        syncFromState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func bindState() {
        state.$query
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncFromState() }
            .store(in: &cancellables)
        state.$matchCount
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncFromState() }
            .store(in: &cancellables)
        state.$activeIndex
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncFromState() }
            .store(in: &cancellables)
        state.$focusToken
            .receive(on: DispatchQueue.main)
            .sink { [weak self] token in self?.focusFieldIfNeeded(token: token) }
            .store(in: &cancellables)
    }

    private func syncFromState() {
        if field.stringValue != state.query,
           field.currentEditor() == nil || field.currentEditor()?.string != state.query {
            field.stringValue = state.query
        }
        let hasQuery = !state.query.isEmpty
        clearButton.isHidden = !hasQuery
        if hasQuery {
            countLabel.stringValue = state.matchCount == 0 ? "0" : "\(state.activeIndex) / \(state.matchCount)"
            countLabel.textColor = state.matchCount == 0 ? RightPanelNSInk.tertiaryText : RightPanelNSInk.secondaryText
            countLabel.isHidden = false
        } else {
            countLabel.stringValue = ""
            countLabel.isHidden = true
        }
        let canStep = state.matchCount > 0
        prevButton.isEnabled = canStep
        nextButton.isEnabled = canStep
        needsLayout = true
    }

    func focusFieldIfNeeded(token: Int) {
        guard token != lastFocusToken else { return }
        lastFocusToken = token
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isHidden, let window = self.window else { return }
            window.makeFirstResponder(self.field)
            self.field.currentEditor()?.selectAll(nil)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && !isHidden {
            focusFieldIfNeeded(token: state.focusToken)
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let cy = floor((h - 24) / 2)

        let doneW = doneButton.intrinsicContentSize.width
        let doneX = w - 10 - doneW
        doneButton.frame = NSRect(x: doneX, y: cy, width: doneW, height: 24)

        let stepW: CGFloat = 26 + 1 + 26
        let stepX = doneX - 8 - stepW
        stepContainer.frame = NSRect(x: stepX, y: cy, width: stepW, height: 24)
        prevButton.frame = NSRect(x: 0, y: 0, width: 26, height: 24)
        stepDivider.frame = NSRect(x: 26, y: 5, width: 1, height: 14)
        nextButton.frame = NSRect(x: 27, y: 0, width: 26, height: 24)

        let capW = max(60, stepX - 8 - 10)
        searchCapsule.frame = NSRect(x: 10, y: cy, width: capW, height: 24)
        glassIcon.frame = NSRect(x: 9, y: 4, width: 14, height: 16)

        var rightEdge = capW - 9
        if !clearButton.isHidden {
            clearButton.frame = NSRect(x: rightEdge - 14, y: 5, width: 14, height: 14)
            rightEdge -= 14 + 6
        }
        if !countLabel.isHidden {
            let countW = countLabel.fittedWidth
            let countH = countLabel.fittedHeight
            countLabel.frame = NSRect(x: rightEdge - countW, y: floor((24 - countH) / 2), width: countW, height: countH)
            rightEdge -= countW + 6
        }
        let fieldX: CGFloat = 9 + 14 + 6
        let fieldH = min(22, field.fittedHeight)
        field.frame = NSRect(x: fieldX, y: floor((24 - fieldH) / 2), width: max(10, rightEdge - fieldX), height: fieldH)

        bottomHairline.frame = NSRect(x: 0, y: h - 1, width: w, height: 1)
    }

    private func updateFocusBorder() {
        searchCapsule.layer?.borderWidth = focused ? 1.5 : 1
        searchCapsule.layer?.borderColor = (focused
            ? RightPanelNSInk.code.withAlphaComponent(0.85)
            : RightPanelNSInk.fieldBorder).cgColor
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        focused = true
        updateFocusBorder()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        focused = false
        updateFocusBorder()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let editor = obj.userInfo?["NSFieldEditor"] as? NSTextView else { return }
        state.updateQuery(editor.string)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                state.step(-1)
            } else {
                state.step(1)
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            state.close()
            return true
        default:
            return false
        }
    }
}

private final class FindClearButton: FlippedNSView {
    var action: (() -> Void)?
    private let icon = NSImageView()
    private let tooltipToken = UUID()
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        icon.image = waiSymbolImage("xmark.circle.fill", pointSize: 12, weight: .regular)
        icon.contentTintColor = RightPanelNSInk.tertiaryText
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() { super.layout(); icon.frame = bounds }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        WaiTooltip.shared.schedule(token: tooltipToken, text: "清空") { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) { WaiTooltip.shared.cancel(token: tooltipToken) }
    override func mouseDown(with event: NSEvent) { WaiTooltip.shared.cancel(token: tooltipToken) }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
}

private final class FindStepButton: FlippedNSView {
    var action: (() -> Void)?
    var isEnabled = false {
        didSet { if !isEnabled { hovering = false; pressed = false }; updateAppearance() }
    }

    private let icon = NSImageView()
    private let helpText: String
    private let tooltipToken = UUID()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    init(symbol: String, help: String) {
        self.helpText = help
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        icon.image = waiSymbolImage(symbol, pointSize: 10.5, weight: .semibold)
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() { super.layout(); icon.frame = bounds }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if isEnabled { hovering = true; updateAppearance() }
        WaiTooltip.shared.schedule(token: tooltipToken, text: helpText) { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateAppearance()
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        WaiTooltip.shared.cancel(token: tooltipToken)
        pressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside
        pressed = false
        hovering = inside
        updateAppearance()
        if fire { action?() }
    }

    private func updateAppearance() {
        icon.contentTintColor = isEnabled ? RightPanelNSInk.text : RightPanelNSInk.disabledIcon
        let alpha: CGFloat = !isEnabled ? 0 : pressed ? 0.14 : hovering ? 0.08 : 0
        layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
    }
}
