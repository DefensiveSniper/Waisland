import AppKit
import Combine
import QuartzCore
import SwiftUI

// 技能车道:标题一行 + 展开后的竖线时间线。
// - 跑完收起:「N 步，用时 X」,有失败接「，K 步失败」(只有失败数是琥珀色),淡色跟着最后一步;整行可点。
// - 在跑:标题就是精灵状态行(精灵、当前一步、命令原文、第几步),列表底下不再另有一行。
// - 展开:竖线串起各步,线上是这一步的类型图标(背景透明,线在图标上下断开);超过 10 行装进框里滚动。

/// 车道标题在跑时显示什么
struct StepLaneLive: Equatable {
    enum Mode: Equatable {
        /// 这一批工具还在跑:当前一步
        case working
        /// 手上没有工具在跑(在想、在写字):状态词
        case idle(String)
    }

    let mode: Mode
    /// 车道挂在文字视图里时拿不到 SwiftUI 环境,会话由这里递进来;在 SwiftUI 树里可为 nil,读环境
    weak var session: ChatSession?

    init(mode: Mode, session: ChatSession? = nil) {
        self.mode = mode
        self.session = session
    }

    static func == (lhs: StepLaneLive, rhs: StepLaneLive) -> Bool {
        lhs.mode == rhs.mode && lhs.session === rhs.session
    }
}

/// 车道标题工具方法（摘要文本、末步标签、耗时）与 SwiftUI 轻量包装。
struct StepLaneHeader: View {
    let steps: [AgentStep]
    let expanded: Bool
    var live: StepLaneLive? = nil
    var chevronProgress: CGFloat? = nil
    var onToggle: (() -> Void)? = nil
    @Environment(\.liveTurnSession) private var environmentSession

    var body: some View {
        StepLaneHeaderRepresentable(
            steps: steps,
            expanded: expanded,
            live: live.map { StepLaneLive(mode: $0.mode, session: $0.session ?? environmentSession) },
            chevronProgress: chevronProgress ?? (expanded ? 1 : 0),
            onToggle: onToggle
        )
        .frame(height: MarkdownStepLaneSpec.summaryRow)
    }

    /// 「14 步，用时 1 分 2 秒」;`failures` 时接「，1 步失败」,只有失败数用琥珀色
    static func summaryText(_ steps: [AgentStep], failures: Bool) -> AttributedString {
        var text = AttributedString("\(steps.count) 步" + (elapsed(steps).map { "，用时 \(TranscriptTime.stepDuration($0))" } ?? ""))
        text.foregroundColor = .white.opacity(0.55)
        let failed = steps.filter { $0.state == .failed }.count
        guard failures, failed > 0 else { return text }
        var comma = AttributedString("，")
        comma.foregroundColor = .white.opacity(0.55)
        var note = AttributedString("\(failed) 步失败")
        note.foregroundColor = WaiInk.waiting
        return text + comma + note
    }

    static func summaryNSAttributedString(_ steps: [AgentStep], failures: Bool, alpha: CGFloat = 1) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 11.5)
        let baseColor = NSColor.white.withAlphaComponent(0.55 * alpha)
        let base = "\(steps.count) 步" + (elapsed(steps).map { "，用时 \(TranscriptTime.stepDuration($0))" } ?? "")
        let out = NSMutableAttributedString(string: base, attributes: [.font: font, .foregroundColor: baseColor])
        let failed = steps.filter { $0.state == .failed }.count
        guard failures, failed > 0 else { return out }
        out.append(NSAttributedString(string: "，", attributes: [.font: font, .foregroundColor: baseColor]))
        out.append(NSAttributedString(
            string: "\(failed) 步失败",
            attributes: [.font: font, .foregroundColor: WaiNSInk.waiting.withAlphaComponent(alpha)]
        ))
        return out
    }

    /// 单步直接写那一步;多步写「最后：末步」。还在跑的子智能体不算末步
    static func lastLabel(_ steps: [AgentStep]) -> String? {
        guard let last = steps.last(where: { $0.subagent?.threadID == nil || $0.state != .running }) ?? steps.last
        else { return nil }
        let title = AgentStepTree.displayTitle(last)
        return steps.count == 1 ? title : "最后：\(title)"
    }

    /// 这一批从第一步开始到最后一步收尾的时长;没有开始时刻就把各步耗时加起来
    static func elapsed(_ steps: [AgentStep]) -> TimeInterval? {
        let timed = steps.compactMap { step -> (start: Date, end: Date)? in
            guard let start = step.startedAt else { return nil }
            return (start, start.addingTimeInterval(step.duration ?? 0))
        }
        if let start = timed.map(\.start).min(), let end = timed.map(\.end).max(), end > start {
            return end.timeIntervalSince(start)
        }
        let total = steps.compactMap(\.duration).reduce(0, +)
        return total > 0 ? total : nil
    }
}

private struct StepLaneHeaderRepresentable: NSViewRepresentable {
    let steps: [AgentStep]
    let expanded: Bool
    let live: StepLaneLive?
    let chevronProgress: CGFloat
    let onToggle: (() -> Void)?

    func makeNSView(context: Context) -> StepLaneHeaderNSView {
        let view = StepLaneHeaderNSView()
        view.configure(steps: steps, expanded: expanded, live: live,
                       chevronProgress: chevronProgress, onToggle: onToggle)
        return view
    }

    func updateNSView(_ view: StepLaneHeaderNSView, context: Context) {
        view.configure(steps: steps, expanded: expanded, live: live,
                       chevronProgress: chevronProgress, onToggle: onToggle)
    }
}

// MARK: - 原生 AppKit 车道标题行

/// 自绘可任意角度旋转的 `>` 箭头,避免 `NSImageView` 图层变换在 layout / 离屏快照里被重置。
@MainActor
private final class StepChevronNSView: FlippedNSView {
    var angle: CGFloat = 0 {
        didSet { if abs(oldValue - angle) > 0.0005 { needsDisplay = true } }
    }
    var tintColor: NSColor = NSColor.white.withAlphaComponent(0.4) {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: bounds.midX, y: bounds.midY)
        ctx.rotate(by: angle)
        ctx.setStrokeColor(tintColor.cgColor)
        ctx.setLineWidth(1.35)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.move(to: CGPoint(x: -1.8, y: -3.2))
        ctx.addLine(to: CGPoint(x: 1.8, y: 0))
        ctx.addLine(to: CGPoint(x: -1.8, y: 3.2))
        ctx.strokePath()
        ctx.restoreGState()
    }
}

@MainActor
final class StepLaneHeaderNSView: FlippedNSView {
    private let chevronView = StepChevronNSView()
    private let spriteView = PixelLogoNSView(state: .running, size: 16)
    private let primaryLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let trailingLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")

    private var steps: [AgentStep] = []
    private var expanded = false
    private var live: StepLaneLive?
    private var chevronProgress: CGFloat = 0
    private var onToggle: (() -> Void)?
    private var hovering = false
    private var tracking: NSTrackingArea?
    private var sessionCancellables: Set<AnyCancellable> = []
    private weak var observedSession: ChatSession?
    private nonisolated(unsafe) var bgTimer: Timer?
    private var backgroundStart: Date?

    private var toggles: Bool { onToggle != nil && !steps.isEmpty }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous

        chevronView.tintColor = NSColor.white.withAlphaComponent(0.4)

        primaryLabel.configureSingleLine(truncation: .byTruncatingTail)
        detailLabel.configureSingleLine(truncation: .byTruncatingMiddle)
        trailingLabel.configureSingleLine(truncation: .byTruncatingTail)
        countLabel.configureSingleLine(truncation: .byClipping)

        addSubview(chevronView)
        addSubview(spriteView)
        addSubview(primaryLabel)
        addSubview(detailLabel)
        addSubview(trailingLabel)
        addSubview(countLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        bgTimer?.invalidate()
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(steps: [AgentStep], expanded: Bool, live: StepLaneLive?,
                   chevronProgress: CGFloat, onToggle: (() -> Void)?) {
        self.steps = steps
        self.expanded = expanded
        self.live = live
        self.chevronProgress = chevronProgress
        self.onToggle = onToggle

        bindSession(live?.session)
        refreshContent()
        updateChevronTransform()
        updateHoverBackground()
        needsLayout = true
    }

    func setChevronProgress(_ progress: CGFloat) {
        guard abs(chevronProgress - progress) > 0.0005 else { return }
        chevronProgress = progress
        updateChevronTransform()
    }

    private func bindSession(_ session: ChatSession?) {
        guard session !== observedSession else { return }
        sessionCancellables.removeAll()
        observedSession = session
        guard let session else { return }
        session.$pendingUserInput.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshContent(); self?.needsLayout = true }
            .store(in: &sessionCancellables)
        session.$pendingApproval.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshContent(); self?.needsLayout = true }
            .store(in: &sessionCancellables)
        session.$activity.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshContent(); self?.needsLayout = true }
            .store(in: &sessionCancellables)
    }

    private func refreshContent() {
        chevronView.isHidden = steps.isEmpty
        stopBackgroundTimer()
        backgroundStart = nil

        if let live {
            let chat = live.session
            let waiting = chat?.pendingUserInput != nil ? "等你回答"
                : chat?.pendingApproval != nil ? "等你确认" : nil
            spriteView.isHidden = false
            spriteView.state = waiting == nil ? .running : .waiting

            switch live.mode {
            case .working:
                let current = steps.last
                primaryLabel.attributedStringValue = NSAttributedString(
                    string: waiting ?? current.map(AgentStepTree.displayTitle) ?? "处理中…",
                    attributes: [.font: NSFont.systemFont(ofSize: 12),
                                 .foregroundColor: NSColor.white.withAlphaComponent(0.85)]
                )
                primaryLabel.isHidden = false

                if let detail = current?.detail, !detail.isEmpty {
                    detailLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
                    detailLabel.textColor = NSColor.white.withAlphaComponent(0.42)
                    detailLabel.stringValue = detail
                    detailLabel.lineBreakMode = .byTruncatingMiddle
                    detailLabel.isHidden = false
                } else {
                    detailLabel.isHidden = true
                }

                trailingLabel.isHidden = true
                countLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
                countLabel.textColor = NSColor.white.withAlphaComponent(0.36)
                countLabel.stringValue = "第 \(steps.count) 步"
                countLabel.isHidden = false

            case .idle(let fallback):
                primaryLabel.attributedStringValue = NSAttributedString(
                    string: waiting ?? chat?.activity ?? fallback,
                    attributes: [.font: NSFont.systemFont(ofSize: 12),
                                 .foregroundColor: NSColor.white.withAlphaComponent(0.85)]
                )
                primaryLabel.isHidden = false
                detailLabel.isHidden = true
                countLabel.isHidden = true

                if !steps.isEmpty {
                    trailingLabel.attributedStringValue = StepLaneHeader.summaryNSAttributedString(steps, failures: false, alpha: 0.6)
                    trailingLabel.isHidden = false
                } else {
                    trailingLabel.isHidden = true
                }
            }
            return
        }

        let background = steps.filter { $0.state == .background }
        if !background.isEmpty {
            spriteView.isHidden = false
            spriteView.state = .running

            if background.count == 1, let step = background.first {
                primaryLabel.attributedStringValue = NSAttributedString(
                    string: "后台运行中",
                    attributes: [.font: NSFont.systemFont(ofSize: 12),
                                 .foregroundColor: NSColor.white.withAlphaComponent(0.85)]
                )
                primaryLabel.isHidden = false
                if let detail = step.detail, !detail.isEmpty {
                    detailLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
                    detailLabel.textColor = NSColor.white.withAlphaComponent(0.42)
                    detailLabel.stringValue = detail
                    detailLabel.lineBreakMode = .byTruncatingMiddle
                    detailLabel.isHidden = false
                } else {
                    detailLabel.isHidden = true
                }
            } else {
                primaryLabel.attributedStringValue = NSAttributedString(
                    string: "\(background.count) 条命令在后台运行",
                    attributes: [.font: NSFont.systemFont(ofSize: 12),
                                 .foregroundColor: NSColor.white.withAlphaComponent(0.85)]
                )
                primaryLabel.isHidden = false
                detailLabel.isHidden = true
            }

            if let start = background.compactMap(\.startedAt).min() {
                backgroundStart = start
                trailingLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
                trailingLabel.textColor = NSColor.white.withAlphaComponent(0.36)
                trailingLabel.stringValue = TranscriptTime.stepDuration(max(0, Date().timeIntervalSince(start)))
                trailingLabel.isHidden = false
                startBackgroundTimerIfNeeded()
            } else {
                trailingLabel.isHidden = true
            }

            countLabel.font = .systemFont(ofSize: 11.5)
            countLabel.textColor = NSColor.white.withAlphaComponent(0.33)
            countLabel.stringValue = "\(steps.count) 步"
            countLabel.isHidden = false
            return
        }

        // 已完成的摘要行
        spriteView.state = .idle
        spriteView.isHidden = true
        detailLabel.isHidden = true
        countLabel.isHidden = true
        primaryLabel.attributedStringValue = StepLaneHeader.summaryNSAttributedString(steps, failures: true)
        primaryLabel.isHidden = false

        if let last = StepLaneHeader.lastLabel(steps) {
            trailingLabel.attributedStringValue = NSAttributedString(
                string: last,
                attributes: [.font: NSFont.systemFont(ofSize: 11.5),
                             .foregroundColor: NSColor.white.withAlphaComponent(0.3)]
            )
            trailingLabel.lineBreakMode = .byTruncatingTail
            trailingLabel.isHidden = false
        } else {
            trailingLabel.isHidden = true
        }
    }

    private func startBackgroundTimerIfNeeded() {
        guard bgTimer == nil, window != nil, backgroundStart != nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let start = self.backgroundStart else { return }
                self.trailingLabel.stringValue = TranscriptTime.stepDuration(max(0, Date().timeIntervalSince(start)))
                self.needsLayout = true
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        bgTimer = timer
    }

    private func stopBackgroundTimer() {
        bgTimer?.invalidate()
        bgTimer = nil
    }

    private func updateChevronTransform() {
        chevronView.angle = chevronProgress * (.pi / 2)
    }

    private func updateHoverBackground() {
        let alpha: CGFloat = (hovering && toggles) ? 0.055 : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let rightLimit = max(6, w - 6)
        var x: CGFloat = 6

        if !chevronView.isHidden {
            chevronView.frame = NSRect(x: x, y: floor((h - 14) / 2), width: 10, height: 14)
            updateChevronTransform()
            x += 10 + 6
        }

        if !spriteView.isHidden {
            spriteView.frame = NSRect(x: x, y: floor((h - 16) / 2), width: 16, height: 16)
            x += 16 + 8
        }

        let spacing: CGFloat = spriteView.isHidden ? 6 : 8
        let countW: CGFloat = countLabel.isHidden ? 0 : countLabel.fittedWidth
        let primaryNaturalW = primaryLabel.fittedWidth

        if !detailLabel.isHidden {
            let reservedRight = (countLabel.isHidden ? 0 : (spacing + countW))
                + (trailingLabel.isHidden ? 0 : (spacing + trailingLabel.fittedWidth))
            let primaryW = min(primaryNaturalW, max(0, rightLimit - x - reservedRight))
            let ph = primaryLabel.fittedHeight
            primaryLabel.frame = NSRect(x: x, y: floor((h - ph) / 2), width: primaryW, height: ph)
            x += primaryW

            let detailAvail = max(0, rightLimit - x - spacing - reservedRight)
            if detailAvail > 8 {
                x += spacing
                let dw = min(detailLabel.fittedWidth, detailAvail)
                let dh = detailLabel.fittedHeight
                detailLabel.frame = NSRect(x: x, y: floor((h - dh) / 2), width: dw, height: dh)
                x += dw
            } else {
                detailLabel.frame = .zero
            }
        } else {
            let reservedCount = countLabel.isHidden ? 0 : (spacing + countW)
            let primaryW = min(primaryNaturalW, max(0, rightLimit - x - reservedCount))
            let ph = primaryLabel.fittedHeight
            primaryLabel.frame = NSRect(x: x, y: floor((h - ph) / 2), width: primaryW, height: ph)
            x += primaryW
        }

        if !trailingLabel.isHidden {
            let reservedCount = countLabel.isHidden ? 0 : (spacing + countW)
            let avail = max(0, rightLimit - x - spacing - reservedCount)
            if avail > 4 {
                x += spacing
                let tw = min(trailingLabel.fittedWidth, avail)
                let th = trailingLabel.fittedHeight
                trailingLabel.frame = NSRect(x: x, y: floor((h - th) / 2), width: tw, height: th)
                x += tw
            } else {
                trailingLabel.frame = .zero
            }
        }

        if !countLabel.isHidden {
            let avail = max(0, rightLimit - x - spacing)
            if avail > 4 {
                x += spacing
                let cw = min(countW, avail)
                let ch = countLabel.fittedHeight
                countLabel.frame = NSRect(x: x, y: floor((h - ch) / 2), width: cw, height: ch)
            } else {
                countLabel.frame = .zero
            }
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
        if hovering, WaiHoverGate.isSuppressed || !isPointerInsideHit {
            hovering = false
            updateHoverBackground()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopBackgroundTimer()
            WaiHoverGate.unregister(self)
            hovering = false
            updateHoverBackground()
        } else {
            startBackgroundTimerIfNeeded()
            WaiHoverGate.register(self) { [weak self] in
                guard let self else { return }
                let inside = !WaiHoverGate.isSuppressed && !TranscriptScrollActivity.isScrolling && self.isPointerInsideHit
                if self.hovering != inside {
                    self.hovering = inside
                    self.updateHoverBackground()
                }
            }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.arrow.set()
        guard !TranscriptScrollActivity.isScrolling, !WaiHoverGate.isSuppressed else { return }
        hovering = true
        updateHoverBackground()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateHoverBackground()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard toggles, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onToggle?()
    }
}

// MARK: - 展开后的竖线时间线（模型常量 + 纯 AppKit 实现）

/// 展开后的竖线时间线。行高固定,车道占位按 `height(_:)` 留白,两处要一致。
enum StepTimeline {
    static let rowHeight: CGFloat = 22
    /// 超过这么多行装进框里滚动
    static let maxRows = 10
    static let boxPadding: CGFloat = 4
    static let lineX: CGFloat = 9
    static let iconSize: CGFloat = 12
    static let childIconSize: CGFloat = 11
    /// 竖线在图标上下各断开这么多
    static let iconGap: CGFloat = 1.5

    /// 一行:一步,或挂在运行中子智能体下面的最近几步
    struct Line: Identifiable, Equatable {
        let step: AgentStep
        let nested: Bool
        var id: String { step.id }
        var child: Bool { nested || step.parentID != nil }
    }

    static func lines(_ steps: [AgentStep]) -> [Line] {
        steps.flatMap { step in
            [Line(step: step, nested: false)] + (step.subagent?.recent ?? []).map { Line(step: $0, nested: true) }
        }
    }

    static func height(_ steps: [AgentStep]) -> CGFloat {
        let count = steps.reduce(0) { $0 + AgentStepTree.rowCount($1) }
        guard count > 0 else { return 0 }
        return count > maxRows ? CGFloat(maxRows) * rowHeight + boxPadding * 2 : CGFloat(count) * rowHeight
    }

    static func symbol(_ kind: AgentStep.Kind) -> String {
        switch kind {
        case .command:  return "terminal"
        case .input:    return "keyboard"
        case .edit:     return "square.and.pencil"
        case .web:      return "globe"
        case .browser:  return "macwindow"
        case .computer: return "cursorarrow"
        case .tool:     return "puzzlepiece"
        case .code:     return "curlybraces"
        case .thinking: return "brain"
        case .image:    return "photo"
        case .agent:    return "person.2"
        }
    }
}

/// 纯 AppKit 竖线步骤时间线：<=10 行直排，>10 行装入圆角滚动框并带底部渐隐遮罩。
@MainActor
final class StepTimelineNSView: FlippedNSView {
    private var lines: [StepTimeline.Line] = []
    private var followsLatest = false
    private var desktopStepPresenter: ((AgentStep) -> Void)?

    private var isScrollBox = false
    private let listContainer = FlippedNSView()
    private let scrollView = NSScrollView()
    private let scrollDocView = FlippedNSView()
    private let fadeMaskLayer = CAGradientLayer()
    private var atBottom = true
    private var rowViews: [StepTimelineRowNSView] = []
    private var hoveredID: String?

    private nonisolated(unsafe) var boundsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var bgTimer: Timer?
    private var hasBackgroundRows = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.documentView = scrollDocView
        scrollView.wantsLayer = true
        scrollView.isHidden = true

        fadeMaskLayer.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        fadeMaskLayer.startPoint = CGPoint(x: 0.5, y: 0)
        fadeMaskLayer.endPoint = CGPoint(x: 0.5, y: 1)

        addSubview(listContainer)
        addSubview(scrollView)

        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateScrollFadeMask() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        bgTimer?.invalidate()
        if let observer = boundsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func configure(steps: [AgentStep], followsLatest: Bool, desktopStepPresenter: ((AgentStep) -> Void)?) {
        let nextLines = StepTimeline.lines(steps)
        let oldLines = lines
        let prevCount = oldLines.count
        let countGrew = nextLines.count > prevCount
        self.followsLatest = followsLatest
        self.desktopStepPresenter = desktopStepPresenter

        let oldScrollBox = isScrollBox
        let nextScrollBox = nextLines.count > StepTimeline.maxRows
        let structureChanged = nextLines != oldLines || nextScrollBox != oldScrollBox
        self.lines = nextLines
        self.isScrollBox = nextScrollBox

        if structureChanged {
            rebuildRows(oldLines: oldLines, oldScrollBox: oldScrollBox)
        } else {
            for row in rowViews {
                row.desktopStepPresenter = desktopStepPresenter
            }
        }

        hasBackgroundRows = nextLines.contains { $0.step.state == .background }
        syncBackgroundTimer()
        if structureChanged { needsLayout = true }

        if isScrollBox, followsLatest, (countGrew || prevCount == 0) {
            DispatchQueue.main.async { [weak self] in
                self?.scrollToLatest()
            }
        }
    }

    private func rebuildRows(oldLines: [StepTimeline.Line], oldScrollBox: Bool) {
        let host: NSView
        if isScrollBox {
            listContainer.isHidden = true
            scrollView.isHidden = false
            layer?.cornerRadius = 10
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.025).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(0.09).cgColor
            layer?.borderWidth = 0.5
            host = scrollDocView
        } else {
            scrollView.isHidden = true
            listContainer.isHidden = false
            layer?.cornerRadius = 0
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            host = listContainer
        }

        let needed = lines.count
        if rowViews.count > needed {
            for i in needed..<rowViews.count {
                rowViews[i].removeFromSuperview()
            }
            rowViews.removeSubrange(needed..<rowViews.count)
        }
        while rowViews.count < needed {
            let row = StepTimelineRowNSView()
            row.onHoverChanged = { [weak self] id, inside in
                self?.handleRowHover(id: id, inside: inside)
            }
            rowViews.append(row)
        }

        // Diff per index so appending a step only reconfigures changed/boundary rows.
        for (index, line) in lines.enumerated() {
            let row = rowViews[index]
            let movedHost = row.superview !== host
            if movedHost {
                row.removeFromSuperview()
                host.addSubview(row)
            }
            let isFirst = (index == 0)
            let isLast = (index == lines.count - 1)
            let wasLast = (index == oldLines.count - 1)
            let unchanged = !movedHost && oldScrollBox == isScrollBox
                && index < oldLines.count && oldLines[index] == line
                && isFirst == (index == 0) && isLast == wasLast
            if unchanged {
                row.desktopStepPresenter = desktopStepPresenter
                row.setHovered(hoveredID == line.id)
            } else {
                row.configure(
                    line: line,
                    first: isFirst,
                    last: isLast,
                    hovered: hoveredID == line.id,
                    desktopStepPresenter: desktopStepPresenter
                )
            }
        }
    }

    private func handleRowHover(id: String, inside: Bool) {
        let next = inside ? id : (hoveredID == id ? nil : hoveredID)
        guard next != hoveredID else { return }
        hoveredID = next
        for (index, line) in lines.enumerated() where index < rowViews.count {
            rowViews[index].setHovered(line.id == hoveredID)
        }
    }

    private func scrollToLatest() {
        guard isScrollBox else { return }
        layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        let maxY = max(0, scrollDocView.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: maxY))
        scrollView.reflectScrolledClipView(clip)
        updateScrollFadeMask()
    }

    private func updateScrollFadeMask() {
        guard isScrollBox else {
            scrollView.layer?.mask = nil
            return
        }
        let clip = scrollView.contentView
        let h = scrollView.bounds.height
        let docH = scrollDocView.frame.height
        atBottom = clip.bounds.origin.y + clip.bounds.height >= docH - 1
        if atBottom || h <= 20 {
            scrollView.layer?.mask = nil
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fadeMaskLayer.frame = scrollView.bounds
            let stop = max(0, (h - 18) / h) as NSNumber
            fadeMaskLayer.locations = [0, stop, 1]
            scrollView.layer?.mask = fadeMaskLayer
            CATransaction.commit()
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let rowH = StepTimeline.rowHeight

        if isScrollBox {
            scrollView.frame = bounds
            let pad = StepTimeline.boxPadding
            let docW = max(0, w - 8)
            let docH = pad * 2 + CGFloat(lines.count) * rowH
            scrollDocView.frame = NSRect(x: 0, y: 0, width: w, height: docH)
            for (i, row) in rowViews.enumerated() {
                row.frame = NSRect(x: 4, y: pad + CGFloat(i) * rowH, width: docW, height: rowH)
            }
            updateScrollFadeMask()
        } else {
            listContainer.frame = NSRect(x: 0, y: 0, width: w, height: h)
            for (i, row) in rowViews.enumerated() {
                row.frame = NSRect(x: 0, y: CGFloat(i) * rowH, width: w, height: rowH)
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopBackgroundTimer()
            if hoveredID != nil {
                hoveredID = nil
                for row in rowViews { row.setHovered(false) }
            }
        } else {
            syncBackgroundTimer()
        }
    }

    private func syncBackgroundTimer() {
        if hasBackgroundRows, window != nil {
            guard bgTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let now = Date()
                    for row in self.rowViews { row.refreshBackgroundElapsed(now: now) }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            bgTimer = timer
        } else {
            stopBackgroundTimer()
        }
    }

    private func stopBackgroundTimer() {
        bgTimer?.invalidate()
        bgTimer = nil
    }
}

/// 单条步骤时间线行：左侧竖线/分枝轨 + 状态图标 + 标题 + 等宽摘要 + 右对齐耗时。
@MainActor
private final class StepTimelineRowNSView: FlippedNSView {
    var onHoverChanged: ((String, Bool) -> Void)?
    var desktopStepPresenter: ((AgentStep) -> Void)?

    private let railView = StepRailNSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")

    private var line: StepTimeline.Line?
    private var first = false
    private var last = false
    private var hovered = false
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous

        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        summaryLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        summaryLabel.configureSingleLine(truncation: .byTruncatingMiddle)

        durationLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        durationLabel.configureSingleLine(truncation: .byClipping)

        addSubview(railView)
        addSubview(titleLabel)
        addSubview(summaryLabel)
        addSubview(durationLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(line: StepTimeline.Line, first: Bool, last: Bool, hovered: Bool,
                   desktopStepPresenter: ((AgentStep) -> Void)?) {
        self.line = line
        self.first = first
        self.last = last
        self.hovered = hovered
        self.desktopStepPresenter = desktopStepPresenter

        let step = line.step
        titleLabel.stringValue = AgentStepTree.displayTitle(step)

        if let summary = AgentStepTree.trailingSummary(step) {
            summaryLabel.stringValue = summary
            summaryLabel.isHidden = false
        } else {
            summaryLabel.stringValue = ""
            summaryLabel.isHidden = true
        }

        refreshDuration(now: Date())
        applyHoverVisuals()
        needsLayout = true
    }

    func setHovered(_ on: Bool) {
        guard on != hovered else { return }
        hovered = on
        applyHoverVisuals()
        updateHoverTip()
    }

    func refreshBackgroundElapsed(now: Date) {
        guard line?.step.state == .background else { return }
        refreshDuration(now: now)
        needsLayout = true
    }

    private func refreshDuration(now: Date) {
        guard let step = line?.step else {
            durationLabel.isHidden = true
            return
        }
        if step.state == .background {
            if let startedAt = step.startedAt {
                durationLabel.stringValue = "后台运行中 " + TranscriptTime.stepDuration(max(0, now.timeIntervalSince(startedAt)))
            } else {
                durationLabel.stringValue = "后台运行中"
            }
            durationLabel.isHidden = false
        } else if let took = step.duration.map(TranscriptTime.stepDuration) {
            durationLabel.stringValue = took
            durationLabel.isHidden = false
        } else {
            durationLabel.stringValue = ""
            durationLabel.isHidden = true
        }
    }

    private func applyHoverVisuals() {
        guard let line else { return }
        let step = line.step
        let isSubagent = step.subagent?.threadID != nil
        let titleAlpha: CGFloat
        switch step.state {
        case .failed: titleAlpha = hovered ? 0.92 : 0.8
        case .running, .background: titleAlpha = 0.88
        case .done, .interrupted: titleAlpha = (hovered || isSubagent) ? 0.92 : 0.62
        }
        titleLabel.textColor = NSColor.white.withAlphaComponent(titleAlpha)
        summaryLabel.textColor = NSColor.white.withAlphaComponent(hovered ? 0.62 : 0.36)
        if step.state == .background {
            durationLabel.textColor = NSColor.white.withAlphaComponent(hovered ? 0.62 : 0.4)
        } else {
            durationLabel.textColor = NSColor.white.withAlphaComponent(hovered ? 0.55 : 0.3)
        }
        railView.configure(line: line, first: first, last: last, hovered: hovered)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(hovered ? 0.06 : 0).cgColor
        CATransaction.commit()
    }

    private func updateHoverTip() {
        guard let step = line?.step else { return }
        let isSubagent = step.subagent?.threadID != nil
        guard hovered, !isSubagent, let window else {
            StepHoverTip.shared.hide(for: step.id)
            return
        }
        let inWindow = convert(bounds, to: nil)
        StepHoverTip.shared.show(step: step, anchor: window.convertToScreen(inWindow), parent: window)
    }

    override func layout() {
        super.layout()
        guard let line else { return }
        let w = bounds.width
        let h = bounds.height
        let railW: CGFloat = line.child ? 36 : 20
        railView.frame = NSRect(x: 0, y: 0, width: railW, height: h)

        let rightLimit = max(railW, w - 6)
        var durW: CGFloat = 0
        if !durationLabel.isHidden {
            durW = durationLabel.fittedWidth
            let dh = durationLabel.fittedHeight
            durationLabel.frame = NSRect(x: max(railW, rightLimit - durW), y: floor((h - dh) / 2),
                                         width: min(durW, rightLimit - railW), height: dh)
        }

        let xStart = railW + 7
        let textRight = durationLabel.isHidden ? rightLimit : max(xStart, rightLimit - durW - 6)
        let avail = max(0, textRight - xStart)
        let titleNatural = titleLabel.fittedWidth
        let isSubagent = line.step.subagent?.threadID != nil

        if summaryLabel.isHidden {
            let tw = min(titleNatural, avail)
            let th = titleLabel.fittedHeight
            titleLabel.frame = NSRect(x: xStart, y: floor((h - th) / 2), width: tw, height: th)
        } else {
            let titleMax = isSubagent ? avail : min(titleNatural, avail)
            let tw = min(titleNatural, titleMax)
            let th = titleLabel.fittedHeight
            titleLabel.frame = NSRect(x: xStart, y: floor((h - th) / 2), width: tw, height: th)

            let sumX = xStart + tw + 7
            let sumAvail = max(0, textRight - sumX)
            if sumAvail > 8 {
                let sw = min(summaryLabel.fittedWidth, sumAvail)
                let sh = summaryLabel.fittedHeight
                summaryLabel.frame = NSRect(x: sumX, y: floor((h - sh) / 2), width: sw, height: sh)
            } else {
                summaryLabel.frame = .zero
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
        if hovered, WaiHoverGate.isSuppressed || !isPointerInsideHit {
            if let id = line?.id { onHoverChanged?(id, false) }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            if let id = line?.id { StepHoverTip.shared.hide(for: id) }
            WaiHoverGate.unregister(self)
        } else {
            WaiHoverGate.register(self) { [weak self] in
                guard let self, let id = self.line?.id else { return }
                let inside = !WaiHoverGate.isSuppressed && !TranscriptScrollActivity.isScrolling && self.isPointerInsideHit
                if self.hovered != inside {
                    self.onHoverChanged?(id, inside)
                }
            }
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.arrow.set()
        guard !TranscriptScrollActivity.isScrolling, !WaiHoverGate.isSuppressed, let id = line?.id else { return }
        onHoverChanged?(id, true)
    }

    override func mouseExited(with event: NSEvent) {
        guard let id = line?.id else { return }
        onHoverChanged?(id, false)
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard let step = line?.step, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        StepHoverTip.shared.hide(for: nil)
        if let thread = step.subagent?.threadID, SubagentViewerWindowController.shared.show(thread: thread) {
            return
        }
        if let desktopStepPresenter {
            desktopStepPresenter(step)
        } else {
            StepViewerWindowController.shared.show(step: step)
        }
    }
}

/// 竖线轨道与状态图标（图标上下断线，子步骤分枝）。
@MainActor
private final class StepRailNSView: FlippedNSView {
    private let symbolView = NSImageView()
    private let bgDotLayer = CALayer()
    private var spinner: StepSpinnerNSView?

    private var child = false
    private var first = false
    private var last = false
    private var stepState: AgentStep.State = .done

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true

        symbolView.imageScaling = .scaleNone
        symbolView.imageAlignment = .alignCenter
        addSubview(symbolView)

        bgDotLayer.cornerRadius = 3
        bgDotLayer.isHidden = true
        layer?.addSublayer(bgDotLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(line: StepTimeline.Line, first: Bool, last: Bool, hovered: Bool) {
        self.child = line.child
        self.first = first
        self.last = last
        self.stepState = line.step.state
        let iconSize = child ? StepTimeline.childIconSize : StepTimeline.iconSize

        switch stepState {
        case .running:
            symbolView.isHidden = true
            bgDotLayer.isHidden = true
            if spinner == nil {
                let s = StepSpinnerNSView(side: 9)
                addSubview(s)
                spinner = s
            }
            spinner?.isHidden = false
        case .background:
            symbolView.isHidden = true
            spinner?.isHidden = true
            bgDotLayer.isHidden = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bgDotLayer.backgroundColor = NSColor.white.withAlphaComponent(hovered ? 0.75 : 0.55).cgColor
            CATransaction.commit()
        case .done, .failed, .interrupted:
            spinner?.isHidden = true
            bgDotLayer.isHidden = true
            symbolView.isHidden = false
            symbolView.image = waiSymbolImage(StepTimeline.symbol(line.step.kind),
                                              pointSize: iconSize - 2, weight: .medium)
            symbolView.contentTintColor = stepState == .failed
                ? WaiNSInk.waiting
                : NSColor.white.withAlphaComponent(hovered ? 0.7 : 0.45)
        }
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let size = child ? StepTimeline.childIconSize : StepTimeline.iconSize
        let iconTop = (h - size) / 2
        let iconX = child ? (StepTimeline.lineX + 12) : (StepTimeline.lineX - size / 2 + 0.5)
        let iconRect = NSRect(x: iconX, y: iconTop, width: size, height: size)

        symbolView.frame = iconRect
        if let spinner {
            spinner.frame = NSRect(x: iconRect.midX - 4.5, y: iconRect.midY - 4.5, width: 9, height: 9)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bgDotLayer.frame = NSRect(x: iconRect.midX - 3, y: iconRect.midY - 3, width: 6, height: 6)
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let h = bounds.height
        let lineX = StepTimeline.lineX
        let size = child ? StepTimeline.childIconSize : StepTimeline.iconSize
        let iconTop = (h - size) / 2
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.14).cgColor)

        if child {
            ctx.fill(CGRect(x: lineX, y: 0, width: 1, height: last ? h / 2 : h))
            ctx.fill(CGRect(x: lineX + 1, y: h / 2, width: 9, height: 1))
        } else {
            if !first {
                let topH = max(0, iconTop - StepTimeline.iconGap)
                if topH > 0 { ctx.fill(CGRect(x: lineX, y: 0, width: 1, height: topH)) }
            }
            if !last {
                let botY = iconTop + size + StepTimeline.iconGap
                let botH = max(0, h - botY)
                if botH > 0 { ctx.fill(CGRect(x: lineX, y: botY, width: 1, height: botH)) }
            }
        }
    }
}

// MARK: - 车道详情收展动效曲线与原生裁切展开视图

/// 车道详情收展动效曲线：240ms cubic-bezier(0.4, 0, 0.2, 1) 缓入缓出。
enum StepLaneMotion {
    static let duration: TimeInterval = 0.24
    static let slideOffset: CGFloat = -5

    static func easeInOut(_ rawT: Double) -> Double {
        let t = min(max(rawT, 0), 1)
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        // cubic-bezier(0.4, 0, 0.2, 1)
        let cx = 3.0 * 0.4
        let bx = 3.0 * (0.2 - 0.4) - cx
        let ax = 1.0 - cx - bx
        var u = t
        for _ in 0..<6 {
            let x = ((ax * u + bx) * u + cx) * u - t
            let dx = (3.0 * ax * u + 2.0 * bx) * u + cx
            if abs(dx) < 1e-7 { break }
            u = min(max(u - x / dx, 0), 1)
        }
        let cy = 0.0
        let by = 3.0 * (1.0 - 0.0) - cy
        let ay = 1.0 - cy - by
        return min(max(((ay * u + by) * u + cy) * u, 0), 1)
    }
}

/// 逐帧推进的展开进度，避免 SwiftUI 隐式动画与 AppKit 行高跳变打架。
@MainActor
final class StepLaneRevealModel: ObservableObject {
    @Published var progress: CGFloat
    var onProgressChange: ((CGFloat) -> Void)?
    private nonisolated(unsafe) var timer: Timer?
    private var fromProgress: CGFloat = 0
    private var toProgress: CGFloat = 0
    private var startTime: CFTimeInterval = 0

    init(expanded: Bool) {
        self.progress = expanded ? 1 : 0
    }

    deinit {
        timer?.invalidate()
    }

    func setImmediate(_ expanded: Bool) {
        stopTimer()
        progress = expanded ? 1 : 0
        onProgressChange?(progress)
    }

    func animate(to expanded: Bool, reduceMotion: Bool = false) {
        let target: CGFloat = expanded ? 1 : 0
        if reduceMotion || abs(progress - target) < 0.001 {
            setImmediate(expanded)
            return
        }
        stopTimer()
        fromProgress = progress
        toProgress = target
        startTime = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let elapsed = CACurrentMediaTime() - startTime
        let t = min(max(elapsed / StepLaneMotion.duration, 0), 1)
        let eased = CGFloat(StepLaneMotion.easeInOut(t))
        progress = fromProgress + (toProgress - fromProgress) * eased
        onProgressChange?(progress)
        if t >= 1 {
            progress = toProgress
            onProgressChange?(progress)
            stopTimer()
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

/// 原生 AppKit 缓入缓出裁切展开的工具详情列表，顶边钉死、高度向下平滑推送。
@MainActor
final class StepLaneDroplistNSView: FlippedNSView {
    private let timelineView = StepTimelineNSView()
    private var steps: [AgentStep] = []
    private var progress: CGFloat = 0
    private var followsLatest = false
    private var desktopStepPresenter: ((AgentStep) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        timelineView.wantsLayer = true
        addSubview(timelineView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func height(steps: [AgentStep], progress: CGFloat) -> CGFloat {
        let pinned = AgentStepTree.pinned(steps)
        let collapsedH = StepTimeline.height(pinned)
        let expandedH = StepTimeline.height(steps)
        let clamped = min(max(progress, 0), 1)
        if clamped <= 0.001 { return collapsedH }
        return collapsedH + (expandedH - collapsedH) * clamped
    }

    var preferredHeight: CGFloat {
        Self.height(steps: steps, progress: progress)
    }

    func configure(steps: [AgentStep], progress: CGFloat, followsLatest: Bool = false,
                   desktopStepPresenter: ((AgentStep) -> Void)? = nil) {
        self.steps = steps
        self.progress = progress
        self.followsLatest = followsLatest
        self.desktopStepPresenter = desktopStepPresenter
        syncTimeline()
        needsLayout = true
    }

    func setProgress(_ progress: CGFloat) {
        let prevVisible = self.progress > 0.001
        let nextVisible = progress > 0.001
        self.progress = progress
        if prevVisible != nextVisible {
            syncTimeline()
        }
        applyVisualProgress()
    }

    private func syncTimeline() {
        let pinned = AgentStepTree.pinned(steps)
        let clamped = min(max(progress, 0), 1)
        if clamped <= 0.001 {
            if pinned.isEmpty {
                timelineView.isHidden = true
            } else {
                timelineView.isHidden = false
                timelineView.configure(steps: pinned, followsLatest: false, desktopStepPresenter: desktopStepPresenter)
            }
        } else {
            timelineView.isHidden = false
            timelineView.configure(steps: steps, followsLatest: followsLatest, desktopStepPresenter: desktopStepPresenter)
        }
        applyVisualProgress()
    }

    private func applyVisualProgress() {
        let pinned = AgentStepTree.pinned(steps)
        let collapsedH = StepTimeline.height(pinned)
        let expandedH = StepTimeline.height(steps)
        let clamped = min(max(progress, 0), 1)
        let w = bounds.width

        if clamped <= 0.001 {
            timelineView.alphaValue = 1
            timelineView.frame = NSRect(x: 0, y: 0, width: w, height: collapsedH)
        } else {
            let fadeOnly = collapsedH == 0
            let offsetY = fadeOnly ? (1 - clamped) * StepLaneMotion.slideOffset : 0
            timelineView.alphaValue = fadeOnly ? min(1, clamped / 0.85) : 1
            timelineView.frame = NSRect(x: 0, y: offsetY, width: w, height: expandedH)
        }
    }

    override func layout() {
        super.layout()
        applyVisualProgress()
    }
}
