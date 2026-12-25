import AppKit

/// 引用可以连续追加。两条以上在输入框内滚动，给正文和消息历史留出空间。
@MainActor
final class ComposerQuotesView: NSScrollView {
    weak var surface: SurfaceState?
    private let list = FlippedNSView()
    private static let pitch: CGFloat = 54
    private var revealLast = false
    var height: CGFloat { max(0, min(2, CGFloat(list.subviews.count)) * Self.pitch - 4) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        scrollerStyle = .overlay
        autohidesScrollers = true
        documentView = list
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ quotes: [ReplyQuote]) {
        revealLast = quotes.count > list.subviews.count
        list.subviews = quotes.enumerated().map { index, quote in
            ComposerQuoteRow(quote: quote, number: index + 1, surface: surface)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = contentSize.width
        let count = list.subviews.count
        list.frame.size = CGSize(width: width, height: max(0, CGFloat(count) * Self.pitch - 4))
        for (index, row) in list.subviews.enumerated() {
            row.frame = NSRect(x: 0, y: CGFloat(index) * Self.pitch, width: width, height: Self.pitch - 4)
        }
        if revealLast, bounds.height > 0 {
            revealLast = false
            if let last = list.subviews.last { list.scrollToVisible(last.frame) }
        }
    }
}

@MainActor
private final class ComposerQuoteRow: FlippedNSView, NSTextFieldDelegate {
    private let title = NSTextField(labelWithString: "")
    private let note = NSTextField()
    private let remove = WaiIconButton(symbol: "xmark", help: "移除引用", pointSize: 10, side: 22)
    private let source = WaiIconButton(symbol: "link", help: "附带来源", pointSize: 12, side: 22)
    private let number: Int
    private let thumbnail: AttachmentThumbNSView?
    private let id: ReplyQuote.ID
    private weak var surface: SurfaceState?

    init(quote: ReplyQuote, number: Int, surface: SurfaceState?) {
        id = quote.id
        self.number = number
        self.surface = surface
        thumbnail = quote.image.map { AttachmentThumbNSView(url: $0) }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        if let thumbnail { addSubview(thumbnail) }
        title.font = .systemFont(ofSize: 12)
        title.textColor = RightPanelNSInk.secondaryText
        title.configureSingleLine(truncation: .byTruncatingTail)
        source.isHidden = quote.source.isEmpty
        source.action = { [weak self] in self?.toggleSource() }
        addSubview(source)
        configureTitle(quote)
        addSubview(title)
        note.isBordered = false
        note.drawsBackground = false
        note.font = .systemFont(ofSize: 13)
        note.textColor = RightPanelNSInk.text
        note.placeholderString = "添加注释（可选）"
        note.setAccessibilityLabel("引用 \(number) 的注释")
        note.stringValue = quote.note
        note.cell?.isScrollable = true
        note.delegate = self
        addSubview(note)
        remove.action = { [weak surface, id] in surface?.removeQuote(id: id) }
        addSubview(remove)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func configureTitle(_ quote: ReplyQuote) {
        title.stringValue = "\(number) · " + quote.content.split(whereSeparator: \.isNewline).joined(separator: " ")
        title.toolTip = quote.content
        source.isActive = quote.includesSource
        source.helpText = (quote.includesSource ? "移除来源 · " : "附带来源 · ") + quote.source
    }

    private func toggleSource() {
        guard let surface, let index = surface.replyQuotes.firstIndex(where: { $0.id == id }) else { return }
        surface.replyQuotes[index].includesSource.toggle()
        configureTitle(surface.replyQuotes[index])
    }

    override func layout() {
        super.layout()
        thumbnail?.frame.origin = NSPoint(x: 10, y: 9)
        let x = (thumbnail?.frame.maxX ?? 0) + 10
        let width = max(0, bounds.width - x - (source.isHidden ? 36 : 60))
        title.frame = NSRect(x: x, y: 5, width: width, height: 17)
        note.frame = NSRect(x: x, y: 25, width: width, height: 20)
        source.frame.origin = NSPoint(x: bounds.width - 54, y: 5)
        remove.frame.origin = NSPoint(x: bounds.width - 30, y: 5)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let surface, let index = surface.replyQuotes.firstIndex(where: { $0.id == id }) else { return }
        surface.replyQuotes[index].note = note.stringValue
    }
}
