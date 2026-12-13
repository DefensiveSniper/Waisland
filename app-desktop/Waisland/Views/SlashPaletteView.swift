import AppKit
import Combine
import QuartzCore
import SwiftUI

/// 「/」指令面板：浮在 composer 输入框正上方，依次展示指令、传统 Skill、Computer Playbook。
/// 由输入框的键盘事件驱动（↑↓ 选择、Tab 补全、回车提交、Esc 关闭），鼠标点按只补全。
/// 状态都在 `SurfaceState`（slashItems/slashSelection），这里只做呈现。
struct SlashPaletteView: View {
    @ObservedObject var vm: SurfaceState
    @ObservedObject private var themeStore = ThemeStore.shared
    /// 鼠标悬停行（仅视觉高亮，不改变选中项、不触发滚动）——避免"鼠标稍动就滚动"。
    @State private var hovered: Int?

    init(vm: SurfaceState) {
        self.vm = vm
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(vm.slashItems.enumerated()), id: \.element.id) { index, item in
                        if index == 0 || vm.slashItems[index - 1].section != item.section {
                            SectionLabel(text: item.section.title)
                        }
                        SlashRow(item: item,
                                 selected: index == vm.slashSelection,
                                 hovered: index == hovered)
                            .id(index)
                            .contentShape(Rectangle())
                            .onTapGesture { vm.slashSelection = index; _ = vm.slashComplete() }
                            // 悬停只做视觉高亮，不动选中项 → 不触发下方的滚动跟随。
                            .onHover { inside in hovered = inside ? index : (hovered == index ? nil : hovered) }
                    }
                }
                .padding(6)
            }
            // 仅在**键盘**移动选中项时把它滚进可视区（悬停不再改选中项，故不会因鼠标移动而滚动）。
            .onChange(of: vm.slashSelection) { _, sel in
                withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(sel, anchor: .center) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: Layout.overlayHeight - 12, alignment: .bottom)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(
                (themeStore.active.slot(.chatSlashAndSkeleton).map { themeStore.isOrnamentActive(for: $0.requiredLevel) } == true)
                    ? themeStore.active.tokens.userBubbleBorder.swiftUIColor
                    : .white.opacity(0.10)
            ))
    }
}

/// 分组小标题（“指令” / “技能” / “Playbook”）。
private struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white.opacity(0.4))
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }
}

/// 单条候选行：图标 + 主标题（命令显示 `/name`，其余显示资产标题）+ 副标题。
/// 选中态用淡白底高亮，与岛内既有 hover 风格一致。
private struct SlashRow: View {
    let item: SlashItem
    let selected: Bool       // 键盘/点击选中 → 较亮
    var hovered: Bool = false // 鼠标悬停 → 淡高亮（不改变选中、不滚动）
    @ObservedObject private var themeStore = ThemeStore.shared

    private var highlightFill: Color {
        guard selected || hovered else { return .clear }
        let themed = themeStore.active.slot(.chatSlashAndSkeleton)
            .map { themeStore.isOrnamentActive(for: $0.requiredLevel) } ?? false
        if themed {
            return themeStore.active.tokens.accent.withAlpha(selected ? 0.14 : 0.07).swiftUIColor
        }
        return .white.opacity(selected ? 0.14 : 0.07)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(primary)
                        .font(.system(size: 13, weight: .medium,
                                      design: isCommand ? .monospaced : .default))
                        .foregroundStyle(.white.opacity(0.95))
                    if let tag {
                        Text(tag)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.white.opacity(0.10), in: Capsule())
                    }
                }
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(highlightFill,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var isCommand: Bool { if case .command = item { return true }; return false }

    private var tag: String? {
        switch item {
        case .command: return nil
        case .skill: return "技能"
        case .computerPlaybook: return "Computer Playbook"
        }
    }

    private var icon: String {
        switch item {
        case .command(let c): return c.icon
        case .skill:          return "wand.and.stars"
        case .computerPlaybook: return "play.rectangle"
        }
    }
    private var primary: String {
        switch item {
        case .command(let c): return c.display
        case .skill(let s):   return s.title
        case .computerPlaybook(let p): return p.title
        }
    }
    private var subtitle: String {
        switch item {
        case .command(let c): return c.subtitle
        case .skill(let s):   return s.subtitle.isEmpty ? "传统 Skill" : s.subtitle
        case .computerPlaybook(let p): return p.subtitle.isEmpty ? "Teach 演示操作指南" : p.subtitle
        }
    }
}

/// 纯 AppKit「/」指令面板：键盘高亮跟随居中滚动，鼠标悬停只高亮不滚动，点按补全。
@MainActor
final class SlashPaletteNSView: FlippedNSView {
    static let maxHeight: CGFloat = Layout.overlayHeight - 12

    private static let outerPad: CGFloat = 6
    private static let itemSpacing: CGFloat = 2
    private static let sectionHeight: CGFloat = 21
    private static let rowHeight: CGFloat = 42

    private let scrollView = NSScrollView()
    private let docView = FlippedNSView()

    private enum Entry {
        case section(NSTextField)
        case row(Int, SlashRowNSView)
    }

    private var entries: [Entry] = []
    private var rowViews: [SlashRowNSView] = []
    private var items: [SlashItem] = []
    private var selection: Int = 0
    private var hoveredIndex: Int?
    private var onCommit: ((Int) -> Void)?
    private var tracking: NSTrackingArea?
    private var pressedIndex: Int?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        layer?.borderWidth = 1

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.documentView = docView
        addSubview(scrollView)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        let store = ThemeStore.shared
        let themed = store.active.slot(.chatSlashAndSkeleton)
            .map { store.isOrnamentActive(for: $0.requiredLevel) } ?? false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.borderColor = themed
            ? store.active.tokens.userBubbleBorder.cgColor
            : NSColor.white.withAlphaComponent(0.10).cgColor
        CATransaction.commit()
        for idx in rowViews.indices {
            updateRowHighlight(at: idx)
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(items: [SlashItem], selection: Int, onCommit: @escaping (Int) -> Void) {
        self.onCommit = onCommit
        let itemsChanged = self.items != items
        let selectionChanged = self.selection != selection

        if itemsChanged {
            self.items = items
            self.selection = selection
            self.hoveredIndex = nil
            rebuildEntries()
            needsLayout = true
            scrollToSelection(animated: false)
        } else if selectionChanged {
            let oldSel = self.selection
            self.selection = selection
            updateRowHighlight(at: oldSel)
            updateRowHighlight(at: selection)
            scrollToSelection(animated: true)
        }
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        min(Self.maxHeight, totalContentHeight())
    }

    private func totalContentHeight() -> CGFloat {
        guard !entries.isEmpty else { return Self.outerPad * 2 }
        var y = Self.outerPad
        for (i, entry) in entries.enumerated() {
            if i > 0 { y += Self.itemSpacing }
            switch entry {
            case .section: y += Self.sectionHeight
            case .row: y += Self.rowHeight
            }
        }
        return ceil(y + Self.outerPad)
    }

    private func rebuildEntries() {
        docView.subviews.forEach { $0.removeFromSuperview() }
        entries.removeAll(keepingCapacity: true)
        rowViews.removeAll(keepingCapacity: true)

        for (index, item) in items.enumerated() {
            if index == 0 || items[index - 1].section != item.section {
                let label = NSTextField(labelWithString: item.section.title)
                label.font = .systemFont(ofSize: 10, weight: .semibold)
                label.textColor = NSColor.white.withAlphaComponent(0.4)
                label.configureSingleLine()
                docView.addSubview(label)
                entries.append(.section(label))
            }
            let row = SlashRowNSView(item: item)
            row.applyHighlight(selected: index == selection, hovered: index == hoveredIndex)
            docView.addSubview(row)
            entries.append(.row(index, row))
            rowViews.append(row)
        }
    }

    private func updateRowHighlight(at index: Int?) {
        guard let index, rowViews.indices.contains(index) else { return }
        rowViews[index].applyHighlight(selected: index == selection, hovered: index == hoveredIndex)
    }

    private func scrollToSelection(animated: Bool) {
        guard rowViews.indices.contains(selection) else { return }
        let docH = totalContentHeight()
        let clipH = scrollView.contentView.bounds.height
        guard clipH > 1, docH > clipH else { return }
        layoutEntriesIfNeeded()
        let rowFrame = rowViews[selection].frame
        let targetY = max(0, min(docH - clipH, rowFrame.midY - clipH / 2))
        let target = NSPoint(x: 0, y: targetY)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                scrollView.contentView.animator().setBoundsOrigin(target)
            }
        } else {
            scrollView.contentView.setBoundsOrigin(target)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func layoutEntriesIfNeeded() {
        let w = bounds.width
        guard w > Self.outerPad * 2 else { return }
        let innerW = w - Self.outerPad * 2
        var y = Self.outerPad
        for (i, entry) in entries.enumerated() {
            if i > 0 { y += Self.itemSpacing }
            switch entry {
            case .section(let label):
                let lh = label.fittedHeight
                label.frame = NSRect(x: Self.outerPad + 10, y: y + 6, width: max(1, innerW - 20), height: lh)
                y += Self.sectionHeight
            case .row(_, let row):
                row.frame = NSRect(x: Self.outerPad, y: y, width: innerW, height: Self.rowHeight)
                y += Self.rowHeight
            }
        }
        let docH = max(bounds.height, ceil(y + Self.outerPad))
        docView.frame = NSRect(x: 0, y: 0, width: w, height: docH)
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        layoutEntriesIfNeeded()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            tracking = area
        }
    }

    private func rowIndex(at windowPoint: NSPoint) -> Int? {
        let docPoint = docView.convert(windowPoint, from: nil)
        for (idx, row) in rowViews.enumerated() where row.frame.contains(docPoint) {
            return idx
        }
        return nil
    }

    private func setHovered(_ next: Int?) {
        guard next != hoveredIndex else { return }
        let old = hoveredIndex
        hoveredIndex = next
        updateRowHighlight(at: old)
        updateRowHighlight(at: next)
    }

    override func mouseMoved(with event: NSEvent) {
        setHovered(rowIndex(at: event.locationInWindow))
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(rowIndex(at: event.locationInWindow))
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(nil)
    }

    override func mouseDown(with event: NSEvent) {
        pressedIndex = rowIndex(at: event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
        let idx = rowIndex(at: event.locationInWindow)
        let shouldCommit = idx != nil && idx == pressedIndex
        pressedIndex = nil
        if shouldCommit, let idx {
            onCommit?(idx)
        }
    }
}

@MainActor
private final class SlashRowNSView: FlippedNSView {
    private let iconView = NSImageView()
    private let primaryLabel = NSTextField(labelWithString: "")
    private var tagContainer: FlippedNSView?
    private var tagLabel: NSTextField?
    private let subtitleLabel = NSTextField(labelWithString: "")

    init(item: SlashItem) {
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        let isCommand: Bool
        let icon: String
        let primary: String
        let subtitle: String
        let tag: String?
        switch item {
        case .command(let c):
            isCommand = true
            icon = c.icon
            primary = c.display
            subtitle = c.subtitle
            tag = nil
        case .skill(let s):
            isCommand = false
            icon = "wand.and.stars"
            primary = s.title
            subtitle = s.subtitle.isEmpty ? "传统 Skill" : s.subtitle
            tag = "技能"
        case .computerPlaybook(let p):
            isCommand = false
            icon = "play.rectangle"
            primary = p.title
            subtitle = p.subtitle.isEmpty ? "Teach 演示操作指南" : p.subtitle
            tag = "Computer Playbook"
        }

        iconView.image = waiSymbolImage(icon, pointSize: 13, weight: .medium)
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.85)
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter

        primaryLabel.stringValue = primary
        primaryLabel.font = isCommand
            ? .monospacedSystemFont(ofSize: 13, weight: .medium)
            : .systemFont(ofSize: 13, weight: .medium)
        primaryLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        primaryLabel.configureSingleLine(truncation: .byTruncatingTail)

        subtitleLabel.stringValue = subtitle
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        subtitleLabel.configureSingleLine(truncation: .byTruncatingTail)

        addSubview(iconView)
        addSubview(primaryLabel)
        addSubview(subtitleLabel)

        if let tag {
            let box = FlippedNSView()
            box.wantsLayer = true
            box.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
            box.layer?.cornerCurve = .continuous
            let lbl = NSTextField(labelWithString: tag)
            lbl.font = .systemFont(ofSize: 9, weight: .semibold)
            lbl.textColor = NSColor.white.withAlphaComponent(0.55)
            lbl.configureSingleLine()
            box.addSubview(lbl)
            addSubview(box)
            tagContainer = box
            tagLabel = lbl
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyHighlight(selected: Bool, hovered: Bool) {
        let store = ThemeStore.shared
        let themed = store.active.slot(.chatSlashAndSkeleton)
            .map { store.isOrnamentActive(for: $0.requiredLevel) } ?? false
        let bg: CGColor
        if !selected && !hovered {
            bg = NSColor.clear.cgColor
        } else if themed {
            bg = store.active.tokens.accent.withAlpha(selected ? 0.14 : 0.07).cgColor
        } else {
            bg = NSColor.white.withAlphaComponent(selected ? 0.14 : 0.07).cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = bg
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 20, h > 1 else { return }

        iconView.frame = NSRect(x: 10, y: floor((h - 20) / 2), width: 20, height: 20)
        let textX: CGFloat = 10 + 20 + 10
        let maxTextW = max(1, w - textX - 10)

        let pH = primaryLabel.fittedHeight
        let sH = subtitleLabel.fittedHeight
        let blockH = pH + 1 + sH
        let topY = floor((h - blockH) / 2)

        if let box = tagContainer, let lbl = tagLabel {
            let tagW = lbl.fittedWidth + 10
            let tagH = lbl.fittedHeight + 2
            let pW = min(primaryLabel.fittedWidth, max(20, maxTextW - tagW - 6))
            primaryLabel.frame = NSRect(x: textX, y: topY, width: pW, height: pH)
            box.frame = NSRect(x: primaryLabel.frame.maxX + 6, y: topY + floor((pH - tagH) / 2),
                               width: tagW, height: tagH)
            box.layer?.cornerRadius = tagH / 2
            lbl.frame = NSRect(x: 5, y: 1, width: max(1, tagW - 10), height: lbl.fittedHeight)
        } else {
            primaryLabel.frame = NSRect(x: textX, y: topY, width: maxTextW, height: pH)
        }
        subtitleLabel.frame = NSRect(x: textX, y: topY + pH + 1, width: maxTextW, height: sH)
    }
}

// MARK: - 桌面端纯 AppKit 「/」指令候选面板（复用「@」浮层样式，支持动态宽度且不超过输入框宽度）

@MainActor
final class DesktopSlashPanelNSView: FlippedNSView, NSTableViewDataSource, NSTableViewDelegate {
    private enum Entry {
        case separator
        case header(SlashItem.Section)
        case item(index: Int, item: SlashItem)
    }

    static let minWidth: CGFloat = 220
    private static let rowHeight = ComposerDroplistStyle.rowHeight
    private static let labelHeight = ComposerDroplistStyle.labelHeight
    private static let separatorHeight = ComposerDroplistStyle.separatorHeight
    private static let padding = ComposerDroplistStyle.padding
    private static let maxHeight = ComposerDroplistStyle.maxHeight
    private static let titleDetailGap: CGFloat = 16
    private static let headerFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static let commandFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
    private static let assetFont = NSFont.systemFont(ofSize: 13)
    private static let detailFont = NSFont.systemFont(ofSize: 11)
    private static let separatorID = NSUserInterfaceItemIdentifier("DesktopSlashSeparator")
    private static let headerID = NSUserInterfaceItemIdentifier("DesktopSlashHeader")
    private static let itemID = NSUserInterfaceItemIdentifier("DesktopSlashItem")

    private let panelBox = FlippedNSView()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()

    private weak var surface: SurfaceState?
    private var cancellables: Set<AnyCancellable> = []
    private var items: [SlashItem] = []
    private var selection = 0
    private var hoveredItemIndex: Int?
    private var entries: [Entry] = []
    private var tableRowForItemIndex: [Int: Int] = [:]
    private var naturalWidth: CGFloat = minWidth
    private var pendingScrollToSelection = false
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    var onLayoutChanged: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        ComposerDroplistStyle.configureShell(
            container: self,
            panelBox: panelBox,
            scrollView: scrollView,
            tableView: tableView,
            columnID: "slash"
        )
        tableView.dataSource = self
        tableView.delegate = self
        isHidden = true
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        let palette = ComposerDroplistStyle.currentPalette()
        ComposerDroplistStyle.applyPanelChrome(to: panelBox, palette: palette)
        for row in 0..<entries.count {
            if let sep = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ComposerDroplistSeparatorNSView {
                sep.applyTheme(palette: palette)
            }
        }
        refreshRowHighlights()
    }

    var panelBorderColorForTesting: CGColor? { panelBox.layer?.borderColor }
    var panelBackgroundColorForTesting: CGColor? { panelBox.layer?.backgroundColor }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    /// 宽按当前候选自然伸展，严格封顶于当前输入框宽度 `maxWidth`。
    func preferredSize(maxWidth: CGFloat) -> NSSize {
        guard !isHidden, !items.isEmpty else { return .zero }
        var contentH = Self.padding * 2
        for entry in entries {
            switch entry {
            case .separator: contentH += Self.separatorHeight
            case .header: contentH += Self.labelHeight
            case .item: contentH += Self.rowHeight
            }
        }
        let clampedMax = max(1, floor(maxWidth))
        let width = min(max(Self.minWidth, naturalWidth), clampedMax)
        return NSSize(width: width, height: min(contentH, Self.maxHeight))
    }

    var tableStyleForTesting: NSTableView.Style { tableView.style }
    func itemCellForTesting(itemIndex: Int) -> NSView? {
        guard let row = tableRowForItemIndex[itemIndex] else { return nil }
        return tableView.view(atColumn: 0, row: row, makeIfNecessary: true)
    }

    func bind(surface: SurfaceState, mentionPicker: TabMentionPicker? = nil) {
        guard self.surface !== surface else { return }
        self.surface = surface
        cancellables.removeAll()

        let mentionOpenPub: AnyPublisher<Bool, Never> = mentionPicker.map {
            $0.$items.map { !$0.isEmpty }.eraseToAnyPublisher()
        } ?? Just(false).eraseToAnyPublisher()

        Publishers.CombineLatest4(
            surface.$composerOverlay,
            surface.$slashItems,
            surface.$slashSelection,
            mentionOpenPub
        )
        .sink { [weak self] overlay, nextItems, nextSelection, mentionOpen in
            guard let self else { return }
            let open = overlay == .slash && !nextItems.isEmpty && !mentionOpen
            self.applyState(open: open, items: open ? nextItems : [], selection: nextSelection)
        }
        .store(in: &cancellables)
    }

    private func applyState(open: Bool, items nextItems: [SlashItem], selection rawSelection: Int) {
        let clampedSelection = nextItems.isEmpty ? 0 : min(max(rawSelection, 0), nextItems.count - 1)
        let itemsChanged = items != nextItems
        let visibilityChanged = isHidden != !open
        let selectionChanged = selection != clampedSelection

        guard itemsChanged || visibilityChanged || selectionChanged else { return }

        let wasVisible = !isHidden
        items = nextItems
        selection = clampedSelection
        isHidden = !open
        if wasVisible, isHidden {
            cancelVisibleTooltips()
        }

        if itemsChanged || visibilityChanged {
            hoveredItemIndex = nil
            rebuildEntries()
            tableView.reloadData()
            if !isHidden {
                scrollView.contentView.setBoundsOrigin(.zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
                pendingScrollToSelection = true
            }
            needsLayout = true
            onLayoutChanged?()
        } else if selectionChanged {
            refreshRowHighlights()
            scrollSelectionIntoView()
        }
    }

    private func scrollSelectionIntoView() {
        guard !isHidden, scrollView.contentView.bounds.height > 1 else {
            pendingScrollToSelection = !isHidden
            return
        }
        pendingScrollToSelection = false
        guard selection > 0 else {
            scrollView.contentView.setBoundsOrigin(.zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            return
        }
        if let row = tableRowForItemIndex[selection] {
            tableView.scrollRowToVisible(row)
            if row > 0, case .header = entries[row - 1] {
                tableView.scrollRowToVisible(row - 1)
            }
        }
    }

    private func rebuildEntries() {
        entries.removeAll(keepingCapacity: true)
        tableRowForItemIndex.removeAll(keepingCapacity: true)
        var maxRowW: CGFloat = 0

        for (i, item) in items.enumerated() {
            if i > 0, items[i - 1].section != item.section {
                entries.append(.separator)
            }
            if i == 0 || items[i - 1].section != item.section {
                entries.append(.header(item.section))
                maxRowW = max(maxRowW, 8 + Self.measureTextWidth(item.section.title, font: Self.headerFont) + 8)
            }
            tableRowForItemIndex[i] = entries.count
            entries.append(.item(index: i, item: item))
            maxRowW = max(maxRowW, Self.measureItemRowWidth(item))
        }
        naturalWidth = ceil(maxRowW) + Self.padding * 2
    }

    private static let measureField: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.configureSingleLine()
        return field
    }()

    private static func measureTextWidth(_ text: String, font: NSFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        measureField.font = font
        measureField.stringValue = text
        return ceil(measureField.fittedWidth)
    }

    private static func measureItemRowWidth(_ item: SlashItem) -> CGFloat {
        let display = Self.presentation(for: item)
        let primaryW = measureTextWidth(display.primary, font: display.isCommand ? commandFont : assetFont)
        let detailW = measureTextWidth(display.detail, font: detailFont)
        let gap: CGFloat = detailW > 0 ? titleDetailGap : 0
        return 8 + 16 + 8 + primaryW + gap + detailW + 8
    }

    fileprivate struct Presentation {
        let isCommand: Bool
        let symbol: String
        let primary: String
        let detail: String
        let tint: NSColor
    }

    fileprivate static func presentation(for item: SlashItem) -> Presentation {
        switch item {
        case .command(let c):
            return Presentation(
                isCommand: true, symbol: c.icon, primary: c.display, detail: c.subtitle,
                tint: RightPanelNSInk.text
            )
        case .skill(let s):
            return Presentation(
                isCommand: false, symbol: "wand.and.stars", primary: s.title,
                detail: s.subtitle.isEmpty ? "传统 Skill" : s.subtitle,
                tint: RightPanelNSInk.code
            )
        case .computerPlaybook(let p):
            return Presentation(
                isCommand: false, symbol: "play.rectangle", primary: p.title,
                detail: p.subtitle.isEmpty ? "Teach 演示操作指南" : p.subtitle,
                tint: RightPanelNSInk.web
            )
        }
    }

    private func cancelVisibleTooltips() {
        tableView.enumerateAvailableRowViews { rowView, _ in
            if let cell = rowView.view(atColumn: 0) as? DesktopSlashItemCellNSView {
                cell.cancelTooltip()
            }
        }
    }

    private func refreshRowHighlights() {
        for row in 0..<entries.count {
            if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? DesktopSlashItemCellNSView {
                cell.setVisualState(selected: cell.itemIndex == selection, hovered: cell.itemIndex == hoveredItemIndex)
            }
        }
    }

    override func layout() {
        super.layout()
        panelBox.frame = bounds
        let p = Self.padding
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

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch entries[row] {
        case .separator: return Self.separatorHeight
        case .header: return Self.labelHeight
        case .item: return Self.rowHeight
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch entries[row] {
        case .separator:
            if let reused = tableView.makeView(withIdentifier: Self.separatorID, owner: self) as? ComposerDroplistSeparatorNSView {
                reused.applyTheme()
                return reused
            }
            let rowW = tableView.bounds.width > 0 ? tableView.bounds.width : max(Self.minWidth, naturalWidth) - Self.padding * 2
            return ComposerDroplistStyle.makeSeparatorRow(width: rowW, identifier: Self.separatorID)
        case .header(let section):
            let cell = (tableView.makeView(withIdentifier: Self.headerID, owner: self) as? DesktopSlashHeaderCellNSView)
                ?? {
                    let v = DesktopSlashHeaderCellNSView()
                    v.identifier = Self.headerID
                    return v
                }()
            cell.configure(title: section.title)
            return cell
        case .item(let index, let item):
            let cell = (tableView.makeView(withIdentifier: Self.itemID, owner: self) as? DesktopSlashItemCellNSView)
                ?? {
                    let v = DesktopSlashItemCellNSView()
                    v.identifier = Self.itemID
                    return v
                }()
            cell.configure(
                itemIndex: index,
                item: item,
                selected: index == selection,
                hovered: index == hoveredItemIndex,
                onHover: { [weak self] inside in
                    guard let self else { return }
                    self.hoveredItemIndex = inside ? index : (self.hoveredItemIndex == index ? nil : self.hoveredItemIndex)
                    self.refreshRowHighlights()
                },
                onCommit: { [weak self] in
                    guard let surface = self?.surface else { return }
                    surface.slashSelection = index
                    _ = surface.slashComplete()
                }
            )
            return cell
        }
    }
}

@MainActor
private final class DesktopSlashHeaderCellNSView: FlippedNSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.5)
        label.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String) {
        label.stringValue = title
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 8, y: floor((bounds.height - lh) / 2),
                             width: max(1, bounds.width - 16), height: lh)
    }
}

@MainActor
private final class DesktopSlashItemCellNSView: FlippedNSView {
    private(set) var itemIndex: Int = 0
    private var presentation: DesktopSlashPanelNSView.Presentation?
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var onHover: ((Bool) -> Void)?
    private var onCommit: (() -> Void)?
    private var isPressed = false
    private var tracking: NSTrackingArea?
    private let tooltipToken = UUID()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = ComposerDroplistStyle.rowCornerRadius
        layer?.cornerCurve = .continuous

        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)

        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.alignment = .right
        detailLabel.configureSingleLine(truncation: .byTruncatingTail)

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

    func configure(itemIndex: Int, item: SlashItem, selected: Bool, hovered: Bool,
                   onHover: @escaping (Bool) -> Void, onCommit: @escaping () -> Void) {
        cancelTooltip()
        self.itemIndex = itemIndex
        let pres = DesktopSlashPanelNSView.presentation(for: item)
        self.presentation = pres
        self.onHover = onHover
        self.onCommit = onCommit

        titleLabel.font = pres.isCommand
            ? .monospacedSystemFont(ofSize: 13, weight: .medium)
            : .systemFont(ofSize: 13)
        titleLabel.stringValue = pres.primary
        detailLabel.stringValue = pres.detail
        setVisualState(selected: selected, hovered: hovered)
        needsLayout = true
    }

    func setVisualState(selected: Bool, hovered: Bool) {
        guard let pres = presentation else { return }
        let palette = ComposerDroplistStyle.currentPalette()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if selected {
            layer?.backgroundColor = palette.selectedFill
            layer?.borderColor = palette.selectedBorder
            layer?.borderWidth = palette.selectedBorderWidth
        } else if hovered {
            layer?.backgroundColor = palette.hoverFill
            layer?.borderColor = nil
            layer?.borderWidth = 0
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderColor = nil
            layer?.borderWidth = 0
        }
        CATransaction.commit()

        titleLabel.textColor = selected ? .white : NSColor.white.withAlphaComponent(0.9)
        detailLabel.textColor = NSColor.white.withAlphaComponent(selected ? 0.78 : 0.45)
        iconView.image = waiSymbolImage(pres.symbol, pointSize: 12, weight: .medium)
        iconView.contentTintColor = selected ? palette.selectedIconTint : pres.tint
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let x: CGFloat = 8
        iconView.frame = NSRect(x: x, y: floor((h - 16) / 2), width: 16, height: 16)
        let textX = x + 16 + 8
        let avail = max(1, w - textX - 8)
        let gap: CGFloat = 16
        let titleNat = ceil(titleLabel.fittedWidth)
        let detailNat = detailLabel.stringValue.isEmpty ? 0 : ceil(detailLabel.fittedWidth)
        let titleW: CGFloat
        let detailW: CGFloat
        if detailNat == 0 {
            titleW = min(titleNat, avail)
            detailW = 0
        } else if titleNat + gap + detailNat <= avail {
            titleW = titleNat
            detailW = detailNat
        } else {
            titleW = min(titleNat, max(avail * 0.45, avail - detailNat - gap))
            detailW = max(0, avail - titleW - gap)
        }
        let th = titleLabel.fittedHeight
        let dh = detailLabel.fittedHeight
        titleLabel.frame = NSRect(x: textX, y: floor((h - th) / 2), width: titleW, height: th)
        detailLabel.isHidden = detailW < 4
        detailLabel.frame = NSRect(x: w - 8 - detailW, y: floor((h - dh) / 2), width: detailW, height: dh)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard let pres = presentation else { return }
        onHover?(true)
        let helpText = pres.detail.isEmpty ? pres.primary : "\(pres.primary) — \(pres.detail)"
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
