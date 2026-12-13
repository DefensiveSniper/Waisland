import AppKit
import QuartzCore

// 一轮里连着的几张凭证取用回执叠成一摞(叠牌):收起时只露最新一张,第二、三张是压在下面的牌边,
// 其余透明地藏在首张底下;展开时同一组卡片从首张底下依次滑出,收起时原路滑回。
// 动画只有一个钟:回执浮层每帧推进 `ReceiptDeckMotion`,同时把占位行改成「最下面那张卡的底边」的高度,
// 正文跟着卡片一起挪;叠牌视图直接按进度与悬停更新子卡几何。

extension CardReceipt {
    /// 凭证取用回执(提供了、没有提供):连着两张以上就叠成一摞
    var stacksInDeck: Bool {
        if case .credential(let result) = body { return result.kind == .request }
        return false
    }
}

/// 叠牌的几何:卡片下标 0 是最新的一张(顶牌)。收起与展开两头的位置、缩放、透明度,中间按各张进度插值。
enum ReceiptDeckLayout {
    static let gap: CGFloat = 8
    /// 收起时第二、三张露出的牌边;悬停时舒展开
    private static let peek: [CGFloat] = [0, 6, 12]
    private static let peekHover: [CGFloat] = [0, 9, 18]
    private static let scale: [CGFloat] = [1, 0.97, 0.94]
    /// 牌边压暗(叠一层黑):卡片本身一直不透明,开合途中不会透出压在下面的字
    private static let dim: [Double] = [0, 0.22, 0.4]
    private static let dimHover: [Double] = [0, 0.1, 0.25]

    /// 收起时牌叠下方留的空:悬停舒展也不改高度(三张以上 18,两张 9)
    static func reserve(_ count: Int) -> CGFloat { count >= 3 ? 18 : 9 }

    struct Frame {
        var y: CGFloat
        var scale: CGFloat
        var dim: Double
    }

    static func frames(heights: [CGFloat], progress: [Double], hover: Bool) -> [Frame] {
        guard let top = heights.first else { return [] }
        var expandedY: CGFloat = 0
        return heights.indices.map { i in
            let depth = min(i, 2)
            let p = CGFloat(i < progress.count ? progress[i] : 0)
            // 收起时第四张起与第三张同位同大,压在它下面看不见;展开时从首张底下依次滑出
            let collapsedY = top - heights[i] + (hover ? peekHover : peek)[depth]
            let frame = Frame(y: collapsedY + (expandedY - collapsedY) * p,
                              scale: scale[depth] + (1 - scale[depth]) * p,
                              dim: (hover ? dimHover : dim)[depth] * Double(1 - p))
            expandedY += heights[i] + gap
            return frame
        }
    }

    /// 牌叠此刻要占的高度:最下面那张卡的底边,不低于收起时的高度
    static func height(heights: [CGFloat], progress: [Double]) -> CGFloat {
        guard let top = heights.first else { return 0 }
        let bottom = zip(frames(heights: heights, progress: progress, hover: false), heights)
            .map { $0.y + $1 }.max() ?? top
        return max(top + reserve(heights.count), bottom)
    }

    static func collapsedHeight(_ heights: [CGFloat]) -> CGFloat {
        (heights.first ?? 0) + reserve(heights.count)
    }

    static func expandedHeight(_ heights: [CGFloat]) -> CGFloat {
        heights.reduce(0, +) + gap * CGFloat(max(0, heights.count - 1))
    }
}

/// 一摞回执的开合进度,每张卡各一个 0(收起)… 1(展开)。由回执浮层的显示刷新钟推进。
@MainActor
final class ReceiptDeckMotion {
    /// 离屏出图用:固定在这个进度(0…1)上,不动画
    static var forcedProgress: Double?
    /// 离屏出图用:当作鼠标停在牌叠(或展开后的第二张)上
    static var forcedHover = false

    private(set) var progress: [Double]
    private(set) var expanded: Bool
    /// 卡片高度(下标 0 是顶牌),由浮层按当前卡宽量好;`heightsWidth` 是量的时候的卡宽
    var heights: [CGFloat] = []
    var heightsWidth: CGFloat = 0

    private var from: [Double] = []
    private var start: CFTimeInterval = 0
    private var delays: [Double] = []
    private(set) var isAnimating = false

    /// 每张卡走 0.36 秒,先快后慢;展开时越往下越晚动(每张 24ms),收起时最下面的先动(每张 18ms)
    static let duration = 0.36

    init(count: Int, expanded: Bool) {
        self.expanded = expanded
        progress = Array(repeating: Self.forcedProgress ?? (expanded ? 1 : 0), count: count)
    }

    /// cubic-bezier(0.2, 0.8, 0.2, 1.0)
    static func curveValue(at rawT: Double) -> Double {
        let t = min(1, max(0, rawT))
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        let cx = 3.0 * 0.2
        let bx = 3.0 * (0.2 - 0.2) - cx
        let ax = 1.0 - cx - bx
        var u = t
        for _ in 0..<6 {
            let x = ((ax * u + bx) * u + cx) * u - t
            let dx = (3.0 * ax * u + 2.0 * bx) * u + cx
            if abs(dx) < 1e-7 { break }
            u = min(max(u - x / dx, 0), 1)
        }
        let cy = 3.0 * 0.8
        let by = 3.0 * (1.0 - 0.8) - cy
        let ay = 1.0 - cy - by
        return min(max(((ay * u + by) * u + cy) * u, 0), 1)
    }

    /// 一摞里多了(或少了)回执:新来的排在最上面(下标 0),停在当前开合方向的终点
    func resize(to count: Int) {
        let added = count - progress.count
        guard added != 0 else { return }
        let rest: Double = Self.forcedProgress ?? (expanded ? 1 : 0)
        guard added > 0 else {
            progress = Array(repeating: rest, count: count)
            isAnimating = false
            return
        }
        progress = Array(repeating: rest, count: added) + progress
        if isAnimating {
            from = Array(repeating: rest, count: added) + from
            delays = Array(repeating: 0, count: added) + delays
        }
    }

    /// 改了开合目标:从各张此刻的位置出发,按新方向的错峰重新走
    func retarget(expanded: Bool, now: CFTimeInterval) {
        guard expanded != self.expanded else { return }
        self.expanded = expanded
        guard Self.forcedProgress == nil else { return }
        let n = progress.count
        from = progress
        delays = (0..<n).map { i in expanded ? Double(i) * 0.024 : Double(n - 1 - i) * 0.018 }
        start = now
        isAnimating = true
    }

    /// 推进到 `now`;走完了返回 false
    @discardableResult
    func step(now: CFTimeInterval) -> Bool {
        guard isAnimating else { return false }
        let target: Double = expanded ? 1 : 0
        let elapsed = now - start
        var done = true
        progress = progress.indices.map { i in
            let t = min(1, max(0, (elapsed - delays[i]) / Self.duration))
            if t < 1 { done = false }
            return from[i] + (target - from[i]) * Self.curveValue(at: t)
        }
        if done { isAnimating = false }
        return !done
    }
}

// MARK: - 原生 AppKit 回执槽与叠牌视图

/// 回执占位行上挂的纯 AppKit 容器：一张回执照常画卡片，一摞画叠牌。
@MainActor
final class ReceiptSlotNSView: FlippedNSView {
    private var singleCard: CardReceiptNSView?
    private var deckView: ReceiptDeckNSView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(spec: MarkdownReceiptSpec, motion: ReceiptDeckMotion?, onToggle: @escaping () -> Void) {
        if let motion, spec.isDeck {
            singleCard?.removeFromSuperview()
            singleCard = nil
            let deck = deckView ?? {
                let v = ReceiptDeckNSView()
                addSubview(v)
                deckView = v
                return v
            }()
            deck.configure(receipts: spec.receipts.reversed(), motion: motion, onToggle: onToggle)
        } else {
            deckView?.removeFromSuperview()
            deckView = nil
            let card = singleCard ?? {
                let v = CardReceiptNSView()
                addSubview(v)
                singleCard = v
                return v
            }()
            card.configure(receipt: spec.receipt, expanded: spec.expanded, onToggle: onToggle, trailingView: nil)
        }
        needsLayout = true
    }

    func syncDeckMotion() {
        deckView?.applyDeckLayout(animated: false)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func layout() {
        super.layout()
        singleCard?.frame = bounds
        deckView?.frame = bounds
    }
}

/// 纯 AppKit 叠牌视图：同一组卡片，收起时顶牌在上、两道牌边在下，展开时铺成一列。点任意一处开合。
@MainActor
final class ReceiptDeckNSView: FlippedNSView {
    private var receipts: [CardReceipt] = []
    private var motion: ReceiptDeckMotion?
    private var onToggle: (() -> Void)?

    private var wrappers: [DeckCardWrapperNSView] = []
    private let countCapsule = DeckCountCapsuleNSView()
    private var hoverDeck = false
    private var hoverCard: Int?
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(receipts: [CardReceipt], motion: ReceiptDeckMotion, onToggle: @escaping () -> Void) {
        let prevReceipts = self.receipts
        self.receipts = receipts
        self.motion = motion
        self.onToggle = onToggle

        let open = motion.expanded
        setAccessibilityLabel(open ? "收起 \(receipts.count) 张凭证回执" : "展开 \(receipts.count) 张凭证回执")

        // Reuse existing card wrappers when receipt IDs haven't changed (e.g. expand/collapse toggle).
        let sameIDs = wrappers.count == receipts.count
            && zip(prevReceipts, receipts).allSatisfy { $0.id == $1.id }
        if sameIDs {
            for i in receipts.indices where prevReceipts[i] != receipts[i] {
                wrappers[i].configure(
                    receipt: receipts[i],
                    trailingView: i == 0 ? countCapsule : nil,
                    onHover: makeHoverHandler(index: i)
                )
            }
            applyDeckLayout(animated: false)
            return
        }

        for w in wrappers { w.removeFromSuperview() }
        wrappers.removeAll(keepingCapacity: true)

        // 先加底层牌，最后加顶牌（index 0），确保 z-order 顶牌在最上。
        var built = Array<DeckCardWrapperNSView?>(repeating: nil, count: receipts.count)
        for i in stride(from: receipts.count - 1, through: 0, by: -1) {
            let wrapper = DeckCardWrapperNSView()
            wrapper.configure(
                receipt: receipts[i],
                trailingView: i == 0 ? countCapsule : nil,
                onHover: makeHoverHandler(index: i)
            )
            addSubview(wrapper)
            built[i] = wrapper
        }
        wrappers = built.compactMap { $0 }
        applyDeckLayout(animated: false)
    }

    private func makeHoverHandler(index i: Int) -> (Bool) -> Void {
        { [weak self] inside in
            guard let self else { return }
            if inside {
                self.hoverCard = i
            } else if self.hoverCard == i {
                self.hoverCard = nil
            }
            self.applyDeckLayout(animated: true)
        }
    }

    func applyDeckLayout(animated: Bool) {
        guard let motion else { return }
        let open = motion.expanded
        let deckHover = (hoverDeck || ReceiptDeckMotion.forcedHover) && !open
        let cardHover = open ? (hoverCard ?? (ReceiptDeckMotion.forcedHover ? 1 : nil)) : nil
        let frames = ReceiptDeckLayout.frames(heights: motion.heights, progress: motion.progress, hover: deckHover)
        let w = bounds.width

        countCapsule.configure(count: receipts.count, verb: open ? "收起" : "展开",
                               expanded: deckHover || cardHover != nil, animated: animated)

        let apply = {
            for (i, wrapper) in self.wrappers.enumerated() {
                let f = i < frames.count ? frames[i] : ReceiptDeckLayout.Frame(y: 0, scale: 1, dim: 0)
                let cardH = i < motion.heights.count ? motion.heights[i] : CardReceiptNSView.measureHeight(receipt: self.receipts[i], expanded: false, width: max(200, w))
                let lit = (deckHover && i == 0) || cardHover == i
                let liftY: CGFloat = (deckHover && i == 0) ? -2 : 0

                wrapper.frame = NSRect(x: 0, y: f.y + liftY, width: w, height: cardH)
                wrapper.applyOverlay(lit: lit, dim: CGFloat(f.dim), shadow: deckHover && i == 0, scale: f.scale)
            }
        }

        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                apply()
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            apply()
            CATransaction.commit()
        }
    }

    override func layout() {
        super.layout()
        applyDeckLayout(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
        if hoverDeck, WaiHoverGate.isSuppressed || !isPointerInsideHit {
            hoverDeck = false
            applyDeckLayout(animated: false)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !TranscriptScrollActivity.isScrolling, !WaiHoverGate.isSuppressed else { return }
        hoverDeck = true
        applyDeckLayout(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        hoverDeck = false
        hoverCard = nil
        applyDeckLayout(animated: true)
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onToggle?()
    }
}

@MainActor
private final class DeckCardWrapperNSView: FlippedNSView {
    private let card = CardReceiptNSView()
    private let highlightLayer = CALayer()
    private let dimLayer = CALayer()
    private var onHover: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        addSubview(card)

        highlightLayer.cornerRadius = 12
        highlightLayer.cornerCurve = .continuous
        highlightLayer.borderWidth = 1
        highlightLayer.backgroundColor = NSColor.clear.cgColor
        highlightLayer.borderColor = NSColor.clear.cgColor

        dimLayer.cornerRadius = 12
        dimLayer.cornerCurve = .continuous
        dimLayer.backgroundColor = NSColor.clear.cgColor

        layer?.addSublayer(highlightLayer)
        layer?.addSublayer(dimLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(receipt: CardReceipt, trailingView: NSView?, onHover: @escaping (Bool) -> Void) {
        self.onHover = onHover
        card.configure(receipt: receipt, expanded: false, onToggle: {}, trailingView: trailingView)
    }

    func applyOverlay(lit: Bool, dim: CGFloat, shadow: Bool, scale: CGFloat) {
        highlightLayer.backgroundColor = NSColor.white.withAlphaComponent(lit ? 0.03 : 0).cgColor
        highlightLayer.borderColor = NSColor.white.withAlphaComponent(lit ? 0.16 : 0).cgColor
        dimLayer.backgroundColor = NSColor.black.withAlphaComponent(dim).cgColor

        if shadow {
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.35
            layer?.shadowRadius = 8
            layer?.shadowOffset = CGSize(width: 0, height: -4)
        } else {
            layer?.shadowOpacity = 0
        }

        // 以底边中点为锚缩放
        let w = bounds.width
        let h = bounds.height
        var t = CATransform3DIdentity
        if abs(scale - 1) > 0.0005 {
            t = CATransform3DTranslate(t, w * 0.5 * (1 - scale), h * (1 - scale), 0)
            t = CATransform3DScale(t, scale, scale, 1)
        }
        layer?.transform = t
    }

    override func layout() {
        super.layout()
        card.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        highlightLayer.frame = bounds
        dimLayer.frame = bounds
        CATransaction.commit()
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
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(false)
    }
}

/// 顶牌右侧、时间前的次数胶囊：平时只有「N 次」宽，悬停时「展开 」或「收起 」从左边滑入。
@MainActor
final class DeckCountCapsuleNSView: FlippedNSView {
    private static let orange = NSColor(srgbRed: 1, green: 0.64, blue: 0, alpha: 1)

    private let verbLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private var expanded = false
    private var configuredCount = -1
    private var configuredVerb = ""
    private var hasConfigured = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 8.5
        layer?.cornerCurve = .circular
        layer?.borderWidth = 1

        for l in [verbLabel, countLabel] {
            l.font = .systemFont(ofSize: 11)
            l.textColor = Self.orange
            l.configureSingleLine(truncation: .byClipping)
            addSubview(l)
        }
        updateVisuals()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(count: Int, verb: String, expanded: Bool, animated: Bool) {
        guard !hasConfigured || configuredCount != count || configuredVerb != verb || self.expanded != expanded else {
            return
        }
        hasConfigured = true
        configuredCount = count
        configuredVerb = verb
        verbLabel.stringValue = verb + " "
        countLabel.stringValue = "\(count) 次"
        let changed = self.expanded != expanded
        self.expanded = expanded
        updateVisuals()
        invalidateIntrinsicContentSize()
        if changed, animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1.0)
                self.superview?.needsLayout = true
                self.superview?.layoutSubtreeIfNeeded()
            }
        } else {
            superview?.needsLayout = true
        }
    }

    private func updateVisuals() {
        verbLabel.alphaValue = expanded ? 1 : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = Self.orange.withAlphaComponent(expanded ? 0.14 : 0).cgColor
        layer?.borderColor = Self.orange.withAlphaComponent(expanded ? 0.6 : 0.4).cgColor
        CATransaction.commit()
    }

    override var intrinsicContentSize: NSSize {
        let countW = countLabel.fittedWidth
        let verbW = expanded ? verbLabel.fittedWidth : 0
        return NSSize(width: ceil(14 + verbW + countW), height: 17)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let countW = countLabel.fittedWidth
        let verbW = expanded ? verbLabel.fittedWidth : 0
        let lh = countLabel.fittedHeight
        let y = floor((h - lh) / 2)
        verbLabel.frame = NSRect(x: 7, y: y, width: verbW, height: lh)
        countLabel.frame = NSRect(x: 7 + verbW, y: y, width: countW, height: lh)
    }
}
