import AppKit

/// 从渲染后的富文本中读取代码块范围、原始复制正文与语言标签。
enum MarkdownCodeBlockMetadata {
    /// 复制按钮挂在哪一类块上——几何与静置透明度按此分流。
    enum Kind { case code, table }

    struct Entry {
        let range: NSRange
        let code: String
        let language: String?
        var kind: Kind = .code
    }

    /// 提取所有代码块；正文来自解析阶段保存的元数据，不包含围栏、窗头或布局换行。
    static func entries(in attributedString: NSAttributedString) -> [Entry] {
        guard attributedString.length > 0 else { return [] }
        var entries: [Entry] = []
        attributedString.enumerateAttribute(
            .mdCodeCopyContent,
            in: NSRange(location: 0, length: attributedString.length)
        ) { value, range, _ in
            guard let code = value as? NSString else { return }
            let spec = attributedString.attribute(.mdCodeFrame, at: range.location,
                                                  effectiveRange: nil) as? MarkdownCodeFrameSpec
            entries.append(Entry(range: range, code: code as String, language: spec?.language))
        }
        // 表格:复制的是重建出的 GFM 原文,按钮与代码块同位,在窗头右侧
        attributedString.enumerateAttribute(
            .mdTableCopyContent,
            in: NSRange(location: 0, length: attributedString.length)
        ) { value, range, _ in
            guard let source = value as? NSString else { return }
            entries.append(Entry(range: range, code: source as String,
                                 language: nil, kind: .table))
        }
        return entries
    }
}

/// 代码块复制动作的唯一剪贴板入口，便于按钮与测试共享完全相同的语义。
enum MarkdownCodeClipboard {
    /// 仅写入代码正文，并替换剪贴板中此前的内容。
    @discardableResult
    static func write(_ code: String, to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(code, forType: .string)
    }
}

/// 管理代码块窗头右侧的复制按钮(独立子视图,不进 TextKit 文本流)。
/// 语言名/精灵窗标由 `MarkdownLayoutManager` 在窗头带里自绘,不再走 overlay。
final class MarkdownCodeCopyOverlay {
    private struct Entry {
        let range: NSRange
        let button: MarkdownCodeCopyButton
        var kind: MarkdownCodeBlockMetadata.Kind = .code
        var blockFrame: NSRect = .zero
    }

    private weak var textView: SelectableMarkdownTextView?
    private var entries: [Entry] = []
    private var blockTrackingAreas: [NSTrackingArea] = []
    private var trackingAreasDirty = false
    private static let trackingIndexKey = "MarkdownCodeCopyOverlay.index"

    var buttonCount: Int { entries.count }
    var trackingAreaCount: Int { blockTrackingAreas.count }

    init(textView: SelectableMarkdownTextView) {
        self.textView = textView
    }

    /// Diff code/table copy buttons to preserve copied-checkmark state across reloads.
    func reload(from attributedString: NSAttributedString, enabled: Bool) {
        guard enabled, let textView else {
            removeAllButtons()
            return
        }
        let metadata = MarkdownCodeBlockMetadata.entries(in: attributedString)
        if metadata.count == entries.count,
           zip(metadata, entries).allSatisfy({ $0.0.range == $0.1.range && $0.0.kind == $0.1.kind && $0.0.code == $0.1.button.code }) {
            layoutButtons()
            return
        }

        var oldEntries = entries
        var nextEntries: [Entry] = []
        nextEntries.reserveCapacity(metadata.count)
        for item in metadata {
            if let matchIdx = oldEntries.firstIndex(where: { $0.kind == item.kind && $0.button.code == item.code }) {
                let old = oldEntries.remove(at: matchIdx)
                let reused = Entry(range: item.range, button: old.button, kind: item.kind, blockFrame: old.blockFrame)
                if reused.button.superview !== textView {
                    textView.addSubview(reused.button, positioned: .above, relativeTo: nil)
                }
                nextEntries.append(reused)
            } else {
                let button = MarkdownCodeCopyButton(code: item.code, idleAlpha: 0.5)
                textView.addSubview(button, positioned: .above, relativeTo: nil)
                nextEntries.append(Entry(range: item.range, button: button, kind: item.kind))
            }
        }
        for stale in oldEntries {
            stale.button.removeFromSuperview()
        }
        entries = nextEntries
        trackingAreasDirty = true
        layoutButtons()
    }

    /// 根据 TextKit 已完成的 glyph 几何，把每个按钮定位到对应代码框的右上角。
    func layoutButtons(deferTrackingRebuild: Bool = false) {
        guard let textView,
              let layoutManager = textView.layoutManager as? MarkdownLayoutManager,
              let textContainer = textView.textContainer else { return }
        if entries.isEmpty {
            if !blockTrackingAreas.isEmpty { removeBlockTrackingAreas() }
            trackingAreasDirty = false
            return
        }
        layoutManager.ensureLayout(for: textContainer)
        let origin = textView.textContainerOrigin
        var trackingFramesChanged = false
        for index in entries.indices {
            let range = entries[index].range
            let isTable = entries[index].kind == .table
            let blockFrame = isTable
                ? layoutManager.tableDecorationRect(forCharacterRange: range, in: textContainer, at: origin)
                : layoutManager.codeBlockDecorationRect(forCharacterRange: range, in: textContainer, at: origin)
            trackingFramesChanged = trackingFramesChanged || entries[index].blockFrame != blockFrame
            entries[index].blockFrame = blockFrame
            // 复制按钮钉在窗头带右侧,几何与窗头绘制同源
            entries[index].button.frame = isTable
                ? layoutManager.tableCopyButtonRect(forCharacterRange: range, in: textContainer, at: origin)
                : layoutManager.codeButtonRect(forCharacterRange: range, in: textContainer, at: origin)
        }
        if deferTrackingRebuild {
            if trackingFramesChanged { trackingAreasDirty = true }
            return
        }
        if trackingFramesChanged || trackingAreasDirty || blockTrackingAreas.count != entries.count {
            trackingAreasDirty = false
            rebuildBlockTrackingAreas()
        }
    }

    /// 处理代码块 tracking area 的进入事件，不依赖窗口级 `acceptsMouseMovedEvents`。
    func handleMouseEntered(_ event: NSEvent) {
        guard let index = trackingIndex(from: event), entries.indices.contains(index) else { return }
        entries[index].button.setBlockHovered(true)
    }

    /// 处理代码块 tracking area 的离开事件；按钮自身仍有 tracking area，移动到按钮不会闪退。
    func handleMouseExited(_ event: NSEvent) {
        guard let index = trackingIndex(from: event), entries.indices.contains(index) else { return }
        entries[index].button.setBlockHovered(false)
    }

    /// 移除旧控件并取消其延迟反馈任务，确保流式重建不会遗留失效控件。
    private func removeAllButtons() {
        removeBlockTrackingAreas()
        for entry in entries {
            entry.button.removeFromSuperview()
        }
        entries.removeAll(keepingCapacity: true)
    }

    /// 依据最新代码框几何重建逐块 tracking area，hover 不进入 SwiftUI 状态树。
    private func rebuildBlockTrackingAreas() {
        guard let textView else { return }
        removeBlockTrackingAreas()
        for (index, entry) in entries.enumerated() where !entry.blockFrame.isEmpty {
            let area = NSTrackingArea(
                rect: entry.blockFrame,
                options: [.mouseEnteredAndExited, .activeAlways],
                owner: textView,
                userInfo: [Self.trackingIndexKey: index]
            )
            textView.addTrackingArea(area)
            blockTrackingAreas.append(area)
        }
    }

    /// 从代码块 tracking area 的 userInfo 中还原对应按钮下标。
    private func trackingIndex(from event: NSEvent) -> Int? {
        event.trackingArea?.userInfo?[Self.trackingIndexKey] as? Int
    }

    /// 从文本视图移除全部旧 tracking area，防止内容更新后旧范围继续响应。
    private func removeBlockTrackingAreas() {
        guard let textView else {
            blockTrackingAreas.removeAll()
            return
        }
        for area in blockTrackingAreas { textView.removeTrackingArea(area) }
        blockTrackingAreas.removeAll(keepingCapacity: true)
    }
}

/// 复刻旧 SwiftUI CodeBlock 的轻量原生按钮：hover 出现，复制后短暂显示 checkmark。
final class MarkdownCodeCopyButton: NSButton {
    /// 离屏快照里没有鼠标,hover-only 的按钮永远拍不到 → 快照模式下强制常显
    /// (与 `KeychainStore.bypass` 同类的离屏开关,生产路径恒为 false)。
    static var forceVisibleForSnapshot = false

    let code: String
    /// 静置态透明度:代码窗头常驻半透明,表格只在 hover 时浮出(0)。
    private let idleAlpha: CGFloat
    private var blockHovered = false
    private var buttonHovered = false
    private var copied = false
    private var resetWorkItem: DispatchWorkItem?
    private var hoverTrackingArea: NSTrackingArea?
    private let tooltipToken = UUID()

    init(code: String, idleAlpha: CGFloat = 0.5) {
        self.code = code
        self.idleAlpha = idleAlpha
        super.init(frame: .zero)
        configure()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        resetWorkItem?.cancel()
        let token = tooltipToken
        Task { @MainActor in WaiTooltip.shared.cancel(token: token) }
    }

    /// 配置图标、背景、辅助功能与点击动作，不参与父文本视图的尺寸计算。
    private func configure() {
        target = self
        action = #selector(copyCode)
        isBordered = false
        focusRingType = .none
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        setAccessibilityLabel("复制代码")
        wantsLayer = true
        layer?.cornerRadius = 5
        // 头部栏本身已是按钮的落点，按钮不再自带底色/描边，只在 hover 时浮出一层。
        layer?.backgroundColor = NSColor.clear.cgColor
        updateIcon()
        updateVisibility()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if hoverTrackingArea == nil {
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            hoverTrackingArea = area
        }
    }

    override func mouseEntered(with event: NSEvent) {
        buttonHovered = true
        updateVisibility()
        WaiTooltip.shared.schedule(token: tooltipToken, text: "复制代码") { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        buttonHovered = false
        updateVisibility()
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { WaiTooltip.shared.cancel(token: tooltipToken) }
    }

    /// 接收所属代码框的 hover 状态，避免按钮只能在鼠标已经移到自身时才出现。
    func setBlockHovered(_ hovered: Bool) {
        guard blockHovered != hovered else { return }
        blockHovered = hovered
        updateVisibility()
    }

    /// 将当前代码正文写入剪贴板，并显示 1.4 秒完成反馈。
    @objc private func copyCode() {
        WaiTooltip.shared.cancel(token: tooltipToken)
        MarkdownCodeClipboard.write(code)
        resetWorkItem?.cancel()
        copied = true
        updateIcon()
        updateVisibility()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.copied = false
            self.updateIcon()
            self.updateVisibility()
        }
        resetWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    /// 根据复制状态切换 SF Symbol 与前景色。
    private func updateIcon() {
        let symbol = copied ? "checkmark" : "square.on.square"
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        contentTintColor = NSColor.white.withAlphaComponent(copied ? 0.95 : 0.75)
    }

    /// 常驻在头部栏（弱显），hover 或复制反馈期间提亮并浮出底色。
    private func updateVisibility() {
        let active = blockHovered || buttonHovered || copied
        let target: CGFloat = (active || Self.forceVisibleForSnapshot) ? 1 : idleAlpha
        layer?.backgroundColor = NSColor.white
            .withAlphaComponent(buttonHovered ? 0.1 : 0).cgColor
        guard alphaValue != target else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = active ? 0.15 : 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = target
        }
    }
}
