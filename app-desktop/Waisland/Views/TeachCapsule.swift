import AppKit
import QuartzCore
import SwiftUI

// MARK: - 教我做 · 前台录制胶囊
// `/teach` 启动 L2 演示录制时，在前台弹出的小胶囊（独立浮窗，盖在被演示的 app 之上）。
// 视觉按 wai 品牌语言重做（取自 app-desktop/Resources/wai-icon.svg）：动态岛式纯黑胶囊 +
// 像素眼 PixelEye（正在「旁观学习」，既是品牌标志、又恰好是这个功能的语义）+ 青/紫品牌
// 描边微光，与系统/通用录制控件区分。开始/结束全由用户在此手动控制（客观触发，模型不插手）。

/// wai 品牌取色（hex 来自 wai-icon.svg）。集中放这里，胶囊各处复用。
private enum WaiBrand {
    static let cyan   = Color(red: 0x42 / 255, green: 0xD7 / 255, blue: 0xFF / 255)  // #42D7FF
    static let violet = Color(red: 0x8A / 255, green: 0x7C / 255, blue: 0xFF / 255)  // #8A7CFF
    static let ink    = Color(red: 0x04 / 255, green: 0x06 / 255, blue: 0x0B / 255)  // #04060B 动态岛黑
    static let live   = Color(red: 0xFF / 255, green: 0x5A / 255, blue: 0x5F / 255)  // 录制红点
}

/// 录制胶囊本体。自身不持计时状态——每秒由 TimelineView 重读 `RecordingService` 的实时进度
/// （起始时间），无需 Combine 订阅；录制红点用一条独立的循环动画做呼吸。
struct TeachCapsule: View {
    let onFinish: () -> Void
    let onDiscard: () -> Void

    // 胶囊本体尺寸 + 透明外边距。外边距给发光/阴影留出余地：浮窗按「本体 + 边距」整体开，
    // 阴影在透明边距里自然淡出，而不是被浮窗矩形裁出四个方角（修复圆角处的方角阴影 bug）。
    static let capsuleSize = CGSize(width: 252, height: 42)
    static let margin: CGFloat = 20
    static var panelSize: CGSize {
        .init(width: capsuleSize.width + margin * 2, height: capsuleSize.height + margin * 2)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 11) {
            // 像素眼：睁着 = WAI 正在旁观学习（品牌标志 + 语义双关）。青色微光。
            PixelEye(state: .running)
                .frame(width: 22, height: 16)
                .shadow(color: WaiBrand.cyan.opacity(0.7), radius: 5)

            // 录制红点（GPU 透明呼吸）+ 局部 1s 计时文本。
            HStack(spacing: 7) {
                RecordingPulseDot(reduceMotion: reduceMotion)
                    .frame(width: 7, height: 7)
                TeachElapsedText()
            }

            Spacer(minLength: 8)

            // 完成（停止 → 蒸馏成 Computer Playbook）：主操作，品牌渐变胶囊。
            Button(action: onFinish) {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                    Text("完成").font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(Capsule().fill(
                    LinearGradient(colors: [WaiBrand.cyan, WaiBrand.violet],
                                   startPoint: .leading, endPoint: .trailing)))
            }
            .buttonStyle(.plain)
            .waiTooltip("完成并把这次演示蒸馏成一份 Computer Playbook")

            // 丢弃：作废这次录制，什么都不学。
            Button(action: onDiscard) {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WaiBrand.live.opacity(0.85))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(.white.opacity(0.06)))
            }
            .buttonStyle(.plain)
            .waiTooltip("丢弃这次录制")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(width: Self.capsuleSize.width, height: Self.capsuleSize.height)
        .background(capsuleBackground)
        .padding(Self.margin)   // 透明余地：阴影/发光在这里淡出，浮窗不再把圆角裁出方角
        .waiTooltip("WAI 正在旁观学习你的操作 —— 拖动可移动")
    }

    /// 动态岛式纯黑胶囊 + 青/紫品牌描边与外发光。
    private var capsuleBackground: some View {
        Capsule()
            .fill(WaiBrand.ink.opacity(0.96))
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(colors: [WaiBrand.cyan.opacity(0.55), WaiBrand.violet.opacity(0.55)],
                                   startPoint: .leading, endPoint: .trailing),
                    lineWidth: 1))
            .shadow(color: WaiBrand.cyan.opacity(0.22), radius: 12)
            .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
    }

    /// 秒 → "m:ss"。
    fileprivate static func clock(_ s: TimeInterval) -> String {
        let t = max(0, Int(s.rounded(.down)))
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// 仅将 1Hz 计时收敛在文本叶子，胶囊其余元素不随秒脉冲重算。
private struct TeachElapsedText: View {
    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { ctx in
            let elapsed = RecordingService.shared.active
                .map { ctx.date.timeIntervalSince($0.startedAt) } ?? 0
            Text(TeachCapsule.clock(elapsed))
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
    }
}

/// 用 GPU CABasicAnimation 驱动红点透明呼吸，替代 30fps CPU 阴影重绘。
private struct RecordingPulseDot: NSViewRepresentable {
    let reduceMotion: Bool

    func makeNSView(context: Context) -> RecordingPulseDotNSView {
        RecordingPulseDotNSView(reduceMotion: reduceMotion)
    }

    func updateNSView(_ nsView: RecordingPulseDotNSView, context: Context) {
        nsView.setReduceMotion(reduceMotion)
    }
}

@MainActor
private final class RecordingPulseDotNSView: WaiAnimatedNSView {
    private let dotLayer = CALayer()
    private var reduceMotion: Bool
    private static let liveColor = NSColor(srgbRed: 0xFF / 255, green: 0x5A / 255, blue: 0x5F / 255, alpha: 1)

    init(reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        super.init(frame: NSRect(x: 0, y: 0, width: 7, height: 7))
        wantsLayer = true
        layer?.masksToBounds = false
        dotLayer.frame = CGRect(x: 0, y: 0, width: 7, height: 7)
        dotLayer.backgroundColor = Self.liveColor.cgColor
        dotLayer.cornerRadius = 3.5
        dotLayer.shadowColor = Self.liveColor.cgColor
        dotLayer.shadowRadius = 2.5
        dotLayer.shadowOpacity = 0.85
        dotLayer.shadowOffset = .zero
        layer?.addSublayer(dotLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: 7, height: 7) }

    func setReduceMotion(_ value: Bool) {
        guard reduceMotion != value else { return }
        reduceMotion = value
        syncAnimation()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.frame = CGRect(x: (bounds.width - 7) / 2, y: (bounds.height - 7) / 2, width: 7, height: 7)
        CATransaction.commit()
    }

    override func visibilityDidChange() {
        syncAnimation()
    }

    private func syncAnimation() {
        let shouldAnimate = isEffectivelyVisible
            && !reduceMotion
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            guard dotLayer.animation(forKey: "pulse") == nil else { return }
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 1.0
            anim.toValue = 0.4
            anim.duration = 0.9
            anim.autoreverses = true
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            dotLayer.add(anim, forKey: "pulse")
        } else {
            dotLayer.removeAnimation(forKey: "pulse")
            dotLayer.opacity = 1
        }
    }
}

/// 录制胶囊的浮窗控制器：一个**不抢焦点、可点击、可拖动、跨 Space、置顶**的小面板，承载
/// `TeachCapsule`。面板配置借鉴 `AgentCursorOverlay`，但**接受鼠标**（要点「完成」/🗑 按钮）
/// 且**不穿透**。`onFinish` / `onDiscard` 由 `IslandViewModel` 注入（停止/丢弃 + 落系统提示）。
@MainActor
final class TeachCapsuleController {
    static let shared = TeachCapsuleController()
    private var panel: NSPanel?
    private init() {}

    /// 弹出（或复用）胶囊。重复调用是幂等的：已显示则前置即可。
    func show(onFinish: @escaping () -> Void, onDiscard: @escaping () -> Void) {
        if let panel {
            panel.orderFrontRegardless()
            return
        }
        let size = NSSize(width: TeachCapsule.panelSize.width, height: TeachCapsule.panelSize.height)
        let hosting = NSHostingView(rootView: TeachCapsule(onFinish: onFinish, onDiscard: onDiscard))
        hosting.frame = NSRect(origin: .zero, size: size)

        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false                       // 阴影/发光交给 SwiftUI 画，避免方角投影
        p.level = .floating                       // 盖在普通窗口之上
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = true      // 拖背景即可挪走（按钮照常可点）
        p.animationBehavior = .utilityWindow
        p.contentView = hosting

        position(p)
        p.orderFrontRegardless()
        panel = p
    }

    /// 收起并释放胶囊。
    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }

    /// 默认落位：主屏顶部居中，往下让 52pt 避开刘海/岛。之后用户可自行拖动。
    private func position(_ p: NSPanel) {
        guard let screen = NSScreen.main else { return }
        let size = p.frame.size
        p.setFrameOrigin(NSPoint(x: screen.frame.midX - size.width / 2,
                                 y: screen.frame.maxY - size.height - 52))
    }
}
