import AppKit
import SwiftUI

/// 滚动活动状态：高速滚轮/惯性期间抑制 `.onHover(true)` 翻转，避免 `NSHostingView`
/// 每帧派发悬停状态变更与 SwiftUI 重绘。
@MainActor
enum TranscriptScrollActivity {
    static var isScrolling = false
    private static var resetWorkItem: DispatchWorkItem?
    private static weak var idleWindow: NSWindow?

    static func pulse(window: NSWindow? = nil, duration: TimeInterval = 0.16) {
        isScrolling = true
        if let window { idleWindow = window }
        resetWorkItem?.cancel()
        let item = DispatchWorkItem {
            resetWorkItem = nil
            isScrolling = false
            idleWindow?.resetCursorRects()
            idleWindow = nil
        }
        resetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }

    static func stop(window: NSWindow? = nil) {
        let wasScrolling = isScrolling
        resetWorkItem?.cancel()
        resetWorkItem = nil
        isScrolling = false
        if wasScrolling {
            (window ?? idleWindow)?.resetCursorRects()
        }
        idleWindow = nil
    }
}

enum TranscriptScrollAnchor {
    case top
    case center
    case bottom
}

/// 命令式滚动控制桥：供流式跟随、通知跳转与定位栅栏直接驱动 AppKit `NSScrollView`。
@MainActor
final class TranscriptScrollController {
    weak var container: TranscriptContainerNSView?

    func scrollToBottom() {
        container?.scrollToBottom()
    }

    func scrollToTop() {
        container?.scrollToTop()
    }

    func scrollToMessage(_ id: UUID, anchor: TranscriptScrollAnchor) {
        container?.scrollToMessage(id, anchor: anchor)
    }

    func rebuildAll() {
        container?.rebuildAll()
    }
}

/// 可变闭包桥：避免回调闭包对象身份变化触发每行 `NSHostingView.rootView` 整体替换。
@MainActor
final class TranscriptActionBridge {
    var turnRetry: ((UUID) -> Void)?
    var desktopStepPresenter: ((AgentStep) -> Void)?
}

/// 从父级 SwiftUI 树或纯 AppKit 面板传入行视图的环境快照。
struct TranscriptRowEnvSnapshot: Equatable {
    var linkRouter: TranscriptLinkRouter?
    var typography: MarkdownTypography
    var liveStepsExpanded: Bool
    weak var liveTurnSession: ChatSession?
    weak var quoteReplyTarget: SurfaceState?
    var hasTurnRetry: Bool
    var hasDesktopStepPresenter: Bool
    var conversationPaneWidth: CGFloat?

    init(
        linkRouter: TranscriptLinkRouter? = nil,
        typography: MarkdownTypography = .island,
        liveStepsExpanded: Bool = false,
        liveTurnSession: ChatSession? = nil,
        quoteReplyTarget: SurfaceState? = nil,
        hasTurnRetry: Bool = false,
        hasDesktopStepPresenter: Bool = false,
        conversationPaneWidth: CGFloat? = nil
    ) {
        self.linkRouter = linkRouter
        self.typography = typography
        self.liveStepsExpanded = liveStepsExpanded
        self.liveTurnSession = liveTurnSession
        self.quoteReplyTarget = quoteReplyTarget
        self.hasTurnRetry = hasTurnRetry
        self.hasDesktopStepPresenter = hasDesktopStepPresenter
        self.conversationPaneWidth = conversationPaneWidth
    }

    init(environment: EnvironmentValues) {
        linkRouter = environment.transcriptLinkRouter
        typography = environment.markdownTypography
        liveStepsExpanded = environment.liveStepsExpanded
        liveTurnSession = environment.liveTurnSession
        quoteReplyTarget = environment.quoteReplyTarget
        hasTurnRetry = environment.turnRetry != nil
        hasDesktopStepPresenter = environment.desktopStepPresenter != nil
        conversationPaneWidth = environment.conversationPaneWidth
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.linkRouter == rhs.linkRouter
            && lhs.typography == rhs.typography
            && lhs.liveStepsExpanded == rhs.liveStepsExpanded
            && lhs.liveTurnSession === rhs.liveTurnSession
            && lhs.quoteReplyTarget === rhs.quoteReplyTarget
            && lhs.hasTurnRetry == rhs.hasTurnRetry
            && lhs.hasDesktopStepPresenter == rhs.hasDesktopStepPresenter
            && lhs.conversationPaneWidth == rhs.conversationPaneWidth
    }
}

/// 会话区 AppKit 滚动视图包装。
struct TranscriptScrollContainer: NSViewRepresentable {
    @ObservedObject var transcript: TranscriptStore
    let bottomInset: CGFloat
    let fenceStyle: UserFenceRail.Style
    let contentWidth: CGFloat?
    let fenceGeometry: FenceGeometryStore
    let pager: EarlierHistoryPager
    let scrollController: TranscriptScrollController
    let actionBridge: TranscriptActionBridge
    @Binding var pinnedToBottom: Bool

    func makeNSView(context: Context) -> TranscriptContainerNSView {
        let view = TranscriptContainerNSView()
        scrollController.container = view
        apply(to: view, context: context)
        return view
    }

    func updateNSView(_ view: TranscriptContainerNSView, context: Context) {
        scrollController.container = view
        apply(to: view, context: context)
    }

    /// 尺寸完全由父级 SwiftUI 布局给定；直接回报提议宽高，阻止 `AppKitPlatformViewHost`
    /// 在任意布局刷新时向下遍历上百个文本/步骤子视图并跑 CoreAutoLayout `fittingSize`。
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TranscriptContainerNSView,
                      context: Context) -> CGSize? {
        guard let w = proposal.width, let h = proposal.height, w.isFinite, h.isFinite else {
            return nil
        }
        return CGSize(width: w, height: h)
    }

    static func dismantleNSView(_ view: TranscriptContainerNSView, coordinator: ()) {
        view.teardown()
    }

    private func apply(to view: TranscriptContainerNSView, context: Context) {
        actionBridge.turnRetry = context.environment.turnRetry
        actionBridge.desktopStepPresenter = context.environment.desktopStepPresenter
        let envSnapshot = TranscriptRowEnvSnapshot(environment: context.environment)
        view.configure(
            transcript: transcript,
            bottomInset: bottomInset,
            fenceStyle: fenceStyle,
            contentWidth: contentWidth,
            fenceGeometry: fenceGeometry,
            pager: pager,
            actionBridge: actionBridge,
            envSnapshot: envSnapshot,
            pinnedBinding: $pinnedToBottom
        )
    }
}

/// 原生滚动视图：拦截滚轮/惯性事件驱动 `TranscriptScrollActivity`，不参与额外绘制。
final class TranscriptNSScrollView: NSScrollView {
    /// 回底跳转后吞掉这一段剩余惯性，否则惯性会接着改写位置，按钮点了像没点
    var swallowsMomentum = false

    override func scrollWheel(with event: NSEvent) {
        if swallowsMomentum {
            if event.momentumPhase.isEmpty {
                swallowsMomentum = false
            } else {
                if event.momentumPhase == .ended || event.momentumPhase == .cancelled { swallowsMomentum = false }
                return
            }
        }
        if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
            TranscriptScrollActivity.stop(window: window)
        } else {
            TranscriptScrollActivity.pulse(window: window)
        }
        super.scrollWheel(with: event)
    }
}

/// 翻转文档视图（y 向下递增）；点击空白背景时收起当前正文选区。
final class TranscriptDocumentView: NSView {
    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if let selecting = window?.firstResponder as? SelectableMarkdownTextView,
           selecting.selectedRange().length > 0 {
            selecting.collapseSelection()
        }
        super.mouseDown(with: event)
    }
}

/// AppKit 会话滚动宿主：管理 `NSScrollView`、`TranscriptDocumentView`、纯 AppKit 消息行
/// 槽位与按视口挂载，滚道内零 `NSHostingView`。
@MainActor
final class TranscriptContainerNSView: NSView {
    private let scrollView = TranscriptNSScrollView()
    private let documentView = TranscriptDocumentView()
    private let wheelListener = TranscriptWheelListener.ListenerView()
    private var replyOverlay: PageReplyOverlayNSView?
    var isEditingSelection: Bool { replyOverlay?.reply.composing == true }

    private struct RowSlot {
        let id: UUID
        var message: ChatMessage
        var turn: TranscriptTurn?
        var turnUserID: UUID?
        var turnAssistantID: UUID?
        var dividerDate: Date?
        var envSnapshot: TranscriptRowEnvSnapshot
        var measuredWidth: CGFloat
        var height: CGFloat
        var y: CGFloat = 0
        var needsRowUpdate: Bool = false
        var needsMeasure: Bool = false
        var view: TranscriptMessageRowNSView?
    }

    private var slots: [RowSlot] = []
    private var slotIndexByID: [UUID: Int] = [:]
    private var mountedSlotIDs: Set<UUID> = []
    private var hintView: EarlierHistoryHintNSView?
    private var hintHeight: CGFloat = 0
    private var hintMeasuredWidth: CGFloat = 0
    private var hasHint = false
    private var topSlack: CGFloat = 0

    private weak var transcript: TranscriptStore?
    private var bottomInset: CGFloat = 0
    private var fenceStyle: UserFenceRail.Style = .island
    private var contentWidth: CGFloat?
    private var fenceGeometry = FenceGeometryStore()
    private var pager = EarlierHistoryPager()
    private var actionBridge = TranscriptActionBridge()
    private var envSnapshot: TranscriptRowEnvSnapshot?
    private var pinnedBinding: Binding<Bool>?
    var onPinnedChange: ((Bool) -> Void)?
    /// 每次滚动回报本次位移（向下为正，程序滚动记 0）与离底距离，供回底按钮判断显隐
    var onScrollMotion: ((_ delta: CGFloat, _ distanceToBottom: CGFloat) -> Void)?
    private var lastMotionOffsetY: CGFloat = 0

    private(set) var pinnedToBottom = true
    private var didInitialScroll = false
    private var lastMessageID: UUID?
    private var lastAnchorID: UUID?
    private var lastLayoutWidth: CGFloat = 0
    private var lastLayoutHeight: CGFloat = 0
    private var needsSync = false
    private var isUpdatingSlots = false
    private var isProgrammaticScroll = false
    private var naturalContentHeight: CGFloat = 0

    private nonisolated(unsafe) var boundsObserver: NSObjectProtocol?
    private var cachedFenceItems: [UserFenceItem] = []

    deinit {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    private static let rowSpacing: CGFloat = 6
    private static let mountLeadMargin: CGFloat = 900
    private static let unmountLeadMargin: CGFloat = 1500

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupHierarchy()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupHierarchy()
    }

    private func setupHierarchy() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.documentView = documentView

        documentView.wantsLayer = true
        documentView.layer?.backgroundColor = NSColor.clear.cgColor

        addSubview(scrollView)
        addSubview(wheelListener)

        wheelListener.onScroll = { [weak self] event in
            self?.handleWheelEvent(event)
        }

        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScrollBoundsDidChange()
            }
        }
    }

    func teardown() {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
            self.boundsObserver = nil
        }
        wheelListener.stopListening()
        detachAllRows()
    }

    override func mouseDown(with event: NSEvent) {
        if let selecting = window?.firstResponder as? SelectableMarkdownTextView,
           selecting.selectedRange().length > 0 {
            selecting.collapseSelection()
        }
        super.mouseDown(with: event)
    }

    override func layout() {
        super.layout()
        if scrollView.frame != bounds {
            scrollView.frame = bounds
        }
        if wheelListener.frame != bounds {
            wheelListener.frame = bounds
        }
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }
        if needsSync || abs(w - lastLayoutWidth) > 0.5 || abs(h - lastLayoutHeight) > 0.5 {
            syncNow()
        }
    }

    /// 注释气泡挂在会话视口上，正文行滚出视口被回收时仍能继续输入。
    func selectionEditor(for surface: SurfaceState) -> PageReplyOverlayNSView {
        if let replyOverlay { return replyOverlay }
        let overlay = PageReplyOverlayNSView(reply: PageReply(), source: { "" }, surface: surface)
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay)
        replyOverlay = overlay
        return overlay
    }

    func configure(
        transcript: TranscriptStore,
        bottomInset: CGFloat,
        fenceStyle: UserFenceRail.Style,
        contentWidth: CGFloat?,
        fenceGeometry: FenceGeometryStore,
        pager: EarlierHistoryPager,
        actionBridge: TranscriptActionBridge,
        envSnapshot: TranscriptRowEnvSnapshot,
        pinnedBinding: Binding<Bool>?
    ) {
        let switchedTranscript = self.transcript !== transcript
        self.transcript = transcript
        self.bottomInset = bottomInset
        self.fenceStyle = fenceStyle
        self.contentWidth = contentWidth
        self.fenceGeometry = fenceGeometry
        self.pager = pager
        self.actionBridge = actionBridge
        self.envSnapshot = envSnapshot
        self.pinnedBinding = pinnedBinding

        if switchedTranscript {
            replyOverlay?.reply.close()
            replyOverlay?.removeFromSuperview()
            replyOverlay = nil
            resetForTranscriptSwitch(transcript)
        }

        needsSync = true
        if bounds.width > 1, bounds.height > 1 {
            syncNow()
        } else {
            needsLayout = true
        }
    }

    func scrollToBottom() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let viewportHeight = scrollView.contentView.bounds.height
        let maxOffset = max(0, documentView.frame.height - viewportHeight)
        setPinnedToBottom(true)
        transcript?.noteViewport(atBottom: true)
        scrollClip(toY: maxOffset)
    }

    /// 回底按钮：先截停惯性再跳到底
    func jumpToBottom() {
        scrollView.swallowsMomentum = true
        scrollToBottom()
    }

    func scrollToTop() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        setPinnedToBottom(false)
        transcript?.noteViewport(atBottom: false)
        scrollClip(toY: 0)
    }

    func scrollToMessage(_ id: UUID, anchor: TranscriptScrollAnchor) {
        guard let index = slotIndexByID[id] else { return }
        if slots.contains(where: { $0.needsMeasure || $0.needsRowUpdate }) {
            flushAllDeferredMeasures()
        }
        let slot = slots[index]
        let viewportHeight = scrollView.contentView.bounds.height
        let maxOffset = max(0, documentView.frame.height - viewportHeight)
        let targetY: CGFloat
        switch anchor {
        case .top:
            targetY = slot.y
        case .center:
            targetY = slot.y - max(0, (viewportHeight - slot.height) * 0.5)
        case .bottom:
            targetY = slot.y + slot.height - viewportHeight
        }
        scrollClip(toY: max(0, min(targetY, maxOffset)))
    }

    private func flushAllDeferredMeasures() {
        let clip = scrollView.contentView
        let viewportHeight = clip.bounds.height
        let (scrollWidth, colX, rowWidth) = columnMetrics()
        isUpdatingSlots = true
        defer { isUpdatingSlots = false }
        var anyChanged = false
        for i in slots.indices where slots[i].needsMeasure || slots[i].needsRowUpdate {
            guard let rowView = slots[i].view else { continue }
            if slots[i].needsRowUpdate {
                rowView.update(
                    message: slots[i].message,
                    turn: slots[i].turn,
                    dividerDate: slots[i].dividerDate,
                    envSnapshot: slots[i].envSnapshot,
                    actionBridge: actionBridge
                )
                slots[i].needsRowUpdate = false
            }
            if slots[i].needsMeasure {
                slots[i].measuredWidth = rowWidth
                slots[i].height = rowView.measureHeight(width: rowWidth)
                slots[i].needsMeasure = false
                anyChanged = true
            }
        }
        if anyChanged {
            relayoutPositions(scrollWidth: scrollWidth, colX: colX, rowWidth: rowWidth, viewportHeight: viewportHeight)
        }
    }

    func rebuildAll() {
        detachAllRows()
        slots.removeAll()
        slotIndexByID.removeAll()
        hintView = nil
        hintHeight = 0
        hintMeasuredWidth = 0
        fenceGeometry.minYs.removeAll()
        needsSync = true
        if bounds.width > 1, bounds.height > 1 {
            syncNow()
        } else {
            needsLayout = true
        }
    }

    private func resetForTranscriptSwitch(_ transcript: TranscriptStore) {
        detachAllRows()
        slots.removeAll()
        slotIndexByID.removeAll()
        hintView = nil
        hintHeight = 0
        hintMeasuredWidth = 0
        hasHint = false
        fenceGeometry.minYs.removeAll()
        fenceGeometry.currentID = nil
        cachedFenceItems.removeAll()
        pager.reset()
        didInitialScroll = false
        lastMessageID = nil
        lastAnchorID = transcript.windowAnchorID
        setPinnedToBottom(true)
        transcript.noteViewport(atBottom: true)
    }

    private func detachAllRows() {
        hintView?.removeFromSuperview()
        for slot in slots {
            slot.view?.removeFromSuperview()
        }
        mountedSlotIDs.removeAll()
    }

    // MARK: - Sync & Layout

    private func columnMetrics() -> (scrollWidth: CGFloat, colX: CGFloat, rowWidth: CGFloat) {
        let scrollWidth = scrollView.contentView.bounds.width
        let outerWidth: CGFloat
        let colX: CGFloat
        if let contentWidth {
            outerWidth = min(contentWidth, max(1, scrollWidth - ResponseArea.columnMargin * 2))
            colX = round((scrollWidth - outerWidth) * 0.5)
        } else {
            outerWidth = scrollWidth
            colX = 0
        }
        let rowWidth = max(1, outerWidth - 2)
        return (scrollWidth, colX, rowWidth)
    }

    private func syncNow() {
        guard let transcript, let envSnapshot, bounds.width > 1, bounds.height > 1 else { return }
        needsSync = false
        lastLayoutWidth = bounds.width
        lastLayoutHeight = bounds.height

        let clip = scrollView.contentView
        let viewportHeight = clip.bounds.height
        let (scrollWidth, colX, rowWidth) = columnMetrics()
        let window = transcript.window
        let messages = window.messages

        // 若正等待翻页锚定：在改写槽位前记住原首条相对当前视口顶边的偏移，同轮钉回实现 0pt 跳动。
        var pendingKeepID: UUID?
        var savedKeepViewportY: CGFloat?
        if let keepID = pager.keepAtTopID {
            pager.keepAtTopID = nil
            if let oldIndex = slotIndexByID[keepID] {
                pendingKeepID = keepID
                savedKeepViewportY = slots[oldIndex].y - max(0, clip.bounds.origin.y)
            }
        }

        // 新消息到达时重新贴底；若只是更早一页扩展（windowAnchorID 变更且末条未变）则保持当前阅读位置。
        let newLastID = messages.last?.id
        if let prevLastID = lastMessageID, let newLastID, newLastID != prevLastID {
            setPinnedToBottom(true)
            pager.reset()
            transcript.noteViewport(atBottom: true)
        }
        lastMessageID = newLastID
        let anchorChanged = transcript.windowAnchorID != lastAnchorID
        lastAnchorID = transcript.windowAnchorID

        isUpdatingSlots = true
        defer { isUpdatingSlots = false }

        // 1. 顶端「向上翻阅查看更多」提示行
        hasHint = window.hasEarlier
        if hasHint {
            let hint = hintView ?? {
                let v = EarlierHistoryHintNSView()
                hintView = v
                hintMeasuredWidth = 0
                return v
            }()
            hint.configure(pager: pager) { [weak self] in
                self?.requestRevealEarlier()
            }
            if abs(hintMeasuredWidth - rowWidth) > 0.5 || hintHeight <= 0 {
                hintHeight = hint.measureHeight(width: rowWidth)
                hintMeasuredWidth = rowWidth
            }
        } else {
            hintView?.removeFromSuperview()
            hintView = nil
            hintHeight = 0
            hintMeasuredWidth = 0
        }

        // 2. 构建/复用纯 AppKit 消息行；只对新行或宽度/内容变化行做一次测量
        cachedFenceItems = UserFenceRail.items(from: messages)
        let turns = TranscriptTurn.lookup(in: messages)
        let dividers = TranscriptTime.dividers(in: transcript.messages, window: messages.indices)

        var oldByID: [UUID: RowSlot] = [:]
        oldByID.reserveCapacity(slots.count)
        for slot in slots {
            oldByID[slot.id] = slot
        }

        var nextSlots: [RowSlot] = []
        nextSlots.reserveCapacity(messages.count)
        var nextIndexByID: [UUID: Int] = [:]
        nextIndexByID.reserveCapacity(messages.count)

        let inWindow = (self.window != nil)
        for (offset, message) in messages.enumerated() {
            let turn = turns[message.id]
            let divider = dividers[message.id]
            let turnUserID = turn?.userMessage?.id
            let turnAssistantID = turn?.assistantMessage?.id

            if var existing = oldByID.removeValue(forKey: message.id) {
                let widthChanged = abs(existing.measuredWidth - rowWidth) > 0.5
                let needsRowUpdate = widthChanged
                    || existing.message !== message
                    || existing.dividerDate != divider
                    || existing.turnUserID != turnUserID
                    || existing.turnAssistantID != turnAssistantID
                    || existing.envSnapshot != envSnapshot
                let needsMeasure = widthChanged
                    || existing.message !== message
                    || existing.dividerDate != divider
                    || existing.envSnapshot.typography != envSnapshot.typography
                    || existing.envSnapshot.conversationPaneWidth != envSnapshot.conversationPaneWidth
                    || existing.envSnapshot.liveStepsExpanded != envSnapshot.liveStepsExpanded
                    || existing.view == nil

                let canDeferOffscreen = inWindow
                    && pendingKeepID == nil
                    && !message.isStreaming
                    && existing.view != nil
                    && existing.view?.superview !== documentView
                    && existing.message === message

                existing.message = message
                existing.turn = turn
                existing.turnUserID = turnUserID
                existing.turnAssistantID = turnAssistantID
                existing.dividerDate = divider
                existing.envSnapshot = envSnapshot

                if existing.view == nil {
                    let rowView = makeRowView(
                        slotID: message.id,
                        message: message,
                        turn: turn,
                        dividerDate: divider,
                        envSnapshot: envSnapshot
                    )
                    existing.view = rowView
                    existing.measuredWidth = rowWidth
                    existing.height = rowView.measureHeight(width: rowWidth)
                    existing.needsRowUpdate = false
                    existing.needsMeasure = false
                } else if canDeferOffscreen {
                    // Defer off-screen width/env re-measures until scroll-in or rail jump.
                    if needsRowUpdate { existing.needsRowUpdate = true }
                    if needsMeasure { existing.needsMeasure = true }
                } else if needsRowUpdate || existing.needsRowUpdate || existing.needsMeasure, let rowView = existing.view {
                    if needsRowUpdate || existing.needsRowUpdate {
                        rowView.update(
                            message: message,
                            turn: turn,
                            dividerDate: divider,
                            envSnapshot: envSnapshot,
                            actionBridge: actionBridge
                        )
                        existing.needsRowUpdate = false
                    }
                    if needsMeasure || existing.needsMeasure {
                        existing.measuredWidth = rowWidth
                        existing.height = rowView.measureHeight(width: rowWidth)
                        existing.needsMeasure = false
                    }
                }

                nextIndexByID[message.id] = offset
                nextSlots.append(existing)
            } else {
                let rowView = makeRowView(
                    slotID: message.id,
                    message: message,
                    turn: turn,
                    dividerDate: divider,
                    envSnapshot: envSnapshot
                )
                let height = rowView.measureHeight(width: rowWidth)
                let slot = RowSlot(
                    id: message.id,
                    message: message,
                    turn: turn,
                    turnUserID: turnUserID,
                    turnAssistantID: turnAssistantID,
                    dividerDate: divider,
                    envSnapshot: envSnapshot,
                    measuredWidth: rowWidth,
                    height: height,
                    view: rowView
                )
                nextIndexByID[message.id] = offset
                nextSlots.append(slot)
            }
        }

        // 不再处于当前窗口的槽位卸下并清几何样本
        for stale in oldByID.values {
            stale.view?.removeFromSuperview()
            mountedSlotIDs.remove(stale.id)
            fenceGeometry.minYs[stale.id] = nil
        }

        slots = nextSlots
        slotIndexByID = nextIndexByID

        relayoutPositions(scrollWidth: scrollWidth, colX: colX, rowWidth: rowWidth, viewportHeight: viewportHeight)

        let maxOffsetY = max(0, documentView.frame.height - viewportHeight)
        if let keepID = pendingKeepID, let savedY = savedKeepViewportY, let keptIdx = slotIndexByID[keepID] {
            let targetY = max(0, min(slots[keptIdx].y - savedY, maxOffsetY))
            scrollClip(toY: targetY)
        } else if !didInitialScroll {
            didInitialScroll = true
            scrollClip(toY: maxOffsetY)
        } else if pinnedToBottom && !fenceGeometry.userScrolling && !SelectableMarkdownTextView.isAnySelectionDragActive {
            scrollClip(toY: maxOffsetY)
        } else if clip.bounds.origin.y > maxOffsetY || anchorChanged && clip.bounds.origin.y > maxOffsetY {
            scrollClip(toY: maxOffsetY)
        }

        updateVisibleMounts(colX: colX, rowWidth: rowWidth)
        updateMetricsAndTick()
    }

    private func makeRowView(
        slotID: UUID,
        message: ChatMessage,
        turn: TranscriptTurn?,
        dividerDate: Date?,
        envSnapshot: TranscriptRowEnvSnapshot
    ) -> TranscriptMessageRowNSView {
        TranscriptMessageRowNSView(
            slotID: slotID,
            message: message,
            turn: turn,
            dividerDate: dividerDate,
            envSnapshot: envSnapshot,
            actionBridge: actionBridge,
            onHeightChange: { [weak self] id, height in
                self?.handleSlotHeightChange(id: id, newHeight: height)
            }
        )
    }

    private func handleSlotHeightChange(id: UUID, newHeight: CGFloat) {
        guard !isUpdatingSlots, newHeight > 0, let idx = slotIndexByID[id] else { return }
        let oldHeight = slots[idx].height
        guard abs(oldHeight - newHeight) > 0.5 else { return }
        let delta = newHeight - oldHeight
        slots[idx].height = newHeight

        let clip = scrollView.contentView
        let viewportHeight = clip.bounds.height
        let (scrollWidth, colX, rowWidth) = columnMetrics()

        // Fast-path tail growth when topSlack is unchanged: skip rebuilding earlier positions & fenceGeometry.
        let nextNatural = naturalContentHeight + delta
        let shortContentAtTop = (fenceStyle == .desktop)
        let nextTopSlack = (!shortContentAtTop && nextNatural < viewportHeight)
            ? (viewportHeight - nextNatural)
            : 0
        if idx == slots.count - 1 && abs(nextTopSlack - topSlack) < 0.5 {
            naturalContentHeight = nextNatural
            if let view = slots[idx].view, view.superview === documentView {
                let targetFrame = NSRect(x: colX, y: slots[idx].y, width: rowWidth, height: newHeight)
                if view.frame != targetFrame { view.frame = targetFrame }
            }
            let docHeight = max(naturalContentHeight, viewportHeight)
            let targetDocFrame = NSRect(x: 0, y: 0, width: scrollWidth, height: docHeight)
            if documentView.frame != targetDocFrame {
                isProgrammaticScroll = true
                documentView.frame = targetDocFrame
                isProgrammaticScroll = false
            }
        } else {
            relayoutPositions(scrollWidth: scrollWidth, colX: colX, rowWidth: rowWidth, viewportHeight: viewportHeight)
        }

        let maxOffsetY = max(0, documentView.frame.height - viewportHeight)
        if pinnedToBottom && !fenceGeometry.userScrolling && !SelectableMarkdownTextView.isAnySelectionDragActive {
            scrollClip(toY: maxOffsetY)
        }
        updateVisibleMounts(colX: colX, rowWidth: rowWidth)
        updateMetricsAndTick()
    }

    private func relayoutPositions(
        scrollWidth: CGFloat,
        colX: CGFloat,
        rowWidth: CGFloat,
        viewportHeight: CGFloat
    ) {
        var rowsHeight: CGFloat = 0
        if hasHint {
            rowsHeight += hintHeight
            if !slots.isEmpty { rowsHeight += Self.rowSpacing }
        }
        for i in slots.indices {
            rowsHeight += slots[i].height
            if i + 1 < slots.count { rowsHeight += Self.rowSpacing }
        }
        naturalContentHeight = rowsHeight + bottomInset

        // 短内容对齐：桌面靠顶像文档；灵动岛靠底贴近输入框。
        let shortContentAtTop = (fenceStyle == .desktop)
        topSlack = (!shortContentAtTop && naturalContentHeight < viewportHeight)
            ? (viewportHeight - naturalContentHeight)
            : 0

        var y = topSlack
        if hasHint {
            y += hintHeight
            if !slots.isEmpty { y += Self.rowSpacing }
        }

        fenceGeometry.minYs.removeAll(keepingCapacity: true)
        for i in slots.indices {
            slots[i].y = y
            let msg = slots[i].message
            if msg.role == .user && msg.compactionEvent == nil && msg.memoryBoundary == nil {
                fenceGeometry.minYs[slots[i].id] = y
            }
            if let view = slots[i].view, view.superview === documentView {
                let targetFrame = NSRect(x: colX, y: y, width: rowWidth, height: slots[i].height)
                if view.frame != targetFrame {
                    view.frame = targetFrame
                }
            }
            y += slots[i].height + Self.rowSpacing
        }

        if let hintView, hintView.superview === documentView {
            let hintFrame = NSRect(x: colX, y: topSlack, width: rowWidth, height: hintHeight)
            if hintView.frame != hintFrame {
                hintView.frame = hintFrame
            }
        }

        let docHeight = max(naturalContentHeight, viewportHeight)
        let targetDocFrame = NSRect(x: 0, y: 0, width: scrollWidth, height: docHeight)
        if documentView.frame != targetDocFrame {
            isProgrammaticScroll = true
            documentView.frame = targetDocFrame
            isProgrammaticScroll = false
        }
    }

    private func updateVisibleMounts(colX: CGFloat? = nil, rowWidth: CGFloat? = nil) {
        guard let transcript else { return }
        let metrics = colX != nil && rowWidth != nil
            ? (colX!, rowWidth!)
            : { let m = columnMetrics(); return (m.colX, m.rowWidth) }()
        let x = metrics.0
        let width = metrics.1

        let clip = scrollView.contentView
        let clipVisible = clip.bounds
        let inWindow = (window != nil)
        let enterBand = clipVisible.insetBy(dx: 0, dy: -Self.mountLeadMargin)
        var leaveBand = clipVisible.insetBy(dx: 0, dy: -Self.unmountLeadMargin)

        let windowMessages = transcript.window.messages
        let keepsLatestPage = (fenceStyle == .desktop)
        let latestStart = keepsLatestPage
            ? max(windowMessages.startIndex, transcript.latestPageStart)
            : windowMessages.endIndex
        let residentStart = max(0, latestStart - windowMessages.startIndex)

        if let hintView, hasHint {
            let hintFrame = NSRect(x: x, y: topSlack, width: width, height: hintHeight)
            if !inWindow || hintFrame.intersects(enterBand) {
                if hintView.frame != hintFrame { hintView.frame = hintFrame }
                if hintView.superview !== documentView {
                    documentView.addSubview(hintView)
                    hintView.layoutSubtreeIfNeeded()
                }
            } else if !hintFrame.intersects(leaveBand), hintView.superview != nil {
                hintView.removeFromSuperview()
            }
        }

        guard !slots.isEmpty else { return }

        // Binary-search enterBand instead of scanning all N slots on every scroll/stream frame.
        let enterRange: Range<Int>
        if !inWindow {
            enterRange = 0..<slots.count
        } else {
            let first = firstSlotEndingAtOrAfter(enterBand.minY)
            let end = firstSlotStartingAfter(enterBand.maxY)
            enterRange = first < end ? first..<end : 0..<0
        }

        // Lazily re-measure stale slots entering the viewport buffer before mounting.
        var anchorShift: CGFloat = 0
        var measuredAny = false
        let prevUpdating = isUpdatingSlots
        isUpdatingSlots = true
        func measureIfNeeded(_ i: Int) {
            guard slots[i].needsMeasure || slots[i].needsRowUpdate, let rowView = slots[i].view else { return }
            if slots[i].needsRowUpdate {
                rowView.update(
                    message: slots[i].message,
                    turn: slots[i].turn,
                    dividerDate: slots[i].dividerDate,
                    envSnapshot: slots[i].envSnapshot,
                    actionBridge: actionBridge
                )
                slots[i].needsRowUpdate = false
            }
            if slots[i].needsMeasure {
                let oldH = slots[i].height
                let oldY = slots[i].y
                let newH = rowView.measureHeight(width: width)
                slots[i].measuredWidth = width
                slots[i].height = newH
                slots[i].needsMeasure = false
                let delta = newH - oldH
                if abs(delta) > 0.5 {
                    measuredAny = true
                    if oldY < clipVisible.minY { anchorShift += delta }
                }
            }
        }
        for i in enterRange { measureIfNeeded(i) }
        if residentStart < slots.count {
            for i in residentStart..<slots.count where !enterRange.contains(i) { measureIfNeeded(i) }
        }
        isUpdatingSlots = prevUpdating

        if measuredAny {
            let m = columnMetrics()
            relayoutPositions(scrollWidth: m.scrollWidth, colX: x, rowWidth: width,
                              viewportHeight: clip.bounds.height)
            if !pinnedToBottom && abs(anchorShift) > 0.5 {
                scrollClip(toY: clip.bounds.origin.y + anchorShift)
            }
            leaveBand = clip.bounds.insetBy(dx: 0, dy: -Self.unmountLeadMargin)
        }

        func mountSlot(_ i: Int) {
            let slot = slots[i]
            guard let rowView = slot.view else { return }
            let targetFrame = NSRect(x: x, y: slot.y, width: width, height: slot.height)
            // 先设置真实 frame 再加进 documentView，确保内部 SelectableMarkdownTextView 在
            // viewDidMoveToWindow() 当场即拿到正确的 visibleRect 与步骤车道挂载区。
            if rowView.frame != targetFrame {
                rowView.frame = targetFrame
            }
            if rowView.superview !== documentView {
                documentView.addSubview(rowView)
                rowView.layoutSubtreeIfNeeded()
            }
            mountedSlotIDs.insert(slot.id)
        }

        for i in enterRange { mountSlot(i) }
        if residentStart < slots.count {
            for i in residentStart..<slots.count where !enterRange.contains(i) { mountSlot(i) }
        }

        if inWindow {
            var toUnmount: [UUID] = []
            for id in mountedSlotIDs {
                guard let i = slotIndexByID[id] else {
                    toUnmount.append(id)
                    continue
                }
                if i >= residentStart { continue }
                let slot = slots[i]
                let targetFrame = NSRect(x: x, y: slot.y, width: width, height: slot.height)
                if !targetFrame.intersects(leaveBand) {
                    slot.view?.removeFromSuperview()
                    toUnmount.append(id)
                }
            }
            for id in toUnmount { mountedSlotIDs.remove(id) }
        }
    }

    private func firstSlotEndingAtOrAfter(_ minY: CGFloat) -> Int {
        var lo = 0
        var hi = slots.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if slots[mid].y + slots[mid].height < minY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func firstSlotStartingAfter(_ maxY: CGFloat) -> Int {
        var lo = 0
        var hi = slots.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if slots[mid].y <= maxY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func scrollClip(toY y: CGFloat) {
        let clip = scrollView.contentView
        let viewportHeight = clip.bounds.height
        let maxY = max(0, documentView.frame.height - viewportHeight)
        let clampedY = max(0, min(y, maxY))
        if abs(clip.bounds.origin.y - clampedY) < 0.25 { return }
        isProgrammaticScroll = true
        clip.scroll(to: NSPoint(x: 0, y: clampedY))
        scrollView.reflectScrolledClipView(clip)
        isProgrammaticScroll = false
    }

    // MARK: - Scroll & Wheel Handling

    private func handleWheelEvent(_ event: NSEvent) {
        fenceGeometry.lastUserScroll = Date()
        if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
            TranscriptScrollActivity.stop(window: window)
        } else {
            TranscriptScrollActivity.pulse(window: window)
        }
        if event.scrollingDeltaY > 0, pinnedToBottom {
            setPinnedToBottom(false)
            transcript?.noteViewport(atBottom: false)
        }
        let atTop = fenceGeometry.metrics.offsetY <= 0.5
        guard let transcript, transcript.window.hasEarlier else {
            pager.reset()
            return
        }
        if pager.feed(event, atTop: atTop) {
            requestRevealEarlier()
        }
    }

    private func handleScrollBoundsDidChange() {
        updateVisibleMounts()
        updateMetricsAndTick()

        let metrics = fenceGeometry.metrics
        let delta = isProgrammaticScroll ? 0 : metrics.offsetY - lastMotionOffsetY
        lastMotionOffsetY = metrics.offsetY
        onScrollMotion?(delta, max(0, metrics.contentHeight - metrics.containerHeight - metrics.offsetY))

        guard !isProgrammaticScroll else { return }

        let userScrolling = fenceGeometry.userScrolling
        let atBottom = userScrolling ? fenceGeometry.metrics.isAtBottom : fenceGeometry.metrics.isNearBottom
        if pinnedToBottom != atBottom {
            setPinnedToBottom(atBottom)
            transcript?.noteViewport(atBottom: atBottom)
        }

        if pager.revealPending, fenceGeometry.metrics.offsetY >= -0.5 {
            pager.revealPending = false
            performRevealEarlier()
        }
    }

    private func updateMetricsAndTick() {
        let clip = scrollView.contentView
        let next = TranscriptScrollMetrics(
            offsetY: clip.bounds.origin.y,
            containerHeight: clip.bounds.height,
            contentHeight: naturalContentHeight
        )
        fenceGeometry.metrics = next
        guard !cachedFenceItems.isEmpty else { return }
        let resolved = UserFenceRail.resolveCurrentID(
            items: cachedFenceItems,
            minYs: fenceGeometry.minYs,
            metrics: next,
            fallback: fenceGeometry.currentID
        )
        if let resolved, resolved != fenceGeometry.currentID {
            fenceGeometry.currentID = resolved
        }
    }

    private func setPinnedToBottom(_ value: Bool) {
        pinnedToBottom = value
        if pinnedBinding?.wrappedValue != value {
            pinnedBinding?.wrappedValue = value
        }
        onPinnedChange?(value)
    }

    func requestRevealEarlier() {
        guard let transcript, transcript.window.hasEarlier else { return }
        if fenceGeometry.metrics.offsetY < -0.5 {
            pager.revealPending = true
        } else {
            performRevealEarlier()
        }
    }

    private func performRevealEarlier() {
        guard let transcript, let keepID = transcript.window.messages.first?.id else { return }
        setPinnedToBottom(false)
        transcript.noteViewport(atBottom: false)
        pager.keepAtTopID = keepID
        transcript.revealEarlierHistory()
    }
}
