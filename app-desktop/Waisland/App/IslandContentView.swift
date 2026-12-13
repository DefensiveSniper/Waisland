import AppKit
import Combine
import QuartzCore

/// 生产环境的岛内容容器：外壳由单一 CALayer 绘制，收束与展开态均使用纯 AppKit 视图。
/// 展开视图保持最终固定宽度，窗口动画只改变裁剪区域，避免逐帧回流 Markdown/TextKit。
@MainActor
final class IslandContentView: NSView {
    private let viewModel: IslandViewModel
    private let collapsedView: CollapsedPillNSView
    private let expandedView: IslandExpandedNSView
    private let rimView = ThemeSlotNSView(slotID: .islandInnerRim)
    private let shapeMask = CAShapeLayer()
    private var expandedSize = CGSize(width: Layout.expandedWidth,
                                      height: Layout.composerHeight)
    private var collapsedSize = CGSize(width: Layout.leftWing + Layout.rightWing,
                                       height: Layout.collapsedHeight)
    private var isChromeOnlyTransition = false
    private var collapsedHovering = false
    private var rimLineWidth: CGFloat = 1.5
    private var rimSyncScheduled = false
    private var cancellables: Set<AnyCancellable> = []
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    /// 自检只读：无论 Panel 当前多窄，展开视图宽度必须始终保持最终 680pt。
    var expandedHostSize: CGSize { expandedView.frame.size }
    /// 自检只读：展开视图当前摆位，核对与外壳是否对齐。
    var expandedHostFrame: CGRect { expandedView.frame }

    /// 自检只读：当前露出的稳定态内容（两棵树都藏着 = 转场中的纯黑外壳）。
    var visibleStableMode: IslandViewModel.Mode? {
        if !collapsedView.isHidden { return .collapsed }
        if !expandedView.isHidden { return .expanded }
        return nil
    }

    override var isFlipped: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(viewModel: IslandViewModel) {
        self.viewModel = viewModel
        collapsedView = CollapsedPillNSView(viewModel: viewModel)
        expandedView = IslandExpandedNSView(viewModel: viewModel)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.mask = shapeMask
        autoresizingMask = [.width, .height]

        collapsedView.autoresizingMask = []
        expandedView.autoresizingMask = []
        collapsedView.isHidden = true
        expandedView.isHidden = true
        collapsedView.onHoverChanged = { [weak self] hovering in
            guard let self, self.collapsedHovering != hovering else { return }
            self.collapsedHovering = hovering
            self.syncInnerRim()
        }

        // 仅沿左右壁与底圆角向内描边，顶边保持开放以与物理刘海无缝衔接。
        let initialLineWidth = rimLineWidth
        rimView.customPathProvider = { rect in
            Self.innerRimPath(in: rect, lineWidth: initialLineWidth)
        }
        rimView.isHidden = true

        addSubview(expandedView)
        addSubview(collapsedView)
        addSubview(rimView)

        viewModel.objectWillChange
            .sink { [weak self] _ in self?.scheduleRimSync() }
            .store(in: &cancellables)
        viewModel.voice.objectWillChange
            .sink { [weak self] _ in self?.scheduleRimSync() }
            .store(in: &cancellables)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncInnerRim() }
        }
        syncInnerRim()
    }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 更新两个稳定态的最终尺寸；展开视图只在这里一次性落位，绝不在转场逐帧改变宽高。
    func updateStableSizes(collapsed: CGSize, expanded: CGSize) {
        guard collapsed != collapsedSize || expanded != expandedSize
                || collapsedView.frame.size != collapsed || expandedView.frame.size != expanded else { return }
        collapsedSize = collapsed
        expandedSize = expanded
        if collapsedView.frame.size != collapsed { collapsedView.frame.size = collapsed }
        if expandedView.frame.size != expanded { expandedView.frame.size = expanded }
        positionHosts(includeHidden: true)
        needsLayout = true
    }

    /// 转场临界区只保留纯黑外壳，隐藏两棵内容树以停表并排除命中与抢焦点。
    func showChromeOnly() {
        isChromeOnlyTransition = true
        collapsedHovering = false
        collapsedView.isHidden = true
        expandedView.isHidden = true
        syncInnerRim()
    }

    /// 同步切换到稳定态内容；展开正文只在窗口 frame 落稳后显示并完成即时布局。
    func showStable(mode: IslandViewModel.Mode) {
        isChromeOnlyTransition = false
        positionHosts(includeHidden: true)
        collapsedView.isHidden = mode != .collapsed
        expandedView.isHidden = mode != .expanded
        if mode == .collapsed {
            collapsedView.syncNow()
        } else {
            collapsedHovering = false
            expandedView.syncNow()
            expandedView.layoutSubtreeIfNeeded()
        }
        syncInnerRim()
        needsLayout = true
    }

    /// 展开落定前以最终固定尺寸预热一次展开视图布局，再恢复隐藏。
    func prepareExpandedContent() {
        let hidden = expandedView.isHidden
        let alpha = expandedView.alphaValue
        expandedView.alphaValue = 0
        positionHosts(includeHidden: true)
        expandedView.isHidden = false
        expandedView.syncNow()
        layoutSubtreeIfNeeded()
        expandedView.layoutSubtreeIfNeeded()
        expandedView.isHidden = hidden
        expandedView.alphaValue = alpha
    }

    /// 展开完成后显式聚焦常驻原生输入框，并确保可编辑态立即生效。
    func focusComposer(in panel: NSWindow) {
        guard !expandedView.isHidden,
              let input = firstSubview(of: SubmittableTextView.self, in: expandedView) else { return }
        input.isEditable = true
        input.isSelectable = true
        panel.makeFirstResponder(input)
        input.setSelectedRange(NSRange(location: (input.string as NSString).length, length: 0))
    }

    /// 会话区是否一行都没 realize：内容超出一屏但子树无任何文本视图。
    nonisolated static func transcriptLooksBlank(textViewCount: Int, docHeight: CGFloat, clipHeight: CGFloat) -> Bool {
        clipHeight > 0 && docHeight > clipHeight + 1 && textViewCount == 0
    }

    /// 展开后自检会话区是否空转。
    func transcriptBlankCheck() -> Bool {
        guard let scroll = transcriptScrollView(), let doc = scroll.documentView else { return false }
        return Self.transcriptLooksBlank(textViewCount: countTextViews(in: doc),
                                         docHeight: doc.frame.height,
                                         clipHeight: scroll.contentView.bounds.height)
    }

    private func transcriptScrollView() -> NSScrollView? {
        var scrolls: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView { scrolls.append(scroll) }
            view.subviews.forEach(walk)
        }
        walk(expandedView)
        if let transcriptScroll = scrolls.first(where: { $0 is TranscriptNSScrollView }) {
            return transcriptScroll
        }
        return scrolls.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    private func countTextViews(in view: NSView) -> Int {
        (view is NSTextView ? 1 : 0) + view.subviews.reduce(0) { $0 + countTextViews(in: $1) }
    }

    /// 展开后标脏会话区可见区域以强制重绘。
    func refreshTranscriptDisplay() {
        guard let scroll = transcriptScrollView(), let doc = scroll.documentView else { return }
        markDirty(doc, in: scroll.contentView.bounds)
    }

    private func markDirty(_ view: NSView, in visible: NSRect) {
        let rect = view.convert(visible, from: view.enclosingScrollView?.contentView ?? view)
        let local = rect.intersection(view.bounds)
        guard !local.isEmpty else { return }
        view.setNeedsDisplay(local)
        view.subviews.forEach { markDirty($0, in: visible) }
    }

    override func layout() {
        super.layout()
        let radius = min(bounds.height / 2, Layout.maxCornerRadius)
        // mask 是独立 CALayer，关闭隐式动画避免裁剪路径滞后窗口动画 0.25s。
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeMask.frame = bounds
        shapeMask.path = Self.chromePath(in: bounds, radius: radius)
        CATransaction.commit()
        if rimView.frame != bounds {
            rimView.frame = bounds
            rimView.needsDisplay = true
        }
        positionHosts()
    }

    private func scheduleRimSync() {
        guard !rimSyncScheduled else { return }
        rimSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.rimSyncScheduled = false
            self.syncInnerRim()
        }
    }

    /// 按岛形态与工作态动态调节内描边透明度，转场与静默收起态直接隐藏。
    private func syncInnerRim() {
        let store = ThemeStore.shared
        guard !isChromeOnlyTransition,
              !store.active.isDefault,
              let spec = store.active.slot(.islandInnerRim),
              store.isOrnamentActive(for: spec.requiredLevel) else {
            rimView.borderGlowOpacityOverride = 0
            rimView.isHidden = true
            return
        }
        let isWorking = viewModel.isBusy
            || viewModel.isReconfiguringAgent
            || viewModel.voice.state == .listening
            || viewModel.chatSessions.contains { $0.isBusy }
        let baseOpacity: Double
        if isWorking {
            baseOpacity = spec.busyOpacity ?? spec.expandedOpacity ?? spec.opacity ?? 0.85
        } else if !expandedView.isHidden {
            baseOpacity = spec.expandedOpacity ?? spec.opacity ?? 0.72
        } else if collapsedHovering {
            baseOpacity = spec.hoverOpacity ?? spec.idleOpacity ?? 0.0
        } else {
            baseOpacity = spec.idleOpacity ?? 0.0
        }
        let scale: CGFloat = store.ornamentLevel == .subtle ? 0.68 : 1.0
        let effective = CGFloat(max(0, min(1, baseOpacity))) * scale
        let lineWidth = CGFloat(spec.lineWidth ?? 1.5)
        if abs(lineWidth - rimLineWidth) > 0.01 {
            rimLineWidth = lineWidth
            rimView.customPathProvider = { rect in
                Self.innerRimPath(in: rect, lineWidth: lineWidth)
            }
        }
        rimView.borderGlowOpacityOverride = effective
        rimView.isHidden = effective <= 0.005
    }

    /// 翻转坐标系下的三边开放内描路径，避免顶边描线破坏物理刘海贴合。
    nonisolated private static func innerRimPath(in rect: CGRect, lineWidth: CGFloat) -> CGPath {
        let inset = lineWidth / 2
        let radius = min(rect.height / 2, Layout.maxCornerRadius)
        let innerRadius = max(0, min(radius - inset, min(rect.width - lineWidth, rect.height - inset) / 2))
        let left = rect.minX + inset
        let right = rect.maxX - inset
        let top = rect.minY
        let bottom = rect.maxY - inset
        let path = CGMutablePath()
        path.move(to: CGPoint(x: left, y: top))
        path.addLine(to: CGPoint(x: left, y: bottom - innerRadius))
        path.addQuadCurve(to: CGPoint(x: left + innerRadius, y: bottom),
                          control: CGPoint(x: left, y: bottom))
        path.addLine(to: CGPoint(x: right - innerRadius, y: bottom))
        path.addQuadCurve(to: CGPoint(x: right, y: bottom - innerRadius),
                          control: CGPoint(x: right, y: bottom))
        path.addLine(to: CGPoint(x: right, y: top))
        return path
    }

    /// 两个视图贴顶居中；隐藏视图转场期间不挪动，露出前由 `showStable` 补位。
    private func positionHosts(includeHidden: Bool = false) {
        func place(_ host: NSView, size: CGSize) {
            guard includeHidden || !host.isHidden else { return }
            let origin = NSPoint(x: (bounds.width - size.width) / 2, y: bounds.maxY - size.height)
            if host.frame.origin != origin { host.setFrameOrigin(origin) }
        }
        place(collapsedView, size: collapsedSize)
        place(expandedView, size: expandedSize)
    }

    /// 顶部直角、底部连续圆角的轻量裁剪路径。
    private static func chromePath(in rect: CGRect, radius: CGFloat) -> CGPath {
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.minY),
                          control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.minY + r),
                          control: CGPoint(x: rect.minX, y: rect.minY))
        path.closeSubpath()
        return path
    }

    /// 深度优先查找指定原生子视图，用于定位输入框。
    private func firstSubview<T: NSView>(of type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let match = firstSubview(of: type, in: child) { return match }
        }
        return nil
    }
}
