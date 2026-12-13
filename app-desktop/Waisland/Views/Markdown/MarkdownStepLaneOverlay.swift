import AppKit
import QuartzCore
import SwiftUI

/// 一个 circle 的步骤车道参数:占位行高度由「收起一行 / 展开 N 行」算出,
/// overlay 直接读它渲染条目。闭包不入 spec —— 相等性只看数据(展开态在内,
/// 翻转才会触发 storage 重组),回调由 textView 侧按序号分发。
final class MarkdownStepLaneSpec: NSObject {
    let laneIndex: Int
    let steps: [AgentStep]
    let expanded: Bool
    /// 这一轮还在跑:标题是精灵状态(在想、在写字)。没有步骤时整条车道只有这一行标题
    let live: StepLaneLive?

    init(laneIndex: Int, steps: [AgentStep], expanded: Bool, live: StepLaneLive? = nil) {
        self.laneIndex = laneIndex
        self.steps = steps
        self.expanded = expanded
        self.live = live
    }

    /// 占位行高度:收起只留标题行,展开再加时间线(超过 10 行时是定高的滚动框)。
    /// 含自带的上下留白 —— 车道两侧不再吃段间隔(见 composer),间距全由这里定,贴正文更紧。
    var height: CGFloat {
        let shown = expanded ? steps : AgentStepTree.pinned(steps)
        return Self.summaryRow + StepTimeline.height(shown) + Self.vPad * 2
    }

    static let summaryRow: CGFloat = 24
    static var stepRow: CGFloat { StepTimeline.rowHeight }
    /// 车道上下留白;取代原本两侧各一个块间距(7),故整体比正文段之间更紧。
    static let vPad: CGFloat = 3

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? MarkdownStepLaneSpec else { return false }
        return laneIndex == other.laneIndex && expanded == other.expanded && steps == other.steps
            && live == other.live
    }
}

/// 纯 AppKit 步骤车道条目：顶部标题行 + 展开后的竖线时间线，零 `NSHostingView`。
@MainActor
final class StepLaneRowNSView: FlippedNSView {
    private let headerView = StepLaneHeaderNSView()
    private let droplistView = StepLaneDroplistNSView()

    private var steps: [AgentStep] = []
    private var expanded = false
    private var live: StepLaneLive?
    private var progress: CGFloat = 0
    private var followsLatest = false
    private var desktopStepPresenter: ((AgentStep) -> Void)?
    private var onToggle: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        addSubview(headerView)
        addSubview(droplistView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var preferredHeight: CGFloat {
        MarkdownStepLaneSpec.summaryRow + droplistView.preferredHeight + MarkdownStepLaneSpec.vPad * 2
    }

    func configure(steps: [AgentStep], expanded: Bool, live: StepLaneLive? = nil,
                   progress: CGFloat, followsLatest: Bool = false,
                   desktopStepPresenter: ((AgentStep) -> Void)? = nil,
                   onToggle: (() -> Void)?) {
        self.steps = steps
        self.expanded = expanded
        self.live = live
        self.progress = progress
        self.followsLatest = followsLatest
        self.desktopStepPresenter = desktopStepPresenter
        self.onToggle = onToggle

        headerView.configure(steps: steps, expanded: expanded, live: live,
                             chevronProgress: progress, onToggle: onToggle)
        droplistView.configure(steps: steps, progress: progress, followsLatest: followsLatest,
                               desktopStepPresenter: desktopStepPresenter)
        needsLayout = true
    }

    func setProgress(_ progress: CGFloat) {
        self.progress = progress
        headerView.setChevronProgress(progress)
        droplistView.setProgress(progress)
        needsLayout = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let vPad = MarkdownStepLaneSpec.vPad
        let headerH = MarkdownStepLaneSpec.summaryRow
        headerView.frame = NSRect(x: 0, y: vPad, width: w, height: headerH)
        let dropH = droplistView.preferredHeight
        droplistView.isHidden = dropH <= 0.5
        droplistView.frame = NSRect(x: 0, y: vPad + headerH, width: w, height: dropH)
    }
}

/// 步骤车道的纯 AppKit 子视图挂载(不进 TextKit 文本流):文本流里只留一条定高占位行,
/// 原生 `StepLaneRowNSView` 直接浮在那条行上 —— 整条回复保持同一个选择域，正文内零 `NSHostingView`。
@MainActor
final class MarkdownStepLaneOverlay: NSObject {
    private struct Entry {
        let range: NSRange
        let spec: MarkdownStepLaneSpec
        /// 第一次进到视口附近才建;离远了摘下来但留着
        var view: StepLaneRowNSView?
        var progress: CGFloat
        var currentHeight: CGFloat
        var band: NSRect = .zero
    }

    private struct LaneAnimation {
        let fromHeight: CGFloat
        var toHeight: CGFloat
        let fromProgress: CGFloat
        var toProgress: CGFloat
        let startTime: CFTimeInterval
    }

    /// 视口上下这么远以内的车道挂在视图树上。主窗口一页的消息行常驻,一长串会话有几十条车道,
    /// 全挂着的话每次更新 AppKit 都要把它们连同焦点视图遍历一遍,写字时每帧多好几毫秒。
    private static let mountMargin: CGFloat = 900
    /// 摘下来的距离比挂上的远一些,在边界附近来回滚不反复挂摘
    private static let unmountMargin: CGFloat = 1500
    private var updateScheduled = false

    private weak var textView: SelectableMarkdownTextView?
    private var entries: [Entry] = []
    private var activeAnimations: [Int: LaneAnimation] = [:]
    private nonisolated(unsafe) var displayLink: CADisplayLink?
    /// 点击某条车道的展开开关;由外部注入。
    var onToggle: ((Int) -> Void)?
    /// 主窗口点击某一步时弹出详情页;岛上为 nil。
    var desktopStepPresenter: ((AgentStep) -> Void)?

    var laneCount: Int { entries.count }
    var isAnimating: Bool { !activeAnimations.isEmpty }

    /// 性能探针用:已经露在视口里却没挂上的车道数,应当恒为 0
    var unmountedInViewForProbe: Int {
        guard let textView else { return 0 }
        let visible = textView.visibleRect
        guard !visible.isEmpty else { return 0 }
        return entries.filter { $0.band.intersects(visible) && $0.view?.superview !== textView }.count
    }

    init(textView: SelectableMarkdownTextView) {
        self.textView = textView
        super.init()
    }

    deinit {
        displayLink?.invalidate()
    }

    /// 按最新富文本重建条目。车道只在封板部分出现,流式尾巴不带车道。
    func reload(from attributedString: NSAttributedString) {
        guard let textView, attributedString.length > 0 else { removeAll(); return }
        var found: [(NSRange, MarkdownStepLaneSpec)] = []
        attributedString.enumerateAttribute(
            .mdStepLane,
            in: NSRange(location: 0, length: attributedString.length)
        ) { value, range, _ in
            guard let spec = value as? MarkdownStepLaneSpec else { return }
            found.append((range, spec))
        }
        // 结构没变且无进行中动画时原样保留，条目与 hover 状态不重建。
        if activeAnimations.isEmpty, found.count == entries.count,
           zip(found, entries).allSatisfy({ $0.0 == $1.range && $0.1.isEqual($1.spec) }) {
            layout()
            return
        }

        let canAnimate = textView.window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var oldByLane: [Int: Entry] = [:]
        oldByLane.reserveCapacity(entries.count)
        for entry in entries {
            oldByLane[entry.spec.laneIndex] = entry
        }

        var next: [Entry] = []
        var keptLanes: Set<Int> = []
        var pendingHeightOverrides: [(NSRange, CGFloat)] = []

        for (range, spec) in found {
            keptLanes.insert(spec.laneIndex)
            if let old = oldByLane.removeValue(forKey: spec.laneIndex) {
                var progress = spec.expanded ? CGFloat(1) : CGFloat(0)
                var currentHeight = spec.height
                if canAnimate, old.spec.expanded != spec.expanded, abs(old.currentHeight - spec.height) > 0.5 {
                    activeAnimations[spec.laneIndex] = LaneAnimation(
                        fromHeight: old.currentHeight,
                        toHeight: spec.height,
                        fromProgress: old.progress,
                        toProgress: spec.expanded ? 1 : 0,
                        startTime: CACurrentMediaTime()
                    )
                    progress = old.progress
                    currentHeight = old.currentHeight
                    pendingHeightOverrides.append((range, currentHeight))
                } else if var running = activeAnimations[spec.laneIndex], canAnimate {
                    running.toHeight = spec.height
                    running.toProgress = spec.expanded ? 1 : 0
                    activeAnimations[spec.laneIndex] = running
                    progress = old.progress
                    currentHeight = old.currentHeight
                    pendingHeightOverrides.append((range, currentHeight))
                } else {
                    activeAnimations.removeValue(forKey: spec.laneIndex)
                }
                if let view = old.view, !old.spec.isEqual(spec) {
                    configure(view, spec: spec, progress: progress)
                }
                next.append(Entry(range: range, spec: spec, view: old.view,
                                  progress: progress, currentHeight: currentHeight))
            } else {
                activeAnimations.removeValue(forKey: spec.laneIndex)
                next.append(Entry(range: range, spec: spec, view: nil,
                                  progress: spec.expanded ? 1 : 0, currentHeight: spec.height))
            }
        }
        for stale in oldByLane.values { stale.view?.removeFromSuperview() }
        for lane in activeAnimations.keys where !keptLanes.contains(lane) {
            activeAnimations.removeValue(forKey: lane)
        }
        entries = next

        // 首帧将占位行拉回起始高度，避免下方正文先瞬跳一帧。
        if !pendingHeightOverrides.isEmpty {
            applyPlaceholderHeights(pendingHeightOverrides)
        }
        if activeAnimations.isEmpty {
            stopDisplayLink()
        } else {
            startDisplayLinkIfNeeded()
        }
        layout()
    }

    private func configure(_ view: StepLaneRowNSView, spec: MarkdownStepLaneSpec, progress: CGFloat) {
        view.configure(
            steps: spec.steps,
            expanded: spec.expanded,
            live: spec.live,
            progress: progress,
            desktopStepPresenter: desktopStepPresenter,
            onToggle: { [weak self] in self?.onToggle?(spec.laneIndex) }
        )
    }

    private func makeView(for entry: Entry) -> StepLaneRowNSView {
        let view = StepLaneRowNSView()
        configure(view, spec: entry.spec, progress: entry.progress)
        return view
    }

    private func applyPlaceholderHeights(_ updates: [(NSRange, CGFloat)]) {
        guard let storage = textView?.textStorage, !updates.isEmpty else { return }
        storage.beginEditing()
        for (range, height) in updates where NSMaxRange(range) <= storage.length {
            let para = NSMutableParagraphStyle()
            para.minimumLineHeight = height
            para.maximumLineHeight = height
            storage.addAttribute(.paragraphStyle, value: para, range: range)
        }
        storage.endEditing()
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil, let textView else { return }
        let link = textView.displayLink(target: self, selector: #selector(stepAnimations))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func stepAnimations() {
        guard let textView,
              let layoutManager = textView.layoutManager as? MarkdownLayoutManager,
              let textContainer = textView.textContainer,
              !activeAnimations.isEmpty else {
            stopDisplayLink()
            return
        }
        let now = CACurrentMediaTime()
        let snapToEnd = textView.window == nil
        var heightUpdates: [(NSRange, CGFloat)] = []
        var finished: [Int] = []

        for i in entries.indices {
            let lane = entries[i].spec.laneIndex
            guard let anim = activeAnimations[lane] else { continue }
            let rawT = snapToEnd ? 1.0 : min(max((now - anim.startTime) / StepLaneMotion.duration, 0), 1)
            let eased = CGFloat(StepLaneMotion.easeInOut(rawT))
            let height = rawT >= 1 ? anim.toHeight : anim.fromHeight + (anim.toHeight - anim.fromHeight) * eased
            let progress = rawT >= 1 ? anim.toProgress : anim.fromProgress + (anim.toProgress - anim.fromProgress) * eased
            entries[i].currentHeight = height
            entries[i].progress = progress
            entries[i].view?.setProgress(progress)
            heightUpdates.append((entries[i].range, height))
            if rawT >= 1 { finished.append(lane) }
        }
        for lane in finished { activeAnimations.removeValue(forKey: lane) }
        let animating = !activeAnimations.isEmpty
        if !animating { stopDisplayLink() }

        applyPlaceholderHeights(heightUpdates)
        layoutManager.ensureLayout(for: textContainer)
        textView.layoutCodeCopyButtons(deferTrackingRebuild: animating)
        textView.layoutCitationHover(deferTrackingRebuild: animating)
        textView.setNeedsDisplay(textView.bounds, avoidAdditionalLayout: true)
        textView.invalidateIntrinsicContentSize()
    }

    /// 下一拍再算:这一刻行的位置可能还没摆好
    func scheduleMountUpdate() {
        guard !updateScheduled, !entries.isEmpty else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.updateScheduled = false
            self?.updateMounts()
        }
    }

    /// 文字视图要画这一块了:里面有没挂上的车道,说明它已经露出来,补挂
    func noteDrawing(_ rect: NSRect) {
        if entries.contains(where: { $0.view?.superview == nil && $0.band.intersects(rect) }) {
            scheduleMountUpdate()
        }
    }

    /// 按当前滚动位置挂上近处的车道、摘下远处的。不在窗口或滚动区里时全挂(离屏出图、测试)。
    func updateMounts() {
        guard let textView, !entries.isEmpty else { return }
        var viewport: NSRect?
        if textView.window != nil, let clip = textView.enclosingScrollView?.contentView {
            viewport = textView.convert(clip.bounds, from: clip)
        }
        for i in entries.indices {
            let band = entries[i].band
            let mounted = entries[i].view?.superview === textView
            let wanted: Bool
            if let viewport {
                let margin = mounted ? Self.unmountMargin : Self.mountMargin
                wanted = viewport.insetBy(dx: 0, dy: -margin).intersects(band)
            } else {
                wanted = true
            }
            if wanted {
                let view = entries[i].view ?? makeView(for: entries[i])
                entries[i].view = view
                if view.frame != band { view.frame = band }
                if !mounted { textView.addSubview(view, positioned: .above, relativeTo: nil) }
            } else if mounted {
                entries[i].view?.removeFromSuperview()
            }
        }
    }

    /// 把每个条目定位到它那条占位行的位置(TextKit 已完成排版后调用)。
    func layout() {
        guard let textView,
              let layoutManager = textView.layoutManager as? MarkdownLayoutManager,
              let textContainer = textView.textContainer else { return }
        layoutManager.ensureLayout(for: textContainer)
        let origin = textView.textContainerOrigin
        for i in entries.indices {
            entries[i].band = layoutManager.stepLaneRect(forCharacterRange: entries[i].range,
                                                         in: textContainer, at: origin)
        }
        updateMounts()
    }

    private func removeAll() {
        stopDisplayLink()
        activeAnimations.removeAll()
        for entry in entries { entry.view?.removeFromSuperview() }
        entries.removeAll(keepingCapacity: true)
    }
}

/// 一个 circle 的步骤条目（SwiftUI 轻量包装，供阶段 3B 前的过渡路径使用）。
struct StepLaneRow: View {
    let steps: [AgentStep]
    let expanded: Bool
    var live: StepLaneLive? = nil
    var reveal: StepLaneRevealModel? = nil
    let onToggle: () -> Void
    @StateObject private var localReveal: StepLaneRevealModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.desktopStepPresenter) private var desktopStepPresenter

    init(steps: [AgentStep], expanded: Bool, live: StepLaneLive? = nil,
         reveal: StepLaneRevealModel? = nil, onToggle: @escaping () -> Void) {
        self.steps = steps
        self.expanded = expanded
        self.live = live
        self.reveal = reveal
        self.onToggle = onToggle
        _localReveal = StateObject(wrappedValue: StepLaneRevealModel(expanded: expanded))
    }

    var body: some View {
        StepLaneRowBridge(
            steps: steps,
            expanded: expanded,
            live: live,
            reveal: reveal ?? localReveal,
            desktopStepPresenter: desktopStepPresenter,
            onToggle: onToggle
        )
        .onChange(of: expanded) { _, next in
            if reveal == nil {
                localReveal.animate(to: next, reduceMotion: reduceMotion)
            }
        }
    }
}

private struct StepLaneRowBridge: View {
    let steps: [AgentStep]
    let expanded: Bool
    let live: StepLaneLive?
    @ObservedObject var reveal: StepLaneRevealModel
    let desktopStepPresenter: ((AgentStep) -> Void)?
    let onToggle: () -> Void

    var body: some View {
        let h = MarkdownStepLaneSpec.summaryRow
            + StepLaneDroplistNSView.height(steps: steps, progress: reveal.progress)
            + MarkdownStepLaneSpec.vPad * 2
        StepLaneRowRepresentable(
            steps: steps,
            expanded: expanded,
            live: live,
            progress: reveal.progress,
            desktopStepPresenter: desktopStepPresenter,
            onToggle: onToggle
        )
        .frame(height: h)
    }
}

private struct StepLaneRowRepresentable: NSViewRepresentable {
    let steps: [AgentStep]
    let expanded: Bool
    let live: StepLaneLive?
    let progress: CGFloat
    let desktopStepPresenter: ((AgentStep) -> Void)?
    let onToggle: () -> Void

    func makeNSView(context: Context) -> StepLaneRowNSView {
        let view = StepLaneRowNSView()
        view.configure(steps: steps, expanded: expanded, live: live, progress: progress,
                       desktopStepPresenter: desktopStepPresenter, onToggle: onToggle)
        return view
    }

    func updateNSView(_ view: StepLaneRowNSView, context: Context) {
        view.configure(steps: steps, expanded: expanded, live: live, progress: progress,
                       desktopStepPresenter: desktopStepPresenter, onToggle: onToggle)
    }
}
