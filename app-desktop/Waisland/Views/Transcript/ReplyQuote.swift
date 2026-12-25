import AppKit
import SwiftUI

/// 选中会话里的文字后「引用」:引用的格式、选区上方的浮动按钮、输入框上的引用条、气泡里的引用块。
///
/// 发出去的是普通 Markdown 引用 —— 引用逐行加「> 」,空一行接正文。模型读得懂;
/// 气泡按同一格式拆回「引用 + 正文」,历史会话从记录里还原也是同一串,不用另存字段。
struct ReplyQuote: Identifiable, Equatable {
    let id = UUID()
    let text: String
    var note = ""
    var image: URL?
    var source = ""
    var label = ""
    var includesSource = true

    var content: String {
        let location = [includesSource ? source : "", label].filter { !$0.isEmpty }.joined(separator: " ")
        return [text, location].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// 框选图按引用顺序排在普通附件前，图号只对有图的引用递增。
    static func compose(_ quotes: [ReplyQuote], body: String) -> String {
        guard !quotes.isEmpty else { return body }
        var imageIndex = 0
        var blocks = quotes.enumerated().map { index, item in
            var title = quotes.count > 1 ? "引用 \(index + 1)" : ""
            if item.image != nil {
                imageIndex += 1
                title += title.isEmpty ? "附图 \(imageIndex)" : "（附图 \(imageIndex)）"
            }
            let note = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
            let quote = compose(quote: item.content, body: note)
            return (title.isEmpty ? "" : title + "\n") + quote.trimmingCharacters(in: .newlines)
        }
        if !body.isEmpty {
            let label = quotes.count > 1 || !quotes[0].note.isEmpty ? "补充说明\n" : ""
            blocks.append(label + body)
        }
        return blocks.joined(separator: "\n\n")
    }

    static func compose(quote: String, body: String) -> String {
        let quoted = quote.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> " + $0 }
            .joined(separator: "\n")
        return quoted + "\n\n" + body
    }

    /// 开头连续的「>」行、一个空行、再接正文 → (引用, 正文)。不是这个形状(或只有引用)返回 nil。
    static func split(_ text: String) -> (quote: String, body: String)? {
        guard text.hasPrefix(">") else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var quote: [String] = []
        var i = 0
        while i < lines.count, lines[i].hasPrefix(">") {
            var line = lines[i].dropFirst()
            if line.hasPrefix(" ") { line = line.dropFirst() }
            quote.append(String(line))
            i += 1
        }
        guard i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let body = lines[(i + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        return (quote.joined(separator: "\n"), body)
    }
}

// MARK: - 去处

private struct QuoteReplyTargetKey: EnvironmentKey {
    static let defaultValue: SurfaceState? = nil
}

extension EnvironmentValues {
    /// 会话正文里选中文字后「引用」交给谁;nil(岛、右侧预览、放大查看)时不弹按钮。
    var quoteReplyTarget: SurfaceState? {
        get { self[QuoteReplyTargetKey.self] }
        set { self[QuoteReplyTargetKey.self] = newValue }
    }
}

extension SelectableMarkdownTextView {
    var availableQuoteTranscript: TranscriptContainerNSView? {
        guard quoteReplyTarget != nil else { return nil }
        var ancestor = superview
        while let view = ancestor {
            if let transcript = view as? TranscriptContainerNSView {
                return transcript.isEditingSelection ? nil : transcript
            }
            ancestor = view.superview
        }
        return nil
    }
}

// MARK: - 选区上方的浮动按钮

/// 全应用同时只有一处选区,按钮也只有一个:挂在主窗口上的子窗口,不抢焦点,
/// 选区还在原处显示着。滚动、改窗口大小时跟着选区走,选区滚出可视区就隐去。
@MainActor
final class SelectionReplyPopup {
    static let shared = SelectionReplyPopup()

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private var panel: Panel?
    private weak var owner: SelectableMarkdownTextView?
    private var observers: [NSObjectProtocol] = []
    /// 按钮与选区之间的空隙
    private let gap: CGFloat = 6

    /// 选区定下来后调:选中了文字、且这段正文有回复去处就弹出(或挪到新位置);
    /// 这段正文的选区没了就收起。
    func refresh(for textView: SelectableMarkdownTextView) {
        guard let window = textView.window,
              window.firstResponder === textView, !Self.selectedText(in: textView).isEmpty,
              textView.availableQuoteTranscript != nil else {
            if owner === textView { hide() }
            return
        }
        if owner !== textView {
            hide()
            owner = textView
            observe(textView, window: window)
        }
        let panel = self.panel ?? makePanel()
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        position()
        panel.orderFront(nil)
    }

    /// 弹出中的按钮(离屏自检拿它的位置与样子)
    var shown: (frame: NSRect, view: NSView)? {
        guard let panel, panel.isVisible, owner != nil, let view = panel.contentView else { return nil }
        return (panel.frame, view)
    }

    /// 这段正文离开窗口、失焦时调
    func hide(ifOwnedBy textView: SelectableMarkdownTextView) {
        if owner === textView { hide() }
    }

    func hide() {
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        owner = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    /// 选中的正文(角标、装饰行剔除,与复制同一套)
    static func selectedText(in textView: SelectableMarkdownTextView) -> String {
        guard let storage = textView.textStorage else { return "" }
        return textView.selectedRanges
            .map { SelectableMarkdownTextView.plainText(from: storage, in: $0.rangeValue) }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makePanel() -> Panel {
        let button = ReplyPopupButton { [weak self] in self?.reply() }
        let panel = Panel(contentRect: NSRect(origin: .zero, size: button.intrinsicContentSize),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = button
        self.panel = panel
        return panel
    }

    private func observe(_ textView: SelectableMarkdownTextView, window: NSWindow) {
        let center = NotificationCenter.default
        let follow: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.position() }
        }
        let close: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
        if let clip = textView.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip,
                                                queue: .main, using: follow))
        }
        textView.postsFrameChangedNotifications = true
        observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: textView,
                                            queue: .main, using: follow))
        observers.append(center.addObserver(forName: NSWindow.didResizeNotification, object: window,
                                            queue: .main, using: follow))
        observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window,
                                            queue: .main, using: close))
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                            queue: .main, using: close))
    }

    private func selectionRects(in textView: SelectableMarkdownTextView) -> (first: NSRect, last: NSRect)? {
        let range = textView.selectedRange()
        guard range.length > 0 else { return nil }
        let first = textView.firstRect(forCharacterRange: range, actualRange: nil)
        let last = textView.firstRect(forCharacterRange: NSRange(location: NSMaxRange(range) - 1, length: 1),
                                      actualRange: nil)
        return (first, last)
    }

    private func position() {
        guard let textView = owner, let window = textView.window, let panel else { return }
        guard let (first, last) = selectionRects(in: textView) else { return hide() }
        let visible: NSRect = {
            if let clip = textView.enclosingScrollView?.contentView {
                return window.convertToScreen(clip.convert(clip.bounds, to: nil))
            }
            return window.convertToScreen(window.contentLayoutRect)
        }()
        let size = panel.frame.size
        var origin = NSPoint(x: first.midX - size.width / 2, y: first.maxY + gap)
        if origin.y + size.height > visible.maxY - 2 {
            origin.y = last.minY - gap - size.height
        }
        origin.x = min(max(origin.x, visible.minX + 6), visible.maxX - 6 - size.width)
        panel.setFrameOrigin(origin)
        // 选区整个滚出可视区:先隐去,滚回来再出现
        let onScreen = first.maxY > visible.minY && last.minY < visible.maxY
        panel.alphaValue = onScreen ? 1 : 0
    }

    func reply(from source: SelectableMarkdownTextView? = nil) {
        guard let textView = source ?? owner, let surface = textView.quoteReplyTarget,
              let window = textView.window, let (first, last) = selectionRects(in: textView),
              let transcript = textView.availableQuoteTranscript else { return hide() }
        let text = Self.selectedText(in: textView)
        hide()
        guard !text.isEmpty else { return }
        let overlay = transcript.selectionEditor(for: surface)
        let anchor = PageReply.Anchor(target: .text(text),
                                      first: overlay.convert(window.convertFromScreen(first), from: nil),
                                      last: overlay.convert(window.convertFromScreen(last), from: nil))
        textView.keepSelection(for: overlay.reply)
        overlay.reply.documentSelected(anchor)
        overlay.reply.open(target: PageReply.defaultTarget(surface), source: "")
    }
}

extension NSView {
    /// 窗口里的输入框(可编辑、显示着的那个)
    func firstEditableComposer() -> SubmittableTextView? {
        if let field = self as? SubmittableTextView, field.isEditable, !field.isHiddenOrHasHiddenAncestor {
            return field
        }
        for sub in subviews {
            if let found = sub.firstEditableComposer() { return found }
        }
        return nil
    }
}

/// 浮动按钮本身:自己画、自己跟踪悬停 —— 它所在的子窗口永远不成为 key,SwiftUI 的悬停与
/// 首次点击在这里都不可靠。
private final class ReplyPopupButton: NSView {
    private let action: () -> Void
    private var hovering = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }
    private let title = NSAttributedString(string: "引用", attributes: [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.92),
    ])
    private let icon: NSImage? = NSImage(systemSymbolName: "arrowshape.turn.up.left", accessibilityDescription: "引用")?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .white)))

    init(action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        setFrameSize(intrinsicContentSize)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: (14 + 5 + title.size().width + 22).rounded(.up), height: 28)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate,
                                                               .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    // 光标:所在子窗口不成为 key,系统不给它发 cursorUpdate,进来时的 I 形会一直留着。
    // 进入与移动时都自己设箭头(同输入框上方的档位面板)。
    override func mouseEntered(with event: NSEvent) {
        NSCursor.arrow.set()
        hovering = true
    }

    override func mouseMoved(with event: NSEvent) { NSCursor.arrow.set() }

    override func mouseExited(with event: NSEvent) {
        hovering = false
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }

    override func mouseDown(with event: NSEvent) {
        NSCursor.arrow.set()
        pressed = true
    }

    override func mouseUp(with event: NSEvent) {
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        NSColor(white: pressed ? 0.32 : hovering ? 0.27 : 0.2, alpha: 0.98).setFill()
        shape.fill()
        NSColor.white.withAlphaComponent(0.12).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        let titleSize = title.size()
        var x: CGFloat = 11
        if let icon {
            let side = icon.size
            icon.draw(in: NSRect(x: x, y: (bounds.height - side.height) / 2, width: side.width, height: side.height))
            x += 14 + 5
        }
        title.draw(at: NSPoint(x: x, y: (bounds.height - titleSize.height) / 2))
        window?.invalidateShadow()
    }
}

// MARK: - 输入框上方的引用条

/// 点了回复、还没发出去的引用:一行灰字(最多两行),右边可以去掉。
struct ReplyQuoteChip: View {
    let quote: String
    let onClear: () -> Void
    @State private var clearHovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.top, 2)
            Text(quote.split(whereSeparator: \.isNewline).joined(separator: " "))
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onClear) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(clearHovering ? 0.85 : 0.45))
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(.white.opacity(clearHovering ? 0.1 : 0)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { clearHovering = $0 }
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.white.opacity(0.06)))
    }
}
