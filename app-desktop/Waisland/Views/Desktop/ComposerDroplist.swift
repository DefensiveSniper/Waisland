import AppKit

// MARK: - 桌面端输入框浮层共用样式（「@」与「/」像素一致，随 .chatSlashAndSkeleton 主题联动）

@MainActor
final class ComposerDroplistSeparatorNSView: FlippedNSView {
    private let line = FlippedNSView()

    init(width: CGFloat, identifier: NSUserInterfaceItemIdentifier) {
        let rowW = max(1, width)
        super.init(frame: NSRect(x: 0, y: 0, width: rowW, height: ComposerDroplistStyle.separatorHeight))
        self.identifier = identifier
        line.wantsLayer = true
        line.autoresizingMask = [.width]
        line.frame = NSRect(x: 6, y: 5, width: max(1, rowW - 12), height: 0.5)
        addSubview(line)
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(palette: ComposerDroplistStyle.ResolvedPalette? = nil) {
        let p = palette ?? ComposerDroplistStyle.currentPalette()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        line.layer?.backgroundColor = p.separatorColor
        CATransaction.commit()
    }
}

@MainActor
enum ComposerDroplistStyle {
    struct ResolvedPalette {
        let isThemed: Bool
        let panelBackground: CGColor
        let panelBorder: CGColor
        let panelBorderWidth: CGFloat
        let separatorColor: CGColor
        let selectedFill: CGColor
        let selectedBorder: CGColor
        let selectedBorderWidth: CGFloat
        let hoverFill: CGColor
        let selectedIconTint: NSColor
        let windowBarSelected: CGColor
        let windowBarNormal: CGColor
    }

    static let backgroundColor = NSColor(srgbRed: 0x2C / 255, green: 0x2C / 255, blue: 0x2C / 255, alpha: 1)
    static let borderColor = NSColor.white.withAlphaComponent(0.12)
    static let hoverFill = NSColor.white.withAlphaComponent(0.07)
    static let borderWidth: CGFloat = 0.5
    static let cornerRadius: CGFloat = 10
    static let rowCornerRadius: CGFloat = 6
    static let rowHeight: CGFloat = 30
    static let labelHeight: CGFloat = 22
    static let separatorHeight: CGFloat = 11
    static let padding: CGFloat = 5
    static let maxHeight: CGFloat = 320

    static func currentPalette(store: ThemeStore? = nil) -> ResolvedPalette {
        let store = store ?? ThemeStore.shared
        let themed = store.active.slot(.chatSlashAndSkeleton) != nil
        guard themed else {
            return ResolvedPalette(
                isThemed: false,
                panelBackground: backgroundColor.cgColor,
                panelBorder: borderColor.cgColor,
                panelBorderWidth: borderWidth,
                separatorColor: borderColor.cgColor,
                selectedFill: DeskNSInk.highlight.cgColor,
                selectedBorder: NSColor.clear.cgColor,
                selectedBorderWidth: 0,
                hoverFill: hoverFill.cgColor,
                selectedIconTint: .white,
                windowBarSelected: NSColor.white.withAlphaComponent(0.5).cgColor,
                windowBarNormal: NSColor.white.withAlphaComponent(0.18).cgColor
            )
        }
        let tokens = store.active.tokens
        // 将主题 composerFill 合成到不透明深灰底，贴合输入卡色调且避免透出背后正文
        let base = Double(0x2C) / 255.0
        let fill = tokens.composerFill
        let bg = NSColor(
            srgbRed: fill.r * fill.a + base * (1 - fill.a),
            green: fill.g * fill.a + base * (1 - fill.a),
            blue: fill.b * fill.a + base * (1 - fill.a),
            alpha: 1
        )
        let sep = tokens.hairlineAccent.withAlpha(min(0.28, tokens.hairlineAccent.a))
        return ResolvedPalette(
            isThemed: true,
            panelBackground: bg.cgColor,
            panelBorder: tokens.userBubbleBorder.cgColor,
            panelBorderWidth: 1,
            separatorColor: sep.cgColor,
            selectedFill: tokens.accent.withAlpha(0.18).cgColor,
            selectedBorder: tokens.accent.withAlpha(0.36).cgColor,
            selectedBorderWidth: 0.5,
            hoverFill: tokens.accent.withAlpha(0.08).cgColor,
            selectedIconTint: tokens.accent.nsColor,
            windowBarSelected: tokens.accent.withAlpha(0.85).cgColor,
            windowBarNormal: tokens.accent.withAlpha(0.28).cgColor
        )
    }

    static func applyPanelChrome(to panelBox: NSView, palette: ResolvedPalette) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panelBox.layer?.backgroundColor = palette.panelBackground
        panelBox.layer?.borderColor = palette.panelBorder
        panelBox.layer?.borderWidth = palette.panelBorderWidth
        CATransaction.commit()
    }
}

/// 桌面输入框候选面板共用列表布局与选中项滚动。各面板负责分组、宽度和提交。
@MainActor
class ComposerDroplistPanel: FlippedNSView {
    private let panelBox = FlippedNSView()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    var selection = 0
    var hoveredItemIndex: Int?
    var itemRows: [(row: Int, followsHeader: Bool)] = []
    private var pendingScrollToSelection = false
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    var onLayoutChanged: (() -> Void)?

    func configurePanel(columnID: String, owner: NSTableViewDataSource & NSTableViewDelegate) {
        wantsLayer = true
        clipsToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.45
        layer?.shadowRadius = 16
        layer?.shadowOffset = CGSize(width: 0, height: -6)

        panelBox.wantsLayer = true
        panelBox.clipsToBounds = true
        panelBox.layer?.cornerRadius = ComposerDroplistStyle.cornerRadius
        panelBox.layer?.cornerCurve = .continuous

        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.scrollerStyle = .overlay

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(columnID))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = .zero
        tableView.style = .plain
        tableView.usesAutomaticRowHeights = false
        tableView.selectionHighlightStyle = .none
        tableView.focusRingType = .none
        tableView.refusesFirstResponder = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        scrollView.documentView = tableView
        panelBox.addSubview(scrollView)
        addSubview(panelBox)
        tableView.dataSource = owner
        tableView.delegate = owner
        isHidden = true
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        let palette = ComposerDroplistStyle.currentPalette()
        ComposerDroplistStyle.applyPanelChrome(to: panelBox, palette: palette)
        for row in 0..<tableView.numberOfRows {
            if let sep = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ComposerDroplistSeparatorNSView {
                sep.applyTheme(palette: palette)
            }
        }
        refreshRowHighlights(palette: palette)
    }

    var panelBorderColorForTesting: CGColor? { panelBox.layer?.borderColor }
    var panelBackgroundColorForTesting: CGColor? { panelBox.layer?.backgroundColor }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    var tableStyleForTesting: NSTableView.Style { tableView.style }
    func itemCellForTesting(itemIndex: Int) -> NSView? {
        guard itemRows.indices.contains(itemIndex) else { return nil }
        return tableView.view(atColumn: 0, row: itemRows[itemIndex].row, makeIfNecessary: true)
    }

    func reloadRows() {
        tableView.reloadData()
        if !isHidden {
            scrollToTop()
            pendingScrollToSelection = true
        }
        needsLayout = true
        onLayoutChanged?()
    }

    private func scrollToTop() {
        scrollView.contentView.setBoundsOrigin(.zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // 首帧先等视口完成布局，选中分组首项时一并露出标题。
    func scrollSelectionIntoView() {
        guard !isHidden, scrollView.contentView.bounds.height > 1 else {
            pendingScrollToSelection = !isHidden
            return
        }
        pendingScrollToSelection = false
        guard selection > 0 else { return scrollToTop() }
        guard itemRows.indices.contains(selection) else { return }
        let (row, followsHeader) = itemRows[selection]
        tableView.scrollRowToVisible(row)
        if followsHeader { tableView.scrollRowToVisible(row - 1) }
    }

    func separatorRow(identifier: NSUserInterfaceItemIdentifier, fallbackWidth: CGFloat) -> NSView {
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? ComposerDroplistSeparatorNSView {
            reused.applyTheme()
            return reused
        }
        let width = tableView.bounds.width > 0 ? tableView.bounds.width : fallbackWidth
        return ComposerDroplistSeparatorNSView(width: width, identifier: identifier)
    }

    func updateHover(index: Int, inside: Bool) {
        if inside { hoveredItemIndex = index }
        else if hoveredItemIndex == index { hoveredItemIndex = nil }
        refreshRowHighlights()
    }

    func cancelVisibleTooltips() {
        tableView.enumerateAvailableRowViews { rowView, _ in
            if let cell = rowView.view(atColumn: 0) as? ComposerDroplistCell {
                cell.cancelTooltip()
            }
        }
    }

    func refreshRowHighlights(palette: ComposerDroplistStyle.ResolvedPalette? = nil) {
        let palette = palette ?? ComposerDroplistStyle.currentPalette()
        for row in 0..<tableView.numberOfRows {
            if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ComposerDroplistCell {
                cell.setVisualState(selected: cell.itemIndex == selection, hovered: cell.itemIndex == hoveredItemIndex, palette: palette)
            }
        }
    }

    override func layout() {
        super.layout()
        panelBox.frame = bounds
        let p = ComposerDroplistStyle.padding
        let innerW = max(1, bounds.width - p * 2)
        let innerH = max(1, bounds.height - p * 2)
        let scrollFrame = NSRect(x: p, y: p, width: innerW, height: innerH)
        if scrollView.frame != scrollFrame { scrollView.frame = scrollFrame }
        if let col = tableView.tableColumns.first, abs(col.width - innerW) > 0.5 {
            col.width = innerW
        }
        if abs(tableView.frame.width - innerW) > 0.5 {
            tableView.setFrameSize(NSSize(width: innerW, height: tableView.frame.height))
        }
        if pendingScrollToSelection, innerH > 1 {
            scrollSelectionIntoView()
        }
    }
}

/// 行复用、鼠标手势和提示气泡使用同一生命周期，避免滚动后提交旧候选。
@MainActor
class ComposerDroplistCell: HoverTrackingNSView {
    private(set) var itemIndex = 0
    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField(labelWithString: "")
    private var onHover: ((Bool) -> Void)?
    private var onCommit: (() -> Void)?
    private var isPressed = false
    private let tooltipToken = UUID()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = ComposerDroplistStyle.rowCornerRadius
        layer?.cornerCurve = .continuous

        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.alignment = .right
        addSubview(titleLabel)
        addSubview(detailLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        let token = tooltipToken
        DispatchQueue.main.async { WaiTooltip.shared.cancel(token: token) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let superview else { return nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    func cancelTooltip() {
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelTooltip()
        isPressed = false
        onHover = nil
        onCommit = nil
    }

    override func viewDidHide() {
        super.viewDidHide()
        isPressed = false
        cancelTooltip()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            isPressed = false
            cancelTooltip()
        }
    }

    func bindItem(index: Int, onHover: @escaping (Bool) -> Void, onCommit: @escaping () -> Void) {
        cancelTooltip()
        itemIndex = index
        self.onHover = onHover
        self.onCommit = onCommit
    }

    func setVisualState(selected: Bool, hovered: Bool, palette: ComposerDroplistStyle.ResolvedPalette) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = selected ? palette.selectedFill : (hovered ? palette.hoverFill : NSColor.clear.cgColor)
        layer?.borderColor = selected ? palette.selectedBorder : nil
        layer?.borderWidth = selected ? palette.selectedBorderWidth : 0
        CATransaction.commit()
        titleLabel.textColor = selected ? .white : NSColor.white.withAlphaComponent(0.9)
        detailLabel.textColor = NSColor.white.withAlphaComponent(selected ? 0.78 : 0.45)
    }

    func showTooltip(_ helpText: String) {
        onHover?(true)
        WaiTooltip.shared.schedule(token: tooltipToken, text: helpText) { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(false)
        cancelTooltip()
    }

    // 截住 mouseDown 防止 NSTableView 追踪循环吞掉 mouseUp，且避免抢走输入框焦点。
    override func mouseDown(with event: NSEvent) {
        cancelTooltip()
        isPressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        cancelTooltip()
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let shouldCommit = isPressed && inside
        isPressed = false
        if shouldCommit { onCommit?() }
    }
}
