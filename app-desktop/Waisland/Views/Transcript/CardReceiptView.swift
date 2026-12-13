import AppKit
import QuartzCore
import SwiftUI

/// 一张回执(或一摞凭证回执)在正文里的占位参数。文本流里只留一条定高占位行,
/// 原生 `ReceiptSlotNSView` 直接浮在那条行上,整条回复仍是同一个选择域，零 `NSHostingView`。
/// 卡宽封顶 560:会话区比这宽时高度与宽度无关,拖动改宽不会重组正文。
final class MarkdownReceiptSpec: NSObject {
    /// 早的在前;两张以上是一摞(叠牌,见 ReceiptDeckNSView)
    let receipts: [CardReceipt]
    let expanded: Bool

    init(receipts: [CardReceipt], expanded: Bool) {
        precondition(!receipts.isEmpty)
        self.receipts = receipts
        self.expanded = expanded
    }

    convenience init(receipt: CardReceipt, expanded: Bool) {
        self.init(receipts: [receipt], expanded: expanded)
    }

    /// 单张就是那一张;一摞按最早那张记开合
    var receipt: CardReceipt { receipts[0] }
    var key: UUID { receipts[0].id }
    var isDeck: Bool { receipts.count > 1 }

    static let maxWidth: CGFloat = 560
    /// 卡片上下留白(占位行比卡片高这么多 ×2);两侧不再吃段间隔
    static let vPad: CGFloat = 8

    /// 叠牌开合动画进行中的占位行高度(含上下留白),按 `key`。组合器途中重排这一行时取它,不跳回静止高度。
    @MainActor static var liveHeights: [UUID: CGFloat] = [:]

    /// 卡宽:不超过 560,会话区更窄时随之收窄(按 8pt 取整,少重组几次)
    static func cardWidth(available: CGFloat) -> CGFloat {
        let stepped = (max(available, 0) / 8).rounded(.down) * 8
        return min(maxWidth, max(200, stepped))
    }

    /// 占位行高度 = 卡片(或牌叠)在该宽度下的实际高度 + 上下留白。
    @MainActor
    func height(available: CGFloat) -> CGFloat {
        if let live = Self.liveHeights[key] { return live }
        let width = Self.cardWidth(available: available)
        if isDeck, let forced = ReceiptDeckMotion.forcedProgress {
            let heights = cardHeights(width: width)
            let progress = Array(repeating: forced, count: heights.count)
            return ceil(ReceiptDeckLayout.height(heights: heights, progress: progress)) + Self.vPad * 2
        }
        if isDeck {
            let heights = cardHeights(width: width)
            let deck = expanded ? ReceiptDeckLayout.expandedHeight(heights) : ReceiptDeckLayout.collapsedHeight(heights)
            return ceil(deck) + Self.vPad * 2
        }
        return Self.cardHeight(receipt, expanded: expanded, width: width) + Self.vPad * 2
    }

    /// 一摞里各张卡(收起态)的高度,新的在前,与叠牌视图的下标一致
    @MainActor
    func cardHeights(width: CGFloat) -> [CGFloat] {
        receipts.reversed().map { Self.cardHeight($0, expanded: false, width: width) }
    }

    /// 一张卡在该宽度下的实际高度(不含留白)，纯 AppKit 测量并缓存。
    @MainActor
    static func cardHeight(_ receipt: CardReceipt, expanded: Bool, width: CGFloat) -> CGFloat {
        let key = "\(receipt.id.uuidString)|\(expanded)|\(Int(width))" as NSString
        if let cached = heights.object(forKey: key) { return CGFloat(cached.doubleValue) }
        let height = ceil(CardReceiptNSView.measureHeight(receipt: receipt, expanded: expanded, width: width))
        heights.setObject(NSNumber(value: Double(height)), forKey: key)
        return height
    }

    private static let heights: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 256
        return c
    }()

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? MarkdownReceiptSpec else { return false }
        return receipts == other.receipts && expanded == other.expanded
    }
}

/// 回执卡挂载:按 `.mdReceipt` 占位行逐条挂原生 `ReceiptSlotNSView`，正文内零 `NSHostingView`。
@MainActor
final class MarkdownReceiptOverlay: NSObject {
    private struct Entry {
        let range: NSRange
        let spec: MarkdownReceiptSpec
        let view: ReceiptSlotNSView
    }

    private weak var textView: SelectableMarkdownTextView?
    private var entries: [Entry] = []
    /// 每一摞的开合进度,按最早那张的 id;重挂视图时沿用,动画不断
    private var motions: [UUID: ReceiptDeckMotion] = [:]
    private nonisolated(unsafe) var clock: CADisplayLink?
    /// 点开 / 收起某张回执(一摞按最早那张的 id)。
    var onToggle: ((UUID) -> Void)?

    var count: Int { entries.count }
    var isAnimating: Bool { motions.values.contains(where: \.isAnimating) }

    init(textView: SelectableMarkdownTextView) {
        self.textView = textView
    }

    deinit {
        clock?.invalidate()
    }

    func reload(from attributedString: NSAttributedString) {
        guard let textView, attributedString.length > 0 else { removeAll(); return }
        var found: [(NSRange, MarkdownReceiptSpec)] = []
        attributedString.enumerateAttribute(.mdReceipt, in: NSRange(location: 0, length: attributedString.length)) {
            value, range, _ in
            guard let spec = value as? MarkdownReceiptSpec else { return }
            found.append((range, spec))
        }
        if found.count == entries.count,
           zip(found, entries).allSatisfy({ $0.0 == $1.range && $0.1.isEqual($1.spec) }) {
            layout()
            return
        }
        var next: [Entry] = []
        var keep: Set<UUID> = []
        for (i, (range, spec)) in found.enumerated() {
            let key = spec.key
            var motion: ReceiptDeckMotion?
            if spec.isDeck {
                let m = motions[key] ?? ReceiptDeckMotion(count: spec.receipts.count, expanded: spec.expanded)
                m.resize(to: spec.receipts.count)
                m.heightsWidth = 0
                if m.expanded != spec.expanded {
                    m.retarget(expanded: spec.expanded, now: CACurrentMediaTime())
                    startClock()
                }
                motions[key] = m
                keep.insert(key)
                motion = m
            }
            let slotView: ReceiptSlotNSView
            if i < entries.count {
                slotView = entries[i].view
                if !entries[i].spec.isEqual(spec) {
                    slotView.configure(spec: spec, motion: motion, onToggle: { [weak self] in self?.toggle(key) })
                }
            } else {
                slotView = ReceiptSlotNSView()
                slotView.configure(spec: spec, motion: motion, onToggle: { [weak self] in self?.toggle(key) })
                textView.addSubview(slotView, positioned: .above, relativeTo: nil)
            }
            next.append(Entry(range: range, spec: spec, view: slotView))
        }
        for stale in entries.dropFirst(found.count) { stale.view.removeFromSuperview() }
        for key in motions.keys where !keep.contains(key) {
            motions[key] = nil
            MarkdownReceiptSpec.liveHeights[key] = nil
        }
        entries = next
        layout()
    }

    private func toggle(_ key: UUID) {
        if let entry = entries.first(where: { $0.spec.key == key }), entry.spec.isDeck {
            MarkdownReceiptSpec.liveHeights[key] = entry.view.frame.height + MarkdownReceiptSpec.vPad * 2
        }
        onToggle?(key)
    }

    /// 性能探针用:不起显示刷新钟,由探针逐帧调 `advance(to:)`
    static var manualClock = false

    private func startClock() {
        guard clock == nil, !Self.manualClock, let textView else { return }
        let link = textView.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        clock = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        if !advance(to: CACurrentMediaTime()) {
            link.invalidate()
            clock = nil
        }
    }

    /// 把在动的叠牌推进到 `now`,并把各自的占位行改成牌叠此刻的高度。还有在动的返回 true。
    @discardableResult
    func advance(to now: CFTimeInterval) -> Bool {
        guard let textView, let storage = textView.textStorage else { return false }
        var active = false
        var changed = false
        storage.beginEditing()
        for entry in entries where entry.spec.isDeck {
            guard let motion = motions[entry.spec.key], motion.isAnimating else { continue }
            let moving = motion.step(now: now)
            entry.view.syncDeckMotion()
            let height = ceil(ReceiptDeckLayout.height(heights: motion.heights, progress: motion.progress))
                + MarkdownReceiptSpec.vPad * 2
            MarkdownReceiptSpec.liveHeights[entry.spec.key] = moving ? height : nil
            active = active || moving
            guard NSMaxRange(entry.range) <= storage.length,
                  storage.attribute(.mdReceipt, at: entry.range.location, effectiveRange: nil) != nil else { continue }
            let current = storage.attribute(.paragraphStyle, at: entry.range.location, effectiveRange: nil) as? NSParagraphStyle
            if current?.minimumLineHeight == height, current?.maximumLineHeight == height { continue }
            let para = NSMutableParagraphStyle()
            para.minimumLineHeight = height
            para.maximumLineHeight = height
            storage.addAttribute(.paragraphStyle, value: para, range: entry.range)
            changed = true
        }
        storage.endEditing()
        if changed {
            layout()
            textView.invalidateIntrinsicContentSize()
        } else if !active {
            // Flush tracking areas deferred during deck animation once settled.
            textView.layoutOverlaysIfNeeded()
        }
        return active
    }

    /// 卡片落在占位行里:左对齐、宽不超过 560,上下让出留白。
    func layout() {
        guard let textView,
              let layoutManager = textView.layoutManager as? MarkdownLayoutManager,
              let textContainer = textView.textContainer else { return }
        layoutManager.ensureLayout(for: textContainer)
        let origin = textView.textContainerOrigin
        for entry in entries {
            let band = layoutManager.stepLaneRect(forCharacterRange: entry.range, in: textContainer, at: origin)
            let pad = MarkdownReceiptSpec.vPad
            let width = MarkdownReceiptSpec.cardWidth(available: band.width)
            if entry.spec.isDeck, let motion = motions[entry.spec.key], motion.heightsWidth != width {
                motion.heights = entry.spec.cardHeights(width: width)
                motion.heightsWidth = width
            }
            entry.view.frame = NSRect(x: band.minX, y: band.minY + pad, width: width,
                                      height: max(0, band.height - pad * 2))
            if entry.spec.isDeck {
                entry.view.syncDeckMotion()
            }
        }
    }

    private func removeAll() {
        for entry in entries { entry.view.removeFromSuperview() }
        for key in motions.keys { MarkdownReceiptSpec.liveHeights[key] = nil }
        motions.removeAll()
        entries.removeAll(keepingCapacity: true)
        clock?.invalidate()
        clock = nil
    }

    /// 性能探针用:第一摞的张数、各张进度、卡框高与按开合状态应有的高度
    func deckCheckForProbe() -> String {
        guard let entry = entries.first(where: { $0.spec.isDeck }), let m = motions[entry.spec.key] else { return "没有叠牌" }
        let expected = m.expanded ? ReceiptDeckLayout.expandedHeight(m.heights) : ReceiptDeckLayout.collapsedHeight(m.heights)
        return String(format: "%d 张,进度 %@,卡框高 %.0f,应为 %.0f", entry.spec.receipts.count,
                      m.progress.map { String(format: "%.0f", $0) }.joined(separator: " "),
                      entry.view.frame.height, ceil(expected))
    }

    /// 性能探针用:点开或收起第一摞,返回它的 key
    @discardableResult
    func toggleFirstDeckForProbe() -> UUID? {
        guard let entry = entries.first(where: { $0.spec.isDeck }) else { return nil }
        toggle(entry.spec.key)
        return entry.spec.key
    }
}

// MARK: - 原生 AppKit 回执卡视图

/// 纯 AppKit 回执卡：问答、审批、凭证与后台命令起因行。
@MainActor
final class CardReceiptNSView: FlippedNSView {
    private static let green = NSColor(srgbRed: 0.43, green: 0.88, blue: 0.55, alpha: 1)
    private static let red = NSColor(srgbRed: 1, green: 0.54, blue: 0.5, alpha: 1)
    private static let orange = NSColor(srgbRed: 1, green: 0.65, blue: 0.23, alpha: 1)
    private static let cardBg = NSColor(srgbRed: 0.141, green: 0.141, blue: 0.149, alpha: 1)

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let measurer = CardReceiptNSView()

    private var receipt: CardReceipt?
    private var expanded = false
    private var onToggle: () -> Void = {}
    private weak var trailingView: NSView?

    // 卡片外观元素（execReport 模式下隐藏并改为 causeRow）
    private let causeIcon = NSImageView()
    private let causeLabel = NSTextField(wrappingLabelWithString: "")

    private let iconBadge = FlippedNSView()
    private let iconImage = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let statusPill = FlippedNSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let chevronButton = ReceiptChevronButton()

    private var bodyViews: [NSView] = []
    private(set) var computedHeight: CGFloat = 44

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true

        causeIcon.imageScaling = .scaleNone
        causeIcon.imageAlignment = .alignCenter
        causeLabel.isEditable = false
        causeLabel.isSelectable = false
        causeLabel.drawsBackground = false
        causeLabel.isBordered = false
        causeLabel.maximumNumberOfLines = 2
        causeLabel.lineBreakMode = .byTruncatingTail

        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 6
        iconBadge.layer?.cornerCurve = .continuous
        iconImage.imageScaling = .scaleNone
        iconImage.imageAlignment = .alignCenter
        iconBadge.addSubview(iconImage)

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        statusPill.wantsLayer = true
        statusPill.layer?.cornerRadius = 9
        statusPill.layer?.cornerCurve = .circular
        statusLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        statusLabel.configureSingleLine(truncation: .byClipping)
        statusPill.addSubview(statusLabel)

        timeLabel.font = .systemFont(ofSize: 11.5)
        timeLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        timeLabel.configureSingleLine(truncation: .byClipping)

        chevronButton.action = { [weak self] in self?.onToggle() }

        addSubview(causeIcon)
        addSubview(causeLabel)
        addSubview(iconBadge)
        addSubview(titleLabel)
        addSubview(statusPill)
        addSubview(timeLabel)
        addSubview(chevronButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func measureHeight(receipt: CardReceipt, expanded: Bool, width: CGFloat) -> CGFloat {
        let v = measurer
        v.configure(receipt: receipt, expanded: expanded, onToggle: {}, trailingView: nil)
        return v.layoutContent(width: width, commitFrames: false)
    }

    func configure(receipt: CardReceipt, expanded: Bool, onToggle: @escaping () -> Void, trailingView: NSView?) {
        self.receipt = receipt
        self.expanded = expanded
        self.onToggle = onToggle

        if self.trailingView !== trailingView {
            self.trailingView?.removeFromSuperview()
            self.trailingView = trailingView
            if let trailingView {
                addSubview(trailingView)
            }
        }

        for v in bodyViews { v.removeFromSuperview() }
        bodyViews.removeAll(keepingCapacity: true)

        if case .execReport(let report) = receipt.body {
            configureExecReport(report)
            needsLayout = true
            return
        }

        causeIcon.isHidden = true
        causeLabel.isHidden = true
        iconBadge.isHidden = false
        titleLabel.isHidden = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = Self.cardBg.cgColor
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        layer?.borderWidth = 1
        CATransaction.commit()

        let icon = Self.iconSpec(for: receipt)
        iconBadge.layer?.backgroundColor = icon.tint.withAlphaComponent(0.16).cgColor
        iconImage.image = waiSymbolImage(icon.symbol, pointSize: 11.5, weight: .semibold)
        iconImage.contentTintColor = icon.tint

        titleLabel.stringValue = Self.titleText(for: receipt)

        if case .approval(_, _, _, _, _, let approved) = receipt.body {
            let tint = approved ? Self.green : Self.red
            statusPill.isHidden = false
            statusPill.layer?.backgroundColor = tint.withAlphaComponent(0.16).cgColor
            statusLabel.textColor = tint
            statusLabel.stringValue = approved ? "已允许" : "已拒绝"
        } else {
            statusPill.isHidden = true
        }

        if let at = receipt.at {
            timeLabel.stringValue = Self.timeFormatter.string(from: at)
            timeLabel.isHidden = false
        } else {
            timeLabel.isHidden = true
        }

        let expandable = Self.canExpand(receipt)
        chevronButton.isHidden = !expandable
        if expandable {
            chevronButton.setExpanded(expanded)
        }

        switch receipt.body {
        case .execReport:
            break
        case .question(let answers):
            for answer in answers {
                let qa = ReceiptQAView(answer: answer, showHeader: answers.count > 1)
                addSubview(qa)
                bodyViews.append(qa)
            }
            if expanded {
                let detail = ReceiptQuestionDetailView(answers: answers)
                addSubview(detail)
                bodyViews.append(detail)
            }
        case .approval(_, _, let command, let cwd, let reason, let approved):
            let cmd = ReceiptCommandBoxView(command: command, approved: approved, expanded: expanded)
            addSubview(cmd)
            bodyViews.append(cmd)
            if expanded {
                let detail = ReceiptApprovalDetailView(cwd: cwd, reason: reason, approved: approved)
                addSubview(detail)
                bodyViews.append(detail)
            }
        case .credential(let result):
            if let purpose = result.purpose {
                let lbl = Self.makeWrappingLabel(purpose, font: .systemFont(ofSize: 12.5),
                                                 color: NSColor.white.withAlphaComponent(0.62))
                addSubview(lbl)
                bodyViews.append(lbl)
            }
            if !result.items.isEmpty {
                let box = ReceiptCredentialItemsView(items: result.items)
                addSubview(box)
                bodyViews.append(box)
            }
            if let note = result.note {
                let lbl = Self.makeWrappingLabel(note, font: .systemFont(ofSize: 12), color: Self.red)
                addSubview(lbl)
                bodyViews.append(lbl)
            }
        }
        needsLayout = true
    }

    private func configureExecReport(_ report: ExecReport) {
        iconBadge.isHidden = true
        titleLabel.isHidden = true
        statusPill.isHidden = true
        timeLabel.isHidden = true
        chevronButton.isHidden = true
        trailingView?.isHidden = true

        causeIcon.isHidden = false
        causeLabel.isHidden = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.cornerRadius = 0
        layer?.borderWidth = 0
        CATransaction.commit()

        causeIcon.image = waiSymbolImage(report.failed ? "exclamationmark.triangle" : "terminal",
                                         pointSize: 10.5, weight: .medium)
        causeIcon.contentTintColor = report.failed ? WaiNSInk.waiting : NSColor.white.withAlphaComponent(0.42)
        causeLabel.attributedStringValue = Self.renderCauseMarkdown(report.causeText)
    }

    override func layout() {
        super.layout()
        computedHeight = layoutContent(width: bounds.width, commitFrames: true)
    }

    @discardableResult
    private func layoutContent(width: CGFloat, commitFrames: Bool) -> CGFloat {
        guard let receipt, width > 1 else { return 44 }
        if case .execReport = receipt.body {
            let iconW: CGFloat = 14
            let textX = iconW + 6
            let textW = max(20, width - textX)
            let measured = Self.measureWrappingHeight(causeLabel, width: textW)
            let h = max(16, measured) + 6
            if commitFrames {
                causeIcon.frame = NSRect(x: 0, y: 4, width: iconW, height: 14)
                causeLabel.frame = NSRect(x: textX, y: 3, width: textW, height: measured)
            }
            return ceil(h)
        }

        let padH: CGFloat = 14
        let padV: CGFloat = 12
        let innerW = max(20, width - padH * 2)
        var y = padV

        // Header row (height 22)
        let headerH: CGFloat = 22
        if commitFrames {
            iconBadge.frame = NSRect(x: padH, y: y, width: 22, height: 22)
            iconImage.frame = iconBadge.bounds

            var rightX = width - padH
            if !chevronButton.isHidden {
                rightX -= 22
                chevronButton.frame = NSRect(x: rightX, y: y, width: 22, height: 22)
                rightX -= 9
            }
            if !timeLabel.isHidden {
                let tw = timeLabel.fittedWidth
                let th = timeLabel.fittedHeight
                rightX -= tw
                timeLabel.frame = NSRect(x: rightX, y: y + floor((headerH - th) / 2), width: tw, height: th)
                rightX -= 9
            }
            if let trailingView {
                trailingView.isHidden = false
                let size = trailingView.intrinsicContentSize
                rightX -= size.width
                trailingView.frame = NSRect(x: rightX, y: y + floor((headerH - size.height) / 2),
                                            width: size.width, height: size.height)
                rightX -= 9
            }

            var leftX = padH + 22 + 9
            var pillW: CGFloat = 0
            if !statusPill.isHidden {
                pillW = ceil(statusLabel.fittedWidth + 16)
            }
            let titleMaxW = max(0, rightX - leftX - (pillW > 0 ? (9 + pillW) : 0))
            let titleW = min(titleLabel.fittedWidth, titleMaxW)
            let titleH = titleLabel.fittedHeight
            titleLabel.frame = NSRect(x: leftX, y: y + floor((headerH - titleH) / 2), width: titleW, height: titleH)
            leftX += titleW

            if !statusPill.isHidden {
                leftX += 9
                let lh = statusLabel.fittedHeight
                let pillH = max(18, lh + 4)
                statusPill.frame = NSRect(x: leftX, y: y + floor((headerH - pillH) / 2), width: pillW, height: pillH)
                statusPill.layer?.cornerRadius = pillH / 2
                statusLabel.frame = NSRect(x: 8, y: floor((pillH - lh) / 2), width: pillW - 16, height: lh)
            }
        }
        y += headerH

        for view in bodyViews {
            y += 9
            let h: CGFloat
            if let measurable = view as? ReceiptMeasurableView {
                h = measurable.layoutAndMeasure(width: innerW, commitFrames: commitFrames)
            } else if let field = view as? NSTextField {
                h = Self.measureWrappingHeight(field, width: innerW)
            } else {
                h = 20
            }
            if commitFrames {
                view.frame = NSRect(x: padH, y: y, width: innerW, height: h)
            }
            y += h
        }
        return ceil(y + padV)
    }

    // MARK: - 元信息辅助

    private static func iconSpec(for receipt: CardReceipt) -> (symbol: String, tint: NSColor) {
        switch receipt.body {
        case .question: return ("questionmark.circle", green)
        case .approval: return ("terminal", orange)
        case .execReport: return ("terminal", NSColor.white.withAlphaComponent(0.5))
        case .credential(let result):
            if !result.accepted && result.note != nil { return ("exclamationmark.triangle", red) }
            guard result.accepted else { return ("key", NSColor.white.withAlphaComponent(0.5)) }
            return result.kind == .request ? ("key", orange) : ("tray.and.arrow.down", green)
        }
    }

    private static func titleText(for receipt: CardReceipt) -> String {
        switch receipt.body {
        case .execReport(let report): return report.causeText
        case .question(let answers):
            if answers.count > 1 { return "你回答了 WAI 的 \(answers.count) 个问题" }
            let header = answers.first?.header.trimmingCharacters(in: .whitespaces) ?? ""
            return header.isEmpty ? "你回答了 WAI 的提问" : "你回答了「\(header)」"
        case .approval(let kind, let subject, _, _, _, _):
            switch kind {
            case .command: return "WAI 想执行命令"
            case .fileChange: return "WAI 想修改文件"
            case .permissions: return "WAI 想申请权限"
            case .mcp: return "WAI 想调用 \(subject ?? "工具")"
            }
        case .credential(let result):
            let quoted = result.name.map { "「\($0)」" } ?? ""
            if result.kind == .save && !result.accepted && result.note != nil { return "没能存下凭证\(quoted)" }
            switch (result.kind, result.accepted) {
            case (.request, true): return "提供了凭证\(quoted)"
            case (.request, false): return "没有提供凭证"
            case (.save, true): return result.updated ? "更新了凭证\(quoted)" : "存下了凭证\(quoted)"
            case (.save, false): return "没有存凭证"
            }
        }
    }

    private static func canExpand(_ receipt: CardReceipt) -> Bool {
        switch receipt.body {
        case .question(let answers): return answers.contains { !$0.options.isEmpty }
        case .approval(_, _, _, let cwd, let reason, _): return cwd != nil || reason != nil
        case .credential, .execReport: return false
        }
    }

    fileprivate static func tildePath(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    fileprivate static func makeWrappingLabel(_ text: String, font: NSFont, color: NSColor,
                                              maxLines: Int = 0) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: text)
        f.font = font
        f.textColor = color
        f.isEditable = false
        f.isSelectable = false
        f.drawsBackground = false
        f.isBordered = false
        f.maximumNumberOfLines = maxLines
        f.lineBreakMode = maxLines > 0 ? .byTruncatingTail : .byWordWrapping
        return f
    }

    fileprivate static func measureWrappingHeight(_ field: NSTextField, width: CGFloat) -> CGFloat {
        field.preferredMaxLayoutWidth = width
        if let cell = field.cell {
            let rect = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude))
            return ceil(max(14, rect.height))
        }
        return ceil(max(14, field.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height))
    }

    private static func renderCauseMarkdown(_ text: String) -> NSAttributedString {
        let baseFont = NSFont.systemFont(ofSize: 12)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let color = NSColor.white.withAlphaComponent(0.5)
        let out = NSMutableAttributedString()
        let parts = text.components(separatedBy: "`")
        for (i, part) in parts.enumerated() where !part.isEmpty {
            let font = (i % 2 == 1) ? monoFont : baseFont
            out.append(NSAttributedString(string: part, attributes: [.font: font, .foregroundColor: color]))
        }
        return out
    }
}

@MainActor
private protocol ReceiptMeasurableView: NSView {
    func layoutAndMeasure(width: CGFloat, commitFrames: Bool) -> CGFloat
}

@MainActor
private final class ReceiptChevronButton: FlippedNSView {
    var action: (() -> Void)?
    private let icon = NSImageView()
    private let tooltipToken = UUID()
    private var expanded = false
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        icon.wantsLayer = true
        icon.image = waiSymbolImage("chevron.down", pointSize: 10, weight: .bold)
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.6)
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setExpanded(_ expanded: Bool) {
        self.expanded = expanded
        setAccessibilityLabel(expanded ? "收起详情" : "展开详情")
        WaiTooltip.shared.updateText(token: tooltipToken, text: expanded ? "收起" : "展开详情")
        updateRotation()
    }

    private func updateRotation() {
        icon.image = waiSymbolImage(expanded ? "chevron.up" : "chevron.down", pointSize: 10, weight: .bold)
    }

    override func layout() {
        super.layout()
        icon.frame = bounds
        updateRotation()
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
        guard !TranscriptScrollActivity.isScrolling, !WaiHoverGate.isSuppressed else { return }
        WaiTooltip.shared.schedule(token: tooltipToken, text: expanded ? "收起" : "展开详情") { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func mouseDown(with event: NSEvent) {
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            action?()
        }
    }

    deinit {
        let token = tooltipToken
        Task { @MainActor in WaiTooltip.shared.cancel(token: token) }
    }
}

@MainActor
private final class ReceiptQAView: FlippedNSView, ReceiptMeasurableView {
    private static let green = NSColor(srgbRed: 0.43, green: 0.88, blue: 0.55, alpha: 1)

    private let qBadge = ReceiptTagBadge(text: "问", accent: false)
    private let qLabel: NSTextField
    private let aBadge = ReceiptTagBadge(text: "答", accent: true)
    private let aLabel: NSTextField
    private let detailLabel: NSTextField?

    init(answer: CardReceipt.Answer, showHeader: Bool) {
        let qText = showHeader && !answer.header.isEmpty ? "\(answer.header)：\(answer.question)" : answer.question
        self.qLabel = CardReceiptNSView.makeWrappingLabel(qText, font: .systemFont(ofSize: 13),
                                                          color: NSColor.white.withAlphaComponent(0.62))
        self.aLabel = CardReceiptNSView.makeWrappingLabel(
            answer.answer,
            font: .systemFont(ofSize: 14, weight: answer.isCustom ? .medium : .semibold),
            color: NSColor.white.withAlphaComponent(0.95)
        )
        if let detail = answer.detail {
            self.detailLabel = CardReceiptNSView.makeWrappingLabel(detail, font: .systemFont(ofSize: 12),
                                                                   color: NSColor.white.withAlphaComponent(0.55))
        } else if answer.isCustom {
            self.detailLabel = CardReceiptNSView.makeWrappingLabel("没有用给出的选项，自己写的",
                                                                   font: .systemFont(ofSize: 12),
                                                                   color: NSColor.white.withAlphaComponent(0.55))
        } else {
            self.detailLabel = nil
        }
        super.init(frame: .zero)
        addSubview(qBadge)
        addSubview(qLabel)
        addSubview(aBadge)
        addSubview(aLabel)
        if let detailLabel { addSubview(detailLabel) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func layoutAndMeasure(width: CGFloat, commitFrames: Bool) -> CGFloat {
        let badgeSize = qBadge.intrinsicContentSize
        let textX = badgeSize.width + 9
        let textW = max(20, width - textX)

        let qH = CardReceiptNSView.measureWrappingHeight(qLabel, width: textW)
        let row1H = max(badgeSize.height, qH)
        if commitFrames {
            qBadge.frame = NSRect(x: 0, y: 1, width: badgeSize.width, height: badgeSize.height)
            qLabel.frame = NSRect(x: textX, y: 0, width: textW, height: qH)
        }

        let y2 = row1H + 6
        let aH = CardReceiptNSView.measureWrappingHeight(aLabel, width: textW)
        var dH: CGFloat = 0
        if let detailLabel {
            dH = CardReceiptNSView.measureWrappingHeight(detailLabel, width: textW)
        }
        let aTotal = aH + (dH > 0 ? 2 + dH : 0)
        let row2H = max(badgeSize.height, aTotal)
        if commitFrames {
            aBadge.frame = NSRect(x: 0, y: y2 + 1, width: badgeSize.width, height: badgeSize.height)
            aLabel.frame = NSRect(x: textX, y: y2, width: textW, height: aH)
            if let detailLabel {
                detailLabel.frame = NSRect(x: textX, y: y2 + aH + 2, width: textW, height: dH)
            }
        }
        return ceil(y2 + row2H)
    }
}

@MainActor
private final class ReceiptTagBadge: FlippedNSView {
    private static let green = NSColor(srgbRed: 0.43, green: 0.88, blue: 0.55, alpha: 1)
    private let label = NSTextField(labelWithString: "")

    init(text: String, accent: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = (accent ? Self.green.withAlphaComponent(0.16) : NSColor.white.withAlphaComponent(0.08)).cgColor

        label.stringValue = text
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = accent ? Self.green : NSColor.white.withAlphaComponent(0.62)
        label.configureSingleLine(truncation: .byClipping)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(label.fittedWidth + 12), height: ceil(label.fittedHeight + 2))
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 6, y: floor((bounds.height - lh) / 2), width: max(0, bounds.width - 12), height: lh)
    }
}

@MainActor
private final class ReceiptCommandBoxView: FlippedNSView, ReceiptMeasurableView {
    private let label: NSTextField

    init(command: String, approved: Bool, expanded: Bool) {
        let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        let color = NSColor.white.withAlphaComponent(approved ? 0.92 : 0.5)
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if !approved {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attrs[.strikethroughColor] = NSColor.white.withAlphaComponent(0.5)
        }
        let field = NSTextField(wrappingLabelWithString: "")
        field.attributedStringValue = NSAttributedString(string: command, attributes: attrs)
        field.isEditable = false
        field.isSelectable = false
        field.drawsBackground = false
        field.isBordered = false
        field.maximumNumberOfLines = expanded ? 0 : 3
        field.lineBreakMode = expanded ? .byCharWrapping : .byTruncatingTail
        self.label = field

        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func layoutAndMeasure(width: CGFloat, commitFrames: Bool) -> CGFloat {
        let textW = max(20, width - 20)
        let textH = CardReceiptNSView.measureWrappingHeight(label, width: textW)
        if commitFrames {
            label.frame = NSRect(x: 10, y: 7, width: textW, height: textH)
        }
        return ceil(textH + 14)
    }
}

@MainActor
private final class ReceiptCredentialItemsView: FlippedNSView, ReceiptMeasurableView {
    private var rows: [(label: NSTextField, value: NSTextField)] = []

    init(items: [CardReceipt.CredentialItem]) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor

        for item in items {
            let l = NSTextField(labelWithString: item.label)
            l.font = .systemFont(ofSize: 12)
            l.textColor = NSColor.white.withAlphaComponent(0.55)
            l.configureSingleLine(truncation: .byTruncatingTail)

            let v = NSTextField(labelWithString: item.value)
            v.font = item.monospaced ? .monospacedSystemFont(ofSize: 12.5, weight: .regular) : .systemFont(ofSize: 12.5)
            v.textColor = NSColor.white.withAlphaComponent(0.9)
            v.configureSingleLine(truncation: .byTruncatingMiddle)

            addSubview(l)
            addSubview(v)
            rows.append((l, v))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func layoutAndMeasure(width: CGFloat, commitFrames: Bool) -> CGFloat {
        var y: CGFloat = 7
        let valX: CGFloat = 10 + 64 + 10
        let valW = max(20, width - valX - 10)
        for (idx, row) in rows.enumerated() {
            let rowH = max(row.label.fittedHeight, row.value.fittedHeight)
            if commitFrames {
                row.label.frame = NSRect(x: 10, y: y, width: 64, height: rowH)
                row.value.frame = NSRect(x: valX, y: y, width: valW, height: rowH)
            }
            y += rowH + (idx + 1 < rows.count ? 4 : 0)
        }
        return ceil(y + 7)
    }
}

@MainActor
private final class ReceiptQuestionDetailView: FlippedNSView, ReceiptMeasurableView {
    private static let green = NSColor(srgbRed: 0.43, green: 0.88, blue: 0.55, alpha: 1)
    private let divider = WaiHairlineView(color: NSColor.white.withAlphaComponent(0.07))
    private var entries: [(icon: NSImageView?, label: NSTextField)] = []

    init(answers: [CardReceipt.Answer]) {
        super.init(frame: .zero)
        addSubview(divider)
        for answer in answers where !answer.options.isEmpty {
            let heading = CardReceiptNSView.makeWrappingLabel(
                answers.count > 1 ? "「\(answer.header)」的全部选项" : "全部选项",
                font: .systemFont(ofSize: 12), color: NSColor.white.withAlphaComponent(0.55)
            )
            addSubview(heading)
            entries.append((nil, heading))

            let chosenSet = Set(answer.answer.components(separatedBy: "、"))
            for option in answer.options {
                appendOption(option, chosen: chosenSet.contains(option))
            }
            if answer.isCustom {
                appendOption("其他：\(answer.answer)", chosen: true)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func appendOption(_ text: String, chosen: Bool) {
        let icon = NSImageView()
        icon.image = waiSymbolImage("checkmark", pointSize: 10, weight: .bold)
        icon.contentTintColor = Self.green
        icon.alphaValue = chosen ? 1 : 0
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        let label = CardReceiptNSView.makeWrappingLabel(
            text, font: .systemFont(ofSize: 12.5),
            color: NSColor.white.withAlphaComponent(chosen ? 0.95 : 0.45)
        )
        addSubview(icon)
        addSubview(label)
        entries.append((icon, label))
    }

    func layoutAndMeasure(width: CGFloat, commitFrames: Bool) -> CGFloat {
        if commitFrames {
            divider.frame = NSRect(x: 0, y: 0, width: width, height: 1)
        }
        var y: CGFloat = 8
        for (idx, entry) in entries.enumerated() {
            if let icon = entry.icon {
                let textX: CGFloat = 14 + 8
                let textW = max(20, width - textX)
                let h = CardReceiptNSView.measureWrappingHeight(entry.label, width: textW)
                if commitFrames {
                    icon.frame = NSRect(x: 0, y: y + 1, width: 14, height: 14)
                    entry.label.frame = NSRect(x: textX, y: y, width: textW, height: h)
                }
                y += h
            } else {
                let h = CardReceiptNSView.measureWrappingHeight(entry.label, width: width)
                if commitFrames {
                    entry.label.frame = NSRect(x: 0, y: y, width: width, height: h)
                }
                y += h
            }
            if idx + 1 < entries.count { y += 5 }
        }
        return ceil(y)
    }
}

@MainActor
private final class ReceiptApprovalDetailView: FlippedNSView, ReceiptMeasurableView {
    private let divider = WaiHairlineView(color: NSColor.white.withAlphaComponent(0.07))
    private var labels: [NSTextField] = []

    init(cwd: String?, reason: String?, approved: Bool) {
        super.init(frame: .zero)
        addSubview(divider)
        if let cwd {
            let text = approved
                ? "在 \(CardReceiptNSView.tildePath(cwd)) 执行"
                : "在 \(CardReceiptNSView.tildePath(cwd))，没有执行"
            let l = CardReceiptNSView.makeWrappingLabel(text, font: .systemFont(ofSize: 12),
                                                        color: NSColor.white.withAlphaComponent(0.55))
            addSubview(l)
            labels.append(l)
        }
        if let reason, !reason.isEmpty {
            let l = CardReceiptNSView.makeWrappingLabel("理由：\(reason)", font: .systemFont(ofSize: 12),
                                                        color: NSColor.white.withAlphaComponent(0.55))
            addSubview(l)
            labels.append(l)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func layoutAndMeasure(width: CGFloat, commitFrames: Bool) -> CGFloat {
        if commitFrames {
            divider.frame = NSRect(x: 0, y: 0, width: width, height: 1)
        }
        var y: CGFloat = 8
        for (idx, l) in labels.enumerated() {
            let h = CardReceiptNSView.measureWrappingHeight(l, width: width)
            if commitFrames {
                l.frame = NSRect(x: 0, y: y, width: width, height: h)
            }
            y += h
            if idx + 1 < labels.count { y += 5 }
        }
        return ceil(y)
    }
}

/// 回执卡 SwiftUI 轻量包装（供独立离屏截图入口复用原生 `CardReceiptNSView`）。
struct CardReceiptView: View {
    let receipt: CardReceipt
    let expanded: Bool
    let onToggle: () -> Void

    var body: some View {
        CardReceiptRepresentable(receipt: receipt, expanded: expanded, onToggle: onToggle)
    }
}

private struct CardReceiptRepresentable: NSViewRepresentable {
    let receipt: CardReceipt
    let expanded: Bool
    let onToggle: () -> Void

    func makeNSView(context: Context) -> CardReceiptNSView {
        let view = CardReceiptNSView()
        view.configure(receipt: receipt, expanded: expanded, onToggle: onToggle, trailingView: nil)
        return view
    }

    func updateNSView(_ view: CardReceiptNSView, context: Context) {
        view.configure(receipt: receipt, expanded: expanded, onToggle: onToggle, trailingView: nil)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CardReceiptNSView, context: Context) -> CGSize? {
        let w = proposal.width.flatMap { $0.isFinite && $0 > 1 ? $0 : nil } ?? MarkdownReceiptSpec.maxWidth
        let h = CardReceiptNSView.measureHeight(receipt: receipt, expanded: expanded, width: w)
        return CGSize(width: w, height: h)
    }
}
