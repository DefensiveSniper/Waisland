import AppKit
import SwiftUI

/// 处理过程的两种呈现(定稿方案 C):
/// - `AgentStepNowRowNSView`:处理中的单行轮换 —— 永远一行,踏步像素小机 + 当前步骤 +
///   真实命令/参数 + 计数,占据原「思考中…」的位置,长 circle 不刷屏;
/// - `LiveStepsNSView`:主窗口展开当前批时间线，灵动岛保持单行轮换;
/// - `AgentStepTree`:收起后点消息铺开的 ⎿ 缩进树（供岛内与工具方法复用）。

/// 原生 AppKit 单行轮换（灵动岛或窄态在跑批次）。
@MainActor
final class AgentStepNowRowNSView: FlippedNSView {
    static let height: CGFloat = 20

    private let spriteView = PixelLogoNSView(state: .running, size: 16)
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        detailLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        detailLabel.textColor = NSColor.white.withAlphaComponent(0.42)
        detailLabel.configureSingleLine(truncation: .byTruncatingMiddle)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        countLabel.textColor = NSColor.white.withAlphaComponent(0.36)
        countLabel.configureSingleLine(truncation: .byClipping)

        addSubview(spriteView)
        addSubview(titleLabel)
        addSubview(detailLabel)
        addSubview(countLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(steps: [AgentStep]) {
        guard let current = steps.last else {
            spriteView.state = .idle
            isHidden = true
            return
        }
        spriteView.state = .running
        isHidden = false
        titleLabel.stringValue = AgentStepTree.displayTitle(current)
        if let detail = current.detail, !detail.isEmpty {
            detailLabel.stringValue = detail
            detailLabel.isHidden = false
        } else {
            detailLabel.stringValue = ""
            detailLabel.isHidden = true
        }
        countLabel.stringValue = "第 \(steps.count) 步"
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
        let h = bounds.height
        spriteView.frame = NSRect(x: 0, y: floor((h - 16) / 2), width: 16, height: 16)
        var x: CGFloat = 16 + 8
        let countW = countLabel.fittedWidth
        let reservedCount = 8 + countW
        let titleW = min(titleLabel.fittedWidth, max(0, w - x - reservedCount))
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: x, y: floor((h - th) / 2), width: titleW, height: th)
        x += titleW

        if !detailLabel.isHidden {
            let avail = max(0, w - x - 8 - reservedCount)
            if avail > 8 {
                x += 8
                let dw = min(detailLabel.fittedWidth, avail)
                let dh = detailLabel.fittedHeight
                detailLabel.frame = NSRect(x: x, y: floor((h - dh) / 2), width: dw, height: dh)
                x += dw
            } else {
                detailLabel.frame = .zero
            }
        }
        let ch = countLabel.fittedHeight
        let cx = x + 8
        countLabel.frame = NSRect(x: cx, y: floor((h - ch) / 2), width: min(countW, max(0, w - cx)), height: ch)
    }
}

/// 原生 AppKit 在跑批次视图：桌面端展开竖线时间线（可点击收合），岛上保持单行轮换。
@MainActor
final class LiveStepsNSView: FlippedNSView {
    var onHeightChanged: (() -> Void)?

    private let nowRow = AgentStepNowRowNSView()
    private let laneRow = StepLaneRowNSView()
    private let reveal = StepLaneRevealModel(expanded: true)
    private var steps: [AgentStep] = []
    private var desktop = false
    private var collapsed = false
    private weak var liveSession: ChatSession?
    private var desktopStepPresenter: ((AgentStep) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        addSubview(nowRow)
        addSubview(laneRow)
        reveal.onProgressChange = { [weak self] progress in
            guard let self else { return }
            self.laneRow.setProgress(progress)
            self.needsLayout = true
            self.onHeightChanged?()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var preferredHeight: CGFloat {
        guard !steps.isEmpty else { return 0 }
        if desktop {
            return MarkdownStepLaneSpec.summaryRow
                + StepLaneDroplistNSView.height(steps: steps, progress: reveal.progress)
                + MarkdownStepLaneSpec.vPad * 2
        }
        return AgentStepNowRowNSView.height
    }

    func resetCollapsed() {
        collapsed = false
        reveal.setImmediate(true)
    }

    func configure(steps: [AgentStep], desktop: Bool, session: ChatSession?,
                   desktopStepPresenter: ((AgentStep) -> Void)?) {
        self.steps = steps
        self.desktop = desktop
        self.liveSession = session
        self.desktopStepPresenter = desktopStepPresenter

        if desktop {
            nowRow.configure(steps: [])
            laneRow.isHidden = steps.isEmpty
            laneRow.configure(
                steps: steps,
                expanded: !collapsed,
                live: StepLaneLive(mode: .working, session: session),
                progress: reveal.progress,
                followsLatest: true,
                desktopStepPresenter: desktopStepPresenter,
                onToggle: { [weak self] in self?.toggleCollapsed() }
            )
        } else {
            laneRow.isHidden = true
            nowRow.configure(steps: steps)
        }
        needsLayout = true
    }

    private func toggleCollapsed() {
        collapsed.toggle()
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        reveal.animate(to: !collapsed, reduceMotion: reduce)
    }

    override func layout() {
        super.layout()
        nowRow.frame = bounds
        laneRow.frame = bounds
    }
}

/// 处理中的单行轮换（SwiftUI 轻量包装）。
struct AgentStepNowRow: View {
    let steps: [AgentStep]

    var body: some View {
        if !steps.isEmpty {
            AgentStepNowRowRepresentable(steps: steps)
                .frame(height: AgentStepNowRowNSView.height)
        }
    }
}

private struct AgentStepNowRowRepresentable: NSViewRepresentable {
    let steps: [AgentStep]
    func makeNSView(context: Context) -> AgentStepNowRowNSView {
        let v = AgentStepNowRowNSView()
        v.configure(steps: steps)
        return v
    }
    func updateNSView(_ v: AgentStepNowRowNSView, context: Context) { v.configure(steps: steps) }
}

/// 在跑的这一批（SwiftUI 轻量包装，供阶段 3B 前的过渡路径与灵动岛使用）。
struct LiveStepsView: View {
    let steps: [AgentStep]
    @Environment(\.liveStepsExpanded) private var desktop
    @Environment(\.liveTurnSession) private var liveSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.desktopStepPresenter) private var desktopStepPresenter
    @State private var collapsed = false
    @StateObject private var reveal = StepLaneRevealModel(expanded: true)

    var body: some View {
        if desktop {
            let h = MarkdownStepLaneSpec.summaryRow
                + StepLaneDroplistNSView.height(steps: steps, progress: reveal.progress)
                + MarkdownStepLaneSpec.vPad * 2
            LiveStepsLaneRepresentable(
                steps: steps,
                expanded: !collapsed,
                live: StepLaneLive(mode: .working, session: liveSession),
                progress: reveal.progress,
                desktopStepPresenter: desktopStepPresenter,
                onToggle: {
                    collapsed.toggle()
                    reveal.animate(to: !collapsed, reduceMotion: reduceMotion)
                }
            )
            .frame(height: h)
        } else {
            AgentStepNowRow(steps: steps)
        }
    }
}

private struct LiveStepsLaneRepresentable: NSViewRepresentable {
    let steps: [AgentStep]
    let expanded: Bool
    let live: StepLaneLive
    let progress: CGFloat
    let desktopStepPresenter: ((AgentStep) -> Void)?
    let onToggle: () -> Void

    func makeNSView(context: Context) -> StepLaneRowNSView {
        let v = StepLaneRowNSView()
        v.configure(steps: steps, expanded: expanded, live: live, progress: progress,
                    followsLatest: true, desktopStepPresenter: desktopStepPresenter, onToggle: onToggle)
        return v
    }

    func updateNSView(_ v: StepLaneRowNSView, context: Context) {
        v.configure(steps: steps, expanded: expanded, live: live, progress: progress,
                    followsLatest: true, desktopStepPresenter: desktopStepPresenter, onToggle: onToggle)
    }
}

/// 收起后铺开的 ⎿ 缩进树（供工具方法与离屏快照复用）。
struct AgentStepTree: View {
    let steps: [AgentStep]
    @State private var hovered: String?
    @Environment(\.desktopStepPresenter) private var desktopStepPresenter

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(steps) { step in
                row(step)
                    .onHover { inside in
                        hovered = inside ? step.id : (hovered == step.id ? nil : hovered)
                    }
                    .zIndex(hovered == step.id ? 1 : 0)
                ForEach(step.subagent?.recent ?? []) { inner in
                    row(inner, nested: true)
                        .onHover { inside in
                            hovered = inside ? inner.id : (hovered == inner.id ? nil : hovered)
                        }
                }
            }
        }
        .padding(.leading, 9)
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    /// 一步在树里占几行:子智能体运行中还要加上挂在它下面的步骤。车道占位高度按这个算。
    static func rowCount(_ step: AgentStep) -> Int {
        1 + (step.subagent?.recent.count ?? 0)
    }

    /// 处理过程收起时仍要露在外面的步骤:还在跑的子智能体。
    static func pinned(_ steps: [AgentStep]) -> [AgentStep] {
        steps.filter { $0.subagent?.threadID != nil && $0.state == .running }
    }

    @ViewBuilder
    private func row(_ step: AgentStep, nested: Bool = false) -> some View {
        let on = hovered == step.id
        let child = step.parentID != nil || nested
        let isSubagent = step.subagent?.threadID != nil
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(child ? "└" : "⎿")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(on ? 0.4 : (child ? 0.16 : 0.22)))
            if step.state == .failed {
                Text("⚠")
                    .font(.system(size: 10))
                    .foregroundStyle(WaiInk.waiting)
            }
            Text(Self.displayTitle(step))
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(step.state == .failed ? (on ? 0.92 : 0.7)
                                                                     : (on || isSubagent ? 0.92 : 0.55)))
                .lineLimit(1)
                .layoutPriority(isSubagent ? 1 : 0)
            if let summary = Self.trailingSummary(step) {
                Text(summary)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(on ? 0.62 : 0.36))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let took = step.duration.map(TranscriptTime.stepDuration) {
                Text(took)
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(on ? 0.55 : 0.3))
                    .lineLimit(1)
                    .fixedSize()
            }
            switch step.state {
            case .done:
                Text("✓")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(on ? 0.55 : 0.36))
            case .running:
                StepSpinner()
            case .failed, .interrupted:
                EmptyView()
            case .background:
                Text("后台运行中")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(on ? 0.62 : 0.4))
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 5)
        .padding(.leading, child ? 14 : 0)
        .background(.white.opacity(on ? 0.07 : 0),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .background(StepHoverTipAnchor(step: step, active: on && !isSubagent))
        .onTapGesture {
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

    /// 省略号只表示「进行中」:词表里自带的一律先剥掉,再按 state 补。
    static func displayTitle(_ step: AgentStep) -> String {
        var text = step.title
        while text.hasSuffix("…") { text.removeLast() }
        return step.state == .running ? text + "…" : text
    }

    /// 行尾等宽摘要 = 参数详情与失败原因的合流(「rollup.py，首次补丁上下文不匹配」)。
    static func trailingSummary(_ step: AgentStep) -> String? {
        let parts = [step.detail, step.failureNote].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "，")
    }
}

/// 助手正文分段拼装工具：按封板段、步骤车道与回执卡构建单选择域项列。
enum SegmentedReplyView {
    /// 离屏快照模式下全部铺开（生产路径恒为 false）。
    static var forceExpandForSnapshot = false

    private static let sanitizedCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 512
        return c
    }()

    /// Cache sanitized display text for immutable sealed segments.
    static func sanitizedSegment(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let key = raw as NSString
        if let cached = sanitizedCache.object(forKey: key) { return cached as String }
        let out = AssistantTextSanitizer.displayText(raw)
        sanitizedCache.setObject(out as NSString, forKey: key)
        return out
    }

    /// 组装封板部分:第 i 批车道紧排在第 i 段正文之前;空批不占车道。
    static func items(sealed: [String], batches: [ArraySlice<AgentStep>],
                      expanded: Set<Int>, receipts: [CardReceipt] = [],
                      openReceipts: Set<UUID> = [],
                      finishedBatch: MarkdownStepLaneSpec? = nil) -> [MarkdownSegmentComposer.Item] {
        var items: [MarkdownSegmentComposer.Item] = []
        func appendReceipts(_ match: (CardReceipt) -> Bool) {
            for receipt in receipts where match(receipt) {
                items.append(.receipt(MarkdownReceiptSpec(receipt: receipt,
                                                          expanded: openReceipts.contains(receipt.id))))
            }
        }
        for (index, segment) in sealed.enumerated() {
            if index < batches.count, !batches[index].isEmpty {
                items.append(.lane(MarkdownStepLaneSpec(laneIndex: index,
                                                        steps: Array(batches[index]),
                                                        expanded: expanded.contains(index))))
            }
            appendReceipts { $0.segment == index }
            let text = sanitizedSegment(segment)
            if !text.isEmpty { items.append(.text(text)) }
        }
        if let finishedBatch { items.append(.lane(finishedBatch)) }
        appendReceipts { $0.segment >= sealed.count }
        return stackCredentialReceipts(items, open: openReceipts)
    }

    /// 连着的两张以上凭证取用回执(中间没有正文与车道)叠成一摞;开合按最早那张的 id 记
    static func stackCredentialReceipts(_ items: [MarkdownSegmentComposer.Item],
                                        open: Set<UUID>) -> [MarkdownSegmentComposer.Item] {
        var out: [MarkdownSegmentComposer.Item] = []
        var run: [CardReceipt] = []
        func flush() {
            if run.count >= 2 {
                out.append(.receipt(MarkdownReceiptSpec(receipts: run, expanded: open.contains(run[0].id))))
            } else if let one = run.first {
                out.append(.receipt(MarkdownReceiptSpec(receipt: one, expanded: open.contains(one.id))))
            }
            run = []
        }
        for item in items {
            if case .receipt(let spec) = item, !spec.isDeck, spec.receipt.stacksInDeck {
                run.append(spec.receipt)
                continue
            }
            flush()
            out.append(item)
        }
        flush()
        return out
    }
}

/// 9pt 转圈（SwiftUI 包装原生 `StepSpinnerNSView`，零主线程逐帧重绘）。
struct StepSpinner: NSViewRepresentable {
    func makeNSView(context: Context) -> StepSpinnerNSView { StepSpinnerNSView(side: 9) }
    func updateNSView(_ nsView: StepSpinnerNSView, context: Context) {}
}

private struct DesktopStepPresenterKey: EnvironmentKey {
    static let defaultValue: ((AgentStep) -> Void)? = nil
}

private struct LiveStepsExpandedKey: EnvironmentKey {
    static let defaultValue = false
}

private struct LiveTurnSessionKey: EnvironmentKey {
    static let defaultValue: ChatSession? = nil
}

extension EnvironmentValues {
    /// 会话列表所属的会话:在跑那条回复底下的精灵状态行据此显示实时状态。
    var liveTurnSession: ChatSession? {
        get { self[LiveTurnSessionKey.self] }
        set { self[LiveTurnSessionKey.self] = newValue }
    }

    /// 主窗口里的会话:在跑的这一轮各批工具默认展开、回复完收起。岛上为 false,保持一行轮换。
    var liveStepsExpanded: Bool {
        get { self[LiveStepsExpandedKey.self] }
        set { self[LiveStepsExpandedKey.self] = newValue }
    }

    /// 桌面主窗口里的会话:点开某一步时在主窗口内弹出详情,不再开独立窗口。岛上为 nil。
    var desktopStepPresenter: ((AgentStep) -> Void)? {
        get { self[DesktopStepPresenterKey.self] }
        set { self[DesktopStepPresenterKey.self] = newValue }
    }
}
