import AppKit
import QuartzCore
import SwiftUI

/// 首页画布与时间线的配色:节点底、框与失败色;状态色沿用 `WaiInk`,智能体图标走 `AgentMark`。
enum HomeInk {
    static let node = Color(red: 0x2B / 255, green: 0x2B / 255, blue: 0x2D / 255)
    static let canvas = Color.black.opacity(0.18)
    static let expandedCanvas = Color(red: 0x1E / 255, green: 0x1E / 255, blue: 0x1F / 255)
    static let panel = Color(red: 0x1B / 255, green: 0x1B / 255, blue: 0x1C / 255)
    /// 279 C 的浅档,用在文字与链接上
    static let runningText = Color(red: 0x5E / 255, green: 0xB3 / 255, blue: 0xE4 / 255)
    static let runningSoft = Color(red: 0x8D / 255, green: 0xC8 / 255, blue: 0xEA / 255)
    /// 178 C:停止与出错
    static let danger = Color(red: 0xFF / 255, green: 0x58 / 255, blue: 0x5D / 255)
    static let dangerText = Color(red: 0xFF / 255, green: 0x8A / 255, blue: 0x8D / 255)
    static let mono = Font.system(size: 10.5, design: .monospaced)
}

/// 画布上的一个节点卡片;放大态多一行最近一步。
struct DispatchNodeCard: View {
    let node: DispatchNode
    let expanded: Bool
    let now: Date
    var selected = false
    var reduceMotion = false

    var body: some View {
        HStack(spacing: 8) {
            leading
            VStack(alignment: .leading, spacing: 2) {
                titleLine
                metaLine
                if expanded, let third = thirdLine { third }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, expanded ? 12 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(HomeInk.node, in: RoundedRectangle(cornerRadius: expanded ? 12 : 10, style: .continuous))
        .overlay(border)
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: expanded ? 12 : 10, style: .continuous)
                    .stroke(HomeInk.runningText.opacity(0.35), lineWidth: 3)
                    .padding(-2)
            }
        }
        .contentShape(Rectangle())
    }

    // MARK: - 行

    @ViewBuilder private var leading: some View {
        switch node.kind {
        case .main:
            PixelLogo(state: dotState, size: expanded ? 24 : 20)
        case .external:
            HookSourceMark(source: node.agent, size: 16)
        default:
            EmptyView()
        }
    }

    private var dotState: SessionDotState {
        switch node.status {
        case .running: return .running
        case .waiting: return .waiting
        default: return .idle
        }
    }

    private var titleLine: some View {
        HStack(spacing: 6) {
            if node.kind == .ticket, node.isActive {
                StatusPulseDot(color: node.status == .waiting ? WaiInk.waiting : WaiInk.running,
                               breathing: node.status == .running && !reduceMotion)
            }
            Text(title)
                .font(.system(size: expanded ? 13 : 12.5, weight: .semibold))
                .foregroundStyle(DeskInk.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var title: String {
        if node.kind == .subagent { return expanded ? "子智能体 · \(node.title)" : "子智能体" }
        return node.title
    }

    @ViewBuilder private var metaLine: some View {
        switch node.kind {
        case .main:
            meta(node.dispatched > 0 ? "\(node.dispatched) 张工单未结束" : (node.status == .running ? "在回答" : "空闲"))
        case .job:
            meta(countdown)
        case .ticket:
            switch node.status {
            case .waiting:
                meta("等你处理 " + (node.waitingFor ?? ""), color: WaiInk.waiting)
            case .running:
                metaWithClock("工单第 \(node.stepCount) 步，已用 ")
            default:
                meta("工单在等后续")
            }
        case .subagent:
            metaWithClock(expanded ? "工单的子智能体，已用 " : "\(node.title) · ")
        case .external:
            meta(Self.origin(node))
        }
    }

    /// 「Claude Code · 终端」;位置里已含智能体名(DeepSeek Harness)时只写位置。
    static func origin(_ node: DispatchNode) -> String {
        let agent = node.agent.map(DispatchGraph.agentName)
        guard let place = node.place else { return agent ?? "" }
        guard let agent, !place.hasPrefix(agent) else { return place }
        return "\(agent) · \(place)"
    }

    /// 放大态的第三行:在跑的写最近一步,等确认的写在等什么。
    private var thirdLine: AnyView? {
        switch node.kind {
        case .ticket where node.status == .running, .subagent:
            return node.step.map { AnyView(mono($0)) }
        case .ticket where node.status == .waiting:
            return AnyView(meta("工单第 \(node.stepCount) 步", size: 11))
        case .external:
            if node.status == .waiting {
                return AnyView(meta("等你确认 " + (node.waitingFor ?? ""), color: WaiInk.waiting, size: 11))
            }
            return node.step.map { AnyView(mono($0)) }
        default:
            return nil
        }
    }

    private var countdown: String {
        guard let due = node.dueAt else { return "定时" }
        let left = due.timeIntervalSince(now)
        return left <= 0 ? "定时 · 到点" : "定时 · 还有 " + HomeClock.duration(left)
    }

    private func meta(_ text: String, color: Color = DeskInk.secondary, size: CGFloat? = nil) -> some View {
        Text(text)
            .font(.system(size: size ?? (expanded ? 11.5 : 11)))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func metaWithClock(_ prefix: String) -> some View {
        let elapsed = node.startedAt.map { HomeClock.duration(now.timeIntervalSince($0)) } ?? "--:--"
        return (Text(prefix) + Text(elapsed).font(.system(size: expanded ? 11.5 : 11, design: .monospaced)))
            .font(.system(size: expanded ? 11.5 : 11))
            .foregroundStyle(DeskInk.secondary)
            .lineLimit(1)
    }

    private func mono(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Color.white.opacity(0.56))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    // MARK: - 边框

    private var border: some View {
        let shape = RoundedRectangle(cornerRadius: expanded ? 12 : 10, style: .continuous)
        let dashed = node.kind == .job
        return shape.strokeBorder(borderColor, style: StrokeStyle(lineWidth: 1, dash: dashed ? [4, 3] : []))
    }

    private var borderColor: Color {
        if selected { return WaiInk.running }
        switch (node.kind, node.status) {
        case (_, .waiting): return WaiInk.waiting.opacity(0.8)
        case (.external, .running): return WaiInk.done.opacity(0.55)
        case (.ticket, .running): return WaiInk.running.opacity(0.75)
        case (.subagent, _): return WaiInk.running.opacity(0.5)
        case (.job, _): return Color.white.opacity(0.24)
        default: return Color.white.opacity(0.2)
        }
    }
}

/// 节点下方的那一行(非放大态):在跑的写最近一步,外部会话等确认时写在等什么、在哪。
struct DispatchNodeTail: View {
    let node: DispatchNode

    var body: some View {
        if let text {
            Text(text)
                .font(node.status == .waiting ? .system(size: 10.5) : HomeInk.mono)
                .foregroundStyle(node.status == .waiting ? WaiInk.waiting : Color.white.opacity(0.56))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var text: String? {
        switch node.kind {
        case .ticket where node.status == .running:
            return node.step
        case .external where node.status == .waiting:
            return "等你确认 " + (node.waitingFor ?? "") + (node.place.map { " · 在 \($0) 里" } ?? "")
        case .external:
            return node.step
        default:
            return nil
        }
    }
}

/// 呼吸的状态点;减弱动态效果时常亮。
struct StatusPulseDot: View {
    let color: Color
    var size: CGFloat = 6
    var breathing = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if breathing && !reduceMotion {
            StatusPulseDotRepresentable(color: NSColor(color), size: size)
                .frame(width: size, height: size)
        } else {
            Circle().fill(color).frame(width: size, height: size)
        }
    }
}

private struct StatusPulseDotRepresentable: NSViewRepresentable {
    let color: NSColor
    let size: CGFloat

    func makeNSView(context: Context) -> StatusPulseDotNSView {
        StatusPulseDotNSView(color: color, size: size)
    }

    func updateNSView(_ nsView: StatusPulseDotNSView, context: Context) {
        nsView.configure(color: color, size: size)
    }
}

@MainActor
private final class StatusPulseDotNSView: WaiAnimatedNSView {
    private let dotLayer = CALayer()
    private var dotColor: NSColor
    private var dotSize: CGFloat

    init(color: NSColor, size: CGFloat) {
        self.dotColor = color
        self.dotSize = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        clipsToBounds = true
        dotLayer.frame = CGRect(x: 0, y: 0, width: size, height: size)
        dotLayer.backgroundColor = color.cgColor
        dotLayer.cornerRadius = size / 2
        layer?.addSublayer(dotLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: dotSize, height: dotSize) }

    func configure(color: NSColor, size: CGFloat) {
        let colorChanged = color != dotColor
        let sizeChanged = size != dotSize
        guard colorChanged || sizeChanged else { return }
        dotColor = color
        dotSize = size
        if colorChanged {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dotLayer.backgroundColor = color.cgColor
            CATransaction.commit()
        }
        if sizeChanged {
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.frame = CGRect(x: (bounds.width - dotSize) / 2,
                                y: (bounds.height - dotSize) / 2,
                                width: dotSize, height: dotSize)
        dotLayer.cornerRadius = dotSize / 2
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        dotLayer.backgroundColor = dotColor.cgColor
    }

    override func visibilityDidChange() {
        if isEffectivelyVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            guard dotLayer.animation(forKey: "pulse") == nil else { return }
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 1.0
            anim.toValue = 0.45
            anim.duration = 0.8
            anim.autoreverses = true
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            dotLayer.add(anim, forKey: "pulse")
        } else {
            dotLayer.removeAnimation(forKey: "pulse")
        }
    }
}

/// 计时文字:不足一小时 mm:ss,否则 h:mm:ss。
enum HomeClock {
    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    static func time(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}

/// 外部智能体的 logo,与侧边栏共用 `AgentMark`;未知来源画灰色终端块。
struct HookSourceMark: View {
    let source: HookSource?
    var size: CGFloat = 16

    var body: some View {
        AgentMark(kind: source.flatMap { AgentKind(rawValue: $0.rawValue) }, size: size)
    }
}
