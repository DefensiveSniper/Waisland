import SwiftUI
import AppKit

/// 助手回复的「原生富文本」渲染:整条消息(所有封板段 + 流式尾巴)渲染进**一个**
/// NSTextView —— 同一个选择域,跨 circle 拖选/复制连续。
///
/// 为什么换掉 SwiftUI 分块 `.textSelection` 方案:把 `.textSelection` 套在整棵
/// 自适应 Markdown 树上,系统 SelectionOverlay 会与 `invalidateIntrinsicContentSize`
/// 首尾相接无限重布局 → 岛 100% CPU 卡死;改成「每个 block 各自一个选择域」虽治
/// 了卡死,但块与块之间不再是同一个选择域,无法跨块拖选/复制。NSTextView 自带
/// **统一**的文本选择模型:既完全不碰 SwiftUI SelectionOverlay(不卡死),又能跨
/// 标题/段落/列表/引用/代码块连续选择 + 原生 Cmd+C 复制。
///
/// 多 circle 的性能账由 `MarkdownSegmentComposer` 接管:封板段各自渲染缓存,
/// 逐 token 只替换尾段字符范围,前缀的排版/选区/按钮不动 —— 分段是缓存单元,
/// 不再是视图边界(视图边界会把选择域切开,正是本视图要治的毛病)。
///
/// 复用:块解析仍走 `MarkdownParser.cachedParse`、行内样式仍由 `MarkdownInline`
/// 解析(两者各自带 NSCache);本文件只负责把 block + 行内 intent 映射成
/// `NSAttributedString`,并按原文整体缓存(`MarkdownNSRenderer`)。
struct MarkdownTextView: NSViewRepresentable {
    /// 封板部分:步骤车道与正文段交替(车道排在它对应正文段之前)。
    /// 车道是定高占位行 + overlay 条目,不切断选择域 —— 见 MarkdownStepLaneOverlay。
    var stable: [MarkdownSegmentComposer.Item] = []
    /// 流式尾巴;单段消息即全文。
    let tail: String
    /// 流式中的气泡置 true:尾巴渲染**只读缓存不写**。流式每个 token 都是一个新的 raw,
    /// 若照常写缓存,一条几百 token 的回复就会把整个 NSCache(256/512 条)灌满并把
    /// 历史气泡的缓存全部逐出 —— 滚动回看时全部重新解析重排。
    var isStreaming: Bool = false
    /// 点击第 i 条车道的展开开关;由 SwiftUI 侧翻转展开集合并回传新的 `stable`。
    var onLaneToggle: ((Int) -> Void)? = nil
    /// 点开 / 收起某张回执卡,同上
    var onReceiptToggle: ((UUID) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SelectableMarkdownTextView {
        let tv = SelectableMarkdownTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        // 容器宽自己管(sizeThatFits 先改容器、排完版再改视图宽;见 SelectableMarkdownTextView.setFrameSize)
        tv.textContainer?.widthTracksTextView = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // 不挂自动缩放:尺寸全由 SwiftUI 摆放。挂着 .width 时,外层宿主视图一改尺寸,AppKit 先按
        // 旧差值把本视图缩放一次(宽度是错的),SwiftUI 再纠正回来 —— 每帧白白多排一遍整篇正文。
        tv.autoresizingMask = []
        // 只渲染我们注入的 `.link`,不自动把裸 URL 识别成链接(与旧 SwiftUI Text 一致)。
        tv.isAutomaticLinkDetectionEnabled = false
        // 关掉系统给链接自动弹的原生 tooltip:引用角标已有自绘气泡,两个会同时浮出来。
        tv.displaysLinkToolTips = false
        // 清空系统链接样式:它会盖掉我们逐 run 写好的颜色/下划线,把角标与来源行也刷成蓝色。
        tv.linkTextAttributes = [:]
        tv.linkRouter = context.environment.transcriptLinkRouter
        tv.quoteReplyTarget = context.environment.quoteReplyTarget
        tv.desktopStepPresenter = context.environment.desktopStepPresenter
        context.coordinator.typography = context.environment.markdownTypography
        // 拖选期间推迟的那次更新,鼠标松开后补上(见 `apply` 的拖选闸)。
        let coordinator = context.coordinator
        tv.onStorageLengthChanged = { [weak coordinator] edits in
            coordinator?.composer.applyLengthEdits(edits)
        }
        tv.onMouseTrackingEnded = { [weak tv, weak coordinator] in
            guard let tv, let coordinator, let pending = coordinator.pending else { return }
            coordinator.pending = nil
            pending.apply(to: tv, coordinator: coordinator, width: coordinator.composer.width)
            // 推迟的更新可能改了高度(拖选期间 turn 收尾):让 SwiftUI 重新问一次 sizeThatFits。
            tv.invalidateIntrinsicContentSize()
        }
        // 拖动改宽期间推迟的表格重排,松手后按最终宽度补上,并让 SwiftUI 重新量高。
        coordinator.observeLiveResizeEnd(tv)
        // 首次组合交给 sizeThatFits:它拿得到真实内宽。若在这里先按参考宽渲一遍,
        // 每个新露出的行都要「参考宽渲染 + 真宽重渲」两次全量解析排版(懒加载行滚入、
        // 收起后重建都会反复付这笔账),错宽的结果还会挤占渲染缓存。
        return tv
    }

    func updateNSView(_ tv: SelectableMarkdownTextView, context: Context) {
        tv.linkRouter = context.environment.transcriptLinkRouter
        tv.quoteReplyTarget = context.environment.quoteReplyTarget
        tv.desktopStepPresenter = context.environment.desktopStepPresenter
        let coordinator = context.coordinator
        coordinator.typography = context.environment.markdownTypography
        coordinator.latest = self
        // 还没量过真宽 → 等 sizeThatFits 首次组合(理由见 makeNSView)。
        guard coordinator.composer.width > 0 else {
            coordinator.pending = self
            return
        }
        apply(to: tv, coordinator: coordinator, width: coordinator.composer.width)
    }

    /// 组合器只在段/尾巴/宽度/缓存档位变化时动 storage(历史气泡不重排,
    /// **保住用户已做的选择**);流式逐 token 走尾段增量替换,封板前缀原地不动,
    /// 前缀内的代码块按钮/角标/步骤车道仅在段结构变化时按稳定前缀重建。
    ///
    /// ★ 拖选闸:鼠标按住拖选期间不动 storage。流式尾巴在指针下被替换、或宽度重组,
    /// 会让拖选锚点指向的字符整体漂移 —— 表现为「明明选 A 行却选中 B 行」。
    /// 推迟的更新在松开鼠标后补上(`onMouseTrackingEnded`)。
    fileprivate func apply(to tv: SelectableMarkdownTextView, coordinator: Coordinator, width: CGFloat) {
        if tv.isTrackingMouse {
            coordinator.pending = self
            return
        }
        coordinator.pending = nil
        guard let storage = tv.textStorage else { return }
        if !isStreaming { tv.flushDeferredCursorRects() }
        guard let update = coordinator.composer.update(
            storage: storage, stable: stable, tail: tail,
            cacheResult: !isStreaming, width: width, typography: coordinator.typography) else { return }
        IslandRenderInstrumentation.recordMarkdownRender()
        let editRange: NSRange? = isStreaming
            ? NSRange(location: update.replacedFrom, length: max(0, storage.length - update.replacedFrom))
            : nil
        tv.noteIncrementalUpdate(replacedFrom: update.replacedFrom, isStreaming: isStreaming)
        tv.refreshPathSlugs(in: editRange, deferCursorInvalidation: isStreaming)
        tv.clampCodeFrames(toAvailable: width, in: editRange)
        tv.markCursorRectsDirty(streaming: isStreaming)
        if !isStreaming {
            tv.refreshCodeCopyButtons(enabled: true)
        } else if update.stablePrefixChanged {
            tv.refreshCodeCopyButtons(enabled: true, upTo: coordinator.composer.stableLength)
        }
        // 车道只出现在封板前缀里:逐 token 的尾巴更新不必重扫(reload 自身也会跳过没变的结构)。
        if !isStreaming || update.stablePrefixChanged || update.replacedFrom == 0 {
            let toggle = onLaneToggle
            tv.refreshStepLanes(onToggle: { toggle?($0) })
            let receiptToggle = onReceiptToggle
            tv.refreshReceipts(onToggle: { receiptToggle?($0) })
        }
    }

    /// SwiftUI 按提议宽度问高度:把文本容器钉到该宽度排版一次,回报实际用到的高度。
    /// 外层在固定会话宽(`Layout.expandedWidth`)的 ScrollView 里,提议宽度恒为有限值。
    func sizeThatFits(_ proposal: ProposedViewSize,
                      nsView tv: SelectableMarkdownTextView,
                      context: Context) -> CGSize? {
        let coordinator = context.coordinator
        // 理想尺寸探测(宽 nil/∞)不配触发组合:它不是真实摆放宽度,按参考宽组合一遍、
        // 紧接着又被真宽重组,等于每行白渲一次。已组合过就按现宽回报,没组合过先给个占位,
        // 真宽提议随后就到。
        guard let proposed = proposal.width, proposed.isFinite, proposed > 1 else {
            guard coordinator.composer.width > 0,
                  let tc = tv.textContainer, let lm = tv.layoutManager else {
                return CGSize(width: Layout.expandedWidth - 24, height: 0)
            }
            lm.ensureLayout(for: tc)
            return CGSize(width: coordinator.composer.width, height: Self.usedHeight(tv, lm, tc))
        }
        let width = proposed
        // 首次拿到真宽(或宽度变化,如 TurnViewer 更宽窗口)时按真宽组合:表格收拢以它为界。
        // ★ 只用最新一次 updateNSView 的参数(pending),否则首渲会落后一拍。
        // 拖选中不重组,只按现有排版回报高度。
        // 拖动改宽期间也不重组(表格列宽随宽度变,重组要整条重生成字形,一帧几十毫秒):
        // 表格先保持原列宽,装不下就窗内横滚;松手后按最终宽度补一次(observeLiveResizeEnd)。
        let deferred = coordinator.composer.width > 0 && MarkdownLiveResize.isActive
        guard let tc = tv.textContainer, let lm = tv.layoutManager else { return nil }
        // 滚动时 SwiftUI 每帧都来问尺寸:宽度和排版都没变就直接回上次的高,不再走一遍排版、钳窗宽和摆按钮
        let revision = (lm as? MarkdownLayoutManager)?.layoutRevision
        if let known = coordinator.measured, known.width == width, known.revision == revision, revision != nil,
           coordinator.composer.width == width, tc.containerSize.width == width, tv.frame.width == width {
            return CGSize(width: width, height: known.height)
        }
        // ★ 先改容器宽、排完版,最后才改视图宽。反过来(改视图宽让容器跟随)会让
        // NSTextView 在改尺寸途中按旧几何取可见字形、把整条字形重新生成一遍 ——
        // 实测同一篇 1 万字的文档,一次改宽几十毫秒到上百毫秒。
        // ★ 改完容器宽立刻整篇排版,再做任何会请求重绘的事(钳窗宽会标脏):NSTextView 标脏时
        // 若排版还没跟上,会按脏区一段段补排,补排途中反复作废、重生字形,比一次排完慢一个量级。
        if tc.containerSize.width != width {
            tc.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
        // 重组放在改完容器宽之后:组合后挂浮层要排版,按新宽排一次就够,不先按旧宽白排一遍
        if coordinator.composer.width != width, !tv.isTrackingMouse, !deferred {
            (coordinator.pending ?? self).apply(to: tv, coordinator: coordinator, width: width)
        }
        IslandRenderInstrumentation.recordMarkdownLayout()
        lm.ensureLayout(for: tc)
        tv.clampCodeFramesIfNeeded(toAvailable: width)
        let height = Self.usedHeight(tv, lm, tc)
        if tv.frame.size.width != width {
            tv.setFrameSize(NSSize(width: width, height: tv.frame.height))
        }
        tv.layoutCodeCopyButtons()
        // 上面这些步骤本身可能改排版,记它们做完之后的版本
        coordinator.measured = (lm as? MarkdownLayoutManager).map { (width, $0.layoutRevision, height) }
        return CGSize(width: width, height: height)
    }

    /// 排版用到的高度。回执卡压尾时(拒绝审批会就此结束一轮),占位行末尾的换行会再生出一行空行,
    /// 卡片下方平白多一截空白 —— 那一行不算。
    private static func usedHeight(_ tv: NSTextView, _ lm: NSLayoutManager, _ tc: NSTextContainer) -> CGFloat {
        var height = lm.usedRect(for: tc).height
        if let storage = tv.textStorage, storage.length > 0,
           storage.attribute(.mdReceipt, at: storage.length - 1, effectiveRange: nil) != nil {
            height -= lm.extraLineFragmentUsedRect.height
        }
        return ceil(max(0, height))
    }

    @MainActor
    final class Coordinator {
        let composer = MarkdownSegmentComposer()
        var typography = MarkdownTypography.island
        /// 上一次量出的高度,和当时的宽度、排版版本
        var measured: (width: CGFloat, revision: Int, height: CGFloat)?
        /// 尚未落地的最新参数:首次组合前(等真宽)或拖选期间(拖选闸)暂存于此。
        var pending: MarkdownTextView?
        /// 最近一次 updateNSView 的参数:拖动改宽结束后按它补组合。
        var latest: MarkdownTextView?
        private var liveResizeToken: NSObjectProtocol?

        func observeLiveResizeEnd(_ tv: SelectableMarkdownTextView) {
            guard liveResizeToken == nil else { return }
            MarkdownLiveResize.installWindowObservers()
            liveResizeToken = NotificationCenter.default.addObserver(
                forName: MarkdownLiveResize.didEnd, object: nil, queue: .main
            ) { [weak self, weak tv] _ in
                MainActor.assumeIsolated {
                    guard let self, let tv, tv.window != nil, let view = self.pending ?? self.latest,
                          let tc = tv.textContainer else { return }
                    let width = tc.containerSize.width
                    guard width > 1, self.composer.width > 0, self.composer.width != width,
                          !tv.isTrackingMouse else { return }
                    view.apply(to: tv, coordinator: self, width: width)
                    tv.invalidateIntrinsicContentSize()
                }
            }
        }

        deinit {
            if let liveResizeToken { NotificationCenter.default.removeObserver(liveResizeToken) }
        }
    }
}

/// 纯 AppKit Markdown 正文控制器:直接驱动 `SelectableMarkdownTextView` 与
/// `MarkdownSegmentComposer`,供纯 AppKit 消息行复用而无需经过 `NSViewRepresentable`。
@MainActor
final class MarkdownTextController {
    struct Input {
        var stable: [MarkdownSegmentComposer.Item] = []
        var tail: String = ""
        var isStreaming: Bool = false
        var typography: MarkdownTypography = .island
        var linkRouter: TranscriptLinkRouter?
        weak var quoteReplyTarget: SurfaceState?
        var desktopStepPresenter: ((AgentStep) -> Void)?
        var onLaneToggle: ((Int) -> Void)?
        var onReceiptToggle: ((UUID) -> Void)?
    }

    let textView: SelectableMarkdownTextView
    private let composer = MarkdownSegmentComposer()
    private var measured: (width: CGFloat, revision: Int, height: CGFloat)?
    private var currentInput = Input()
    private var pendingInput: Input?
    private nonisolated(unsafe) var liveResizeToken: NSObjectProtocol?

    var onNeedsHeightUpdate: (() -> Void)?

    init() {
        let tv = SelectableMarkdownTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = []
        tv.isAutomaticLinkDetectionEnabled = false
        tv.displaysLinkToolTips = false
        tv.linkTextAttributes = [:]
        self.textView = tv

        tv.onStorageLengthChanged = { [weak self] edits in
            self?.composer.applyLengthEdits(edits)
        }
        tv.onMouseTrackingEnded = { [weak self] in
            guard let self, let pending = self.pendingInput else { return }
            self.pendingInput = nil
            self.currentInput = pending
            if self.composer.width > 0 {
                self.apply(pending, width: self.composer.width)
                self.measured = nil
                self.onNeedsHeightUpdate?()
            }
        }
        tv.onContentHeightInvalidated = { [weak self] in
            guard let self else { return }
            self.measured = nil
            self.onNeedsHeightUpdate?()
        }

        MarkdownLiveResize.installWindowObservers()
        liveResizeToken = NotificationCenter.default.addObserver(
            forName: MarkdownLiveResize.didEnd, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.textView.window != nil, let tc = self.textView.textContainer else { return }
                let width = tc.containerSize.width
                guard width > 1, self.composer.width > 0, self.composer.width != width,
                      !self.textView.isTrackingMouse else { return }
                let input = self.pendingInput ?? self.currentInput
                self.apply(input, width: width)
                self.measured = nil
                self.onNeedsHeightUpdate?()
            }
        }
    }

    deinit {
        if let liveResizeToken { NotificationCenter.default.removeObserver(liveResizeToken) }
    }

    func update(_ input: Input) {
        currentInput = input
        textView.linkRouter = input.linkRouter
        textView.quoteReplyTarget = input.quoteReplyTarget
        textView.desktopStepPresenter = input.desktopStepPresenter
        guard composer.width > 0 else {
            pendingInput = input
            return
        }
        apply(input, width: composer.width)
    }

    @discardableResult
    func layout(width: CGFloat) -> CGFloat {
        let clampedWidth = max(1, width)
        guard let tc = textView.textContainer, let lm = textView.layoutManager else { return 0 }
        let deferred = composer.width > 0 && MarkdownLiveResize.isActive
        let revision = (lm as? MarkdownLayoutManager)?.layoutRevision
        if let known = measured, known.width == clampedWidth, known.revision == revision, revision != nil,
           composer.width == clampedWidth, tc.containerSize.width == clampedWidth,
           abs(textView.frame.width - clampedWidth) < 0.5, abs(textView.frame.height - known.height) < 0.5 {
            return known.height
        }
        if tc.containerSize.width != clampedWidth {
            tc.containerSize = NSSize(width: clampedWidth, height: .greatestFiniteMagnitude)
        }
        if (composer.width != clampedWidth || pendingInput != nil), !textView.isTrackingMouse, !deferred {
            apply(pendingInput ?? currentInput, width: clampedWidth)
        }
        IslandRenderInstrumentation.recordMarkdownLayout()
        lm.ensureLayout(for: tc)
        textView.clampCodeFramesIfNeeded(toAvailable: clampedWidth)
        let height = Self.usedHeight(textView, lm, tc)
        if textView.frame.size.width != clampedWidth || textView.frame.size.height != height {
            textView.setFrameSize(NSSize(width: clampedWidth, height: height))
        }
        textView.layoutOverlaysIfNeeded()
        measured = (lm as? MarkdownLayoutManager).map { (clampedWidth, $0.layoutRevision, height) }
        return height
    }

    private func apply(_ input: Input, width: CGFloat) {
        if textView.isTrackingMouse {
            pendingInput = input
            return
        }
        pendingInput = nil
        guard let storage = textView.textStorage else { return }
        if !input.isStreaming { textView.flushDeferredCursorRects() }
        guard let update = composer.update(
            storage: storage, stable: input.stable, tail: input.tail,
            cacheResult: !input.isStreaming, width: width, typography: input.typography) else { return }
        IslandRenderInstrumentation.recordMarkdownRender()
        measured = nil
        let editRange: NSRange? = input.isStreaming
            ? NSRange(location: update.replacedFrom, length: max(0, storage.length - update.replacedFrom))
            : nil
        textView.noteIncrementalUpdate(replacedFrom: update.replacedFrom, isStreaming: input.isStreaming)
        textView.refreshPathSlugs(in: editRange, deferCursorInvalidation: input.isStreaming)
        textView.clampCodeFrames(toAvailable: width, in: editRange)
        textView.markCursorRectsDirty(streaming: input.isStreaming)
        if !input.isStreaming {
            textView.refreshCodeCopyButtons(enabled: true)
        } else if update.stablePrefixChanged {
            textView.refreshCodeCopyButtons(enabled: true, upTo: composer.stableLength)
        }
        if !input.isStreaming || update.stablePrefixChanged || update.replacedFrom == 0 {
            let laneToggle = input.onLaneToggle
            textView.refreshStepLanes(onToggle: { laneToggle?($0) })
            let receiptToggle = input.onReceiptToggle
            textView.refreshReceipts(onToggle: { receiptToggle?($0) })
        }
    }

    private static func usedHeight(_ tv: NSTextView, _ lm: NSLayoutManager, _ tc: NSTextContainer) -> CGFloat {
        var height = lm.usedRect(for: tc).height
        if let storage = tv.textStorage, storage.length > 0,
           storage.attribute(.mdReceipt, at: storage.length - 1, effectiveRange: nil) != nil {
            height -= lm.extraLineFragmentUsedRect.height
        }
        return ceil(max(0, height))
    }
}

/// 正在拖动改宽(右侧面板分隔条、窗口边缘)。期间正文只重新折行,不重组富文本;
/// 结束时发 `didEnd`,各正文视图按最终宽度补一次组合。
@MainActor
enum MarkdownLiveResize {
    static let didEnd = Notification.Name("MarkdownLiveResize.didEnd")
    private(set) static var isActive = false
    private static var windowTokens: [NSObjectProtocol] = []

    private static var watchdog: Timer?

    static func begin() {
        installWindowObservers()
        isActive = true
        // 兜底:万一漏了松手事件(视图在拖动中被拆掉等),鼠标一松就收尾,
        // 不让表格一直停在旧列宽
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                if NSEvent.pressedMouseButtons & 1 == 0 { end() }
            }
        }
    }

    static func end() {
        watchdog?.invalidate()
        watchdog = nil
        guard isActive else { return }
        isActive = false
        NotificationCenter.default.post(name: didEnd, object: nil)
    }

    /// 窗口边缘拖动改尺寸同样算:跟系统的 live resize 起止。
    static func installWindowObservers() {
        guard windowTokens.isEmpty else { return }
        let center = NotificationCenter.default
        windowTokens = [
            center.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { begin() }
            },
            center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { end() }
            },
        ]
    }
}

// MARK: - 自定义 NSTextView:非激活面板的 I 形光标 + 自带自定义 LayoutManager

/// 指针:字上 I 形、链接上小手、空白处箭头(见 `cursor(at:)`)。岛是 nonactivating 面板,系统不采用
/// 非活跃 app 的光标区,所以另挂 always-active 的跟踪区,在 cursorUpdate 与 mouseMoved 里按同一规则设。
final class SelectableMarkdownTextView: NSTextView {
    private var cursorTracking: NSTrackingArea?
    /// 滚动订阅:见 `observeScrolling()`。
    private var scrollObserver: NSObjectProtocol?
    /// 列表内容变高变矮:这一行在视口里的位置变了,车道要重新判断挂不挂
    private var documentObserver: NSObjectProtocol?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private lazy var codeCopyOverlay = MarkdownCodeCopyOverlay(textView: self)
    private lazy var citationHover = CitationHoverOverlay(textView: self)
    private lazy var tooltipOverlay = RichTextTooltipOverlay(textView: self)
    private lazy var stepLaneOverlay = MarkdownStepLaneOverlay(textView: self)
    private lazy var receiptOverlay = MarkdownReceiptOverlay(textView: self)
    private var lastClampedWidth: CGFloat = -1
    private var cursorRectsDirty = false
    private var incrementalTailEdit: Int?
    private var lastOverlayLayout: (size: CGSize, revision: Int)?
    /// 性能探针用:回执浮层(点开叠牌、逐帧推进动画)
    var receiptOverlayForProbe: MarkdownReceiptOverlay { receiptOverlay }

    /// 鼠标按住(拖选)期间为 true:`MarkdownTextView.apply` 据此推迟 storage 更新。
    private(set) var isTrackingMouse = false
    /// 鼠标松开后回调,补上拖选期间推迟的更新。
    var onMouseTrackingEnded: (() -> Void)?
    /// 步骤车道/回执动画改变文本高度时直通纯 AppKit 行宿主,不绕经 SwiftUI。
    var onContentHeightInvalidated: (() -> Void)?
    /// 路径小标签增删图标占位符后回告组合器同步段长。
    var onStorageLengthChanged: (([(location: Int, delta: Int)]) -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onContentHeightInvalidated?()
    }
    /// 主窗口点击某一步时在主窗口内弹出详情；岛上为 nil。
    var desktopStepPresenter: ((AgentStep) -> Void)? {
        didSet { stepLaneOverlay.desktopStepPresenter = desktopStepPresenter }
    }

    /// 主窗口里点链接与路径样的行内代码交给它;nil(岛)时链接走系统默认。
    var linkRouter: TranscriptLinkRouter? {
        didSet { if linkRouter != oldValue { refreshPathSlugs() } }
    }

    func noteIncrementalUpdate(replacedFrom: Int, isStreaming: Bool) {
        incrementalTailEdit = (isStreaming && replacedFrom > 0) ? replacedFrom : nil
        lastOverlayLayout = nil
    }

    func markCursorRectsDirty(streaming: Bool) {
        if streaming {
            cursorRectsDirty = true
        } else {
            cursorRectsDirty = false
            window?.invalidateCursorRects(for: self)
        }
    }

    func flushDeferredCursorRects() {
        guard cursorRectsDirty else { return }
        cursorRectsDirty = false
        window?.invalidateCursorRects(for: self)
    }

    /// 像路径的行内代码里,盘上确有其文件的换成路径小标签(图标 + 蓝字 + 圆角底,点了进右侧面板);
    /// 找不到的退回普通行内代码。只在核对结果变了的地方动 storage。
    func refreshPathSlugs(in scope: NSRange? = nil, deferCursorInvalidation: Bool = false) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let scanRange: NSRange
        if let scope {
            let loc = min(max(0, scope.location), storage.length)
            let len = min(max(0, scope.length), storage.length - loc)
            guard len > 0 else { return }
            scanRange = NSRange(location: loc, length: len)
        } else {
            scanRange = NSRange(location: 0, length: storage.length)
        }
        var changes: [(range: NSRange, url: URL?, color: NSColor)] = []
        storage.enumerateAttribute(.mdPathCandidate, in: scanRange) { value, range, _ in
            guard let color = value as? NSColor else { return }
            let code = (storage.string as NSString).substring(with: range)
            let url = linkRouter.flatMap { PathSlugResolver.resolve(code, router: $0) }
            let current = storage.attribute(.mdPathSlug, at: range.location, effectiveRange: nil) as? URL
            if current != url { changes.append((range, url, color)) }
        }
        guard !changes.isEmpty else { return }
        var edits: [(location: Int, delta: Int)] = []
        var minInvalid = Int.max
        var maxInvalidEnd = 0
        storage.beginEditing()
        for change in changes.reversed() {
            let range = change.range
            let hasSlot = range.location > 0
                && storage.attribute(.mdSlugIconSlot, at: range.location - 1, effectiveRange: nil) != nil
            if let url = change.url {
                let code = (storage.string as NSString).substring(with: range)
                let localVisible = Self.visibleSlugRange(in: code)
                let slugFont = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
                    ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
                var slotAttrs: [NSAttributedString.Key: Any] = [
                    .attachment: PathSlugIconAttachment(symbol: PathSlugIcon.symbol(for: url), font: slugFont),
                    .mdSlugIconSlot: true,
                    .mdCopyExcluded: true,
                    .font: slugFont,
                    .mdPathSlug: url,
                    .link: url,
                    .waiTooltip: url.path,
                ]
                if let para = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) {
                    slotAttrs[.paragraphStyle] = para
                }
                if let scrollFrame = storage.attribute(.mdScrollFrame, at: range.location, effectiveRange: nil) {
                    slotAttrs[.mdScrollFrame] = scrollFrame
                }
                let slotLoc: Int
                let textRange: NSRange
                if hasSlot {
                    slotLoc = range.location - 1
                    storage.setAttributes(slotAttrs, range: NSRange(location: slotLoc, length: 1))
                    textRange = range
                } else {
                    slotLoc = range.location
                    storage.insert(NSAttributedString(string: "\u{FFFC}", attributes: slotAttrs), at: slotLoc)
                    edits.append((location: slotLoc, delta: 1))
                    textRange = NSRange(location: slotLoc + 1, length: range.length)
                }
                storage.addAttributes([.mdPathSlug: url, .link: url, .foregroundColor: PathSlugStyle.text,
                                       .waiTooltip: url.path], range: textRange)
                storage.removeAttribute(.mdSlugHidden, range: textRange)
                let visibleStart = textRange.location + localVisible.location
                let visibleEnd = textRange.location + NSMaxRange(localVisible)
                let before = NSRange(location: textRange.location, length: visibleStart - textRange.location)
                let after = NSRange(location: visibleEnd, length: NSMaxRange(textRange) - visibleEnd)
                for hidden in [before, after] where hidden.length > 0 {
                    storage.addAttribute(.mdSlugHidden, value: true, range: hidden)
                }
                let ns = storage.string as NSString
                if visibleEnd > visibleStart {
                    storage.addAttribute(.kern, value: PathSlugStyle.rightPad + PathSlugStyle.outerGap,
                                         range: ns.rangeOfComposedCharacterSequence(at: visibleEnd - 1))
                }
                if slotLoc > 0 {
                    let prevRange = ns.rangeOfComposedCharacterSequence(at: slotLoc - 1)
                    let prevChar = ns.character(at: prevRange.location)
                    if prevChar != 0x0A && prevChar != 0x2028
                        && storage.attribute(.mdPathSlug, at: prevRange.location, effectiveRange: nil) == nil {
                        storage.addAttribute(.kern, value: PathSlugStyle.outerGap, range: prevRange)
                    }
                }
                minInvalid = min(minInvalid, slotLoc)
                maxInvalidEnd = max(maxInvalidEnd, NSMaxRange(textRange))
            } else {
                storage.removeAttribute(.mdPathSlug, range: range)
                storage.removeAttribute(.link, range: range)
                storage.removeAttribute(.waiTooltip, range: range)
                storage.removeAttribute(.mdSlugHidden, range: range)
                storage.removeAttribute(.kern, range: range)
                storage.addAttribute(.foregroundColor, value: change.color, range: range)
                let prevIdx = hasSlot ? range.location - 2 : range.location - 1
                if prevIdx >= 0, storage.attribute(.mdPathSlug, at: prevIdx, effectiveRange: nil) == nil {
                    let ns = storage.string as NSString
                    storage.removeAttribute(.kern, range: ns.rangeOfComposedCharacterSequence(at: prevIdx))
                }
                if hasSlot {
                    let slotLoc = range.location - 1
                    storage.deleteCharacters(in: NSRange(location: slotLoc, length: 1))
                    edits.append((location: slotLoc, delta: -1))
                    minInvalid = min(minInvalid, slotLoc)
                } else {
                    minInvalid = min(minInvalid, range.location)
                }
                maxInvalidEnd = max(maxInvalidEnd, NSMaxRange(range))
            }
        }
        storage.endEditing()
        if !edits.isEmpty {
            onStorageLengthChanged?(edits)
        }
        if minInvalid < storage.length {
            let totalDelta = edits.reduce(0) { $0 + $1.delta }
            let end = min(storage.length, max(minInvalid, maxInvalidEnd + max(0, totalDelta)))
            if end > minInvalid {
                layoutManager?.invalidateGlyphs(forCharacterRange: NSRange(location: minInvalid, length: end - minInvalid),
                                                   changeInLength: 0, actualCharacterRange: nil)
            }
        }
        if !deferCursorInvalidation {
            tooltipOverlay.reload(from: attributedString())
            window?.invalidateCursorRects(for: self)
        } else {
            cursorRectsDirty = true
        }
    }

    /// 路径小标签里可见的文件/目录名范围(UTF-16)，隐藏前置目录与末尾 `/`
    static func visibleSlugRange(in path: String) -> NSRange {
        let ns = path as NSString
        guard ns.length > 0 else { return NSRange(location: 0, length: 0) }
        var trimmed = ns
        while trimmed.length > 1, trimmed.hasSuffix("/") {
            trimmed = trimmed.substring(to: trimmed.length - 1) as NSString
        }
        let slash = trimmed.range(of: "/", options: .backwards)
        let start = slash.location == NSNotFound ? 0 : NSMaxRange(slash)
        let length = trimmed.length - start
        return length > 0 ? NSRange(location: start, length: length) : NSRange(location: 0, length: ns.length)
    }

    /// 路径里最后一段之前那部分的长度(UTF-16):`a/b/c.swift:12` → `a/b/`;末尾的 `/` 不算一段
    static func directoryPrefix(of path: String) -> Int {
        visibleSlugRange(in: path).location
    }

    /// 指针下的路径小标签(悬停时底色加深)
    private func pathSlug(at point: NSPoint) -> NSRange? {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage,
              lm.numberOfGlyphs > 0 else { return nil }
        let origin = textContainerOrigin
        let p = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = lm.glyphIndex(for: p, in: tc)
        guard glyph < lm.numberOfGlyphs,
              lm.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: tc).contains(p) else { return nil }
        let index = lm.characterIndexForGlyph(at: glyph)
        var range = NSRange()
        guard index < storage.length,
              storage.attribute(.mdPathSlug, at: index, longestEffectiveRange: &range,
                                in: NSRange(location: 0, length: storage.length)) != nil else { return nil }
        return range
    }

    private func setHoveredPathSlug(_ range: NSRange?) {
        guard let lm = layoutManager as? MarkdownLayoutManager, lm.hoveredPathSlug != range else { return }
        lm.hoveredPathSlug = range
        needsDisplay = true
    }
    /// 选中文字后「回复」交给的界面;nil 时不弹回复按钮(见 SelectionReplyPopup)
    weak var quoteReplyTarget: SurfaceState?
    /// 任一会话正文正在拖选:会话区据此暂停流式贴底跟随 —— 否则内容在指针下被推走,
    /// 选区会一路扩到别的行。
    static private(set) var isAnySelectionDragActive = false

    var codeCopyButtonCount: Int { codeCopyOverlay.buttonCount }
    var codeCopyTrackingAreaCount: Int { codeCopyOverlay.trackingAreaCount }

    /// 用自带的 `MarkdownLayoutManager` 装配 TextKit 1 文本栈(代码块圆角底框、引用竖条
    /// 由它绘制;TextKit 1 的 `usedRect` 也用于 sizeThatFits 量高,稳定可靠)。
    convenience init() {
        let storage = NSTextStorage()
        let layout = MarkdownLayoutManager()
        storage.addLayoutManager(layout)
        let container = MarkdownTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        // 不让容器自动跟随视图宽:见 setFrameSize
        container.widthTracksTextView = false
        layout.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                (self.layoutManager as? MarkdownLayoutManager)?.cachedPlans = nil
                self.needsDisplay = true
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if cursorTracking == nil {
            let t = NSTrackingArea(rect: .zero,
                                   options: [.cursorUpdate, .mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                   owner: self, userInfo: nil)
            addTrackingArea(t)
            cursorTracking = t
        }
    }

    /// 指针形状与系统惯例一致:指在字上是 I 形,链接上是小手,行尾、段间与浮层占位处是箭头。
    /// 光标区、cursorUpdate、mouseMoved 三处共用同一判断,非激活面板靠后两处补上。
    func cursor(at point: NSPoint) -> NSCursor {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage,
              lm.numberOfGlyphs > 0 else { return .arrow }
        let origin = textContainerOrigin
        var p = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        var fraction: CGFloat = 0
        let glyph = lm.glyphIndex(for: p, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        // 横滚窗里字形画在平移后的位置:行框按平移前的排版坐标比
        if let lm = lm as? MarkdownLayoutManager,
           let spec = lm.scrollableFrame(at: p, in: tc, at: .zero) { p.x += spec.scrollX }
        guard glyph < lm.numberOfGlyphs,
              lm.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).contains(p) else { return .arrow }
        let char = lm.characterIndexForGlyph(at: glyph)
        guard char < storage.length else { return .arrow }
        let attrs = storage.attributes(at: char, effectiveRange: nil)
        if attrs[.mdStepLane] != nil || attrs[.mdReceipt] != nil
            || attrs[.mdCodeTitleRow] != nil || attrs[.mdTableTitleRow] != nil
            || attrs[.mdCopyExcluded] != nil {
            return .arrow
        }
        return attrs[.link] == nil ? .iBeam : .pointingHand
    }

    /// 只给看得见的行登记:每行有字的那段按链接与否切开,登记 I 形或小手;其余地方没有光标区,系统给箭头。
    /// 滚动期间跳过字形行框枚举（鼠标移动/静止时会由 `mouseMoved` 与停滚后的 `resetCursorRects` 补齐）。
    override func resetCursorRects() {
        guard !TranscriptScrollActivity.isScrolling else { return }
        let visible = visibleRect
        guard !visible.isEmpty, let lm = layoutManager, let tc = textContainer, let storage = textStorage,
              lm.numberOfGlyphs > 0 else { return }
        let origin = textContainerOrigin
        let glyphs = lm.glyphRange(forBoundingRect: visible.offsetBy(dx: -origin.x, dy: -origin.y), in: tc)
        lm.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, lineGlyphs, _ in
            let chars = lm.characterRange(forGlyphRange: lineGlyphs, actualGlyphRange: nil)
            guard chars.location < storage.length else { return }
            let lead = storage.attributes(at: chars.location, effectiveRange: nil)
            if lead[.mdStepLane] != nil || lead[.mdReceipt] != nil
                || lead[.mdCodeTitleRow] != nil || lead[.mdTableTitleRow] != nil {
                return
            }
            storage.enumerateAttribute(.link, in: chars) { value, run, _ in
                let runGlyphs = lm.glyphRange(forCharacterRange: run, actualCharacterRange: nil)
                var rect = lm.boundingRect(forGlyphRange: runGlyphs, in: tc).intersection(used)
                    .offsetBy(dx: origin.x, dy: origin.y)
                if let markdown = lm as? MarkdownLayoutManager {
                    rect = markdown.displayedRect(rect, forCharacterAt: run.location, origin: origin)
                }
                rect = rect.intersection(visible)
                if !rect.isEmpty { self.addCursorRect(rect, cursor: value == nil ? .iBeam : .pointingHand) }
            }
        }
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor(event) }

    /// 不调 super:NSTextView 拿着焦点时会在 mouseMoved 里先设 I 形(空白处、链接上也设),
    /// 再由这里纠正 —— 每动一下设两遍,指针就在 I 形与箭头 / 小手之间抽动。
    override func mouseMoved(with event: NSEvent) {
        updateCursor(event)
        setHoveredPathSlug(pathSlug(at: convert(event.locationInWindow, from: nil)))
    }

    /// 指针落在正文自身按字/链设光标;落入内嵌非文本子视图(步骤车道、回执、复制按钮)立即复位默认箭头。
    private func updateCursor(_ event: NSEvent) {
        guard let content = window?.contentView else { return }
        let location = event.locationInWindow
        let hitPoint = content.superview?.convert(location, from: nil) ?? location
        guard let hit = content.hitTest(hitPoint) else { return }
        if hit === self {
            cursor(at: convert(location, from: nil)).set()
        } else if hit.isDescendant(of: self), !(hit is NSTextView) {
            NSCursor.arrow.set()
        }
    }

    /// 代码块不折行、宽表按列宽排开,超宽部分靠滚轮横向推。只在横向分量占优、且指针确实
    /// 落在可滚的窗上时消费事件;其余一律回落给会话区纵向滚动,不抢滚。
    override func scrollWheel(with event: NSEvent) {
        let shiftSwap = event.modifierFlags.contains(.shift) && event.scrollingDeltaX == 0
        let dx = shiftSwap ? event.scrollingDeltaY : event.scrollingDeltaX
        let dy = shiftSwap ? 0 : event.scrollingDeltaY
        guard dx != 0, abs(dx) > abs(dy),
              let lm = layoutManager as? MarkdownLayoutManager,
              let tc = textContainer,
              let spec = lm.scrollableFrame(at: convert(event.locationInWindow, from: nil),
                                            in: tc, at: textContainerOrigin) else {
            super.scrollWheel(with: event); return
        }
        // 触控板给像素级 delta,鼠标滚轮给行数——后者要乘个步进才推得动。
        let step = event.hasPreciseScrollingDeltas ? dx : dx * 12
        if spec.setScrollX(spec.scrollX - step) {
            needsDisplay = true
            // 表格里的引用角标、链接跟着字形平移,命中区与光标区要跟上
            citationHover.layout()
            tooltipOverlay.layout()
            window?.invalidateCursorRects(for: self)
        }
    }

    /// NSTextView 的拖选是在 `mouseDown` 里同步跑的跟踪循环,返回即已松开。
    override func mouseDown(with event: NSEvent) {
        isTrackingMouse = true
        Self.isAnySelectionDragActive = true
        defer {
            isTrackingMouse = false
            Self.isAnySelectionDragActive = false
            onMouseTrackingEnded?()
        }
        super.mouseDown(with: event)
        // 跟踪循环已结束:单击且没拖出选区,才把点中的行内代码当路径打开
        if let linkRouter, event.clickCount == 1, selectedRange().length == 0,
           let code = inlineCode(at: event.locationInWindow) {
            _ = linkRouter.openInlineCode(code)
        }
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        // 路径小标签一律开成文件标签(HTML 也是,在文件标签里预览、编辑);网页标签的小标签开进浏览器
        if let linkRouter, let storage = textStorage, charIndex < storage.length,
           let url = storage.attribute(.mdPathSlug, at: charIndex, effectiveRange: nil) as? URL {
            if url.isFileURL { linkRouter.openFileTab(url) } else { _ = linkRouter.openLink(url) }
            return
        }
        if let linkRouter, linkRouter.openLink(link) { return }
        super.clicked(onLink: link, at: charIndex)
    }

    /// 指针下的字形带链接时返回链接和它的字符位置
    fileprivate func link(at point: NSPoint) -> (value: Any, index: Int)? {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage,
              lm.numberOfGlyphs > 0 else { return nil }
        let origin = textContainerOrigin
        var p = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        var fraction: CGFloat = 0
        let glyph = lm.glyphIndex(for: p, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        if let lm = lm as? MarkdownLayoutManager,
           let spec = lm.scrollableFrame(at: p, in: tc, at: .zero) { p.x += spec.scrollX }
        guard glyph < lm.numberOfGlyphs,
              lm.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).contains(p) else { return nil }
        let index = lm.characterIndexForGlyph(at: glyph)
        guard index < storage.length,
              let value = storage.attribute(.link, at: index, effectiveRange: nil) else { return nil }
        return (value, index)
    }

    /// 指针下的字形属于行内代码时返回整段代码文字。
    private func inlineCode(at windowPoint: NSPoint) -> String? {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage,
              storage.length > 0 else { return nil }
        let origin = textContainerOrigin
        var point = convert(windowPoint, from: nil)
        point.x -= origin.x
        point.y -= origin.y
        let glyph = lm.glyphIndex(for: point, in: tc)
        guard lm.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: tc).contains(point) else {
            return nil
        }
        let index = lm.characterIndexForGlyph(at: glyph)
        var range = NSRange()
        guard index < storage.length, storage.attribute(.link, at: index, effectiveRange: nil) == nil,
              storage.attribute(.mdInlineCode, at: index, longestEffectiveRange: &range,
                                in: NSRange(location: 0, length: storage.length)) != nil else { return nil }
        return storage.attributedSubstring(from: range).string
    }

    /// 每条回复各是一个 NSTextView:焦点移走(点了别的消息、输入框、或岛收起)时
    /// 系统会保留旧选区并照常画出来,看上去像「怎么点都取消不掉」。失焦即收起选区。
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            collapseSelection()
            SelectionReplyPopup.shared.hide(ifOwnedBy: self)
        }
        return resigned
    }

    /// 把选区收成插入点(不画),保留焦点。
    func collapseSelection() {
        let sel = selectedRange()
        guard sel.length > 0 else { return }
        setSelectedRange(NSRange(location: sel.location, length: 0))
    }

    /// 进出代码块、引用角标的跟踪区都会到这里。不调 super:NSTextView 的 mouseEntered 会无条件
    /// 设一次 I 形(实测),划过角标、代码块时与小手、箭头来回抢,指针抽动。
    override func mouseEntered(with event: NSEvent) {
        codeCopyOverlay.handleMouseEntered(event)
        citationHover.handleMouseEntered(event)
        tooltipOverlay.handleMouseEntered(event)
        updateCursor(event)
    }

    override func mouseExited(with event: NSEvent) {
        codeCopyOverlay.handleMouseExited(event)
        citationHover.handleMouseExited(event)
        tooltipOverlay.handleMouseExited(event)
        if event.trackingArea === cursorTracking, let content = window?.contentView {
            let location = event.locationInWindow
            let hitPoint = content.superview?.convert(location, from: nil) ?? location
            let hit = content.hitTest(hitPoint)
            if !(hit is NSTextView) { NSCursor.arrow.set() }
        } else {
            updateCursor(event)
        }
        setHoveredPathSlug(nil)
    }

    /// 滚动时 NSClipView 只失效「新露出的那一条」,其余像素靠 blit 搬运
    /// (`copiesOnScroll` 自 macOS 11 起已废弃无效,系统恒定最小化失效区)。
    /// 于是长表里任何一条没画对的像素都会被一路搬下去 —— 表现为局部文字缺失、
    /// 双击(强制重绘)才恢复、别处又冒出来。按 AppKit 文档的指引,自己在滚动时
    /// 把可见区标脏,坏像素就活不过一次滚动。
    private func observeScrolling() {
        if let token = scrollObserver {
            NotificationCenter.default.removeObserver(token)
            scrollObserver = nil
        }
        if let token = documentObserver {
            NotificationCenter.default.removeObserver(token)
            documentObserver = nil
        }
        guard window != nil, let clip = enclosingScrollView?.contentView else { return }
        if let document = clip.documentView, document !== self {
            document.postsFrameChangedNotifications = true
            documentObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: document, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stepLaneOverlay.scheduleMountUpdate()
                }
            }
        }
        clip.postsBoundsChangedNotifications = true
        // queue 传 nil = 同步派发:必须在这一帧合成前就标脏,异步会晚一帧、看得见闪。
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.invalidateBlockWindowsOnScroll()
                if self.stepLaneOverlay.laneCount > 0 {
                    self.stepLaneOverlay.updateMounts()
                }
            }
        }
    }

    /// 只把可见区里的块级窗体(表格/代码像素窗)标脏:坏像素只会出在那些整块自绘的装饰上,
    /// 普通正文交给系统 blit。旧做法每次滚动都整块标脏所有可见文本视图,滚动时每帧重画
    /// 全部可见正文。窗体几何还没算过(尚未绘制)时保守地整块标脏。
    private func invalidateBlockWindowsOnScroll() {
        let visible = visibleRect
        guard !visible.isEmpty else { return }
        guard let lm = layoutManager as? MarkdownLayoutManager,
              let plans = lm.cachedPlans else {
            setNeedsDisplay(visible)
            return
        }
        for plan in plans where plan.box.intersects(visible) {
            setNeedsDisplay(plan.box.intersection(visible).insetBy(dx: -2, dy: -2))
        }
    }

    /// 帧变化(SwiftUI 重新摆放本视图)同样会让 blit 的假设失效,整块重画。
    /// 容器宽在改视图宽**之前**先跟上(不用 widthTracksTextView 自动跟随):自动跟随时
    /// NSTextView 在改尺寸途中按旧几何取可见字形,整条字形重生成一遍,一次改宽几十毫秒。
    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        let widthChanged = abs(newSize.width - oldSize.width) > 0.5
        let heightChanged = abs(newSize.height - oldSize.height) > 0.5
        // 只在视图宽真的变了时同步:改容器宽后 NSTextView 会顺手调自己的高度(也走这里),
        // 那一下若也拿容器宽去比视图宽,会把刚设好的新容器宽拉回旧宽。
        if let tc = textContainer, !tc.widthTracksTextView, widthChanged,
           abs(tc.containerSize.width - newSize.width) > 0.5 {
            tc.containerSize = NSSize(width: newSize.width, height: tc.containerSize.height)
            layoutManager?.ensureLayout(for: tc)
        }
        super.setFrameSize(newSize)
        let tailFrom = incrementalTailEdit
        incrementalTailEdit = nil
        guard widthChanged || heightChanged else { return }
        if widthChanged || newSize.height < oldSize.height {
            needsDisplay = true
            return
        }
        // Height-only tail growth: dirty from enclosing block-window or edited tail to bottom.
        if let dirtyRect = incrementalGrowthDirtyRect(oldHeight: oldSize.height, replacedFrom: tailFrom) {
            setNeedsDisplay(dirtyRect)
        } else {
            needsDisplay = true
        }
    }

    private func incrementalGrowthDirtyRect(oldHeight: CGFloat, replacedFrom: Int?) -> NSRect? {
        guard let replacedFrom, replacedFrom > 0,
              let storage = textStorage, storage.length > 0,
              let lm = layoutManager, lm.numberOfGlyphs > 0 else { return nil }
        let originY = textContainerOrigin.y
        let clampedFrom = min(replacedFrom, storage.length - 1)
        let tailGlyph = lm.glyphIndexForCharacter(at: clampedFrom)
        guard tailGlyph < lm.numberOfGlyphs else { return nil }
        var dirtyTop = min(max(0, oldHeight - 32),
                           lm.lineFragmentRect(forGlyphAt: tailGlyph, effectiveRange: nil).minY + originY - 4)
        // Always include the full enclosing code/table block-window when the growing tail lies inside one.
        let tailSpan = NSRange(location: clampedFrom, length: storage.length - clampedFrom)
        let whole = NSRange(location: 0, length: storage.length)
        var earliestWindowStart = Int.max
        storage.enumerateAttribute(.mdScrollFrame, in: tailSpan, options: []) { value, range, _ in
            guard value != nil else { return }
            var full = NSRange()
            _ = storage.attribute(.mdScrollFrame, at: range.location, longestEffectiveRange: &full, in: whole)
            earliestWindowStart = min(earliestWindowStart, full.location)
        }
        if earliestWindowStart < storage.length {
            let winGlyph = lm.glyphIndexForCharacter(at: earliestWindowStart)
            guard winGlyph < lm.numberOfGlyphs else { return nil }
            dirtyTop = min(dirtyTop, lm.lineFragmentRect(forGlyphAt: winGlyph, effectiveRange: nil).minY + originY - 4)
        }
        if let mdLM = lm as? MarkdownLayoutManager, let plans = mdLM.cachedPlans {
            for plan in plans where plan.box.maxY >= dirtyTop - 4 {
                dirtyTop = min(dirtyTop, plan.box.minY - 4)
            }
        }
        let y = max(0, floor(dirtyTop))
        guard y > 0 else { return nil }
        return NSRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.maxY - y))
    }

    /// 不接受 AppKit 的自动缩放:SwiftUI 的宿主会给被托管视图挂上宽高跟随的缩放掩码,
    /// 宿主一改尺寸,AppKit 先按旧差值把本视图缩一次(宽度是错的),SwiftUI 随后再摆回正确宽度 ——
    /// 每帧白白多排一遍整篇正文。尺寸只认 SwiftUI 的摆放(sizeThatFits / layoutHostedView)。
    override func resize(withOldSuperviewSize oldSize: NSSize) {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeScrolling()
        stepLaneOverlay.scheduleMountUpdate()
        if window == nil {
            SelectionReplyPopup.shared.hide(ifOwnedBy: self)
            citationHover.dismiss()
            tooltipOverlay.dismiss()
        }
    }

    deinit {
        if let token = scrollObserver { NotificationCenter.default.removeObserver(token) }
        if let token = documentObserver { NotificationCenter.default.removeObserver(token) }
        if let token = themeObserver { NotificationCenter.default.removeObserver(token) }
    }

    override func layout() {
        super.layout()
        if scrollObserver == nil { observeScrolling() }   // SwiftUI 重建层级后补挂
        layoutOverlaysIfNeeded()
    }

    func layoutOverlaysIfNeeded() {
        let animating = stepLaneOverlay.isAnimating || receiptOverlay.isAnimating
        let rev = (layoutManager as? MarkdownLayoutManager)?.layoutRevision ?? -1
        if !animating, let last = lastOverlayLayout,
           abs(last.size.width - bounds.width) < 0.5,
           abs(last.size.height - bounds.height) < 0.5,
           last.revision == rev {
            return
        }
        layoutCodeCopyButtons(deferTrackingRebuild: animating)
        // 角标命中区随排版走(换行位置一变矩形就失效),与代码块按钮同一时机刷新。
        citationHover.layout(deferTrackingRebuild: animating)
        if !animating {
            tooltipOverlay.layout()
            lastOverlayLayout = (bounds.size, rev)
        }
    }

    /// 表格/代码的整块窗体在这里画,且每个绘制周期只画一次(见 `drawBlockWindows` 的说明):
    /// 交给按批调用的 `drawBackground` 会让后一批的窗底盖掉前一批已画的字。
    override func draw(_ dirtyRect: NSRect) {
        stepLaneOverlay.noteDrawing(dirtyRect)
        if let lm = layoutManager as? MarkdownLayoutManager, let tc = textContainer {
            lm.drawBlockWindows(dirtyRect: dirtyRect, in: tc, at: textContainerOrigin)
        }
        super.draw(dirtyRect)
    }

    /// 按当前文本内容刷新代码块按钮。`upTo` 非空时只扫描该字符位之前的稳定前缀
    /// (流式中的封板段):前缀内的字符范围不随尾段替换漂移,按钮可跨 token 存活;
    /// 尾巴里的块不建控件,避免逐 token 重建与几何漂移。
    func refreshCodeCopyButtons(enabled: Bool, upTo limit: Int? = nil) {
        let full = attributedString()
        let text: NSAttributedString
        if let limit, limit < full.length {
            text = full.attributedSubstring(from: NSRange(location: 0, length: max(0, limit)))
        } else {
            text = full
        }
        codeCopyOverlay.reload(from: text, enabled: enabled)
        // 引用角标同理:只认稳定前缀,定稿后全量扫出。
        citationHover.reload(from: text, enabled: enabled)
        tooltipOverlay.reload(from: text, enabled: enabled)
        lastOverlayLayout = nil
    }

    func refreshRichTextTooltips() {
        tooltipOverlay.reload(from: attributedString())
        lastOverlayLayout = nil
    }

    /// 代码块、表格的窗宽跟到容器宽:只改窗框与裁剪,不动文字。
    func clampCodeFrames(toAvailable width: CGFloat, in scope: NSRange? = nil) {
        guard let storage = textStorage, storage.length > 0 else {
            lastClampedWidth = width
            return
        }
        let widthChanged = abs(width - lastClampedWidth) > 0.01
        let scanRange: NSRange
        if !widthChanged, let scope {
            let loc = min(max(0, scope.location), storage.length)
            let len = min(max(0, scope.length), storage.length - loc)
            if len == 0 { return }
            scanRange = NSRange(location: loc, length: len)
        } else {
            scanRange = NSRange(location: 0, length: storage.length)
        }
        lastClampedWidth = width
        var changed = false
        storage.enumerateAttribute(.mdScrollFrame, in: scanRange, options: []) { value, _, _ in
            if let spec = value as? MarkdownScrollFrame, spec.clamp(toAvailable: width) { changed = true }
        }
        guard changed else { return }
        (layoutManager as? MarkdownLayoutManager)?.cachedPlans = nil
        // 只标脏、不逼排版:排版没跟上时 NSTextView 会按脏区一段段补排,补排途中反复重生字形
        setNeedsDisplay(bounds, avoidAdditionalLayout: true)
    }

    func clampCodeFramesIfNeeded(toAvailable width: CGFloat) {
        guard abs(width - lastClampedWidth) > 0.01 else { return }
        clampCodeFrames(toAvailable: width)
    }

    /// 在 TextKit 完成当前宽度排版后更新按钮几何，不改变文本容器或 usedRect。
    func layoutCodeCopyButtons(deferTrackingRebuild: Bool = false) {
        codeCopyOverlay.layoutButtons(deferTrackingRebuild: deferTrackingRebuild)
        stepLaneOverlay.layout()
        receiptOverlay.layout()
    }

    /// 供步骤车道高度动画同步刷新角标命中区。
    func layoutCitationHover(deferTrackingRebuild: Bool = false) {
        citationHover.layout(deferTrackingRebuild: deferTrackingRebuild)
        if !deferTrackingRebuild { tooltipOverlay.layout() }
    }

    /// 按当前文本重挂步骤车道条目。车道只在封板部分出现,故不分稳定前缀档。
    func refreshStepLanes(onToggle: @escaping (Int) -> Void) {
        stepLaneOverlay.onToggle = onToggle
        stepLaneOverlay.reload(from: attributedString())
        lastOverlayLayout = nil
    }

    /// 测试用:当前挂出的步骤车道条目数。
    var stepLaneCount: Int { stepLaneOverlay.laneCount }
    var stepLaneMissingForProbe: Int { stepLaneOverlay.unmountedInViewForProbe }

    /// 按当前文本重挂回执卡(与步骤车道同时机)。
    func refreshReceipts(onToggle: @escaping (UUID) -> Void) {
        receiptOverlay.onToggle = onToggle
        receiptOverlay.reload(from: attributedString())
        lastOverlayLayout = nil
    }

    /// 复制、拖出都走这里,纯文本与富文本用同一套剔除规则。选区里没有正文(只点中角标)时
    /// 不写剪贴板,原有内容留着。
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let storage = textStorage else { return false }
        let ranges = selectedRanges.map(\.rangeValue)
        let text = ranges.map { Self.plainText(from: storage, in: $0) }.joined()
        guard !text.isEmpty else { return false }
        let rich = NSMutableAttributedString()
        ranges.forEach { rich.append(Self.richText(from: storage, in: $0)) }
        let rtf = rich.rtf(from: NSRange(location: 0, length: rich.length), documentAttributes: [:])
        pboard.declareTypes(rtf == nil ? [.string] : [.rtf, .string], owner: nil)
        if let rtf { pboard.setData(rtf, forType: .rtf) }
        return pboard.setString(text, forType: .string)
    }

    override func copy(_ sender: Any?) {
        _ = writeSelection(to: .general, types: [.rtf, .string])
    }

    /// 装饰不进剪贴板:代码块窗头、段间隔、引用角标
    private static func isCopySkipped(_ attrs: [NSAttributedString.Key: Any]) -> Bool {
        attrs[.mdCodeTitleRow] != nil || attrs[.mdCopyExcluded] != nil || attrs[.mdCitationBadge] != nil
    }

    /// 按属性把渲染串还原成可粘贴正文。
    static func plainText(from storage: NSTextStorage, in range: NSRange) -> String {
        var out = ""
        storage.enumerateAttributes(in: range, options: []) { attrs, sub, _ in
            if isCopySkipped(attrs) { return }
            let piece = storage.attributedSubstring(from: sub).string
            if let latex = attrs[.mdMathSource] as? NSString {
                out += latex as String            // 渲染是 Unicode 近似,粘出去要能再编辑
            } else {
                out += piece.replacingOccurrences(of: "\u{2028}", with: "\n")
            }
        }
        return out
    }

    /// 富文本这一路:保留字体与链接,去掉装饰和列表的悬挂缩进。
    private static func richText(from storage: NSTextStorage, in range: NSRange) -> NSAttributedString {
        let out = NSMutableAttributedString()
        storage.enumerateAttributes(in: range, options: []) { attrs, sub, _ in
            if isCopySkipped(attrs) { return }
            var kept = attrs
            if kept[.mdHangingIndent] != nil { kept[.paragraphStyle] = nil }
            out.append(NSAttributedString(string: storage.attributedSubstring(from: sub).string, attributes: kept))
        }
        return out
    }

    /// 选区高亮被 `MarkdownLayoutManager.fillBackgroundRectArray` 收窄到文字宽后,系统
    /// 默认的「只失效选区增量」算法不再够用:拖动收缩选区时,被取消选中那几行底部会残留
    /// 一条蓝色高亮(看起来像下划线)。这里在每次选区变化时,把「旧选区 + 新选区」覆盖到
    /// 的行**整行宽**都标脏强制重绘,确保残影被背景重绘擦掉。`stillSelecting`(拖动中)也走
    /// 这条,故拖动过程实时干净。
    override func setSelectedRanges(_ ranges: [NSValue],
                                   affinity: NSSelectionAffinity,
                                   stillSelecting: Bool) {
        let old = selectedRanges
        let ranges = withoutBlankSelections(ranges)
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        invalidateSelectionBand(old)
        invalidateSelectionBand(ranges)
        // 拖选途中先收起回复按钮;选区定下来(松手、键盘选、全选)再按新选区弹出或收起
        if quoteReplyTarget != nil {
            if stillSelecting {
                SelectionReplyPopup.shared.hide(ifOwnedBy: self)
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    SelectionReplyPopup.shared.refresh(for: self)
                }
            }
        }
    }

    /// 换行、段间空白,和不进剪贴板的列表符、引用角标,都不能单独被选中:选区里没有正文就收成插入点。
    /// 否则双击、三击行尾空白时,系统按词、按段扩选会选到那个换行,收窄后的高亮只剩一条细线。
    private func withoutBlankSelections(_ ranges: [NSValue]) -> [NSValue] {
        guard let storage = textStorage else { return ranges }
        let kept = ranges.map { value -> NSValue in
            let range = value.rangeValue
            guard range.length > 0, NSMaxRange(range) <= storage.length,
                  !Self.hasContent(storage, in: range) else { return value }
            return NSValue(range: NSRange(location: range.location, length: 0))
        }
        let selected = kept.filter { $0.rangeValue.length > 0 }
        return selected.isEmpty ? Array(kept.prefix(1)) : selected
    }

    private static let blankScalars = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{2028}\u{2029}\u{FFFC}\u{200B}"))

    /// 区间里有没有会进剪贴板的正文(与复制同一套剔除规则,找到一个字就停)
    private static func hasContent(_ storage: NSTextStorage, in range: NSRange) -> Bool {
        let string = storage.string as NSString
        var found = false
        storage.enumerateAttributes(in: range, options: []) { attrs, sub, stop in
            if isCopySkipped(attrs) { return }
            if attrs[.mdMathSource] != nil
                || string.substring(with: sub).unicodeScalars.contains(where: { !blankScalars.contains($0) }) {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    /// 把若干字符区间所覆盖的「整行宽」矩形标脏(含行尾空白区,才能擦掉收窄高亮的残影)。
    private func invalidateSelectionBand(_ ranges: [NSValue]) {
        guard let lm = layoutManager, let tc = textContainer else { return }
        let origin = textContainerOrigin
        for v in ranges {
            let cr = v.rangeValue
            guard cr.length > 0 else { continue }
            let gr = lm.glyphRange(forCharacterRange: cr, actualCharacterRange: nil)
            var band = lm.boundingRect(forGlyphRange: gr, in: tc)
            band.origin.x = 0
            band.size.width = bounds.width                 // 整宽,覆盖被收窄高亮遗漏的行尾区
            band = band.offsetBy(dx: origin.x, dy: origin.y)
            setNeedsDisplay(band.insetBy(dx: -1, dy: -5))   // 外扩:高亮上移了半个行距,再防边缘 1px 残留
        }
    }
}

// MARK: - 代码块底框 / 引用竖条的绘制

extension NSAttributedString.Key {
    /// 整块代码范围(含窗头占位行),值为 `MarkdownCodeFrameSpec` —— 像素窗 + 窗头装饰。
    static let mdCodeFrame = NSAttributedString.Key("mdCodeFrame")
    /// 窗头占位行(26px 定高空行),值同 `MarkdownCodeFrameSpec` —— 精灵窗标/语言名/带底
    /// 虚线都锚这一行;复制时该行被剔除,拖选不会带走窗头。
    static let mdCodeTitleRow = NSAttributedString.Key("mdCodeTitleRow")
    /// 保存代码块解析后的纯正文，供原生覆盖按钮直接复制，不从渲染字符串反推。
    static let mdCodeCopyContent = NSAttributedString.Key("mdCodeCopyContent")
    /// 标记「该段落是引用」,值为竖条颜色 —— LayoutManager 据此在段落左侧画竖条。
    static let mdQuoteBar = NSAttributedString.Key("mdQuoteBar")
    /// 标记「这段是引用角标」,值为徽底色 —— LayoutManager 据此画圆角小方块。
    /// 引用角标:值为 CitationBadgeMark(每个角标一份,相邻角标不会被并成一段)
    static let mdCitationBadge = NSAttributedString.Key("mdCitationBadge")
    /// 行内代码(不画任何东西):主窗口据此把点中的路径交给右侧面板。
    static let mdInlineCode = NSAttributedString.Key("mdInlineCode")
    /// 像路径的行内代码,值为它原本的字色;主窗口核对盘上确有其文件后才变成路径小标签
    static let mdPathCandidate = NSAttributedString.Key("mdPathCandidate")
    /// 核对过的路径小标签,值为文件 URL(同时挂 `.link`,点了开成文件标签)。LayoutManager 据此画圆角底
    static let mdPathSlug = NSAttributedString.Key("mdPathSlug")
    /// 路径小标签里不显示的目录部分:字还在(复制、选中照旧是整条路径),只是不出字形、不占宽
    static let mdSlugHidden = NSAttributedString.Key("mdSlugHidden")
    /// 路径小标签前置图标占位符（不进剪贴板，随标签增删）
    static let mdSlugIconSlot = NSAttributedString.Key("mdSlugIconSlot")
    /// 标记「该段顶部有一条通栏细线」,值为线色（来源列表的上边线）。
    static let mdRuleAbove = NSAttributedString.Key("mdRuleAbove")
    /// 标记「该行是独立分割线」(--- 块的定高空行),值为位置 NSNumber(相邻线不合并);
    /// 细线由 LayoutManager 画,不再用 ─ 字符行(会被选中复制出「────────」)。
    static let mdRuleLine = NSAttributedString.Key("mdRuleLine")
    /// 标记「复制时剔除」(段间隔等纯装饰行):plainText 与选区高亮都跳过。
    static let mdCopyExcluded = NSAttributedString.Key("mdCopyExcluded")
    /// 公式渲染结果的原始 LaTeX(含定界符),复制时还原成可再编辑的源码。
    static let mdMathSource = NSAttributedString.Key("mdMathSource")
    /// 整表范围,值为该表的 GFM 原文(NSString) —— 供表头右侧的复制按钮取用。
    static let mdTableCopyContent = NSAttributedString.Key("mdTableCopyContent")
    /// 整表范围,值为 `MarkdownTableFrameSpec` —— 像素窗底 + 阶梯角边框。
    static let mdTableFrame = NSAttributedString.Key("mdTableFrame")
    /// 表头行范围,值为线色 —— 行底像素虚线。
    static let mdTableHeadRule = NSAttributedString.Key("mdTableHeadRule")
    /// 体行(第二行起)范围,值为行号 NSNumber —— 行顶细虚线(色取 MarkdownTableStyle.rowSep)。
    static let mdTableRowSep = NSAttributedString.Key("mdTableRowSep")
    /// 表格窗头占位行(与代码块窗头同高的定高空行),值为 `MarkdownTableFrameSpec` ——
    /// 精灵窗标、「table」字样、带底虚线与复制按钮都锚这一行;不随表格横滚,复制时剔除。
    static let mdTableTitleRow = NSAttributedString.Key("mdTableTitleRow")
    /// 可横滚像素窗(代码块、表格)的整块范围,值为该块的 `MarkdownScrollFrame`(与
    /// mdCodeFrame / mdTableFrame 同一实例)—— 裁剪、平移、命中、选区高亮、滚轮都只认它。
    static let mdScrollFrame = NSAttributedString.Key("mdScrollFrame")
    /// 刻度条数字 run,值为 `MarkdownTableBarSpec` —— 数字车道左侧的像素刻度条。
    static let mdTableBar = NSAttributedString.Key("mdTableBar")
    /// 步骤车道占位行(定高空行),值为 `MarkdownStepLaneSpec` —— circle 步骤条目锚这一行,
    /// 条目本身走 overlay 子视图;该行同时带 mdCopyExcluded,拖选复制只带走正文。
    static let mdStepLane = NSAttributedString.Key("mdStepLane")
    /// 回执卡占位行:值为 MarkdownReceiptSpec,卡片由 MarkdownReceiptOverlay 浮在上面
    static let mdReceipt = NSAttributedString.Key("mdReceipt")
}

/// 可横滚的像素窗(代码块、表格)共用的宽度与横滚状态。每块一个实例,相邻块不合并;
/// 引用类型 → 同一块的所有 run 共享一份位移,滚动只需改这里再重绘。
/// 内容超出窗宽时不折行(代码)或按列宽排开(表格),超出部分由装饰层裁到窗内、
/// 再按 `scrollX` 平移 —— 横滚就是平移这一步。
class MarkdownScrollFrame: NSObject {
    /// 窗宽 = 自然宽钳到当前容器宽;容器改宽时由文本视图就地更新(`clamp(toAvailable:)`),
    /// 不必为此重渲整条富文本 —— 宽度只影响窗框与裁剪。
    fileprivate(set) var width: CGFloat
    /// 不受容器限制时的窗宽
    let naturalWidth: CGFloat
    /// 内容宽(不含左右内边距);> 可视宽即可横滚。
    let contentWidth: CGFloat
    var scrollX: CGFloat = 0

    init(width: CGFloat, contentWidth: CGFloat) {
        self.width = width; self.naturalWidth = width; self.contentWidth = contentWidth
    }

    /// 每个文本视图各持一份:渲染缓存里的结果会被多个视图共用,而窗宽与横滚位置是各视图自己的。
    func detachedCopy() -> MarkdownScrollFrame {
        let copy = MarkdownScrollFrame(width: naturalWidth, contentWidth: contentWidth)
        copy.copyState(from: self)
        return copy
    }

    fileprivate func copyState(from other: MarkdownScrollFrame) {
        width = other.width
        scrollX = other.scrollX
    }

    /// 按容器可用宽收窗;返回窗宽是否变了。横滚位移随之钳回新范围。
    @discardableResult
    func clamp(toAvailable available: CGFloat) -> Bool {
        let next = min(naturalWidth, max(0, available - 2))
        guard abs(next - width) > 0.01 else { return false }
        width = next
        scrollX = min(scrollX, overflow)
        return true
    }

    /// 窗内可视宽(扣掉左右内边距):滚到底时末字符正好停在右内边距上。
    var viewportWidth: CGFloat { max(0, width - MarkdownTableStyle.codeHPad * 2) }
    /// 可横滚的总量;0 表示整块都装得下。
    var overflow: CGFloat { max(0, contentWidth - viewportWidth) }

    /// 位移钳到 [0, overflow];返回是否真的变了(调用方据此决定要不要重绘)。
    @discardableResult
    func setScrollX(_ x: CGFloat) -> Bool {
        let clamped = min(max(0, x), overflow)
        guard abs(clamped - scrollX) > 0.01 else { return false }
        scrollX = clamped
        return true
    }
}

/// 代码块像素窗(B3 精灵窗标):窗宽与横滚见基类,另带语言名。
/// 代码不折行(见 appendCode 的 byClipping),超出窗宽的部分靠横滚移进视野。
final class MarkdownCodeFrameSpec: MarkdownScrollFrame {
    let language: String?

    init(width: CGFloat, language: String?, contentWidth: CGFloat = 0) {
        self.language = language
        super.init(width: width, contentWidth: contentWidth)
    }

    override func detachedCopy() -> MarkdownScrollFrame {
        let copy = MarkdownCodeFrameSpec(width: naturalWidth, language: language, contentWidth: contentWidth)
        copy.copyState(from: self)
        return copy
    }
}

/// 单元格 block:AppKit 会为**每个**单元格调用背景/边框绘制,长表里这是每次重绘的固定大头;
/// 窗体与分隔线全是我们自绘的,这里空实现掉。
final class MarkdownTableCellBlock: NSTextTableBlock {
    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView?,
                                 characterRange charRange: NSRange, layoutManager: NSLayoutManager) {}
}

/// 按列宽排开、可比容器宽的表:NSTextTable 默认把整表钳进容器宽(列一多就逐字折行),
/// 这里把它的排版区放宽到表的自然宽;配合 `MarkdownTextContainer` 不截断单元格行宽,
/// 超出窗宽的列靠横滚移进视野。只在自家容器里放宽 —— 普通容器会截断行宽,
/// 放宽反而让排版器反复重试卡死,那里退回系统行为(整表钳进容器)。
final class MarkdownWideTable: NSTextTable {
    var layoutWidth: CGFloat = 0

    private func widened(_ rect: NSRect, _ container: NSTextContainer) -> NSRect {
        guard container is MarkdownTextContainer, layoutWidth > rect.width else { return rect }
        var r = rect
        r.size.width = layoutWidth
        return r
    }

    override func rect(for block: NSTextTableBlock, layoutAt startingPoint: NSPoint, in rect: NSRect,
                       textContainer: NSTextContainer, characterRange charRange: NSRange) -> NSRect {
        super.rect(for: block, layoutAt: startingPoint, in: widened(rect, textContainer),
                   textContainer: textContainer, characterRange: charRange)
    }

    override func boundsRect(for block: NSTextTableBlock, contentRect: NSRect, in rect: NSRect,
                             textContainer: NSTextContainer, characterRange charRange: NSRange) -> NSRect {
        super.boundsRect(for: block, contentRect: contentRect, in: widened(rect, textContainer),
                         textContainer: textContainer, characterRange: charRange)
    }
}

/// 正文的文本容器:表格单元格的行宽不按容器宽截断(宽表的右侧列排在容器外,横滚移进来);
/// 其余文字照常。
final class MarkdownTextContainer: NSTextContainer {
    override var isSimpleRectangularTextContainer: Bool { false }

    override func lineFragmentRect(forProposedRect proposedRect: NSRect, at characterIndex: Int,
                                   writingDirection baseWritingDirection: NSWritingDirection,
                                   remaining remainingRect: UnsafeMutablePointer<NSRect>?) -> NSRect {
        if let storage = layoutManager?.textStorage, characterIndex < storage.length,
           storage.attribute(.mdTableFrame, at: characterIndex, effectiveRange: nil) != nil,
           storage.attribute(.mdTableTitleRow, at: characterIndex, effectiveRange: nil) == nil {
            remainingRect?.pointee = .zero
            return proposedRect
        }
        return super.lineFragmentRect(forProposedRect: proposedRect, at: characterIndex,
                                      writingDirection: baseWritingDirection, remaining: remainingRect)
    }
}

/// 表格像素窗:配色 + 窗宽与横滚(见基类)。内容宽 = 整表宽扣掉首末列的外侧内边距,
/// 与代码块同一口径,滚到底时末列文字停在右内边距上。窗宽不低于窗头所需
/// (精灵 + 「table」+ 复制按钮),一两列的小表窗比表宽。
final class MarkdownTableFrameSpec: MarkdownScrollFrame {
    let bg: NSColor
    let border: NSColor
    let tableWidth: CGFloat

    static let titleMinWidth: CGFloat = {
        let S = MarkdownTableStyle.self
        let label = MarkdownTableMetrics.rawTextWidth("table", font: S.codeLangFontNS)
        return ceil(S.codeHPad + S.spriteSize + 7 + label + 16 + 18 + S.codeHPad)
    }()

    init(bg: NSColor, border: NSColor, tableWidth: CGFloat) {
        self.bg = bg; self.border = border; self.tableWidth = tableWidth
        super.init(width: max(tableWidth, Self.titleMinWidth),
                   contentWidth: max(0, tableWidth - MarkdownTableStyle.cellHPad * 2))
    }

    override func detachedCopy() -> MarkdownScrollFrame {
        let copy = MarkdownTableFrameSpec(bg: bg, border: border, tableWidth: tableWidth)
        copy.copyState(from: self)
        return copy
    }
}

/// 刻度条参数:归一化长度、是否榜首(running 蓝)、数字右对齐车道宽。
final class MarkdownTableBarSpec: NSObject {
    let fraction: CGFloat
    let highlight: Bool
    let numberLane: CGFloat
    init(fraction: CGFloat, highlight: Bool, numberLane: CGFloat) {
        self.fraction = fraction; self.highlight = highlight; self.numberLane = numberLane
    }
}

/// 在默认背景(含选区高亮)之下,补画两类块级装饰:代码块整段圆角底框、引用左侧竖条。
/// 普通 `.backgroundColor` 是逐字形矩形(右缘参差),不适合代码块;故用自绘整段包围盒。
/// 一块像素窗的已解析绘制指令:几何在布局后算一次、缓存起来,绘制阶段只落笔。
struct BlockWindowPlan {
    struct Dash { var y, height, x0, x1, block, gap: CGFloat; var color: NSColor }

    var box: NSRect
    var fill: NSColor
    var border: NSColor
    var dashes: [Dash] = []
    var sprites: [(rect: NSRect, tint: NSColor)] = []
    var bars: [(rect: NSRect, color: NSColor)] = []
    var labels: [(text: NSAttributedString, at: NSPoint)] = []
    /// 可横滚的窗:横滚条与刻度条依赖 `scrollX`(随手势变),绘制时按它平移、裁进 `scrollClip`。
    var scrollSpec: MarkdownScrollFrame?
    var scrollClip: NSRect = .zero

    /// `clip` = 本次脏矩形:窗外的装饰整批跳过,长表滚动时每帧只画看得见的那几条。
    func draw(clip: NSRect) {
        let path = MarkdownLayoutManager.pixelWindowPath(box, step: MarkdownTableStyle.pixelStep)
        fill.setFill(); path.fill()
        border.setStroke(); path.lineWidth = MarkdownTableStyle.borderWidth; path.stroke()
        for d in dashes where d.y + d.height >= clip.minY && d.y <= clip.maxY {
            MarkdownLayoutManager.fillPixelDashes(y: d.y, height: d.height, from: d.x0, to: d.x1,
                                                  block: d.block, gap: d.gap, color: d.color)
        }
        for s in sprites where s.rect.intersects(clip) {
            MarkdownLayoutManager.drawSprite(in: s.rect, tint: s.tint)
        }
        // 刻度条长在单元格里,跟字形一起横滚;同色刻度块攒成一条 path,避免逐块 fill
        let shift = scrollSpec?.scrollX ?? 0
        let visibleBars = bars.filter { $0.rect.offsetBy(dx: -shift, dy: 0).intersects(clip) }
        if !visibleBars.isEmpty {
            NSGraphicsContext.saveGraphicsState()
            if scrollSpec != nil { NSBezierPath(rect: scrollClip).setClip() }
            for color in Set(visibleBars.map { $0.color }) {
                let p = NSBezierPath()
                for b in visibleBars where b.color == color { p.appendRect(b.rect.offsetBy(dx: -shift, dy: 0)) }
                color.setFill()
                p.fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        for l in labels where NSRect(origin: l.at, size: l.text.size()).intersects(clip) {
            l.text.draw(at: l.at)
        }
    }
}

/// 右键菜单:选中文字、点在链接上、什么都没选,三种各有各的项
extension SelectableMarkdownTextView: TextMenuProviding {
    func menuItems(at point: NSPoint, standard: [DeskMenuItem]) -> [DeskMenuItem] {
        let selectAll = DeskMenuItem(title: "全选", icon: "selection.pin.in.out") { [weak self] in self?.selectAll(nil) }
        if selectedRange().length > 0 {
            var items: [DeskMenuItem] = []
            if quoteReplyTarget != nil {
                items.append(DeskMenuItem(title: "回复", icon: "arrowshape.turn.up.left") { [weak self] in
                    SelectionReplyPopup.shared.reply(from: self)
                })
            }
            items.append(DeskMenuItem(title: "复制", icon: "doc.on.doc") { [weak self] in self?.copy(nil) })
            return items + [DeskMenuItem(title: selectAll.title, icon: selectAll.icon, separatorBefore: true,
                                         action: selectAll.action)]
        }
        SelectionReplyPopup.shared.hide(ifOwnedBy: self)
        if let link = link(at: point) {
            let text = (link.value as? URL).map { $0.isFileURL ? $0.path : $0.absoluteString } ?? "\(link.value)"
            return [
                DeskMenuItem(title: "打开链接", icon: "arrow.up.right.square") { [weak self] in
                    self?.clicked(onLink: link.value, at: link.index)
                },
                DeskMenuItem(title: "复制链接", icon: "link") { ContextMenuRouter.copyToPasteboard(text) },
            ]
        }
        guard let storage = textStorage, storage.length > 0 else { return [] }
        let title = quoteReplyTarget == nil ? "复制全文" : "复制这条回复"
        return [
            DeskMenuItem(title: title, icon: "doc.on.doc") {
                let whole = NSRange(location: 0, length: storage.length)
                let text = Self.plainText(from: storage, in: whole).trimmingCharacters(in: .whitespacesAndNewlines)
                ContextMenuRouter.copyToPasteboard(text)
            },
            selectAll,
        ]
    }
}

final class MarkdownLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    /// 文字或排版一变就加一:量尺寸时据此判断上次的结果还能不能用
    private(set) var layoutRevision = 0

    override init() {
        super.init()
        delegate = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    /// 路径小标签内部不允许按词折行，保证图标与可见文件名落在同一行内
    func layoutManager(_ layoutManager: NSLayoutManager,
                       shouldBreakLineByWordBeforeCharacterAt charIndex: Int) -> Bool {
        guard let ts = textStorage, charIndex > 0, charIndex < ts.length,
              ts.attribute(.mdPathSlug, at: charIndex, effectiveRange: nil) != nil else { return true }
        let slug = fullRange(of: .mdPathSlug, at: charIndex, in: ts)
        return charIndex <= slug.location
    }

    /// 指针下的路径小标签,底色加深
    var hoveredPathSlug: NSRange?

    /// 块级窗体的绘制指令缓存(见 `drawBlockWindows` 的说明)。
    var cachedPlans: [BlockWindowPlan]?
    var cachedPlansOrigin: NSPoint = .zero
    var cachedPlansWidth: CGFloat = 0

    /// 布局变了几何就作废。三个入口覆盖:重排、文本编辑、容器改尺寸。
    override func invalidateLayout(forCharacterRange charRange: NSRange,
                                   actualCharacterRange: NSRangePointer?) {
        layoutRevision &+= 1
        cachedPlans = nil
        super.invalidateLayout(forCharacterRange: charRange, actualCharacterRange: actualCharacterRange)
    }

    override func processEditing(for textStorage: NSTextStorage,
                                 edited editMask: NSTextStorageEditActions, range newCharRange: NSRange,
                                 changeInLength delta: Int, invalidatedRange invalidatedCharRange: NSRange) {
        cachedPlans = nil
        layoutRevision &+= 1
        super.processEditing(for: textStorage, edited: editMask, range: newCharRange,
                             changeInLength: delta, invalidatedRange: invalidatedCharRange)
    }

    override func textContainerChangedGeometry(_ container: NSTextContainer) {
        cachedPlans = nil
        layoutRevision &+= 1
        super.textContainerChangedGeometry(container)
    }

    /// 路径小标签只露文件名:目录部分的字形设成空,不画、不占宽,字还在 storage 里
    override func setGlyphs(_ glyphs: UnsafePointer<CGGlyph>, properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
                            characterIndexes charIndexes: UnsafePointer<Int>, font aFont: NSFont,
                            forGlyphRange glyphRange: NSRange) {
        guard let ts = textStorage, glyphRange.length > 0 else {
            super.setGlyphs(glyphs, properties: props, characterIndexes: charIndexes, font: aFont, forGlyphRange: glyphRange)
            return
        }
        let first = charIndexes[0], last = charIndexes[glyphRange.length - 1]
        let span = NSRange(location: first, length: max(0, min(last, ts.length - 1) - first + 1))
        var hidden: [NSRange] = []
        if span.length > 0 {
            ts.enumerateAttribute(.mdSlugHidden, in: span, options: []) { value, range, _ in
                if value != nil { hidden.append(range) }
            }
        }
        guard !hidden.isEmpty else {
            super.setGlyphs(glyphs, properties: props, characterIndexes: charIndexes, font: aFont, forGlyphRange: glyphRange)
            return
        }
        var properties = Array(UnsafeBufferPointer(start: props, count: glyphRange.length))
        for index in 0..<glyphRange.length where hidden.contains(where: { NSLocationInRange(charIndexes[index], $0) }) {
            properties[index] = .null
        }
        properties.withUnsafeBufferPointer { buffer in
            super.setGlyphs(glyphs, properties: buffer.baseAddress!, characterIndexes: charIndexes, font: aFont,
                            forGlyphRange: glyphRange)
        }
    }

    // 绘制期按当前主题动态染色装饰件，不改动正文属性与渲染缓存键
    private static func themedChromeAccent(alpha: Double) -> NSColor? {
        MainActor.assumeIsolated {
            let store = ThemeStore.shared
            guard let spec = store.active.slot(.chatMarkdownChrome),
                  store.isOrnamentActive(for: spec.requiredLevel) else { return nil }
            return store.active.tokens.accent.withAlpha(alpha).nsColor
        }
    }

    private static func themedRuleLineColor() -> NSColor? {
        MainActor.assumeIsolated {
            let store = ThemeStore.shared
            guard let spec = store.active.slot(.chatMarkdownChrome),
                  store.isOrnamentActive(for: spec.requiredLevel) else { return nil }
            let accent = store.active.tokens.hairlineAccent
            return accent.withAlpha(min(0.42, accent.a)).nsColor
        }
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        // 先画我们的块级装饰(最底层),再让系统画 `.backgroundColor` 与选区高亮(其上),
        // 最后 drawGlyphs 画文字(最上)—— 保证选区高亮压在代码底框之上、不被遮住。
        guard let ts = textStorage, let tc = textContainers.first else {
            super.drawBackground(forGlyphRange: glyphsToShow, at: origin); return
        }
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)

        let themedQuoteColor = Self.themedChromeAccent(alpha: 0.55)
        ts.enumerateAttribute(.mdQuoteBar, in: charRange, options: []) { value, range, _ in
            guard let color = value as? NSColor else { return }
            let gr = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let r = boundingRect(forGlyphRange: gr, in: tc).offsetBy(dx: origin.x, dy: origin.y)
            (themedQuoteColor ?? color).setFill()
            NSBezierPath(rect: NSRect(x: origin.x + 3, y: r.minY, width: 2.5, height: r.height)).fill()
        }

        // 段顶通栏细线：来源列表的上边线。贴首行行框顶边画(行框含段前距,字形外框不含),
        // 段前距才落在线与文字之间。
        ts.enumerateAttribute(.mdRuleAbove, in: charRange, options: []) { value, range, _ in
            guard let color = value as? NSColor else { return }
            let gr = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let line = lineFragmentRect(forGlyphAt: gr.location, effectiveRange: nil)
                .offsetBy(dx: origin.x, dy: origin.y)
            color.setFill()
            NSBezierPath(rect: NSRect(x: origin.x + 1, y: line.minY,
                                      width: tc.size.width - 2, height: 0.5)).fill()
        }

        // 独立分割线(--- 块):在定高空行的纵向中点画通栏细线,行内无可见字形。
        let ruleColor = Self.themedRuleLineColor() ?? NSColor.white.withAlphaComponent(0.12)
        ts.enumerateAttribute(.mdRuleLine, in: charRange, options: []) { value, range, _ in
            guard value is NSNumber else { return }
            let band = bandRect(forCharacterRange: fullRange(of: .mdRuleLine, at: range.location, in: ts),
                                in: tc, at: origin)
            ruleColor.setFill()
            NSBezierPath(rect: NSRect(x: origin.x + 1, y: band.midY - 0.5,
                                      width: tc.size.width - 2, height: 1)).fill()
        }

        // 引用角标的圆角小方块：按基线定位（角标是上标，行框高度不能直接用）。
        ts.enumerateAttribute(.mdCitationBadge, in: charRange, options: []) { value, range, _ in
            guard let mark = value as? CitationBadgeMark else { return }
            // 表格单元格里的角标随横滚平移,滚出窗外就不画
            let box = displayedRect(citationBadgeRect(forCharacterRange: range, in: tc, at: origin),
                                    forCharacterAt: range.location, origin: origin)
            guard !box.isEmpty else { return }
            mark.fill.setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        }

        // 列表记号:只在这一批含条目首字时画,跨批重复画会把半透明的记号叠亮。
        ts.enumerateAttribute(.mdListMark, in: charRange, options: []) { value, range, _ in
            guard let mark = value as? MarkdownListMark,
                  range.location == 0
                    || (ts.attribute(.mdListMark, at: range.location - 1, effectiveRange: nil) as? MarkdownListMark) !== mark
            else { return }
            let glyph = glyphIndexForCharacter(at: range.location)
            let line = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            // 首字是上标角标时,字形位置含抬升量;记号要落在该行真正的基线上
            let raise = (ts.attribute(.baselineOffset, at: range.location, effectiveRange: nil) as? NSNumber)?
                .doubleValue ?? 0
            mark.draw(at: NSPoint(x: origin.x + line.minX + mark.lead,
                                  y: origin.y + line.minY + location(forGlyphAt: glyph).y + CGFloat(raise)))
        }

        // 路径小标签:每行一块圆角底(折行的长路径分两块),高度按字体而不是行高
        ts.enumerateAttribute(.mdPathSlug, in: charRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let slug = fullRange(of: .mdPathSlug, at: range.location, in: ts)
            let hovered = hoveredPathSlug.map { NSIntersectionRange($0, slug).length > 0 } ?? false
            (hovered ? PathSlugStyle.hoverFill : PathSlugStyle.fill).setFill()
            for box in pathSlugRects(forCharacterRange: slug, in: tc, at: origin) where !box.isEmpty {
                NSBezierPath(roundedRect: box, xRadius: PathSlugStyle.cornerRadius,
                             yRadius: PathSlugStyle.cornerRadius).fill()
            }
        }

        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    /// 代码块不折行(见 appendCode 的 byClipping)、宽表按列宽排开,字形会长到像素窗外面。
    /// 这里按块把绘制裁到窗内、再按 `spec.scrollX` 平移 —— 横滚就是平移这一步。
    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        guard let ts = textStorage else {
            super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin); return
        }
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        ts.enumerateAttribute(.mdScrollFrame, in: charRange, options: []) { value, range, _ in
            let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let part = NSIntersectionRange(glyphs, glyphsToShow)
            guard part.length > 0 else { return }
            guard let spec = value as? MarkdownScrollFrame else {
                drawGlyphsKeepingBadgeInk(part, at: origin); return
            }
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: Self.scrollClipRect(spec: spec, at: origin)).setClip()
            if spec.scrollX != 0 {
                let shift = NSAffineTransform()
                shift.translateX(by: -spec.scrollX, yBy: 0)
                shift.concat()
            }
            drawGlyphsKeepingBadgeInk(part, at: origin)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// 系统会把选中的字换成选区字色,角标不参与选区:选区盖到时把角标摘出来,用自己的字色画。
    /// 没有选区时直接交给系统,滚动重绘不多花时间。
    private func drawGlyphsKeepingBadgeInk(_ glyphs: NSRange, at origin: NSPoint) {
        let chars = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        guard let ts = textStorage, let view = firstTextView else {
            super.drawGlyphs(forGlyphRange: glyphs, at: origin)
            return
        }
        let selectedRanges = view.selectedRanges.map(\.rangeValue)
        guard selectedRanges.contains(where: { NSIntersectionRange($0, chars).length > 0 }) else {
            super.drawGlyphs(forGlyphRange: glyphs, at: origin)
            return
        }
        var cursor = glyphs.location
        ts.enumerateAttribute(.mdCitationBadge, in: chars, options: []) { value, range, _ in
            guard let mark = value as? CitationBadgeMark,
                  selectedRanges.contains(where: { NSIntersectionRange($0, range).length > 0 }) else { return }
            let badge = NSIntersectionRange(glyphRange(forCharacterRange: range, actualCharacterRange: nil), glyphs)
            guard badge.length > 0 else { return }
            if badge.location > cursor {
                super.drawGlyphs(forGlyphRange: NSRange(location: cursor, length: badge.location - cursor), at: origin)
            }
            let badgeChars = characterRange(forGlyphRange: badge, actualGlyphRange: nil)
            let line = lineFragmentRect(forGlyphAt: badge.location, effectiveRange: nil)
            // 字形位置已含上标抬升;剥掉段落样式以免列表/引用缩进把数字再次右移。
            let at = location(forGlyphAt: badge.location)
            let raw = ts.attributedSubstring(from: badgeChars)
            let font = (raw.length > 0 ? raw.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil)
                ?? NSFont.systemFont(ofSize: 9, weight: .semibold)
            let piece = NSAttributedString(string: raw.string, attributes: [
                .font: font,
                .foregroundColor: mark.ink,
            ])
            piece.draw(with: NSRect(x: origin.x + line.minX + at.x, y: origin.y + line.minY + at.y, width: 200, height: 40),
                       options: [])
            cursor = NSMaxRange(badge)
        }
        if cursor < NSMaxRange(glyphs) {
            super.drawGlyphs(forGlyphRange: NSRange(location: cursor, length: NSMaxRange(glyphs) - cursor), at: origin)
        }
    }

    /// 文本视图按脏矩形取要画的字形。宽表右侧的列排在容器外,横滚后才平移进视野 ——
    /// 按脏矩形的横向范围取会漏掉它们(该行只有容器内那几列被画出来)。
    /// 故横向一律放到无限宽:纵向范围不变,同一条带里的字形都交给绘制,由裁剪收窄。
    override func glyphRange(forBoundingRect bounds: NSRect, in container: NSTextContainer) -> NSRange {
        super.glyphRange(forBoundingRect: Self.fullWidth(bounds), in: container)
    }

    override func glyphRange(forBoundingRectWithoutAdditionalLayout bounds: NSRect,
                             in container: NSTextContainer) -> NSRange {
        super.glyphRange(forBoundingRectWithoutAdditionalLayout: Self.fullWidth(bounds), in: container)
    }

    private static func fullWidth(_ rect: NSRect) -> NSRect {
        NSRect(x: -1_000_000, y: rect.minY, width: 2_000_000, height: rect.height)
    }

    /// 命中测试与绘制对齐:横滚后字形被平移了 `scrollX`,点击/拖选的坐标也要
    /// 同样平移回去,否则点中的是横滚前那个位置上的字。
    /// 两个入口都要覆写(AppKit 内部未必互相转调);`hitShiftApplied` 防止转调时平移两次。
    private var hitShiftApplied = false

    private func codeHitPoint(_ point: NSPoint, in container: NSTextContainer) -> NSPoint {
        guard !hitShiftApplied,
              let spec = scrollableFrame(at: point, in: container, at: .zero),
              spec.scrollX != 0 else { return point }
        return NSPoint(x: point.x + spec.scrollX, y: point.y)
    }

    override func glyphIndex(for point: NSPoint, in container: NSTextContainer,
                             fractionOfDistanceThroughGlyph partialFraction: UnsafeMutablePointer<CGFloat>?) -> Int {
        let p = codeHitPoint(point, in: container)
        let wasApplied = hitShiftApplied
        hitShiftApplied = true
        defer { hitShiftApplied = wasApplied }
        return super.glyphIndex(for: p, in: container, fractionOfDistanceThroughGlyph: partialFraction)
    }

    override func characterIndex(for point: NSPoint, in container: NSTextContainer,
                                 fractionOfDistanceBetweenInsertionPoints partialFraction: UnsafeMutablePointer<CGFloat>?) -> Int {
        let p = codeHitPoint(point, in: container)
        let wasApplied = hitShiftApplied
        hitShiftApplied = true
        defer { hitShiftApplied = wasApplied }
        return super.characterIndex(for: p, in: container, fractionOfDistanceBetweenInsertionPoints: partialFraction)
    }

    /// 窗内可视区 = 内边距围出的内容盒(不是窗框):字形滚进/滚出都停在内边距上,
    /// 不会贴到像素窗边框上。纵向不设限——本块字形本来就只落在自己那几行上。
    static func scrollClipRect(spec: MarkdownScrollFrame, at origin: NSPoint) -> NSRect {
        NSRect(x: origin.x + 1 + MarkdownTableStyle.codeHPad, y: -1_000_000,
               width: spec.viewportWidth, height: 2_000_000)
    }

    /// 排版坐标里的矩形 → 实际画出来的位置:落在横滚窗里的平移 `scrollX` 并裁进窗内
    /// (整个滚出窗外时为空);其余原样返回。`rect` 与 `origin` 同一坐标系。
    func displayedRect(_ rect: NSRect, forCharacterAt index: Int, origin: NSPoint) -> NSRect {
        guard let ts = textStorage, index < ts.length,
              let spec = ts.attribute(.mdScrollFrame, at: index, effectiveRange: nil) as? MarkdownScrollFrame
        else { return rect }
        let clip = Self.scrollClipRect(spec: spec, at: origin)
        return rect.offsetBy(dx: -spec.scrollX, dy: 0)
            .intersection(NSRect(x: clip.minX, y: rect.minY, width: clip.width, height: rect.height))
    }

    /// 窗底内缘的横滚指示条:底轨 + 按比例的滑块,复用像素窗配色。
    private func drawScroller(spec: MarkdownScrollFrame, box: NSRect) {
        let S = MarkdownTableStyle.self
        let track = NSRect(x: box.minX + S.codeHPad, y: box.maxY - 3,
                           width: max(0, spec.width - S.codeHPad * 2), height: 2)
        guard track.width > 24 else { return }
        NSColor.white.withAlphaComponent(0.08).setFill()
        NSBezierPath(rect: track).fill()

        let ratio = spec.contentWidth > 0 ? spec.viewportWidth / spec.contentWidth : 1
        let thumbW = max(24, track.width * min(1, ratio))
        let progress = spec.overflow > 0 ? spec.scrollX / spec.overflow : 0
        let thumb = NSRect(x: track.minX + (track.width - thumbW) * progress,
                           y: track.minY, width: thumbW, height: track.height)
        S.headRule.setFill()
        NSBezierPath(rect: thumb).fill()
    }

    /// 命中测试:该点落在哪个可横滚的窗里(滚轮横滚、点击平移用)。
    /// 指针每动一下都要问一次(光标形状、点选),窗框几何取绘制用的缓存,不逐次重算整表。
    func scrollableFrame(at point: NSPoint, in tc: NSTextContainer,
                         at origin: NSPoint) -> MarkdownScrollFrame? {
        guard let ts = textStorage, ts.length > 0 else { return nil }
        for plan in blockWindowPlans(in: tc, at: origin) {
            if let spec = plan.scrollSpec, spec.overflow > 0, plan.box.contains(point) { return spec }
        }
        return nil
    }

    /// 像素窗外框:代码块与表格各按自己的纵向留白算(与 `buildBlockWindowPlans` 同一公式)。
    private func frameBox(spec: MarkdownScrollFrame, range: NSRange,
                          in tc: NSTextContainer, at origin: NSPoint) -> NSRect {
        let band = bandRect(forCharacterRange: range, in: tc, at: origin)
        let bottom: CGFloat = spec is MarkdownTableFrameSpec ? MarkdownTableStyle.tableBottomPad + 2 : 4
        return NSRect(x: origin.x + 1, y: band.minY - 2,
                      width: spec.width, height: band.height + 2 + bottom)
    }

    // MARK: 表格装饰(B 案「像素窗」)

    /// 局部重绘时 enumerate 到的是「脏区∩属性区」,几何必须按完整属性区算,
    /// 故一律先扩到 longestEffectiveRange 再取包围盒;绘制由系统按脏区裁剪。
    private func fullRange(of key: NSAttributedString.Key, at location: Int, in ts: NSTextStorage) -> NSRange {
        var full = NSRange(location: location, length: 0)
        _ = ts.attribute(key, at: location, longestEffectiveRange: &full,
                         in: NSRange(location: 0, length: ts.length))
        return full
    }

    private func bandRect(forCharacterRange range: NSRange,
                          in tc: NSTextContainer, at origin: NSPoint) -> NSRect {
        let gr = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        return boundingRect(forGlyphRange: gr, in: tc).offsetBy(dx: origin.x, dy: origin.y)
    }

    /// 整块窗体装饰(表格 / 代码像素窗):**一个绘制周期只能画一次**,由
    /// `SelectableMarkdownTextView.draw(_:)` 在 super 之前调用。
    /// ★ 不能放进 `drawBackground(forGlyphRange:)`:AppKit 对大文档按批「先底后字」
    /// 反复调用,而窗底是整块重填 —— 后一批的填充会盖掉前一批已画好的字,
    /// 表现为表格中一条条未渲染的黑带(局部重绘才恢复)。
    /// ★ 绘制范围**不能**由脏矩形里的 glyph 反推:表格的行间距与上下内边距是
    /// **完全没有字形的横条**,AppKit 只标脏这种条时按 glyph 取范围会一无所获 →
    /// 整条不画,就是表格里那些未渲染的黑带。块级窗体的数量以「一条消息里的
    /// 表格/代码块」为界,故全量枚举再按几何裁剪,不依赖字形。
    /// ★ 几何只在布局后算一次并缓存:滚动时 AppKit 按 tile 反复调用绘制,
    /// 每次重算整表几何要 1–3ms,十几个 tile 就吃光整帧预算 —— 系统合成不完整的帧,
    /// 表现为局部文字缺失(小范围重绘即恢复,别处又冒出来)。绘制阶段只落笔。
    func drawBlockWindows(dirtyRect: NSRect, in tc: NSTextContainer, at origin: NSPoint) {
        for plan in blockWindowPlans(in: tc, at: origin) where plan.box.intersects(dirtyRect) {
            plan.draw(clip: dirtyRect)
            // 横滚条随 spec.scrollX 变化,不进缓存,按缓存好的窗框现算
            if let spec = plan.scrollSpec, spec.overflow > 0 {
                drawScroller(spec: spec, box: plan.box)
            }
        }
    }

    /// 命中缓存则直接返回;失效条件由 `invalidateLayout` / 文本编辑 / 容器改尺寸触发。
    private func blockWindowPlans(in tc: NSTextContainer, at origin: NSPoint) -> [BlockWindowPlan] {
        if let cached = cachedPlans, cachedPlansOrigin == origin,
           cachedPlansWidth == tc.size.width { return cached }
        // 建表期间 boundingRect 可能触发布局并清缓存,故先攒在局部再落缓存
        let built = buildBlockWindowPlans(in: tc, at: origin)
        cachedPlans = built
        cachedPlansOrigin = origin
        cachedPlansWidth = tc.size.width
        return built
    }

    private func buildBlockWindowPlans(in tc: NSTextContainer, at origin: NSPoint) -> [BlockWindowPlan] {
        guard let ts = textStorage, ts.length > 0 else { return [] }
        let S = MarkdownTableStyle.self
        let inset: CGFloat = 12                          // 虚线/精灵距像素窗左右缘
        let whole = NSRange(location: 0, length: ts.length)
        var plans: [BlockWindowPlan] = []

        // 表格:同一张表的所有 run 共享一个 spec 实例 → 枚举出的 range 即完整一张表。
        // 首行是窗头占位行(与代码块同款:精灵窗标 + 「table」+ 带底虚线,不随横滚);
        // 注意 bandRect 是字形包围盒,不含 text block 的上下 padding,表头虚线与窗底
        // 的纵向几何都要自己补 headerVPad / cellVPad,否则贴着文字画。
        ts.enumerateAttribute(.mdTableFrame, in: whole, options: []) { value, range, _ in
            guard let spec = value as? MarkdownTableFrameSpec else { return }
            var plan = BlockWindowPlan(box: frameBox(spec: spec, range: range, in: tc, at: origin),
                                       fill: spec.bg, border: spec.border)
            plan.scrollSpec = spec
            plan.scrollClip = Self.scrollClipRect(spec: spec, at: origin)
            let left = origin.x + 1
            let right = left + spec.width

            ts.enumerateAttribute(.mdTableTitleRow, in: range, options: []) { value, r, _ in
                guard value is MarkdownTableFrameSpec else { return }
                let bar = bandRect(forCharacterRange: r, in: tc, at: origin)
                let sprite = NSRect(x: left + S.codeHPad, y: bar.midY - S.spriteSize / 2,
                                    width: S.spriteSize, height: S.spriteSize)
                plan.sprites.append((sprite, S.sprite))
                let text = NSAttributedString(string: "table", attributes: [
                    .font: S.codeLangFontNS, .foregroundColor: S.headText,
                ])
                plan.labels.append((text, NSPoint(x: sprite.maxX + 7,
                                                  y: bar.midY - text.size().height / 2)))
                plan.dashes.append(.init(y: bar.maxY - 2, height: 2,
                                         x0: left + S.codeHPad, x1: right - S.codeHPad,
                                         block: 4, gap: 3,
                                         color: Self.themedChromeAccent(alpha: 0.48) ?? S.headRule))
            }
            ts.enumerateAttribute(.mdTableHeadRule, in: range, options: []) { value, r, _ in
                guard let color = value as? NSColor else { return }
                let head = bandRect(forCharacterRange: r, in: tc, at: origin)
                // 画在表头带底缘(字形底 + 下 padding)
                plan.dashes.append(.init(y: head.maxY + S.headerVPad - 1, height: 1,
                                         x0: left + inset, x1: right - inset,
                                         block: 4, gap: 3, color: color))
            }
            ts.enumerateAttribute(.mdTableRowSep, in: range, options: []) { value, r, _ in
                guard value is NSNumber else { return }
                let row = bandRect(forCharacterRange: r, in: tc, at: origin)
                plan.dashes.append(.init(y: row.minY, height: 1,
                                         x0: origin.x + 1 + inset, x1: right - inset,
                                         block: 3, gap: 3, color: S.rowSep))
            }
            ts.enumerateAttribute(.mdTableBar, in: range, options: []) { value, r, _ in
                guard let bar = value as? MarkdownTableBarSpec else { return }
                let numRect = bandRect(forCharacterRange: r, in: tc, at: origin)
                // 数字右对齐 → 其右缘即内容区右缘;条右缘钉在数字车道左侧,不随位数抖动
                let laneRight = numRect.maxX - bar.numberLane - S.barGap
                let unit = S.barBlock + S.barSpace
                let filled = max(S.barBlock, bar.fraction * S.barLane)
                let n = max(1, Int((filled + S.barSpace) / unit))
                var x = laneRight - (CGFloat(n) * unit - S.barSpace)
                let y = numRect.midY - S.barHeight / 2
                let color = bar.highlight ? S.barTop : S.barFill
                for _ in 0..<n {
                    plan.bars.append((NSRect(x: x, y: y, width: S.barBlock, height: S.barHeight), color))
                    x += unit
                }
            }
            plans.append(plan)
        }

        // 代码块:窗框 + 窗头(精灵窗标 / 语言名 / 带底虚线);横滚条绘制时现算。
        ts.enumerateAttribute(.mdCodeFrame, in: whole, options: []) { value, range, _ in
            guard let spec = value as? MarkdownCodeFrameSpec else { return }
            let band = bandRect(forCharacterRange: range, in: tc, at: origin)
            var plan = BlockWindowPlan(
                box: NSRect(x: origin.x + 1, y: band.minY - 2,
                            width: spec.width, height: band.height + 6),
                fill: S.bg, border: S.border)
            plan.scrollSpec = spec
            plan.scrollClip = Self.scrollClipRect(spec: spec, at: origin)
            let left = origin.x + 1

            ts.enumerateAttribute(.mdCodeTitleRow, in: range, options: []) { value, r, _ in
                guard let spec = value as? MarkdownCodeFrameSpec else { return }
                let bar = bandRect(forCharacterRange: r, in: tc, at: origin)
                // 精灵窗标居带左(窗口 icon 位),语言名随其右
                let sprite = NSRect(x: left + S.codeHPad, y: bar.midY - S.spriteSize / 2,
                                    width: S.spriteSize, height: S.spriteSize)
                plan.sprites.append((sprite, S.sprite))
                if let lang = spec.language {
                    let text = NSAttributedString(string: lang, attributes: [
                        .font: S.codeLangFontNS, .foregroundColor: S.headText,
                    ])
                    plan.labels.append((text, NSPoint(x: sprite.maxX + 7,
                                                      y: bar.midY - text.size().height / 2)))
                }
                plan.dashes.append(.init(y: bar.maxY - 2, height: 2,
                                         x0: left + S.codeHPad, x1: left + spec.width - S.codeHPad,
                                         block: 4, gap: 3,
                                         color: Self.themedChromeAccent(alpha: 0.48) ?? S.headRule))
            }
            plans.append(plan)
        }
        return plans
    }

    /// 阶梯像素角矩形(与 SwiftUI `PixelWindowShape` 同一点序;视图是 flipped 坐标,y 向下)。
    fileprivate static func pixelWindowPath(_ r: NSRect, step s: CGFloat) -> NSBezierPath {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: r.minX, y: r.minY + 2 * s))
        p.line(to: NSPoint(x: r.minX + s, y: r.minY + 2 * s))
        p.line(to: NSPoint(x: r.minX + s, y: r.minY + s))
        p.line(to: NSPoint(x: r.minX + 2 * s, y: r.minY + s))
        p.line(to: NSPoint(x: r.minX + 2 * s, y: r.minY))
        p.line(to: NSPoint(x: r.maxX - 2 * s, y: r.minY))
        p.line(to: NSPoint(x: r.maxX - 2 * s, y: r.minY + s))
        p.line(to: NSPoint(x: r.maxX - s, y: r.minY + s))
        p.line(to: NSPoint(x: r.maxX - s, y: r.minY + 2 * s))
        p.line(to: NSPoint(x: r.maxX, y: r.minY + 2 * s))
        p.line(to: NSPoint(x: r.maxX, y: r.maxY - 2 * s))
        p.line(to: NSPoint(x: r.maxX - s, y: r.maxY - 2 * s))
        p.line(to: NSPoint(x: r.maxX - s, y: r.maxY - s))
        p.line(to: NSPoint(x: r.maxX - 2 * s, y: r.maxY - s))
        p.line(to: NSPoint(x: r.maxX - 2 * s, y: r.maxY))
        p.line(to: NSPoint(x: r.minX + 2 * s, y: r.maxY))
        p.line(to: NSPoint(x: r.minX + 2 * s, y: r.maxY - s))
        p.line(to: NSPoint(x: r.minX + s, y: r.maxY - s))
        p.line(to: NSPoint(x: r.minX + s, y: r.maxY - 2 * s))
        p.line(to: NSPoint(x: r.minX, y: r.maxY - 2 * s))
        p.close()
        return p
    }

    /// 像素虚线:block 宽方块 + gap 空隙。
    /// 一条虚线上百个小方块**必须攒成一条 path 一次填**:逐块 `fill()` 在长表里是上千次
    /// 光栅化调用,足以吃掉整帧绘制预算(表现为局部文字来不及画)。
    fileprivate static func fillPixelDashes(y: CGFloat, height: CGFloat, from x0: CGFloat, to x1: CGFloat,
                                        block: CGFloat, gap: CGFloat, color: NSColor) {
        guard x1 > x0 else { return }
        let path = NSBezierPath()
        var x = x0
        while x < x1 {
            path.appendRect(NSRect(x: x, y: y, width: min(block, x1 - x), height: height))
            x += block + gap
        }
        color.setFill()
        path.fill()
    }

    /// 静置精灵(站姿帧,与 PixelLogo 同源点阵);flipped 坐标下 art 行序即 y 增序。
    fileprivate static func drawSprite(in rect: NSRect, tint: NSColor) {
        let cell = rect.width / 8
        func fill(_ pts: [(Int, Int)], _ color: NSColor) {
            let path = NSBezierPath()
            for (c, r) in pts {
                path.appendRect(NSRect(x: rect.minX + CGFloat(c) * cell + 0.15,
                                       y: rect.minY + CGFloat(r) * cell + 0.15,
                                       width: cell - 0.3, height: cell - 0.3))
            }
            color.setFill()
            path.fill()
        }
        fill(WaiSpriteStand.cells.body, tint.withAlphaComponent(0.5))
        fill(WaiSpriteStand.cells.glow, tint)
    }

    /// 路径小标签的底块:每行一块,横向贴住图标与看得见的字,纵向按字体高度。
    private func pathSlugRects(forCharacterRange range: NSRange,
                               in tc: NSTextContainer, at origin: NSPoint) -> [NSRect] {
        guard let ts = textStorage, range.location < ts.length else { return [] }
        let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return [] }
        var lastVisibleGlyph: Int?
        for g in stride(from: NSMaxRange(glyphs) - 1, through: glyphs.location, by: -1) {
            if propertyForGlyph(at: g) != .null, characterIndexForGlyph(at: g) < NSMaxRange(range) {
                lastVisibleGlyph = g
                break
            }
        }
        var rects: [NSRect] = []
        enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, lineGlyphs, _ in
            var part = NSIntersectionRange(glyphs, lineGlyphs)
            // 跳过藏起的空字形与落到本段范围外的邻近字形
            while part.length > 0, self.propertyForGlyph(at: part.location) == .null
                    || self.characterIndexForGlyph(at: part.location) < range.location {
                part = NSRange(location: part.location + 1, length: part.length - 1)
            }
            while part.length > 0, self.propertyForGlyph(at: NSMaxRange(part) - 1) == .null
                    || self.characterIndexForGlyph(at: NSMaxRange(part) - 1) >= NSMaxRange(range) {
                part = NSRange(location: part.location, length: part.length - 1)
            }
            guard part.length > 0 else { return }
            let firstChar = self.characterIndexForGlyph(at: part.location)
            let startsWithIcon = ts.attribute(.mdSlugIconSlot, at: firstChar, effectiveRange: nil) != nil
            var baselineGlyph = part.location
            for g in part.location..<NSMaxRange(part) {
                let c = self.characterIndexForGlyph(at: g)
                if ts.attribute(.mdSlugIconSlot, at: c, effectiveRange: nil) == nil {
                    baselineGlyph = g
                    break
                }
            }
            let fontChar = self.characterIndexForGlyph(at: baselineGlyph)
            let font = ts.attribute(.font, at: min(fontChar, ts.length - 1), effectiveRange: nil) as? NSFont
                ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            let first = self.boundingRect(forGlyphRange: NSRange(location: part.location, length: 1), in: tc)
            let last = self.boundingRect(forGlyphRange: NSRange(location: NSMaxRange(part) - 1, length: 1), in: tc)
            let left = startsWithIcon ? first.minX : max(0, first.minX - PathSlugStyle.wrapPad)
            let endsSlug = lastVisibleGlyph.map { NSMaxRange(part) - 1 == $0 } ?? false
            let right = endsSlug ? last.maxX - PathSlugStyle.outerGap : last.maxX + PathSlugStyle.wrapPad
            let baseline = fragment.minY + self.location(forGlyphAt: baselineGlyph).y
            let box = NSRect(x: left, y: baseline - font.ascender - 2,
                             width: max(0, right - left),
                             height: font.ascender - font.descender + 4)
            rects.append(self.displayedRect(box.offsetBy(dx: origin.x, dy: origin.y),
                                            forCharacterAt: range.location, origin: origin))
        }
        return rects
    }

    /// 角标底块几何：横向贴住角标那几个字形，纵向以该行基线为准（上标偏移已计入常量）。
    func citationBadgeRect(forCharacterRange range: NSRange,
                           in tc: NSTextContainer, at origin: NSPoint) -> NSRect {
        let gr = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var lineGlyphs = NSRange()
        let fragment = lineFragmentRect(forGlyphAt: gr.location, effectiveRange: &lineGlyphs)
            .offsetBy(dx: origin.x, dy: origin.y)
        // 只量角标落在首行的那部分:万一被折到两行,并集外框会横跨整行,画出一条长灰条。
        let onLine = NSIntersectionRange(gr, lineGlyphs)
        let textRect = boundingRect(forGlyphRange: onLine.length > 0 ? onLine : gr, in: tc)
            .offsetBy(dx: origin.x, dy: origin.y)
        // location 已计入 baselineOffset（角标已被抬到上标位），这里不能再减一次抬升量。
        let baseline = fragment.minY + location(forGlyphAt: gr.location).y
        let side = MarkdownNSRenderer.citationBadgeSide
        let width = max(side, textRect.width)
        let bottom = baseline + 2.5
        return NSRect(x: max(origin.x, textRect.midX - width / 2),
                      y: bottom - side,
                      width: width, height: side)
    }

    /// 代码块像素窗的统一几何(含窗头带):窗框绘制、hover 追踪区、按钮定位共用。
    /// `range` 传块内任意范围(overlay 传 copy-content 范围即可),经 mdCodeFrame 扩到整块。
    func codeBlockDecorationRect(forCharacterRange range: NSRange,
                                 in textContainer: NSTextContainer,
                                 at origin: NSPoint) -> NSRect {
        guard let ts = textStorage, range.location < ts.length,
              let spec = ts.attribute(.mdCodeFrame, at: range.location, effectiveRange: nil)
                as? MarkdownCodeFrameSpec else { return .zero }
        let band = bandRect(forCharacterRange: fullRange(of: .mdCodeFrame, at: range.location, in: ts),
                            in: textContainer, at: origin)
        return NSRect(x: origin.x + 1, y: band.minY - 2,
                      width: spec.width, height: band.height + 6)
    }

    /// 表格窗体几何(hover 追踪区):与 `buildBlockWindowPlans` 里的 box 同一公式。
    func tableDecorationRect(forCharacterRange range: NSRange,
                             in tc: NSTextContainer, at origin: NSPoint) -> NSRect {
        guard let ts = textStorage, range.location < ts.length,
              let spec = ts.attribute(.mdTableFrame, at: range.location, effectiveRange: nil)
                as? MarkdownTableFrameSpec else { return .zero }
        return frameBox(spec: spec, range: fullRange(of: .mdTableFrame, at: range.location, in: ts),
                        in: tc, at: origin)
    }

    /// 步骤车道占位行的矩形:条目子视图铺满这条行(左缘与正文左缘齐)。
    func stepLaneRect(forCharacterRange range: NSRange,
                      in tc: NSTextContainer, at origin: NSPoint) -> NSRect {
        let band = bandRect(forCharacterRange: range, in: tc, at: origin)
        return NSRect(x: origin.x, y: band.minY,
                      width: max(0, tc.size.width), height: band.height)
    }

    /// 表格复制按钮:与代码块同位,在窗头带右侧,18×18 垂直居中。
    func tableCopyButtonRect(forCharacterRange range: NSRange,
                             in tc: NSTextContainer, at origin: NSPoint) -> NSRect {
        guard let ts = textStorage, range.location < ts.length,
              let spec = ts.attribute(.mdTableFrame, at: range.location, effectiveRange: nil)
                as? MarkdownTableFrameSpec else { return .zero }
        let full = fullRange(of: .mdTableFrame, at: range.location, in: ts)
        // 窗头占位行是整表的第一行
        let bar = bandRect(forCharacterRange: NSRange(location: full.location, length: 1),
                           in: tc, at: origin)
        return NSRect(x: origin.x + 1 + spec.width - MarkdownTableStyle.codeHPad - 18,
                      y: bar.midY - 9, width: 18, height: 18)
    }

    /// 复制按钮在窗头右侧的落点(18×18,窗头带内垂直居中)。
    func codeButtonRect(forCharacterRange range: NSRange,
                        in textContainer: NSTextContainer,
                        at origin: NSPoint) -> NSRect {
        guard let ts = textStorage, range.location < ts.length,
              let spec = ts.attribute(.mdCodeFrame, at: range.location, effectiveRange: nil)
                as? MarkdownCodeFrameSpec else { return .zero }
        let full = fullRange(of: .mdCodeFrame, at: range.location, in: ts)
        // 窗头占位行是整块的第一行
        let bar = bandRect(forCharacterRange: NSRange(location: full.location, length: 1),
                           in: textContainer, at: origin)
        return NSRect(x: origin.x + 1 + spec.width - MarkdownTableStyle.codeHPad - 18,
                      y: bar.midY - 9, width: 18, height: 18)
    }

    /// 选区高亮「诚实化」:逐行拆分后,每行右缘钳到该行文字实际右缘(不铺到容器右缘,
    /// 多行中段矩形也不再统一取最宽行);复制时被剔除的装饰行(段间隔/代码窗头)整行
    /// 不画高亮 —— 高亮范围与 Cmd+C 实际带走的内容一致。本视图没有 `.backgroundColor`
    /// 属性(代码底框/引用竖条/表头底色都另行绘制),此方法只服务选区高亮。
    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<NSRect>,
                                         count rectCount: Int,
                                         forCharacterRange charRange: NSRange,
                                         color: NSColor) {
        guard let tc = textContainers.first, let ts = textStorage else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }
        // 拆行后仍交给 super 填充 —— 由系统完成实际绘制与擦除记账,避免自绘破坏增量重绘
        // (否则拖动收缩选区会留蓝色残影)。
        var rows = [NSRect]()
        // 交来的矩形在视图坐标里;下面按文本容器坐标算(行框、已用区都是),画之前再换回去。
        // 文字有上下留白(textContainerInset)时两者差一个容器原点。
        let origin = firstTextView?.textContainerOrigin ?? .zero
        for i in 0..<rectCount {
            let r = rectArray[i].offsetBy(dx: -origin.x, dy: -origin.y)
            let gr = glyphRange(forBoundingRect: r, in: tc)
            guard gr.length > 0 else { continue }
            enumerateLineFragments(forGlyphRange: gr) { fragment, used, _, lineGlyphs, _ in
                let lineChars = self.characterRange(forGlyphRange: lineGlyphs, actualGlyphRange: nil)
                // ★ 只认真正含选中字符的行。窗口里按像素对齐后,系统交来的高亮矩形会比行高
                // 略高、探进下一行一两个点;按矩形反推字形会把下一行也算进来,在同一横向
                // 区间画出一条「假选区」(局部重绘后还会残留成一小块),看上去就是选了上一行、
                // 下一行也被选中。
                // 多行选区时首/末行的矩形同样会探进邻行:再要求该行纵向大半落在矩形内。
                if NSIntersectionRange(lineChars, charRange).length == 0 { return }
                let overlap = min(r.maxY, fragment.maxY) - max(r.minY, fragment.minY)
                if overlap < fragment.height * 0.5 { return }
                if Self.isCopyExcludedLine(lineChars, in: ts) { return }
                var minX = max(r.minX, fragment.minX)
                // 列表的悬挂留白不算正文:高亮从这一行第一个字开始
                if ts.attribute(.mdHangingIndent, at: lineChars.location, effectiveRange: nil) != nil {
                    minX = max(minX, fragment.minX + self.location(forGlyphAt: lineGlyphs.location).x)
                }
                let maxX = min(r.maxX, used.maxX)
                guard maxX > minX else { return }
                // 纵向按文字居中:行框还带着段前/段后距,文字只占已用区的上部,行距全压在下面 ——
                // 照行框画,字会贴着高亮上沿。已用区(不含段前段后)整体上移约半个行距,字落在正中,
                // 同段相邻两行的高亮仍首尾相接。
                let lineSpacing = (ts.attribute(.paragraphStyle, at: min(lineChars.location, ts.length - 1),
                                                effectiveRange: nil) as? NSParagraphStyle)?.lineSpacing ?? 0
                // 上移量取半个行距再少 0.5pt:字形墨迹整体比字体框中心低一点(中文、大写字母都是),
                // 按框居中时字反而显得偏下。
                let lift = max(0, lineSpacing / 2 - 0.5)
                // 全文最后一行排版时不带行距(后面没有下一行),已用区只有字的高度:
                // 照样给它「字高 + 行距」那么高的高亮,和别的行同形,否则底边会切进字里。
                let isLastLine = NSMaxRange(lineGlyphs) >= self.numberOfGlyphs
                    && self.extraLineFragmentTextContainer == nil
                let textHeight = used.height - (isLastLine ? 0 : lineSpacing)
                var top = used.minY - lift
                var bottom = used.minY + textHeight + lineSpacing - lift
                // 正文第一行:上移的那截出了视图会被裁掉,字又显得偏上。选区只在这一行时,
                // 底边对称收回同样多;还要接着下一行时保持相接,不在两行之间留缝。
                let viewTop = -(self.firstTextView?.textContainerOrigin.y ?? 0)
                if top < viewTop {
                    let clipped = viewTop - top
                    top = viewTop
                    if NSMaxRange(charRange) <= NSMaxRange(lineChars) { bottom -= clipped }
                }
                // 最后一行:下沿出了视图同样被裁。选区从这一行开始时,上沿对称收回同样多。
                if let tv = self.firstTextView {
                    let viewBottom = tv.bounds.height - tv.textContainerOrigin.y
                    if bottom > viewBottom {
                        let clipped = bottom - viewBottom
                        bottom = viewBottom
                        if charRange.location >= lineChars.location { top = min(top + clipped, bottom - 1) }
                    }
                }
                let row = NSRect(x: minX, y: top, width: maxX - minX, height: max(bottom - top, 1))
                // 横滚窗(代码块、表格):高亮与字形同步平移,并裁进像素窗,不越窗流到正文里。
                let scrolls = ts.attribute(.mdScrollFrame, at: min(lineChars.location, ts.length - 1),
                                           effectiveRange: nil) is MarkdownScrollFrame
                for var piece in self.selectablePieces(of: row, selected: NSIntersectionRange(lineChars, charRange),
                                                       in: ts, tc: tc) {
                    if scrolls {
                        piece = self.displayedRect(piece, forCharacterAt: lineChars.location, origin: .zero)
                        guard piece.width > 0 else { continue }
                    }
                    rows.append(piece.offsetBy(dx: origin.x, dy: origin.y))
                }
            }
        }
        guard !rows.isEmpty else { return }
        rows.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            super.fillBackgroundRectArray(base, count: buf.count, forCharacterRange: charRange, color: color)
        }
    }

    /// 从一行的高亮里挖掉引用角标(按底块宽,比字形略宽)与行内的复制剔除段,相邻的挖口合并。
    private func selectablePieces(of row: NSRect, selected: NSRange,
                                  in ts: NSTextStorage, tc: NSTextContainer) -> [NSRect] {
        var cuts: [(minX: CGFloat, maxX: CGFloat)] = []
        ts.enumerateAttribute(.mdCitationBadge, in: selected, options: []) { value, range, _ in
            guard value != nil else { return }
            let box = citationBadgeRect(forCharacterRange: fullRange(of: .mdCitationBadge, at: range.location, in: ts),
                                        in: tc, at: .zero)
            cuts.append((box.minX, box.maxX))
        }
        ts.enumerateAttribute(.mdCopyExcluded, in: selected, options: []) { value, range, _ in
            guard value != nil, ts.attribute(.mdSlugIconSlot, at: range.location, effectiveRange: nil) == nil else { return }
            let box = boundingRect(forGlyphRange: glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: tc)
            cuts.append((box.minX, box.maxX))
        }
        guard !cuts.isEmpty else { return [row] }
        var pieces: [NSRect] = []
        var cursor = row.minX
        for cut in cuts.sorted(by: { $0.minX < $1.minX }) {
            if cut.minX > cursor {
                pieces.append(NSRect(x: cursor, y: row.minY, width: min(cut.minX, row.maxX) - cursor, height: row.height))
            }
            cursor = max(cursor, cut.maxX)
            if cursor >= row.maxX { break }
        }
        if cursor < row.maxX {
            pieces.append(NSRect(x: cursor, y: row.minY, width: row.maxX - cursor, height: row.height))
        }
        return pieces.filter { $0.width > 0 }
    }

    /// 该行是否整行由「复制剔除」运行覆盖(段间隔/代码窗头):是则选区高亮跳过。
    private static func isCopyExcludedLine(_ range: NSRange, in ts: NSTextStorage) -> Bool {
        guard range.length > 0 else { return false }
        var excluded = true
        ts.enumerateAttributes(in: range, options: []) { attrs, _, stop in
            if attrs[.mdCopyExcluded] == nil && attrs[.mdCodeTitleRow] == nil {
                excluded = false
                stop.pointee = true
            }
        }
        return excluded
    }
}

// MARK: - block + 行内 intent → NSAttributedString

/// 把 `[MarkdownBlock]` 渲染成单条 `NSAttributedString`,按原文整体缓存。
/// 颜色/字号尽量对齐旧 SwiftUI 渲染(白色不同透明度、13pt 正文、等宽代码等)。
enum MarkdownNSRenderer {
    private final class Box: NSObject {
        let value: NSAttributedString
        init(_ v: NSAttributedString) { value = v }
    }
    private static let cache: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.countLimit = 256
        return c
    }()

    /// `cacheResult=false`(流式中间态)时只查不写:中间态永不复用,写入只会把
    /// 历史气泡的缓存挤出去。turn 完成后气泡以最终 raw 再渲染一次,才落缓存。
    /// `availableWidth` 只被代码块与表格消费(按内容收拢的上界),先折成 `effectiveWidth` 再进缓存键:
    /// 宽过饱和宽时同一份结果复用,不随宽度逐点重渲。
    static func render(_ raw: String, cacheResult: Bool = true,
                       availableWidth: CGFloat = Layout.expandedWidth - 24,
                       typography: MarkdownTypography = .island) -> NSAttributedString {
        renderWithWidth(raw, cacheResult: cacheResult,
                        availableWidth: availableWidth, typography: typography).attributed
    }

    /// Single-pass render returning both attributed string and effectiveWidth from one parse.
    static func renderWithWidth(_ raw: String, cacheResult: Bool = true,
                                availableWidth: CGFloat = Layout.expandedWidth - 24,
                                typography: MarkdownTypography = .island) -> (attributed: NSAttributedString, effectiveWidth: CGFloat) {
        let rawKey = raw as NSString
        if let box = saturationCache.object(forKey: rawKey) {
            let effWidth = effectiveWidth(forSaturation: box.value, available: availableWidth)
            let key = "\(Int(effWidth.rounded()))|\(typography.cacheTag)|\(raw)" as NSString
            if let b = cache.object(forKey: key) { return (b.value, effWidth) }
            renderCountForTests += 1
            let normalized = CitationNormalizer.normalize(raw)
            let out = build(MarkdownParser.cachedParse(normalized.text, cacheResult: cacheResult),
                            references: normalized.references,
                            availableWidth: effWidth, typography: typography)
            if cacheResult { cache.setObject(Box(out), forKey: key) }
            return (out, effWidth)
        }
        let normalized = CitationNormalizer.normalize(raw)
        let blocks = MarkdownParser.cachedParse(normalized.text, cacheResult: cacheResult)
        let saturation = saturationWidth(for: blocks)
        if cacheResult { saturationCache.setObject(WidthBox(saturation), forKey: rawKey) }
        let effWidth = effectiveWidth(forSaturation: saturation, available: availableWidth)
        let key = "\(Int(effWidth.rounded()))|\(typography.cacheTag)|\(raw)" as NSString
        if let b = cache.object(forKey: key) { return (b.value, effWidth) }
        renderCountForTests += 1
        let out = build(blocks, references: normalized.references,
                        availableWidth: effWidth, typography: typography)
        if cacheResult { cache.setObject(Box(out), forKey: key) }
        return (out, effWidth)
    }

    /// 可用宽低于饱和宽时按这个步长取整:拖动调宽时含宽表格的消息每 8pt 才重渲一次。
    static let widthStep: CGFloat = 8

    /// 渲染真正用到的可用宽:不低于饱和宽时就取饱和宽(结果与宽度无关),否则向下取整到 `widthStep`。
    static func effectiveWidth(_ raw: String, available: CGFloat, cacheResult: Bool = true) -> CGFloat {
        effectiveWidth(forSaturation: saturationWidth(raw, cacheResult: cacheResult), available: available)
    }

    private static func effectiveWidth(forSaturation saturation: CGFloat, available: CGFloat) -> CGFloat {
        if available >= saturation { return saturation }
        return max(widthStep, (available / widthStep).rounded(.down) * widthStep)
    }

    private final class WidthBox {
        let value: CGFloat
        init(_ value: CGFloat) { self.value = value }
    }

    private static let saturationCache: NSCache<NSString, WidthBox> = {
        let c = NSCache<NSString, WidthBox>()
        c.countLimit = 512
        return c
    }()

    /// 可用宽不低于它时渲染结果与宽度无关:只有表格按可用宽分配列宽,其余文字交给 TextKit 折行,
    /// 代码块窗宽在视图里就地收。没有表格的原文为 0。
    static func saturationWidth(_ raw: String, cacheResult: Bool = true) -> CGFloat {
        let key = raw as NSString
        if let box = saturationCache.object(forKey: key) { return box.value }
        let normalized = CitationNormalizer.normalize(raw)
        let width = saturationWidth(for: MarkdownParser.cachedParse(normalized.text, cacheResult: cacheResult))
        if cacheResult { saturationCache.setObject(WidthBox(width), forKey: key) }
        return width
    }

    private static func saturationWidth(for blocks: [MarkdownBlock]) -> CGFloat {
        var width: CGFloat = 0
        for block in blocks {
            switch block {
            case .table(let header, let rows, let aligns):
                // 可用宽足够时表格按自然宽收拢;appendTable 内另减 2
                let m = MarkdownTableMetrics(header: header, rows: rows, aligns: aligns, availableWidth: 100_000)
                width = max(width, m.width + 2 + 2)
            default:
                break
            }
        }
        return width
    }

    /// 代码块不受可用宽限制时的窗宽,及正文实测宽。
    private static func codeNaturalWidth(language: String?, code: String) -> (block: CGFloat, content: CGFloat) {
        let S = MarkdownTableStyle.self
        let lang = (language?.isEmpty == false) ? language : nil
        // 正文按「终端网格」量:字形经 MonoGrid 吸附到整格,直接量原样文本会低估含 CJK 的行,窗宽就会比实际内容窄。
        let contentWidth = MonoGrid.codeWidth(code, font: S.codeFontNS)
        let langW = lang.map { MarkdownTableMetrics.rawTextWidth($0, font: S.codeLangFontNS) } ?? 0
        let titleMin = S.codeHPad + S.spriteSize + 7 + langW + 16 + 18 + S.codeHPad
        return (max(contentWidth + S.codeHPad * 2 + 2, max(titleMin, 140)), contentWidth)
    }

    /// 测试用:富文本重建次数(缓存未命中才 +1)。
    private(set) static var renderCountForTests = 0
    static func resetRenderCountForTests() { renderCountForTests = 0 }

    // MARK: 样式常量
    private static func w(_ a: CGFloat) -> NSColor { NSColor.white.withAlphaComponent(a) }

    // 引用角标（aicss inline-citations）：12pt 见方的圆角小方块，抬到上标位。
    static let citationBadgeSide: CGFloat = 12
    static let citationBadgeRaise: CGFloat = 3.5
    /// 来源列表行首角标的抬升:底块(12pt 高、底边在角标基线下 2.5)中线 ≈ 12pt 标题字面中线
    static let citationFooterBadgeRaise: CGFloat = 1
    private static let citationBadgeFont = NSFont.systemFont(ofSize: 9, weight: .semibold)


    private static func build(_ blocks: [MarkdownBlock],
                              references: [CitationNormalizer.Reference] = [],
                              availableWidth: CGFloat,
                              typography t: MarkdownTypography) -> NSAttributedString {
        let s = NSMutableAttributedString()
        for (i, block) in blocks.enumerated() {
            appendBlock(block, to: s, availableWidth: availableWidth, typography: t)
            // 块之间插一行细间距;分割线行自带上下留白,两侧不再叠加
            if i < blocks.count - 1, !isRule(block), !isRule(blocks[i + 1]) {
                s.append(blockSpacer(t))
            }
        }
        if !references.isEmpty {
            s.append(blockSpacer(t))
            appendCitationFooter(references, to: s)
        }
        return s
    }

    /// 块间距用一行小字号空行实现(而非 paragraphSpacing):这样代码块内部的换行
    /// 用真 `\n` 且段间距为 0 → 行间紧凑、复制出来仍是规整代码(不混入 U+2028)。
    /// 段(circle)之间的间隔也用它(MarkdownSegmentComposer),段内段间节奏一致。
    static func blockSpacer(_ t: MarkdownTypography) -> NSAttributedString {
        NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: t.blockGap)])
    }
    /// 段(circle)间隔:与块间距同高,但带「复制剔除」标记 —— 跨段拖选复制只留上一段
    /// 行尾的单个换行(不多出空行),选区高亮也跳过该行。
    static func segmentJoiner(_ t: MarkdownTypography) -> NSAttributedString {
        NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: t.blockGap),
            .mdCopyExcluded: true,
        ])
    }

    /// 步骤车道:按 spec 高度的定高空行,不含可见字形 —— 条目由 overlay 子视图铺在这条行上。
    /// 与代码块窗头带同一套做法(定高占位 + 复制剔除),这样条目内联却不切断选择域。
    /// 回执卡占位行:高度 = 卡片在该宽度下的实际高度 + 上下留白(要实排量高,只在主线程)。
    @MainActor
    static func receiptPlaceholder(_ spec: MarkdownReceiptSpec, width: CGFloat) -> NSAttributedString {
        let height = spec.height(available: width)
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = height
        para.maximumLineHeight = height
        return NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 9),
            .paragraphStyle: para,
            .mdReceipt: spec,
            .mdCopyExcluded: true,
        ])
    }

    static func stepLanePlaceholder(_ spec: MarkdownStepLaneSpec) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = spec.height
        para.maximumLineHeight = spec.height
        return NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 9),
            .paragraphStyle: para,
            .mdStepLane: spec,
            .mdCopyExcluded: true,
        ])
    }

    private static func appendBlock(_ block: MarkdownBlock, to s: NSMutableAttributedString,
                                    availableWidth: CGFloat, typography t: MarkdownTypography) {
        switch block {
        case .heading(let level, let text):
            let f = NSFont.systemFont(ofSize: t.headingSize(level), weight: .semibold)
            appendParagraph(inline(text, font: f, color: w(0.95)), to: s, typography: t)
        case .paragraph(let text):
            appendParagraph(inline(text, font: t.bodyFont, color: w(0.9)), to: s, typography: t)
        case .list(let items):
            appendList(items, to: s, typography: t)
        case .code(let language, let code):
            appendCode(language: language, code: code, to: s, availableWidth: availableWidth)
        case .quote(let lines):
            appendQuote(lines, to: s, typography: t)
        case .table(let header, let rows, let aligns):
            appendTable(header: header, rows: rows, aligns: aligns, to: s,
                        availableWidth: availableWidth)
        case .rule:
            appendRule(to: s)
        }
    }

    // MARK: 各 block

    private static func appendParagraph(_ content: NSAttributedString, to s: NSMutableAttributedString,
                                        typography t: MarkdownTypography) {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = t.lineSpacing
        let m = NSMutableAttributedString(attributedString: content)
        m.append(NSAttributedString(string: "\n"))
        m.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: m.length))
        s.append(m)
    }

    private static func appendList(_ items: [MarkdownListItem], to s: NSMutableAttributedString,
                                   typography t: MarkdownTypography) {
        let body = t.bodyFont
        for item in items {
            let lead = CGFloat(item.indent) * 14 + 2            // 对齐旧 .padding(.leading, indent*14)
            // 记号自绘在左侧留白里,不进文本;序号很长时留白跟着放宽,不压到正文
            let mark = MarkdownListMark(marker: item.marker, lead: lead, font: body, color: w(0.5))
            let isBullet = item.marker == "•"
            let standardGutter: CGFloat = item.ordered ? 22 : 14
            let markWidth = isBullet ? 0 : MarkdownListMark.width(of: item.marker, font: body)
            let gutter = markWidth < standardGutter ? standardGutter : ceil(markWidth) + 4
            let para = NSMutableParagraphStyle()
            para.lineSpacing = t.lineSpacing
            para.firstLineHeadIndent = lead + gutter
            para.headIndent = lead + gutter                      // 折行后文字与首行文字左缘对齐
            para.paragraphSpacing = t.listItemSpacing
                + (item.ordered || isBullet ? 0 : MarkdownListMark.extraLineHeight(of: item.marker, font: body, style: para))
            let content = inline(item.text, font: body, color: w(0.9))
            let line = NSMutableAttributedString()
            // 记号原本替这一行撑起正文字体的行高。开头不是正文字号(行内代码、角标、空条目)时,
            // 放一个零宽字符顶上,它和段间隔一样不选中、不复制
            let firstFont = content.length > 0 ? content.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil
            if (firstFont?.pointSize ?? 0) < body.pointSize {
                line.append(NSAttributedString(string: "\u{200B}", attributes: [.font: body, .mdCopyExcluded: true]))
            }
            line.append(content)
            line.append(NSAttributedString(string: "\n"))
            line.addAttributes([.paragraphStyle: para, .mdListMark: mark, .mdHangingIndent: true],
                               range: NSRange(location: 0, length: line.length))
            s.append(line)
        }
    }

    /// 代码块 = B3 像素窗:窗头带(26px 定高占位行,精灵窗标+语言名+带底虚线由装饰层画)
    /// + 代码正文。窗宽按最长行实测收拢、钳到可用宽;复制按钮仍走 overlay。
    /// 窗头占位行会被 `plainText(from:in:)` 剔除,拖选复制只有代码。
    private static func appendCode(language: String?, code: String, to s: NSMutableAttributedString,
                                   availableWidth: CGFloat) {
        let S = MarkdownTableStyle.self
        let lang = (language?.isEmpty == false) ? language : nil

        // 窗宽先取自然宽,装进文本视图后再按容器宽收(`MarkdownCodeFrameSpec.clamp`)。
        let natural = codeNaturalWidth(language: language, code: code)
        let contentWidth = natural.content
        let blockWidth = natural.block

        let spec = MarkdownCodeFrameSpec(width: blockWidth, language: lang, contentWidth: contentWidth)

        // 窗头占位行:26px 定高空行,不含可见字形;几何锚点与复制剔除都认 mdCodeTitleRow。
        let barPara = NSMutableParagraphStyle()
        barPara.minimumLineHeight = S.codeTitleBar
        barPara.maximumLineHeight = S.codeTitleBar
        s.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 9),
            .paragraphStyle: barPara,
            .mdCodeFrame: spec,
            .mdCodeTitleRow: spec,
            .mdScrollFrame: spec,
        ]))

        let para = NSMutableParagraphStyle()
        para.firstLineHeadIndent = 1 + S.codeHPad                 // 窗框x=1,文字再让内边距
        para.headIndent = 1 + S.codeHPad
        // 代码一律不折行:ASCII 图/长命令折一次列就全毁。超宽部分留在窗外,由装饰层
        // 裁剪到窗内并按 spec.scrollX 平移 —— 与终端/GitHub 一致的横滚语义。
        para.lineBreakMode = .byClipping
        // 框线图要上下行的竖线接上,行高取字体本身的;其余代码(含按列对齐的中文)放宽到 1.5 倍左右
        let grid = MonoGrid.needsGrid(code)
        let boxDrawing = MonoGrid.hasBoxDrawing(code)
        let lineHeight = boxDrawing ? S.codeGridLineHeight : S.codeLineHeight
        para.minimumLineHeight = lineHeight
        para.maximumLineHeight = lineHeight
        // 代码内部用真 `\n`(段间距 0、行高固定 → 复制规整);整段共用段落样式与窗标记。
        let attributes: [NSAttributedString.Key: Any] = [
            .font: S.codeFontNS,
            .baselineOffset: boxDrawing ? 0 : S.codeBaselineRaise,
            .foregroundColor: w(0.85),
            .paragraphStyle: para,
            .mdCodeFrame: spec,
            .mdScrollFrame: spec,
            .mdCodeCopyContent: code as NSString,
        ]
        s.append(grid ? MonoGrid.attributed(code + "\n", font: S.codeFontNS, attributes: attributes)
                      : NSAttributedString(string: code + "\n", attributes: attributes))
    }

    /// 正文末尾的来源列表（aicss inline-citations 的 footer）：一条上边线 + 每源一行
    /// 「角标 标题 域名」(域名更暗，靠颜色与留白分隔)，整行是链接。
    private static func appendCitationFooter(_ refs: [CitationNormalizer.Reference],
                                             to s: NSMutableAttributedString) {
        let start = s.length
        var firstRowLength = 0
        for (index, ref) in refs.enumerated() {
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 1.5
            para.paragraphSpacing = 2
            para.headIndent = 18
            // 首行与上边线之间留出呼吸位:段前距算进行框,上边线贴行框顶画,空位落在线下
            if index == 0 { para.paragraphSpacingBefore = 9 }
            let badge = citationBadge(number: ref.number, url: ref.url, raise: citationFooterBadgeRaise)
            // 窄编号居中绘底块会向左多出半个差值，首行补齐该缩进以免左侧越界被裁。
            para.firstLineHeadIndent = max(0, ceil((citationBadgeSide - badge.size().width) * 0.5 * 2) / 2)
            let row = NSMutableAttributedString()
            row.append(badge)
            // 角标后的空格只是间距,和角标一样不选中、不复制
            row.append(NSAttributedString(string: " ", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .mdCopyExcluded: true,
            ]))
            row.append(NSAttributedString(string: ref.label, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: w(0.9),
            ]))
            row.append(NSAttributedString(string: "   ", attributes: [
                .font: NSFont.systemFont(ofSize: 12),
            ]))
            row.append(NSAttributedString(string: ref.host + " ↗\n", attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: w(0.55),
            ]))
            let full = NSRange(location: 0, length: row.length)
            row.addAttribute(.paragraphStyle, value: para, range: full)
            row.addAttribute(.mdHangingIndent, value: true, range: full)
            row.addAttribute(.link, value: linkValue(ref.url), range: full)
            if firstRowLength == 0 { firstRowLength = row.length }
            s.append(row)
        }
        // 上边线挂在首行整行上：只挂第一个字形会把角标那段 run 切碎。
        s.addAttribute(.mdRuleAbove, value: w(0.16),
                       range: NSRange(location: start, length: firstRowLength))
    }

    /// 一个引用角标：可见文字只有编号，圆角底块由 LayoutManager 画。
    /// 正文里抬成上标;来源列表里 `raise` 取小值,底块与后面 12pt 标题的中线对齐。
    private static func citationBadge(number: Int, url: String,
                                      raise: CGFloat = citationBadgeRaise) -> NSAttributedString {
        // 编号两侧各留一个小号不换行空格，保持单一属性段且避免折行拆散角标。
        NSAttributedString(string: "\u{00A0}\(number)\u{00A0}", attributes: [
            .font: citationBadgeFont,
            .foregroundColor: w(0.62),
            .baselineOffset: raise,
            .mdCitationBadge: CitationBadgeMark(fill: w(0.2), ink: w(0.62)),
            .link: linkValue(url),
        ])
    }

    /// `.link` 统一存 URL（与行内链接同型），拼不出 URL 时退回原串。
    private static func linkValue(_ url: String) -> Any { URL(string: url) ?? url }

    private static func appendQuote(_ lines: [String], to s: NSMutableAttributedString,
                                    typography t: MarkdownTypography) {
        let body = t.bodyFont
        let text = lines.joined(separator: "\u{2028}")           // 引用内换行用行分隔符,不触发段间距
        let para = NSMutableParagraphStyle()
        para.lineSpacing = t.lineSpacing
        para.firstLineHeadIndent = 14
        para.headIndent = 14
        let m = NSMutableAttributedString(attributedString: inline(text, font: body, color: w(0.72)))
        m.append(NSAttributedString(string: "\n"))
        m.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: m.length))
        m.addAttribute(.mdQuoteBar, value: w(0.22), range: NSRange(location: 0, length: m.length))
        s.append(m)
    }

    /// 分割线(`---`):18px 定高空行,通栏细线由 LayoutManager 按 mdRuleLine 画。
    /// 行内只有 \n 参与复制 → 跨线复制得到与段落间一致的一个空行,两侧不叠块间距。
    private static func appendRule(to s: NSMutableAttributedString) {
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = 18
        para.maximumLineHeight = 18
        s.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 7),
            .paragraphStyle: para,
            .mdRuleLine: NSNumber(value: s.length),
        ]))
    }

    /// GFM 表格用原生 `NSTextTable`:整张表仍在同一个文本流里 → 选择/复制可跨表连续。
    /// 视觉是 B 案「像素窗」:列宽由 `MarkdownTableMetrics` 实测内容后显式分配
    /// (fixed 布局,修「列宽跟字符不匹配」),像素窗边框/窗头/表头虚线/行分隔/刻度条
    /// 全部经 mdTable* 属性交给 `MarkdownLayoutManager` 自绘,不进文本流。
    /// 列多装不下时不再把每列压窄逐字折行:各列保底宽排开,整表比窗宽,窗内左右横滚。
    private static func appendTable(header: [String], rows: [[String]],
                                   aligns: [MarkdownTableAlign], to s: NSMutableAttributedString,
                                   availableWidth: CGFloat) {
        let cols = max(header.count, rows.map(\.count).max() ?? 0)
        guard cols > 0 else { return }
        let S = MarkdownTableStyle.self
        // 表格按内容收拢;装不下时各列保底宽、整表可宽过窗(窗宽在视图里按容器宽收)
        let m = MarkdownTableMetrics(header: header, rows: rows, aligns: aligns,
                                     availableWidth: availableWidth - 2)
        let spec = MarkdownTableFrameSpec(bg: S.bg, border: S.border, tableWidth: m.width)
        spec.clamp(toAvailable: availableWidth)

        let table = MarkdownWideTable()
        table.numberOfColumns = cols
        table.layoutAlgorithm = .fixedLayoutAlgorithm
        table.collapsesBorders = true
        table.setContentWidth(m.width, type: .absoluteValueType)
        table.layoutWidth = m.width

        let tableStart = s.length
        var headerRange = NSRange(location: 0, length: 0)

        // 窗头占位行:与代码块窗头同高的定高空行,精灵窗标/「table」/复制按钮都锚这一行
        let barPara = NSMutableParagraphStyle()
        barPara.minimumLineHeight = S.codeTitleBar
        barPara.maximumLineHeight = S.codeTitleBar
        s.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 9),
            .paragraphStyle: barPara,
            .mdTableTitleRow: spec,
            .mdCopyExcluded: true,
        ]))

        let allRows = [header] + rows
        for (ri, row) in allRows.enumerated() {
            let isHeader = ri == 0
            let rowStart = s.length
            for c in 0..<cols {
                let col = m.columns[c]
                let blk = MarkdownTableCellBlock(table: table, startingRow: ri, rowSpan: 1,
                                                 startingColumn: c, columnSpan: 1)
                blk.setContentWidth(col.contentWidth, type: .absoluteValueType)
                blk.setWidth(S.cellHPad, type: .absoluteValueType, for: .padding, edge: .minX)
                blk.setWidth(S.cellHPad, type: .absoluteValueType, for: .padding, edge: .maxX)
                let vPad = isHeader ? S.headerVPad : S.cellVPad
                blk.setWidth(vPad, type: .absoluteValueType, for: .padding, edge: .minY)
                blk.setWidth(ri == allRows.count - 1 ? S.tableBottomPad : vPad,
                             type: .absoluteValueType, for: .padding, edge: .maxY)
                let para = NSMutableParagraphStyle()
                para.textBlocks = [blk]
                para.alignment = nsAlign(col.align)
                para.lineSpacing = 1
                // 按词折行:列有保底宽,英文词与路径段不再被拦腰截断;单个词比列还宽时
                // 系统照样在词内断开,仍收在本格内,不侵占邻列
                para.lineBreakMode = .byWordWrapping
                let font = isHeader ? S.headerFontNS : (col.isNumeric ? S.numberFontNS : S.bodyFontNS)
                let color = isHeader ? S.headText : (col.isNumeric ? S.numText : S.bodyText)
                let cellStart = s.length
                let cell = NSMutableAttributedString(attributedString:
                    inline(cellAt(row, c), font: font, color: color))
                cell.append(NSAttributedString(string: "\n"))
                cell.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: cell.length))
                s.append(cell)
                // 刻度条挂在数字 run 上(不含换行),几何由 LayoutManager 按车道画
                if !isHeader, col.hasBar, ri - 1 < m.barFractions.count,
                   let frac = m.barFractions[ri - 1], cell.length > 1 {
                    s.addAttribute(.mdTableBar,
                                   value: MarkdownTableBarSpec(fraction: frac,
                                                               highlight: m.barHighlights[ri - 1],
                                                               numberLane: m.barNumberLane),
                                   range: NSRange(location: cellStart, length: cell.length - 1))
                }
            }
            let rowRange = NSRange(location: rowStart, length: s.length - rowStart)
            if isHeader {
                headerRange = rowRange
            } else if ri >= 2 {
                // 值用行号(而非共享色):相邻体行同值会被 enumerate 合并成一段,分隔线就丢行
                s.addAttribute(.mdTableRowSep, value: NSNumber(value: ri), range: rowRange)
            }
        }
        if headerRange.length > 0 {
            s.addAttribute(.mdTableHeadRule, value: S.headRule, range: headerRange)
        }
        let tableRange = NSRange(location: tableStart, length: s.length - tableStart)
        s.addAttribute(.mdTableFrame, value: spec, range: tableRange)
        s.addAttribute(.mdScrollFrame, value: spec, range: tableRange)
        // 复制按钮取这里的 GFM 原文:渲染结果是 Unicode 近似,粘出去要能再当表格用
        s.addAttribute(.mdTableCopyContent,
                       value: MarkdownTableSource.markdown(header: header, rows: rows,
                                                           aligns: aligns) as NSString,
                       range: tableRange)
    }

    // MARK: 行内 intent → NSAttributedString

    /// 复用 `MarkdownInline.attributed`(Foundation 解析 + NSCache),再把它的
    /// `inlinePresentationIntent`(粗/斜/行内代码/删除线)与 `.link` 落成真正的
    /// NSFont 字形与属性 —— Foundation 的 intent 是语义标记,NSTextView 不会自动应用。
    /// 表格量列宽也走这里:行内代码是等宽字体、粗体更宽,按正文字体量会少算,列窄了词就被拦腰截断。
    static func inline(_ str: String, font: NSFont, color: NSColor) -> NSAttributedString {
        // 公式与 <br> 先用哨兵占位:LaTeX 里的 `_`/`\{` 会被 Markdown 解析吃掉
        let (masked, mathSpans) = MathInline.mask(str)
        let attr = MarkdownInline.attributed(masked)
        let out = NSMutableAttributedString()
        for run in attr.runs {
            let piece = String(attr[run.range].characters)
            guard !piece.isEmpty else { continue }
            var f = font
            let intent = run.inlinePresentationIntent
            if let intent {
                if intent.contains(.stronglyEmphasized) { f = bold(f) }
                if intent.contains(.emphasized) { f = italic(f) }
                if intent.contains(.code) { f = NSFont.monospacedSystemFont(ofSize: font.pointSize - 0.5, weight: .regular) }
            }
            // 引用角标（`[[N]](<url>)` 的可见文字是 `[N]`）不走普通链接样式，改画成小徽章。
            if let link = run.link, CitationNormalizer.isBadgeLabel(piece) {
                let number = piece.dropFirst().dropLast()
                appendCitationBadgeSpacerIfNeeded(to: out)
                out.append(citationBadge(number: Int(number) ?? 0, url: link.absoluteString))
                continue
            }
            var a: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: color]
            if let intent, intent.contains(.code) { a[.mdInlineCode] = true }
            // 像路径的行内代码先标成候选:是不是盘上真有的文件,由主窗口的文本视图核对后再变小标签
            if let intent, intent.contains(.code), run.link == nil, TranscriptLinkRouter.looksLikePath(piece) {
                a[.mdPathCandidate] = color
            }
            if let link = run.link {
                a[.link] = link
                a[.foregroundColor] = NSColor(red: 0.42, green: 0.72, blue: 1.0, alpha: 0.95)
                a[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if let intent, intent.contains(.strikethrough) {
                a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            out.append(NSAttributedString(string: piece, attributes: a))
        }
        MathInline.substitute(out, spans: mathSpans, font: font, color: color)
        MathInline.restoreLineBreaks(out)
        excludeSpacesBeforeBadges(in: out)
        return out.length > 0 ? out : NSAttributedString(string: str, attributes: [.font: font, .foregroundColor: color])
    }

    /// 角标前无空格时补 copy-excluded 间距,避免圆角底块贴紧前字或相邻角标重叠。
    private static func appendCitationBadgeSpacerIfNeeded(to out: NSMutableAttributedString) {
        guard out.length > 0 else { return }
        let lastIndex = out.length - 1
        let prev = (out.string as NSString).character(at: lastIndex)
        if prev == 0x20 || prev == 0x0A || prev == 0x09 || prev == 0x2028 { return }
        let afterBadge = out.attribute(.mdCitationBadge, at: lastIndex, effectiveRange: nil) != nil
        out.append(NSAttributedString(
            string: afterBadge ? "\u{2009}" : "\u{202F}",
            attributes: [
                .font: citationBadgeFont,
                .kern: afterBadge ? CGFloat(4.0) : CGFloat(3.0),
                .mdCopyExcluded: true,
            ]
        ))
    }

    /// 紧贴角标前的空格只是把角标和前文隔开,跟角标一样选不中、复制不到。
    /// 角标后的空格留着:`甲 [1] 乙` 复制出来仍是 `甲 乙`。
    private static func excludeSpacesBeforeBadges(in text: NSMutableAttributedString) {
        let chars = text.string as NSString
        var spaces: [NSRange] = []
        text.enumerateAttribute(.mdCitationBadge, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard value != nil else { return }
            var start = range.location
            while start > 0, chars.character(at: start - 1) == 0x20 { start -= 1 }
            if start < range.location { spaces.append(NSRange(location: start, length: range.location - start)) }
        }
        for range in spaces {
            text.addAttribute(.mdCopyExcluded, value: true, range: range)
            text.addAttribute(.kern, value: CGFloat(1.0),
                              range: NSRange(location: NSMaxRange(range) - 1, length: 1))
        }
    }

    // MARK: 小工具

    /// 路径小标签两侧留出的空隙(字距),圆角底画在这段空隙里
    static let pathSlugGap: CGFloat = 4

    private static func isRule(_ block: MarkdownBlock) -> Bool {
        if case .rule = block { return true }
        return false
    }
    private static func bold(_ f: NSFont) -> NSFont { NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
    private static func italic(_ f: NSFont) -> NSFont { NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
    private static func cellAt(_ row: [String], _ i: Int) -> String { i >= 0 && i < row.count ? row[i] : "" }
    private static func nsAlign(_ a: MarkdownTableAlign) -> NSTextAlignment {
        switch a {
        case .auto, .leading: return .left
        case .center: return .center
        case .trailing: return .right
        }
    }
}


/// 引用角标的标记值。每个角标单独一个实例(按对象身份比较):相邻角标的属性值若相等,
/// 遍历时会被并成一段 —— 底块画成一整条、复制成「[3  7]」、悬停只认第一个链接。
final class CitationBadgeMark: NSObject {
    let fill: NSColor
    /// 编号的字色:角标不参与选区,选中时也不跟着变成选区字色
    let ink: NSColor

    init(fill: NSColor, ink: NSColor) {
        self.fill = fill
        self.ink = ink
    }
}
