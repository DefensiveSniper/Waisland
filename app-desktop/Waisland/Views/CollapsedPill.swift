import AppKit
import Combine
import QuartzCore
import SwiftUI

/// Idle state: a pure-black bar wrapping the notch. The notch center is occluded,
/// so content sits in the wings — pixel logo + status on the LEFT, a pixel eye on
/// the RIGHT that's shut at rest and open while WAI is working. Tap to expand.
///
/// 多会话（方案 D）：右翼在眼的正下方排后台会话状态点（恒 ≤2 粒——右翼默认仅 30pt，
/// 放不下更多；上限调到 4/5 时只显示最近的两个后台会话，其余靠会话条/未读蓝点覆盖）。
/// 水平排放不下眼(20pt)+点列，故取纵排贴眼——「眼旁」的物理可行位。
/// 眼的语义同步升级：**任一**会话在忙即睁眼（不再只看前台）。
struct CollapsedPill: View {
    @ObservedObject var vm: IslandViewModel
    @AppStorage(SettingsKeys.pillSessionDotsEnabled) private var dotsOn = true

    /// 点列:第 0 粒永远是主会话,其后一粒给最近的活跃后台侧聊(休眠的不占位)。
    private var backgroundChats: [ChatSession] {
        let sides = vm.chatSessions.filter { $0.role == .side && $0 !== vm.activeChat && !$0.isDormant }
        return [vm.mainChat] + Array(sides.prefix(1))
    }

    /// 全部会话归约成一个眼神：等你确认 > 在跑 > 完成未读 > 空闲（与 `dotState` 同优先级）。
    /// 后台会话状态经 ViewModel 的合并转发驱动刷新。
    private var eyeState: SessionDotState {
        let all = vm.chatSessions.map(\.dotState)
        for s in [SessionDotState.waiting, .running, .unreadDone] where all.contains(s) { return s }
        return .idle
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left wing: pixel logo + live status（文案与 logo 保持前台会话语义）.
            HStack(spacing: 7) {
                PixelLogo(state: vm.activeChat.dotState)
                Text(vm.statusLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity((vm.isBusy || vm.isReconfiguringAgent) ? 0.9 : 0.6))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.leading, 18)
            .frame(width: Layout.leftWing, alignment: .leading)

            Spacer(minLength: 0)            // the notch (occluded dead center)

            // Right wing: the pixel eye + 眼下的后台会话点列（有后台会话且开关开时）.
            VStack(spacing: 2.5) {
                PixelEye(state: eyeState)
                if dotsOn && vm.chatSessions.count > 1 {
                    HStack(spacing: 2.5) {
                        ForEach(backgroundChats.prefix(2)) { chat in
                            SessionMiniDot(chat: chat)
                        }
                    }
                }
            }
            .frame(width: Layout.rightWing)
            .padding(.trailing, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { vm.expand() }
    }
}

/// 纯 AppKit 会话状态点：CALayer 自绘与 GPU 呼吸/慢闪，不可见时自动停动画。
@MainActor
final class IslandSessionDotNSView: WaiAnimatedNSView {
    private var state: SessionDotState
    private var dotSize: CGFloat
    private let dotLayer = CALayer()
    private var activeAnimState: SessionDotState?

    init(state: SessionDotState, size: CGFloat = 6) {
        self.state = state
        self.dotSize = size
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

    func configure(state: SessionDotState, size: CGFloat? = nil) {
        let nextSize = size ?? dotSize
        let sizeChanged = abs(nextSize - dotSize) > 0.01
        let stateChanged = state != self.state
        guard sizeChanged || stateChanged else { return }
        self.state = state
        self.dotSize = nextSize
        if sizeChanged {
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
        applyAppearance()
        syncAnimation()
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

/// 纯 AppKit 收束态胶囊：左翼品牌精灵与状态、中央留给刘海、右翼 W 眼与后台状态点。
@MainActor
final class CollapsedPillNSView: FlippedNSView {
    private let vm: IslandViewModel
    private let whisperView = ThemeSlotNSView(slotID: .islandPillWhisper)
    private let logoView = PixelLogoNSView(state: .idle, size: 20)
    private let statusLabel = NSTextField(labelWithString: "")
    private let eyeView = PixelEyeNSView(state: .idle)
    private let dotViews = [
        IslandSessionDotNSView(state: .idle, size: 4),
        IslandSessionDotNSView(state: .idle, size: 4),
    ]

    private struct Snapshot: Equatable {
        let activeDot: SessionDotState
        let status: String
        let statusBright: Bool
        let eyeState: SessionDotState
        let dotStates: [SessionDotState]
    }

    private var lastSnapshot: Snapshot?
    private var visibleDotCount = 0
    private var pressed = false
    private var hovering = false
    private var tracking: NSTrackingArea?
    private var refreshScheduled = false
    private var cancellables: Set<AnyCancellable> = []
    private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    var onHoverChanged: ((Bool) -> Void)?

    init(viewModel: IslandViewModel) {
        self.vm = viewModel
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false

        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.configureSingleLine(truncation: .byTruncatingTail)
        statusLabel.isEditable = false
        statusLabel.isSelectable = false

        addSubview(whisperView)
        addSubview(logoView)
        addSubview(statusLabel)
        addSubview(eyeView)
        for dot in dotViews {
            dot.isHidden = true
            addSubview(dot)
        }

        vm.objectWillChange
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isHidden else { return }
                self.syncNow()
            }
        }
        syncNow()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var isHidden: Bool {
        didSet {
            if oldValue && !isHidden {
                syncNow()
            } else if !oldValue && isHidden && hovering {
                hovering = false
                onHoverChanged?(false)
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            tracking = area
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil && hovering {
            hovering = false
            onHoverChanged?(false)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor, !hovering else { return }
        hovering = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard hovering else { return }
        hovering = false
        onHoverChanged?(false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let shouldFire = pressed && bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if shouldFire { vm.expand() }
    }

    private func scheduleRefresh() {
        guard !isHidden, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            guard !self.isHidden else { return }
            self.syncNow()
        }
    }

    func syncNow() {
        let dotsOn = UserDefaults.standard.object(forKey: SettingsKeys.pillSessionDotsEnabled) as? Bool ?? true
        let eyeState: SessionDotState = {
            let all = vm.chatSessions.map(\.dotState)
            for s in [SessionDotState.waiting, .running, .unreadDone] where all.contains(s) { return s }
            return .idle
        }()
        let dotStates: [SessionDotState]
        if dotsOn && vm.chatSessions.count > 1 {
            let sides = vm.chatSessions.filter { $0.role == .side && $0 !== vm.activeChat && !$0.isDormant }
            let bg = [vm.mainChat] + Array(sides.prefix(1))
            dotStates = bg.prefix(2).map(\.dotState)
        } else {
            dotStates = []
        }

        let snap = Snapshot(
            activeDot: vm.activeChat.dotState,
            status: vm.statusLabel,
            statusBright: vm.isBusy || vm.isReconfiguringAgent,
            eyeState: eyeState,
            dotStates: dotStates
        )
        guard snap != lastSnapshot else { return }
        let dotsCountChanged = visibleDotCount != dotStates.count
        lastSnapshot = snap
        visibleDotCount = dotStates.count

        logoView.state = snap.activeDot
        statusLabel.stringValue = snap.status
        statusLabel.textColor = NSColor.white.withAlphaComponent(snap.statusBright ? 0.9 : 0.6)
        eyeView.state = snap.eyeState

        for (i, dot) in dotViews.enumerated() {
            if i < dotStates.count {
                dot.isHidden = false
                dot.configure(state: dotStates[i], size: 4)
            } else {
                dot.isHidden = true
            }
        }
        if dotsCountChanged {
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        // 内收 4pt 避开底左连续圆角裁剪，使 8×8 静态微暗纹完整落在安全区内。
        whisperView.frame = NSRect(x: 4, y: 0, width: max(1, min(Layout.leftWing, w - 4)), height: h)
        logoView.frame = NSRect(x: 18, y: floor((h - 20) / 2), width: 20, height: 20)
        let labelX: CGFloat = 18 + 20 + 7
        let labelMaxW = max(0, Layout.leftWing - labelX)
        let labelH = statusLabel.fittedHeight
        statusLabel.frame = NSRect(x: labelX, y: floor((h - labelH) / 2), width: labelMaxW, height: labelH)

        let rightWingW = Layout.rightWing
        let rightWingX = w - 4 - rightWingW
        let eyeW: CGFloat = 26
        let eyeH: CGFloat = 16
        let eyeX = rightWingX + (rightWingW - eyeW) / 2

        if visibleDotCount > 0 {
            let dotSize: CGFloat = 4
            let gap: CGFloat = 2.5
            let totalH = eyeH + gap + dotSize
            let topY = (h - totalH) / 2
            eyeView.frame = NSRect(x: eyeX, y: topY, width: eyeW, height: eyeH)
            let dotsW = CGFloat(visibleDotCount) * dotSize + CGFloat(visibleDotCount - 1) * gap
            var dotX = rightWingX + (rightWingW - dotsW) / 2
            let dotY = topY + eyeH + gap
            for i in 0..<visibleDotCount {
                dotViews[i].frame = NSRect(x: dotX, y: dotY, width: dotSize, height: dotSize)
                dotX += dotSize + gap
            }
        } else {
            eyeView.frame = NSRect(x: eyeX, y: (h - eyeH) / 2, width: eyeW, height: eyeH)
        }
    }
}
