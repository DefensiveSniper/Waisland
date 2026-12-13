import AppKit
import Combine
import QuartzCore
import SwiftUI

// 左侧面板的收起与展开:面板收成左上角包着红绿灯的胶囊,内容区补到窗口左缘。
// 动画全程按「面板展开」的宽度排版,只挪位置:展开先让出宽度再动,收起动完才还回宽度,
// 会话记录只重排一次(与右侧面板同一做法)。

/// 收展走到哪了。`progress` 0 展开、1 收起;`settled` 表示收起动画走完、宽度已还给内容区。
struct SidebarMotion: Equatable {
    var progress: CGFloat = 0
    var settled = false
    /// 全屏时系统收走红绿灯,胶囊只剩一个按钮
    var fullScreen = false
    /// 右侧面板放大着(跟着它自己的动画走)
    var panelExpanded = false

    static let collapseDuration = 0.34
    static let expandDuration = 0.38
    static let capsuleHeight: CGFloat = 34
    static let buttonSize: CGFloat = 30
    /// 按钮离面板右缘
    static let buttonInset: CGFloat = 6
    /// 最后一颗红绿灯与按钮的间距
    private static let buttonGap: CGFloat = 8
    /// 胶囊右缘与页面标题的间距
    private static let titleGap: CGFloat = 16

    static func capsuleWidth(fullScreen: Bool) -> CGFloat {
        guard !fullScreen else { return capsuleHeight }
        return DesktopSidebar.trafficRight - DesktopSidebar.margin + buttonGap + buttonSize + buttonInset
    }

    /// 收起后顶栏左边要空出这么宽,标题才不压在胶囊下面
    static func clearance(fullScreen: Bool) -> CGFloat {
        DesktopSidebar.margin + capsuleWidth(fullScreen: fullScreen) + titleGap
    }

    /// 页面左缘现在的位置:收起走完前一直按展开排
    var layoutLeading: CGFloat { settled ? 0 : DesktopSidebar.width }

    /// 底边先收,右缘后收,两段重叠;导航行在前半程淡出
    static func vertical(_ p: CGFloat) -> CGFloat { ease(segment(p, 0, 0.78)) }
    static func horizontal(_ p: CGFloat) -> CGFloat { ease(segment(p, 0.22, 1)) }
    static func fade(_ p: CGFloat) -> CGFloat { segment(p, 0.04, 0.5) }
    static func rounding(_ p: CGFloat) -> CGFloat { ease(segment(p, 0.5, 1)) }

    private static func segment(_ p: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
        min(1, max(0, (p - from) / (to - from)))
    }

    static func ease(_ t: CGFloat) -> CGFloat {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }
}

/// 右侧面板收展走到哪了。`progress` 0 展开、1 收起;`settled` 表示收起动画走完、宽度已还给页面。
struct RightPanelMotion: Equatable {
    var progress: CGFloat = 1
    var settled = true
    /// 本轮收展锁定住的面板宽,确保面板平移与页面补位共用同一距离
    var width: CGFloat = CGFloat(DesktopRightDock.defaultWidth)

    static let duration = 0.28

    /// 对称三次缓入缓出,与左侧面板水平收展同源
    static func eased(_ p: CGFloat) -> CGFloat {
        SidebarMotion.ease(min(1, max(0, p)))
    }

    /// 面板刚体水平平移量(向窗外右移为正)
    var slideOffset: CGFloat { settled ? 0 : width * Self.eased(progress) }
    /// 居中列向新中线的同步位移量
    var centerShift: CGFloat { settled ? 0 : (width / 2) * Self.eased(progress) }
    /// 顶栏与满宽页面向右缘延展的负边距
    var trailingBleed: CGFloat { settled ? 0 : -width * Self.eased(progress) }
}

/// 右侧面板这一刻有多宽、页面还露出多宽。
struct RightPanelSpan {
    /// 侧边栏收展的进度
    var progress: CGFloat
    /// 0 平时、1 放大
    var expansion: CGFloat
    /// 盖出去的那截还剩多少:1 全在,弹回时走到 0
    var lift: CGFloat
    /// 布局里占的宽
    let width: CGFloat
    /// 拖过页面最窄宽度后,盖在页面上的那截
    let overhang: CGFloat
    /// 侧边栏展开时要让出的那截:随展开退掉,不一下跳窄
    let spread: CGFloat
    let windowWidth: CGFloat

    /// 侧边栏右边(或窗口左缘起)的全部宽
    private var room: CGFloat { windowWidth - DesktopSidebar.width * (1 - SidebarMotion.horizontal(progress)) }

    var panel: CGFloat {
        let base = width + overhang * lift + spread * SidebarMotion.horizontal(progress)
        return base + (max(base, room) - base) * expansion
    }

    /// 页面露出来的宽
    var page: CGFloat { max(0, room - panel) }

    /// 页面变暗的程度:露出的宽从最窄宽度减到放大线,暗到 1
    var dimming: CGFloat {
        guard windowWidth > 0 else { return 0 }
        let full = DesktopRightDock.minContentWidth, snap = DesktopRightDock.maximizeBelow
        return min(1, max(0, (full - page) / (full - snap)))
    }
}

// MARK: - AppKit 驱动的共享状态（仅由尚未迁移的 SwiftUI 中心页叶子修饰器读取）

/// 由 `DesktopWindowContentView` 定时器单向写入，避免 SwiftUI `Animatable` 逐帧驱动外层容器。
@MainActor
final class DesktopShellMotionState: ObservableObject {
    @Published var sidebar = SidebarMotion()
    @Published var rightPanel = RightPanelMotion()
}

/// 隔离的 `NSHostingView` 相对主窗口根视图的偏移，供跨容器坐标系上报精确位置。
@MainActor
final class DesktopRootOriginStore: ObservableObject {
    @Published var origin: CGPoint

    init(_ origin: CGPoint = .zero) {
        self.origin = origin
    }
}

private struct DesktopShellMotionKey: EnvironmentKey {
    static let defaultValue: DesktopShellMotionState? = nil
}

private struct DesktopRootOriginStoreKey: EnvironmentKey {
    static let defaultValue: DesktopRootOriginStore? = nil
}

extension EnvironmentValues {
    var desktopShellMotion: DesktopShellMotionState? {
        get { self[DesktopShellMotionKey.self] }
        set { self[DesktopShellMotionKey.self] = newValue }
    }

    var desktopRootOriginStore: DesktopRootOriginStore? {
        get { self[DesktopRootOriginStoreKey.self] }
        set { self[DesktopRootOriginStoreKey.self] = newValue }
    }
}

// MARK: - 跨容器坐标上报（HomeExitEffects / DeskMenu）

private struct DesktopRootFrameObserver: ViewModifier {
    @ObservedObject var originStore: DesktopRootOriginStore
    let action: (CGRect) -> Void
    @State private var localFrame: CGRect = .zero
    @State private var measured = false

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(HomeExitEffects.space)) } action: { frame in
                localFrame = frame
                measured = true
                action(frame.offsetBy(dx: originStore.origin.x, dy: originStore.origin.y))
            }
            .onChange(of: originStore.origin) { _, origin in
                guard measured else { return }
                action(localFrame.offsetBy(dx: origin.x, dy: origin.y))
            }
    }
}

private struct DesktopRootFrameReader: ViewModifier {
    @Environment(\.desktopRootOriginStore) private var originStore
    let action: (CGRect) -> Void

    func body(content: Content) -> some View {
        if let originStore {
            content.modifier(DesktopRootFrameObserver(originStore: originStore, action: action))
        } else {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(HomeExitEffects.space)) } action: { action($0) }
        }
    }
}

extension View {
    /// 上报元素在主窗口坐标系（`HomeExitEffects.space`）下的位置，兼容独立 `NSHostingView`。
    func onDesktopRootFrameChange(_ action: @escaping (CGRect) -> Void) -> some View {
        modifier(DesktopRootFrameReader(action: action))
    }
}

// MARK: - 中心页叶子补位修饰器（供尚未迁移的 SwiftUI 页面与 AppKit 容器同帧联动）

private struct CenterShiftLeaf: ViewModifier {
    @ObservedObject var state: DesktopShellMotionState

    func body(content: Content) -> some View {
        let leftShift = state.sidebar.settled ? 0 : -(DesktopSidebar.width / 2) * SidebarMotion.horizontal(state.sidebar.progress)
        let rightShift = state.rightPanel.centerShift
        content.offset(x: leftShift + rightShift)
    }
}

private struct LeadingRailLeaf: ViewModifier {
    @ObservedObject var state: DesktopShellMotionState

    func body(content: Content) -> some View {
        // 贴左缘的轨道（如消息定位栅栏）：左面板收起跟到新左缘，右面板收展抵消父级居中偏移。
        let leftShift = state.sidebar.settled ? 0 : -(DesktopSidebar.width / 2) * SidebarMotion.horizontal(state.sidebar.progress)
        let rightShift = -state.rightPanel.centerShift
        content.offset(x: leftShift + rightShift)
    }
}

private struct EdgeFillLeaf: ViewModifier {
    @ObservedObject var state: DesktopShellMotionState

    func body(content: Content) -> some View {
        let leadingPad = state.sidebar.settled ? 0 : -DesktopSidebar.width * SidebarMotion.horizontal(state.sidebar.progress)
        let trailingPad = state.rightPanel.trailingBleed
        content
            .padding(.leading, leadingPad)
            .padding(.trailing, trailingPad)
    }
}

private struct HeaderLeadingLeaf: ViewModifier {
    @ObservedObject var state: DesktopShellMotionState
    let expanded: CGFloat

    func body(content: Content) -> some View {
        let collapsed = SidebarMotion.clearance(fullScreen: state.sidebar.fullScreen)
        let inset = expanded + (collapsed - expanded) * SidebarMotion.horizontal(state.sidebar.progress)
        content.padding(.leading, inset)
    }
}

private struct ShellMotionReader<Leaf: ViewModifier>: ViewModifier {
    @Environment(\.desktopShellMotion) private var state
    let make: (DesktopShellMotionState) -> Leaf

    func body(content: Content) -> some View {
        if let state {
            content.modifier(make(state))
        } else {
            content
        }
    }
}

extension View {
    /// 居中的内容:跟到左右面板收展后的新中线
    func sidebarCentered() -> some View {
        modifier(ShellMotionReader { CenterShiftLeaf(state: $0) })
    }

    /// 贴在会话区左缘的轨道:左面板收起时跟到新左缘,右面板收展时抵消父级中线偏移保持不动
    func sidebarLeadingRail() -> some View {
        modifier(ShellMotionReader { LeadingRailLeaf(state: $0) })
    }

    /// 撑满的内容:左缘跟左侧面板走,右缘跟右侧面板走
    func sidebarFill() -> some View {
        modifier(ShellMotionReader { EdgeFillLeaf(state: $0) })
    }

    /// 页面顶栏的左边距:收起后让开胶囊
    func sidebarHeaderLeading(_ expanded: CGFloat) -> some View {
        modifier(ShellMotionReader { HeaderLeadingLeaf(state: $0, expanded: expanded) })
    }
}

// MARK: - 原生 AppKit 侧边栏胶囊容器

/// 顶栏空白处原生拖拽视图：拖动窗口，双击按系统设置缩放或最小化。
final class WindowDragNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            WindowDragArea.titlebarDoubleClick(window)
        } else {
            window.performDrag(with: event)
        }
    }
}

/// 主窗口左侧面板原生容器：展开是满高圆角卡，收起是包着红绿灯的胶囊。
/// 内部常驻挂载 `DesktopSidebarNSView`，动画期间只改卡片几何、显隐与 `CALayer` 变换。
@MainActor
final class SidebarCapsuleNSView: FlippedNSView {
    private let sidebarView: DesktopSidebarNSView
    private let onToggle: () -> Void
    private let dragArea = WindowDragNSView()
    private let topEmblemView = ThemeSlotNSView(slotID: .sidebarCardChrome)
    private let toggleButton: WaiIconButton
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    private var progress: CGFloat = 0
    private var settled = false
    private var fullScreen = false
    private var collapsed = false
    private var emblemFits = false
    private var fullSize = CGSize(width: DesktopSidebar.width - DesktopSidebar.margin * 2, height: 600)

    init(sidebarView: DesktopSidebarNSView, onToggle: @escaping () -> Void) {
        self.sidebarView = sidebarView
        self.onToggle = onToggle
        self.toggleButton = WaiIconButton(symbol: "sidebar.left", help: "收起左侧面板 ⌘↑",
                                          pointSize: 15, weight: .medium, side: SidebarMotion.buttonSize)
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = DeskNSInk.sidebar.cgColor
        layer?.borderColor = DeskNSInk.hairline.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous

        toggleButton.action = { [weak self] in self?.onToggle() }
        toggleButton.setAccessibilityLabel("收起左侧面板")

        sidebarView.wantsLayer = true
        addSubview(sidebarView)
        addSubview(dragArea)
        addSubview(topEmblemView)
        addSubview(toggleButton)
        applyTheme()
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: ThemeStore.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let obs = themeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func applyTheme() {
        let theme = ThemeStore.shared.active
        layer?.borderColor = theme.isDefault ? DeskNSInk.hairline.cgColor : theme.tokens.sidebarBorder.cgColor
        topEmblemView.isHidden = theme.isDefault || !emblemFits
    }

    func apply(progress: CGFloat, settled: Bool, fullScreen: Bool, collapsed: Bool, windowHeight: CGFloat) {
        self.progress = progress
        self.settled = settled
        self.fullScreen = fullScreen
        self.collapsed = collapsed

        let margin = DesktopSidebar.margin
        let fullW = DesktopSidebar.width - margin * 2
        let fullH = max(SidebarMotion.capsuleHeight, windowHeight - margin * 2)
        self.fullSize = CGSize(width: fullW, height: fullH)

        let x = SidebarMotion.horizontal(progress)
        let up = SidebarMotion.vertical(progress)
        let round = SidebarMotion.rounding(progress)
        let fade = SidebarMotion.fade(progress)

        let cardW = mix(fullW, SidebarMotion.capsuleWidth(fullScreen: fullScreen), x)
        let cardH = mix(fullH, SidebarMotion.capsuleHeight, up)
        let cardFrame = NSRect(x: margin, y: margin, width: cardW, height: cardH)
        let cardCorner = mix(14, SidebarMotion.capsuleHeight / 2, round)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if frame != cardFrame {
            frame = cardFrame
        }
        layer?.cornerRadius = cardCorner
        // 连续圆角到了半高会在两端描出一截竖线，收成胶囊的后半程切为正圆弧。
        layer?.cornerCurve = round > 0 ? .circular : .continuous

        dragArea.frame = NSRect(x: 0, y: 0, width: cardW, height: min(cardH, 48))

        let trailing = mix(SidebarMotion.buttonInset, fullScreen ? 2 : SidebarMotion.buttonInset, x)
        let buttonTop = (SidebarMotion.capsuleHeight - SidebarMotion.buttonSize) / 2
        toggleButton.frame = NSRect(x: cardW - trailing - SidebarMotion.buttonSize, y: buttonTop,
                                    width: SidebarMotion.buttonSize, height: SidebarMotion.buttonSize)

        // 顶部红绿灯与折叠钮之间的空白带放迷你节日徽章，折叠前半程平滑淡出。
        let emblemLeft = fullScreen ? CGFloat(8) : max(8, DesktopSidebar.trafficRight - margin + 4)
        let emblemRight = max(emblemLeft, toggleButton.frame.minX - 6)
        let emblemW = emblemRight - emblemLeft
        emblemFits = !settled && emblemW >= 32
        if emblemFits {
            topEmblemView.frame = NSRect(x: emblemLeft, y: 0, width: emblemW, height: SidebarMotion.capsuleHeight)
            topEmblemView.alphaValue = 1 - fade
            topEmblemView.isHidden = ThemeStore.shared.active.isDefault
        } else {
            topEmblemView.alphaValue = 0
            topEmblemView.isHidden = true
        }
        toggleButton.cornerRadius = mix(7, SidebarMotion.buttonSize / 2, round)
        toggleButton.layer?.cornerCurve = round > 0 ? .circular : .continuous
        let help = collapsed ? "展开左侧面板 ⌘↓" : "收起左侧面板 ⌘↑"
        if toggleButton.helpText != help {
            toggleButton.helpText = help
            toggleButton.setAccessibilityLabel(collapsed ? "展开左侧面板" : "收起左侧面板")
        }

        // 收起落定后隐藏内部导航视图以停表与避焦，展开时直接复显不重建。
        if settled {
            if !sidebarView.isHidden {
                sidebarView.isHidden = true
            }
            sidebarView.setCollapsedReporting(true)
        } else {
            if sidebarView.isHidden {
                sidebarView.isHidden = false
            }
            let hostFrame = NSRect(x: cardW - fullW, y: 0, width: fullW, height: fullH)
            if sidebarView.frame != hostFrame {
                sidebarView.frame = hostFrame
            }
            let scale = 1 - 0.06 * up
            var transform = CATransform3DIdentity
            transform = CATransform3DTranslate(transform, fullW * (1 - scale), -14 * up, 0)
            transform = CATransform3DScale(transform, scale, scale, 1)
            sidebarView.layer?.transform = transform
            sidebarView.alphaValue = 1 - fade
            sidebarView.setCollapsedReporting(collapsed)
        }
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if toggleButton.frame.contains(local) {
            return toggleButton.hitTest(local) ?? toggleButton
        }
        if dragArea.frame.contains(local) {
            return dragArea
        }
        guard !collapsed, !sidebarView.isHidden else { return self }
        return sidebarView.hitTest(local) ?? self
    }

    private func mix(_ from: CGFloat, _ to: CGFloat, _ t: CGFloat) -> CGFloat {
        from + (to - from) * t
    }
}
