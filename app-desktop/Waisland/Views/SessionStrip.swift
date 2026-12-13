import AppKit
import QuartzCore
import SwiftUI

/// 多会话并行的呈现层（方案 A + D，定稿见 docs/mockups/multi-session.html）：
/// - `SessionStateDot`：会话状态点（跑动蓝呼吸 / 等确认橙慢闪 / 完成未读绿 / 空闲灰），
///   会话条 chip、收束态胶囊点列、设置页动态预览三处共用同一规范。
/// - `SessionStripView`：展开态标题栏下的会话条（chips + 新建），单会话时由调用方隐藏。
/// - `SessionMiniDot`：胶囊右翼的后台会话小点（自观察，后台状态变化只重绘自己）。
/// - 设置 ▸ 显示 的两张动态效果预览卡。

// MARK: - 状态点

struct SessionStateDot: View {
    let state: SessionDotState
    var size: CGFloat = 6

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // 用 GPU CALayer 驱动呼吸/慢闪，避免每帧触发 SwiftUI 视图图重算。
        SessionStateDotRepresentable(state: state, size: size, reduceMotion: reduceMotion)
            .frame(width: size, height: size)
    }
}

private struct SessionStateDotRepresentable: NSViewRepresentable {
    let state: SessionDotState
    let size: CGFloat
    let reduceMotion: Bool

    func makeNSView(context: Context) -> SessionStateDotNSView {
        SessionStateDotNSView(state: state, size: size, reduceMotion: reduceMotion)
    }

    func updateNSView(_ nsView: SessionStateDotNSView, context: Context) {
        nsView.configure(state: state, size: size, reduceMotion: reduceMotion)
    }
}

@MainActor
private final class SessionStateDotNSView: WaiAnimatedNSView {
    private var state: SessionDotState
    private var dotSize: CGFloat
    private var reduceMotion: Bool
    private let dotLayer = CALayer()
    private var activeAnimState: SessionDotState?

    init(state: SessionDotState, size: CGFloat, reduceMotion: Bool) {
        self.state = state
        self.dotSize = size
        self.reduceMotion = reduceMotion
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        dotLayer.masksToBounds = false
        dotLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        dotLayer.position = CGPoint(x: size / 2, y: size / 2)
        layer?.addSublayer(dotLayer)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: dotSize, height: dotSize) }

    func configure(state: SessionDotState, size: CGFloat, reduceMotion: Bool) {
        let appearanceChanged = state != self.state || size != self.dotSize
        let animChanged = state != self.state || reduceMotion != self.reduceMotion
        guard appearanceChanged || animChanged else { return }
        let sizeChanged = size != self.dotSize
        self.state = state
        self.dotSize = size
        self.reduceMotion = reduceMotion
        if sizeChanged {
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
        if appearanceChanged { applyAppearance() }
        if animChanged { syncAnimation() }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.bounds = CGRect(x: 0, y: 0, width: dotSize, height: dotSize)
        dotLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        dotLayer.cornerRadius = dotSize / 2
        if state != .idle && state != .dormant {
            dotLayer.shadowPath = CGPath(ellipseIn: dotLayer.bounds, transform: nil)
        }
        CATransaction.commit()
    }

    override func visibilityDidChange() {
        syncAnimation()
    }

    private func applyAppearance() {
        let quiet = state == .idle || state == .dormant
        let color = quiet ? WaiNSInk.mute.withAlphaComponent(0.34) : WaiNSInk.of(state)
        let rect = CGRect(x: 0, y: 0, width: dotSize, height: dotSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.bounds = rect
        dotLayer.cornerRadius = dotSize / 2
        if state == .dormant {
            // 休眠为空心灰环，与空闲实心灰点区分。
            dotLayer.backgroundColor = NSColor.clear.cgColor
            dotLayer.borderColor = color.cgColor
            dotLayer.borderWidth = 1
        } else {
            dotLayer.backgroundColor = color.cgColor
            dotLayer.borderColor = nil
            dotLayer.borderWidth = 0
        }
        if quiet {
            dotLayer.shadowOpacity = 0
            dotLayer.shadowPath = nil
        } else {
            dotLayer.shadowColor = color.cgColor
            dotLayer.shadowOpacity = 0.7
            dotLayer.shadowRadius = dotSize * 0.45
            dotLayer.shadowOffset = .zero
            dotLayer.shadowPath = CGPath(ellipseIn: rect, transform: nil)
        }
        CATransaction.commit()
    }

    private func syncAnimation() {
        let shouldAnimate = (state == .running || state == .waiting)
            && !reduceMotion
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && isEffectivelyVisible
        guard shouldAnimate else {
            if activeAnimState != nil {
                dotLayer.removeAnimation(forKey: "pulse")
                activeAnimState = nil
            }
            return
        }
        if activeAnimState == state, dotLayer.animation(forKey: "pulse") != nil { return }
        dotLayer.removeAnimation(forKey: "pulse")
        activeAnimState = state

        if state == .running {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.72
            scale.toValue = 1.0
            scale.duration = 0.9

            let alpha = CABasicAnimation(keyPath: "opacity")
            alpha.fromValue = 0.55
            alpha.toValue = 1.0
            alpha.duration = 0.9

            let group = CAAnimationGroup()
            group.animations = [scale, alpha]
            group.duration = 0.9
            group.autoreverses = true
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            group.isRemovedOnCompletion = false
            dotLayer.add(group, forKey: "pulse")
        } else {
            let alpha = CABasicAnimation(keyPath: "opacity")
            alpha.fromValue = 0.3
            alpha.toValue = 1.0
            alpha.duration = 0.6
            alpha.autoreverses = true
            alpha.repeatCount = .infinity
            alpha.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            alpha.isRemovedOnCompletion = false
            dotLayer.add(alpha, forKey: "pulse")
        }
    }
}

/// 胶囊右翼用的自观察小点：后台会话状态变化只重绘这颗点。
struct SessionMiniDot: View {
    @ObservedObject var chat: ChatSession

    var body: some View {
        SessionStateDot(state: chat.dotState, size: 4)
    }
}

// MARK: - 会话条（方案 A：标题栏下独立行）

/// 一枚会话 chip：状态点 + 标题 + hover 关闭。自观察 ChatSession——后台会话
/// 状态/标题变化只重算这枚 chip，不动整条。关闭钮 opacity 显隐，布局恒定。
private struct SessionChip: View {
    @ObservedObject var chat: ChatSession
    let active: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var hovering = false

    private var isMain: Bool { chat.role == .main }

    var body: some View {
        HStack(spacing: 6) {
            SessionStateDot(state: chat.dotState)
            Text(chat.displayTitle)
                .font(.system(size: 11, weight: active ? .medium : .regular))
                .foregroundStyle(.white.opacity(active ? 0.95 : (chat.isDormant ? 0.4 : 0.65)))
                .lineLimit(1)
            // 主会话固定首位、不可关闭;侧聊 hover 出关闭钮。
            if !isMain {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .buttonStyle(.plain)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3.5)
        .background(.white.opacity(isMain ? (active ? 0.12 : 0.0) : (active ? 0.13 : 0.05)),
                    in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous)
            .strokeBorder(.white.opacity(isMain ? 0.18 : (active ? 0.16 : 0.06))))
        .contentShape(Capsule(style: .continuous))
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
    }
}

/// 会话条：主会话固定首位 + 侧聊 chips + 「＋」新建侧聊。只有主会话或开关关闭时整行不挂载。
/// 侧聊空闲超时转休眠（`reapIdleSessions`）：进程掐断、chip 变灰留在条上，点即 resume。
struct SessionStripView: View {
    @ObservedObject var vm: IslandViewModel

    var body: some View {
        HStack(spacing: 6) {
            ForEach(vm.chatSessions) { chat in
                SessionChip(chat: chat,
                            active: chat === vm.activeChat,
                            onSelect: { vm.switchTo(chat) },
                            onClose: { vm.center.closeSession(chat) })
            }
            // 正看着的工单:临时挂一枚 chip;✕ 只是回到主会话,工单照常进行。
            if vm.activeChat.role == .bot {
                SessionChip(chat: vm.activeChat, active: true,
                            onSelect: {},
                            onClose: { vm.switchTo(vm.mainChat) })
            }
            if vm.center.liveSideSessions.count < SessionCenter.maxParallelSessions {
                Button { vm.newConversation() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.5))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(.white.opacity(0.05), in: Capsule(style: .continuous))
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(height: Layout.sessionStripHeight)
    }
}

// MARK: - 设置 ▸ 显示 的动态效果预览

/// 会话条效果预览：完整展开岛的缩微仿真（对齐 docs/mockups/multi-session.html 方案 A 定稿图）——
/// 标题栏 + 会话条 chips（呼吸/慢闪/未读动效）+ 会话气泡 + composer，一眼看懂会话条在岛里的位置。
struct SessionStripPreview: View {
    var body: some View {
        VStack(spacing: 0) {
            // 标题栏：品牌 + 状态在左，音效/新建/设置在右（与真岛 NotchTitleBar 同构）。
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    PixelLogo(state: .running)
                    Text("思考中…")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                }
                Spacer(minLength: 0)
                HStack(spacing: 10) {
                    Image(systemName: "speaker.wave.2.fill")
                    Image(systemName: "square.and.pencil")
                    Image(systemName: "gearshape.fill")
                }
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
            }
            .padding(.horizontal, 12)
            .frame(height: 26)

            // 会话条（本开关控制的主角）。
            HStack(spacing: 5) {
                demoChip(state: .running, title: "修权限面板", active: true)
                demoChip(state: .unreadDone, title: "查竞品", active: false)
                demoChip(state: .waiting, title: "重构评审", active: false)
                Image(systemName: "plus")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.horizontal, 7).padding(.vertical, 3.5)
                    .background(.white.opacity(0.06), in: Capsule())
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(height: 24)

            // 会话区：一问一答两条气泡。
            VStack(alignment: .leading, spacing: 6) {
                Text("权限面板的日历判定改成 writeOnly 兼容")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                Text("正在改 PermissionsSettingsTab 的判定分支……")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)

            // composer：占位输入框 + 工具栏。
            VStack(alignment: .leading, spacing: 7) {
                Text("有问题，尽管问")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.4))
                HStack(spacing: 5) {
                    toolbarPill("＋")
                    toolbarPill("Auto")
                    Spacer(minLength: 0)
                    toolbarPill("gpt-5.5")
                    toolbarPill("medium")
                    toolbarPill("➤")
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.white.opacity(0.09)))
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(.white.opacity(0.07)))
    }

    private func demoChip(state: SessionDotState, title: String, active: Bool) -> some View {
        HStack(spacing: 5) {
            SessionStateDot(state: state, size: 5)
            Text(title)
                .font(.system(size: 10, weight: active ? .medium : .regular))
                .foregroundStyle(.white.opacity(active ? 0.95 : 0.6))
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(.white.opacity(active ? 0.14 : 0.05), in: Capsule())
    }

    private func toolbarPill(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 8.5))
            .foregroundStyle(.white.opacity(0.55))
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(.white.opacity(0.06), in: Capsule())
    }
}

/// 胶囊点列效果预览：黑色收束条缩微（左 logo+状态文案，右翼睁眼 + 眼下两粒后台会话点）。
struct PillDotsPreview: View {
    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                PixelLogo(state: .running)
                Text("思考中…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .padding(.leading, 14)
            Spacer(minLength: 24)   // 缩微「刘海」区
            VStack(spacing: 2.5) {
                PixelEye(state: .running)
                HStack(spacing: 2.5) {
                    SessionStateDot(state: .unreadDone, size: 4)
                    SessionStateDot(state: .waiting, size: 4)
                }
            }
            .padding(.trailing, 12)
        }
        .frame(height: 36)
        .frame(maxWidth: .infinity)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
