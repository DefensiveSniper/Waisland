import AppKit
import QuartzCore
import SwiftUI

/// 时间线上一次正在跑或排着的运行(定时任务、记忆固结……):右上角走秒,第二行写在哪里跑、
/// 第几步、正在做什么,底边一道蓝光来回扫。很久没有新进展时走秒与扫光变黄、放慢;
/// 右侧正在看它时描蓝边。点开在右侧看运行详情。
struct RunningTimelineCard: View {
    let entry: TimelineEntry
    /// 跟踪器里的这次运行;刚开跑、跟踪器还没抄到时为 nil
    let run: LiveRun?
    let now: Date
    let selected: Bool
    let open: () -> Void
    @State private var hovering = false

    private var queued: Bool { entry.live == .queued }
    private var stalled: Bool { run?.stalled(now: now) ?? false }
    private var accent: Color { stalled ? WaiInk.waiting : HomeInk.runningText }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TimelineCard<EmptyView>.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(queued ? DeskInk.secondary : DeskInk.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if queued {
                    Text("排队中")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(DeskInk.secondary)
                } else {
                    Text(LiveRun.clock(now.timeIntervalSince(run?.startedAt ?? entry.time ?? now)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(accent)
                        .monospacedDigit()
                }
                if hovering {
                    HStack(spacing: 2) {
                        Text("查看")
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeskInk.muted)
                    .transition(.opacity)
                }
            }
            .frame(height: TimelineCardMetrics.headerHeight)
            lineText
                .font(.system(size: 12))
                .foregroundStyle(DeskInk.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 14)
        .padding(.top, 9)
        .padding(.bottom, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(fill))
        .overlay {
            // 扫光层按卡片圆角裁切，底边 2pt 扫光条贴合底角收住
            if !queued {
                ScanBar(color: accent, slow: stalled, cornerRadius: TimelineCard<EmptyView>.cornerRadius)
                    .allowsHitTesting(false)
            }
        }
        .overlay(shape.strokeBorder(border))
        .contentShape(shape)
        .onTapGesture(perform: open)
        .onHover { if !$0 || !HomeScrollActivity.isScrolling { hovering = $0 } }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .animation(.easeOut(duration: 0.2), value: selected)
    }

    /// 很久没进展时前半句染黄
    private var lineText: Text {
        if queued { return Text(entry.detail ?? "等主会话空下来就开始") }
        guard let run else {
            return Text("在主会话上跑，正在启动")
        }
        let line = run.line(now: now)
        if stalled, let split = line.range(of: "，") {
            return Text(line[..<split.lowerBound]).foregroundColor(WaiInk.waiting) + Text(line[split.lowerBound...])
        }
        // 正在写回复:末尾一个光标,随走秒一明一暗
        if case .replying = run.activity {
            let on = Int(now.timeIntervalSince1970) % 2 == 0
            return Text(line) + Text("▍").foregroundColor(accent.opacity(on ? 0.9 : 0.25))
        }
        return Text(line)
    }

    private var fill: Color {
        if selected { return HomeInk.runningText.opacity(0.06) }
        if queued { return Color.white.opacity(0.025) }
        return Color.white.opacity(hovering ? 0.075 : 0.045)
    }

    private var border: Color {
        if selected { return HomeInk.runningText.opacity(0.5) }
        return Color.white.opacity(hovering ? 0.14 : 0.08)
    }
}

/// 卡片底边的扫光:一段蓝光从左扫到右,周而复始;很久没进展时放慢。
private struct ScanBar: View {
    let color: Color
    let slow: Bool
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScanBarRepresentable(color: NSColor(color), slow: slow, cornerRadius: cornerRadius, reduceMotion: reduceMotion)
    }
}

private struct ScanBarRepresentable: NSViewRepresentable {
    let color: NSColor
    let slow: Bool
    let cornerRadius: CGFloat
    let reduceMotion: Bool

    func makeNSView(context: Context) -> ScanBarNSView {
        ScanBarNSView(color: color, slow: slow, cornerRadius: cornerRadius, reduceMotion: reduceMotion)
    }

    func updateNSView(_ nsView: ScanBarNSView, context: Context) {
        nsView.configure(color: color, slow: slow, cornerRadius: cornerRadius, reduceMotion: reduceMotion)
    }
}

@MainActor
private final class ScanBarNSView: WaiAnimatedNSView {
    private let trackLayer = CALayer()
    private let barLayer = CALayer()
    private var barColor: NSColor
    private var slow: Bool
    private var cornerRadius: CGFloat
    private var reduceMotion: Bool
    private var animatedWidth: CGFloat = 0
    private var animatedSlow: Bool?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    init(color: NSColor, slow: Bool, cornerRadius: CGFloat, reduceMotion: Bool) {
        self.barColor = color
        self.slow = slow
        self.cornerRadius = cornerRadius
        self.reduceMotion = reduceMotion
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        trackLayer.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        trackLayer.masksToBounds = true
        barLayer.anchorPoint = .zero
        barLayer.backgroundColor = resolvedBarCGColor()
        trackLayer.addSublayer(barLayer)
        layer?.addSublayer(trackLayer)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: ThemeStore.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyBarColor() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    /// 正常态扫光跟随主题流光色，卡住黄态保持语义警示色不变。
    private func resolvedBarCGColor() -> CGColor {
        let theme = ThemeStore.shared.active
        if !slow, !theme.isDefault {
            return theme.tokens.dockSheen.cgColor
        }
        return barColor.cgColor
    }

    private func applyBarColor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        barLayer.backgroundColor = resolvedBarCGColor()
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(color: NSColor, slow: Bool, cornerRadius: CGFloat, reduceMotion: Bool) {
        let colorChanged = color != barColor
        let radiusChanged = cornerRadius != self.cornerRadius
        let animChanged = slow != self.slow || reduceMotion != self.reduceMotion
        guard colorChanged || radiusChanged || animChanged else { return }
        barColor = color
        self.slow = slow
        self.cornerRadius = cornerRadius
        self.reduceMotion = reduceMotion
        if colorChanged || radiusChanged || animChanged {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if colorChanged || animChanged { barLayer.backgroundColor = resolvedBarCGColor() }
            if radiusChanged { layer?.cornerRadius = cornerRadius }
            CATransaction.commit()
        }
        if animChanged { syncAnimation() }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.frame = CGRect(x: 0, y: max(0, bounds.height - 2), width: bounds.width, height: 2)
        barLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width * 0.3, height: 2)
        barLayer.position = .zero
        CATransaction.commit()
        syncAnimation()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        barLayer.backgroundColor = resolvedBarCGColor()
    }

    override func visibilityDidChange() {
        syncAnimation()
    }

    private func syncAnimation() {
        let shouldAnimate = isEffectivelyVisible
            && !reduceMotion
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && bounds.width > 0
        guard shouldAnimate else {
            barLayer.removeAnimation(forKey: "scan")
            animatedWidth = 0
            animatedSlow = nil
            return
        }
        if barLayer.animation(forKey: "scan") != nil,
           abs(bounds.width - animatedWidth) < 0.5,
           animatedSlow == slow {
            return
        }
        animatedWidth = bounds.width
        animatedSlow = slow
        barLayer.removeAnimation(forKey: "scan")
        let barW = bounds.width * 0.3
        let anim = CABasicAnimation(keyPath: "position.x")
        anim.fromValue = -barW
        anim.toValue = bounds.width
        anim.duration = slow ? 4.0 : 1.8
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        barLayer.add(anim, forKey: "scan")
    }
}
