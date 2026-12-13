import AppKit

/// 独立窗口中的只读单轮内容纯 AppKit 视图：直接复用 `TranscriptMessageRowNSView` 渲染用户输入与模型输出。
@MainActor
final class TurnViewerNSView: FlippedNSView {
    private let headerView = FlippedNSView()
    private let logoView = PixelLogoNSView(state: .idle, size: 20)
    private let titleLabel = NSTextField(labelWithString: "本轮对话")
    private let subLabel = NSTextField(labelWithString: "仅显示本轮输入与输出")
    private let hairline = WaiHairlineView(color: NSColor.white.withAlphaComponent(0.08))
    private let hairlineTheme = ThemeSlotNSView(slotID: .windowHeaderHairline)
    private let leftFiligree = ThemeSlotNSView(slotID: .viewerHeaderAndMargins)
    private let rightFiligree = ThemeSlotNSView(slotID: .viewerHeaderAndMargins)

    private let scrollView = NSScrollView()
    private let documentView = FlippedNSView()
    private let actionBridge = TranscriptActionBridge()
    private var sections: [(label: NSTextField, row: TranscriptMessageRowNSView)] = []
    private var lastScrollWidth: CGFloat = 0
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    init(turn: TranscriptTurn) {
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = StepViewerNSView.backgroundColor.cgColor

        addSubview(headerView)
        headerView.addSubview(logoView)

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        titleLabel.configureSingleLine()
        headerView.addSubview(titleLabel)

        subLabel.font = .systemFont(ofSize: 11)
        subLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        subLabel.configureSingleLine()
        headerView.addSubview(subLabel)

        addSubview(hairline)
        addSubview(hairlineTheme)

        rightFiligree.mirrorsHorizontally = true
        addSubview(leftFiligree)
        addSubview(rightFiligree)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = documentView
        addSubview(scrollView)

        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
        configure(turn: turn)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        hairlineTheme.applyTheme()
        hairline.isHidden = !hairlineTheme.isHidden
    }

    func configure(turn: TranscriptTurn) {
        sections.forEach {
            $0.label.removeFromSuperview()
            $0.row.removeFromSuperview()
        }
        sections.removeAll()

        let env = TranscriptRowEnvSnapshot(typography: .island)

        if let userMsg = turn.userMessage {
            addSection(title: "你", message: userMsg, env: env)
        }
        if let assistantMsg = turn.assistantMessage {
            addSection(title: "WAI", message: assistantMsg, env: env)
        }

        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        lastScrollWidth = 0
        needsLayout = true
    }

    private func addSection(title: String, message: ChatMessage, env: TranscriptRowEnvSnapshot) {
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 11, weight: .semibold)
        lbl.textColor = NSColor.white.withAlphaComponent(0.42)
        lbl.configureSingleLine()

        let row = TranscriptMessageRowNSView(
            slotID: message.id,
            message: message,
            turn: nil,
            dividerDate: nil,
            envSnapshot: env,
            actionBridge: actionBridge,
            showsActions: false
        ) { [weak self] _, _ in
            self?.relayoutDocument()
        }
        documentView.addSubview(lbl)
        documentView.addSubview(row)
        sections.append((lbl, row))
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        headerView.frame = NSRect(x: 0, y: 0, width: w, height: 52)
        let hlFrame = NSRect(x: 0, y: 52, width: w, height: 1)
        hairline.frame = hlFrame
        if hairlineTheme.frame != hlFrame {
            hairlineTheme.frame = hlFrame
            hairlineTheme.needsDisplay = true
        }

        let bodyH = max(0, h - 53)
        let colW = min(820, max(40, w - 56))
        let gutter = max(0, (w - colW) / 2)
        let effectiveGutter: CGFloat = gutter >= 72 ? gutter : 0
        leftFiligree.currentGutter = effectiveGutter
        rightFiligree.currentGutter = effectiveGutter
        leftFiligree.frame = NSRect(x: 0, y: 53, width: min(130, w), height: bodyH)
        rightFiligree.frame = NSRect(x: max(0, w - 130), y: 53, width: min(130, w), height: bodyH)

        logoView.frame = NSRect(x: 82, y: floor((52 - 20) / 2), width: 20, height: 20)
        let titleX: CGFloat = 82 + 20 + 9
        let titleW = max(20, w - 24 - titleX)
        let th = titleLabel.fittedHeight
        let sh = subLabel.fittedHeight
        let stackY = floor((52 - (th + 1 + sh)) / 2)
        titleLabel.frame = NSRect(x: titleX, y: stackY, width: titleW, height: th)
        subLabel.frame = NSRect(x: titleX, y: stackY + th + 1, width: titleW, height: sh)

        scrollView.frame = NSRect(x: 0, y: 53, width: w, height: max(0, h - 53))
        let sw = max(1, scrollView.contentSize.width)
        if abs(sw - lastScrollWidth) > 0.5 || documentView.frame.height < 1 {
            lastScrollWidth = sw
            relayoutDocument()
        }
    }

    private func relayoutDocument() {
        let width = max(1, scrollView.contentSize.width)
        let colW = min(820, max(40, width - 56))
        let colX = floor((width - colW) / 2)
        var y: CGFloat = 24
        for (i, sec) in sections.enumerated() {
            if i > 0 { y += 24 }
            let lh = sec.label.fittedHeight
            sec.label.frame = NSRect(x: colX, y: y, width: colW, height: lh)
            y += lh + 8
            let rh = sec.row.measureHeight(width: colW)
            sec.row.frame = NSRect(x: colX, y: y, width: colW, height: rh)
            y += rh
        }
        documentView.frame = NSRect(x: 0, y: 0, width: width, height: max(scrollView.contentSize.height, y + 24))
    }
}

/// `TurnViewerNSView` 的纯 AppKit 视图控制器，供 `TurnViewerWindowController` 直接托管。
@MainActor
final class TurnViewerViewController: NSViewController {
    let viewerView: TurnViewerNSView

    init(turn: TranscriptTurn) {
        self.viewerView = TurnViewerNSView(turn: turn)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = viewerView
    }
}
