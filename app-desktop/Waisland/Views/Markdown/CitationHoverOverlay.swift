import AppKit

/// 正文引用角标（`[N]`）的 hover 气泡。
///
/// 角标是渲染进 NSTextView 的 Markdown 链接，没有独立视图可挂 hover，所以**逐个角标建
/// tracking area**，靠 enter/exit 驱动。
///
/// 不走 `mouseMoved`：岛是 NSPanel，窗口未开 `acceptsMouseMovedEvents`，
/// 该事件根本不会送达（`MarkdownCodeCopyOverlay` 早前已踩过同一个坑）。
/// 也不用系统 `.toolTip`：约 1 秒延迟、样式不可控、只能单行纯文本。
///
/// 站点标题与 provider 来自 `CitationSourceStore`；查不到时降级成只显示域名与 URL。
@MainActor
final class CitationHoverOverlay {
    private struct Entry {
        let range: NSRange
        let url: String
        var frame: NSRect = .zero
    }

    private weak var textView: SelectableMarkdownTextView?
    private var entries: [Entry] = []
    private var trackingAreas: [NSTrackingArea] = []
    private var trackingAreasDirty = false
    private static let trackingIndexKey = "CitationHoverOverlay.index"

    init(textView: SelectableMarkdownTextView) {
        self.textView = textView
    }

    /// 按最新富文本重扫角标。与代码块按钮同理，流式阶段传 false 直接清空，
    /// 避免逐 token 重建 tracking area。
    func reload(from attributedString: NSAttributedString, enabled: Bool) {
        dismiss()
        guard enabled else {
            removeTrackingAreas()
            entries.removeAll(keepingCapacity: true)
            trackingAreasDirty = false
            return
        }
        let next = Self.citationEntries(in: attributedString)
        if next.count == entries.count,
           zip(next, entries).allSatisfy({ $0.0.range == $0.1.range && $0.0.url == $0.1.url }) {
            layout()
            return
        }
        removeTrackingAreas()
        entries = next
        trackingAreasDirty = true
        layout()
    }

    /// 依据 TextKit 已完成的几何刷新每个角标的命中矩形。
    func layout(deferTrackingRebuild: Bool = false) {
        guard let textView,
              let layoutManager = textView.layoutManager,
              let container = textView.textContainer, !entries.isEmpty else {
            if entries.isEmpty { removeTrackingAreas() }
            trackingAreasDirty = false
            return
        }
        if deferTrackingRebuild {
            trackingAreasDirty = true
            return
        }
        layoutManager.ensureLayout(for: container)
        let origin = textView.textContainerOrigin
        var changed = trackingAreasDirty || trackingAreas.count != entries.count
        for index in entries.indices {
            let glyphs = layoutManager.glyphRange(forCharacterRange: entries[index].range,
                                                  actualCharacterRange: nil)
            var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
            rect.origin.x += origin.x
            rect.origin.y += origin.y
            // 表格单元格里的角标随横滚平移;滚出窗外时命中区为空
            if let markdown = layoutManager as? MarkdownLayoutManager {
                rect = markdown.displayedRect(rect, forCharacterAt: entries[index].range.location,
                                              origin: origin)
            }
            changed = changed || entries[index].frame != rect
            entries[index].frame = rect
        }
        if changed {
            trackingAreasDirty = false
            rebuildTrackingAreas()
        }
    }

    func handleMouseEntered(_ event: NSEvent) {
        guard let index = trackingIndex(from: event), entries.indices.contains(index),
              let textView else { return }
        let entry = entries[index]
        let source = CitationSourceStore.shared.source(for: entry.url)
        guard let window = textView.window else { return }
        let inWindow = textView.convert(entry.frame, to: nil)
        CitationHoverPanel.shared.show(owner: self, title: source?.title, url: entry.url,
                                       provider: source?.provider, above: window.convertToScreen(inWindow),
                                       attachedTo: window)
    }

    func handleMouseExited(_ event: NSEvent) {
        guard trackingIndex(from: event) != nil else { return }
        dismiss()
    }

    func dismiss() {
        CitationHoverPanel.shared.hide(ifOwnedBy: self)
    }

    // MARK: - 内部

    /// 扫出所有引用角标区间。
    ///
    /// 认渲染阶段打的 `mdCitationBadge` 标记，不认普通链接：正文里的普通链接
    /// （如「参赛队伍页」）本身已有可读文字，再弹卡片纯属打扰；来源列表那几行同理。
    private static func citationEntries(in attributedString: NSAttributedString) -> [Entry] {
        var found: [Entry] = []
        let full = NSRange(location: 0, length: attributedString.length)
        attributedString.enumerateAttribute(.mdCitationBadge, in: full) { badge, range, _ in
            guard badge != nil,
                  let value = attributedString.attribute(.link, at: range.location, effectiveRange: nil)
            else { return }
            let url = (value as? URL)?.absoluteString ?? (value as? String) ?? ""
            guard !url.isEmpty else { return }
            found.append(Entry(range: range, url: url))
        }
        return found
    }

    private func rebuildTrackingAreas() {
        guard let textView else { return }
        removeTrackingAreas()
        for (index, entry) in entries.enumerated() where !entry.frame.isEmpty {
            let area = NSTrackingArea(
                rect: entry.frame,
                options: [.mouseEnteredAndExited, .activeAlways],
                owner: textView,
                userInfo: [Self.trackingIndexKey: index]
            )
            textView.addTrackingArea(area)
            trackingAreas.append(area)
        }
    }

    private func removeTrackingAreas() {
        guard let textView else {
            trackingAreas.removeAll()
            return
        }
        for area in trackingAreas { textView.removeTrackingArea(area) }
        trackingAreas.removeAll(keepingCapacity: true)
    }

    private func trackingIndex(from event: NSEvent) -> Int? {
        event.trackingArea?.userInfo?[Self.trackingIndexKey] as? Int
    }
}

/// 气泡本体。用无边框 panel 而非 subview：正文所在的滚动视图会裁剪超出边界的子视图，
/// 靠近顶部的角标气泡会被切掉。
@MainActor
private final class CitationHoverPanel: NSPanel {
    static let shared = CitationHoverPanel()
    private weak var owner: CitationHoverOverlay?
    private let titleLabel = NSTextField(labelWithString: "")
    private let urlLabel = NSTextField(labelWithString: "")
    private let providerLabel = NSTextField(labelWithString: "")
    /// 内容宽度必须是**确定值**：靠 fittingSize 自适应时，长 URL 会把自然宽度撑到远超
    /// 上限，而 panel 又被钳到上限，标签就溢出到卡片外。固定宽度后标签才会走截断。
    private var widthConstraint: NSLayoutConstraint!
    private static let minWidth: CGFloat = 220
    private static let maxWidth: CGFloat = 360
    private static let horizontalInset: CGFloat = 22

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        // 气泡不接收点击：鼠标穿透过去，选中/拖拽/复制正文的行为不受影响。
        ignoresMouseEvents = true

        let container = NSVisualEffectView()
        container.material = .popover
        container.blendingMode = .behindWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 8
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        container.layer?.masksToBounds = true

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 2
        titleLabel.preferredMaxLayoutWidth = 320

        urlLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        urlLabel.textColor = .tertiaryLabelColor
        // 与标题一致地做省略：URL 常长过卡片宽度，中间截断能同时保住域名与末段路径。
        urlLabel.lineBreakMode = .byTruncatingMiddle
        urlLabel.maximumNumberOfLines = 1
        urlLabel.cell?.truncatesLastVisibleLine = true

        providerLabel.font = .systemFont(ofSize: 10.5)
        providerLabel.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [titleLabel, urlLabel, providerLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 9, left: 11, bottom: 9, right: 11)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        // 长 URL 比卡片宽时,标签默认不肯缩、两头溢出(左边越过边距,与上下两行错开):
        // 降低横向抗压缩并钉住右边距,它才会在卡片宽度内中间截断。
        for label in [titleLabel, urlLabel, providerLabel] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor, constant: -11).isActive = true
        }
        container.translatesAutoresizingMaskIntoConstraints = false
        widthConstraint = container.widthAnchor.constraint(equalToConstant: Self.maxWidth)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            widthConstraint,
        ])
        contentView = container
    }

    func update(title: String?, url: String, provider: String?) {
        let host = URL(string: url)?.host ?? url
        // 拿不到站点标题时用域名兜底——hosted 路径的检索结果不回流内核，属常态而非异常。
        titleLabel.stringValue = (title?.isEmpty == false) ? title! : host
        urlLabel.stringValue = url
        if let provider, !provider.isEmpty {
            providerLabel.stringValue = "检索来源：\(CitationHoverPanel.providerLabel(provider))"
            providerLabel.isHidden = false
        } else {
            providerLabel.isHidden = true
        }

        // 先按各行的自然宽度定卡片宽度（钳在 min…max），再让标签在这个确定宽度里截断。
        // 顺序不能反：宽度未定时标签不会截断，长 URL 会把卡片撑破。
        let natural = [titleLabel, urlLabel, providerLabel]
            .filter { !$0.isHidden }
            .map { $0.cell?.cellSize(forBounds: NSRect(x: 0, y: 0,
                                                       width: CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)).width ?? 0 }
            .max() ?? Self.minWidth
        let width = min(max(natural + Self.horizontalInset, Self.minWidth), Self.maxWidth)
        widthConstraint.constant = width
        titleLabel.preferredMaxLayoutWidth = width - Self.horizontalInset
    }

    /// 与 AppServerBridge 的处理过程行保持同一套显示名。
    static func providerLabel(_ provider: String) -> String {
        switch provider {
        case "web_search": return "模型自带搜索"
        case "brave":      return "Brave"
        case "doubao":     return "豆包"
        default:           return provider
        }
    }

    func show(owner: CitationHoverOverlay, title: String?, url: String, provider: String?,
              above anchor: NSRect, attachedTo parent: NSWindow) {
        self.owner = owner
        update(title: title, url: url, provider: provider)
        if let oldParent = self.parent, oldParent !== parent {
            oldParent.removeChildWindow(self)
        }
        present(above: anchor, attachedTo: parent)
    }

    func hide(ifOwnedBy caller: CitationHoverOverlay) {
        guard owner === caller else { return }
        owner = nil
        parent?.removeChildWindow(self)
        orderOut(nil)
    }

    func present(above anchor: NSRect, attachedTo parent: NSWindow) {
        layoutIfNeededForFitting()
        // 宽度由 widthConstraint 定死（见 update），这里只取高度，避免又被内容撑宽。
        let width = widthConstraint.constant
        let height = max(contentView?.fittingSize.height ?? 0, 44)
        var origin = NSPoint(x: anchor.minX, y: anchor.maxY + 8)
        // 贴近屏幕边缘时回收，避免气泡被切。
        if let screen = parent.screen {
            let visible = screen.visibleFrame
            origin.x = min(origin.x, visible.maxX - width - 8)
            origin.x = max(origin.x, visible.minX + 8)
            // 顶部放不下就翻到角标下方。
            if origin.y + height > visible.maxY { origin.y = anchor.minY - height - 8 }
        }
        setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)),
                 display: true)
        if parent.childWindows?.contains(self) != true {
            parent.addChildWindow(self, ordered: .above)
        }
        orderFront(nil)
    }

    private func layoutIfNeededForFitting() {
        contentView?.layoutSubtreeIfNeeded()
    }
}
