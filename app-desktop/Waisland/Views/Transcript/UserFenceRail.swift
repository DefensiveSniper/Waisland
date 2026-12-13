import AppKit
import Combine
import QuartzCore
import SwiftUI

/// 栅栏上的一条用户消息刻度：身份 + hover 预览文案；`reply` 是这一问之后第一段回答的开头(桌面版卡片用)。
struct UserFenceItem: Identifiable, Equatable {
    let id: UUID
    let preview: String
    var reply = ""
}

/// 展开岛会话区右侧的用户消息定位栅栏。
/// 高度取会话框的 2/3，等分十格、每条用户消息一格；超过十条时栅栏内可上下滑动，
/// 当前格随会话滚动自动居中。当前位置最长最亮，上下呈对称阶梯衰减；hover 左侧弹预览，点击跳转。
struct UserFenceRail: View {
    /// 岛:刻度靠右、左侧弹单行气泡。桌面:贴会话区左缘、刻度靠左,右侧弹卡片(问题 + 回答开头)。
    enum Style: Equatable { case island, desktop }

    let items: [UserFenceItem]
    var style: Style = .island
    /// 当前刻度的唯一观察点：跨界只触发本视图重算，不惊动会话区。
    @ObservedObject var state: FenceGeometryStore
    let onSelect: (UUID) -> Void
    @ObservedObject private var themeStore = ThemeStore.shared

    init(items: [UserFenceItem], style: Style = .island, state: FenceGeometryStore, onSelect: @escaping (UUID) -> Void) {
        self.items = items
        self.style = style
        self.state = state
        self.onSelect = onSelect
    }

    /// 栅栏一屏露出的格数。
    static let visibleTickCount = 10
    /// 栅栏高度占会话框高度的比例。
    private let heightRatio: CGFloat = 2.0 / 3.0
    private var railWidth: CGFloat { style == .desktop ? 30 : 18 }
    /// 桌面版每格固定 12pt,栅栏紧凑地居中在左缘
    private let desktopPitch: CGFloat = 12

    @State private var hoveredID: UUID?
    /// 离屏截图没有鼠标:设了就当作第几条刻度正被 hover
    static var snapshotHoverIndex: Int?

    private var activeHoverID: UUID? {
        hoveredID ?? Self.snapshotHoverIndex.flatMap { items.indices.contains($0) ? items[$0].id : nil }
    }

    var body: some View {
        GeometryReader { geo in
            let railHeight = style == .desktop
                ? min(desktopPitch * CGFloat(min(items.count, Self.visibleTickCount)), geo.size.height)
                : (geo.size.height * heightRatio).rounded()
            let pitch = style == .desktop ? desktopPitch : railHeight / CGFloat(Self.visibleTickCount)
            tickColumn(pitch: pitch)
                .frame(width: railWidth, height: railHeight)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: railWidth)
        // 预览画在滚动区之外：栅栏的 ScrollView 会裁掉越界的子视图。
        .overlayPreferenceValue(HoveredTickAnchorKey.self) { anchor in
            GeometryReader { geo in
                if let anchor, let item = items.first(where: { $0.id == activeHoverID }) {
                    let rect = geo[anchor]
                    if style == .desktop {
                        Color.clear
                            .frame(width: 0, height: 0)
                            .overlay(alignment: .leading) { previewCard(item) }
                            .position(x: rect.maxX + 4, y: rect.midY)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    } else {
                        Color.clear
                            .frame(width: 0, height: 0)
                            .overlay(alignment: .trailing) { previewTip(item.preview) }
                            .position(x: rect.minX - 2, y: rect.midY)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
            }
        }
        .animation(.easeOut(duration: 0.12), value: hoveredID)
        .padding(.trailing, style == .desktop ? 0 : 1)
        .zIndex(2)
    }

    /// 十条以内直接居中排开；更多时放进滚动区，当前格变化或窗口放出新消息时滚回居中。
    @ViewBuilder
    private func tickColumn(pitch: CGFloat) -> some View {
        let activeID = Self.validatedFallback(state.currentID, items: items)
        let currentIndex = items.firstIndex(where: { $0.id == activeID })
        let column = LazyVStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                tickRow(item: item, distance: stairDistance(index: index, currentIndex: currentIndex))
                    .frame(height: pitch)
            }
        }
        if items.count <= Self.visibleTickCount {
            column
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical) { column }
                    .scrollIndicators(.never)
                    .defaultScrollAnchor(.bottom)
                    .mask(edgeFade(pitch: pitch))
                    .onAppear { center(activeID, proxy: proxy) }
                    .onChange(of: RailFocus(activeID: activeID, firstID: items.first?.id)) { _, focus in
                        center(focus.activeID, proxy: proxy)
                    }
            }
        }
    }

    /// 当前格落在第 5 格（锚点 4/9 让格子对齐网格，一屏正好十个整格）。
    /// 推到下一轮再滚：窗口刚放出新消息时栅栏自身还没按新列表布局，当场滚会落在旧位置。
    private func center(_ id: UUID?, proxy: ScrollViewProxy) {
        guard let id else { return }
        let anchor = UnitPoint(x: 0.5, y: 4.0 / 9.0)
        DispatchQueue.main.async { proxy.scrollTo(id, anchor: anchor) }
    }

    /// 上下边缘半格渐隐：对齐时刻度本身不受影响，滚动中的半截格子柔和收进边缘。
    private func edgeFade(pitch: CGFloat) -> some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                .frame(height: pitch / 2)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: pitch / 2)
        }
    }

    /// 单条刻度：可点区域 + 右对齐横条；hover 时上报自身位置供栅栏外的预览定位。
    @ViewBuilder
    private func tickRow(item: UserFenceItem, distance: Int) -> some View {
        let isCurrent = distance == 0
        let isHovered = activeHoverID == item.id
        Button {
            state.currentID = item.id
            onSelect(item.id)
        } label: {
            let edge: Alignment = style == .desktop ? .leading : .trailing
            let themedSpec = themeStore.active.slot(.chatFenceRail)
                .flatMap { themeStore.isOrnamentActive(for: $0.requiredLevel) ? $0 : nil }
            let accentColor: Color? = isCurrent
                ? themedSpec.map {
                    ($0.colors?.first.flatMap(ThemeColor.init(hex:)) ?? themeStore.active.tokens.accent).swiftUIColor
                }
                : nil
            ZStack(alignment: edge) {
                Color.clear
                Capsule(style: .continuous)
                    .fill(accentColor ?? Color.white.opacity(tickOpacity(distance: distance, hovered: isHovered)))
                    .frame(width: tickWidth(distance: distance), height: isCurrent ? 2.5 : 2)
                    .shadow(color: accentColor?.opacity(0.55) ?? .clear, radius: accentColor == nil ? 0 : 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .anchorPreference(key: HoveredTickAnchorKey.self, value: .bounds) { isHovered ? $0 : nil }
        .onHover { hovering in
            hoveredID = hovering ? item.id : (hoveredID == item.id ? nil : hoveredID)
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .animation(.easeOut(duration: 0.14), value: isCurrent)
    }

    /// 预览气泡：单行截断，浮在刻度左侧。
    private func previewTip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: 220, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.black.opacity(0.92))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
            .fixedSize(horizontal: true, vertical: true)
    }

    /// 桌面版预览卡:问题一行加粗,下面是回答开头最多三行。
    private func previewCard(_ item: UserFenceItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.preview)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)
                .truncationMode(.tail)
            if !item.reply.isEmpty {
                Text(item.reply)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineSpacing(3)
                    .lineLimit(3)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 320, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(red: 0x26 / 255, green: 0x26 / 255, blue: 0x28 / 255))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    (themeStore.active.slot(.chatFenceRail).map { themeStore.isOrnamentActive(for: $0.requiredLevel) } == true)
                        ? themeStore.active.tokens.userBubbleBorder.swiftUIColor
                        : Color.white.opacity(0.1),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(0.45), radius: 16, y: 6)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 相对当前条的阶梯距离；无当前时全部视为远距离。
    private func stairDistance(index: Int, currentIndex: Int?) -> Int {
        guard let currentIndex else { return 4 }
        return abs(index - currentIndex)
    }

    /// 阶梯宽度:岛 current 14 · ±1 10 · ±2 7 · ±3 5 · 更远 4;桌面 current 24,其余短刻度。
    private func tickWidth(distance: Int) -> CGFloat {
        if style == .desktop {
            switch distance {
            case 0: return 24
            case 1: return 12
            case 2: return 10
            default: return 8
            }
        }
        switch distance {
        case 0: return 14
        case 1: return 10
        case 2: return 7
        case 3: return 5
        default: return 4
        }
    }

    /// 阶梯不透明度；hover 时提亮。
    private func tickOpacity(distance: Int, hovered: Bool) -> Double {
        if hovered { return 0.95 }
        switch distance {
        case 0: return 0.95
        case 1: return 0.75
        case 2: return 0.55
        case 3: return 0.40
        default: return 0.35
        }
    }

    /// 从用户消息生成 hover 预览文案（单行、截断前的完整短预览）。
    /// 只取前 256 字符参与空白折叠：预览最多 48 字符，避免每次列表重建都对全文做清洗。
    static func previewText(for message: ChatMessage) -> String {
        // 引用回复只看正文,引用的那段不进预览
        let text = ReplyQuote.split(message.text)?.body ?? message.text
        let collapsed = text.prefix(256)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if !collapsed.isEmpty {
            if collapsed.count <= 48 { return collapsed }
            let end = collapsed.index(collapsed.startIndex, offsetBy: 48)
            return String(collapsed[..<end]) + "…"
        }
        if !message.imagePaths.isEmpty { return "图片" }
        if !message.filePaths.isEmpty { return "附件" }
        return "（空消息）"
    }

    /// 回答开头:去掉 Markdown 记号、折叠空白,最多 160 字符。只看前 400 字符,列表重建时不清洗全文。
    static func replyPreview(for message: ChatMessage) -> String {
        var text = String(message.text.prefix(400))
        for mark in ["**", "__", "`", "#", "> "] { text = text.replacingOccurrences(of: mark, with: "") }
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > 160 else { return collapsed }
        return String(collapsed.prefix(160)) + "…"
    }

    /// 从会话消息列表提取栅栏数据源（仅用户消息，保持时间顺序）；每条带上它之后第一段非空回答的开头。
    static func items<Messages: Sequence>(from messages: Messages) -> [UserFenceItem]
        where Messages.Element == ChatMessage {
        var items: [UserFenceItem] = []
        for message in messages {
            if message.role == .user, message.compactionEvent == nil, message.memoryBoundary == nil {
                items.append(UserFenceItem(id: message.id, preview: previewText(for: message)))
            } else if message.role == .assistant, message.compactionEvent == nil, message.memoryBoundary == nil,
                      let last = items.indices.last, items[last].reply.isEmpty {
                items[last].reply = replyPreview(for: message)
            }
        }
        return items
    }
}

/// 栅栏需要重新居中的时机：当前格变化，或窗口往前放出新消息。
private struct RailFocus: Equatable {
    let activeID: UUID?
    let firstID: UUID?
}

/// 被 hover 的刻度在栅栏坐标中的位置；同一时刻至多一条。
private struct HoveredTickAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

// MARK: - 滚动驱动的当前位置

/// 会话滚动几何快照（内容坐标系）。
struct TranscriptScrollMetrics: Equatable {
    var offsetY: CGFloat = 0
    var containerHeight: CGFloat = 0
    var contentHeight: CGFloat = 0

    /// 视口焦点线在内容坐标中的 Y：会话框顶部下方一小段容差。
    /// 容差用于吸收「点击刻度跳转到顶部」后 minY 与 offset 的边界抖动。
    var focusY: CGFloat {
        offsetY + 12
    }

    /// 是否贴底（用于强制当前条落到最后一条用户消息）。
    var isNearBottom: Bool {
        guard containerHeight > 0, contentHeight > 0 else { return true }
        return offsetY + containerHeight >= contentHeight - 80
    }

    /// 真正到底(只留一两点误差):用户自己在滚时,只有滚回这里才重新贴底
    var isAtBottom: Bool {
        guard containerHeight > 0, contentHeight > 0 else { return true }
        return offsetY + containerHeight >= contentHeight - 2
    }
}

/// 栅栏几何与当前刻度的载体（引用类型，刻意绕开 @State/偏好树）。
///
/// 性能约束：滚动时 offset 与每条存活行的 minY 逐帧变化，若走 @State 或 PreferenceKey，
/// 每帧都会触发整个会话区 body 重算 + 偏好归并，滑动直接掉帧。
/// 因此 minYs/metrics 是普通存储属性（逐帧写入不发任何通知）；
/// 只有 currentID 是 @Published，且**仅由 UserFenceRail 观察**——
/// ResponseArea 用普通 @State 持有本对象而不订阅，快速滑动连续跨越消息边界时
/// 只重算小小的栅栏视图，会话区 body 一次都不动。
final class FenceGeometryStore: ObservableObject {
    /// 存活行实测顶边（内容坐标）；行被 LazyVStack 回收时须移除，维持「只用本帧存活样本」前提。
    var minYs: [UUID: CGFloat] = [:]
    var metrics = TranscriptScrollMetrics()
    /// 最近一次滚轮/触控板滚动(含惯性)的时刻,由会话区的滚轮监听写入
    var lastUserScroll: Date = .distantPast
    /// 用户正在滚(最近 0.6 秒内有滚动事件):这期间不自动贴底
    var userScrolling: Bool { Date().timeIntervalSince(lastUserScroll) < 0.6 }
    /// 当前刻度；只在跨越消息边界时变化。
    @Published var currentID: UUID?
}

extension UserFenceRail {
    /// 解析当前用户消息（scrollspy 语义）。
    ///
    /// 语义：当前刻度 = 顶边越过会话框顶部的**最后一条**用户消息；
    /// 阅读它的长回复期间（下一条顶边还没到顶）刻度保持不动。
    ///
    /// 实现约束：只用本帧实测的 minY 样本（LazyVStack 存活行），不缓存历史值——
    /// 快速滑动时懒加载行的实测高度会整体平移内容坐标系，旧缓存与新 offset 混用
    /// 会产生错序比较，正是刻度不规则跳动的根因。视口附近没有可判定样本时
    /// 维持 fallback（滞回），宁可不动也不乱跳。
    static func resolveCurrentID(
        items: [UserFenceItem],
        minYs: [UUID: CGFloat],
        metrics: TranscriptScrollMetrics,
        fallback: UUID?
    ) -> UUID? {
        guard !items.isEmpty else { return nil }
        if items.count == 1 { return items[0].id }

        // 不可滚动或贴底：固定最后一条。
        if metrics.contentHeight <= metrics.containerHeight + 1 || metrics.isNearBottom {
            return items.last?.id
        }

        let focusY = metrics.focusY
        var currentIndex: Int?
        var runningY = -CGFloat.greatestFiniteMagnitude
        for index in items.indices {
            guard let y = minYs[items[index].id] else { continue }
            // 同帧样本本应随序号递增；对布局中途的瞬时错序做钳制防御。
            runningY = max(runningY, y)
            if runningY <= focusY {
                currentIndex = index
            } else {
                // 钳制后单调不减：一旦越过焦点线，后续不可能再命中。
                break
            }
        }
        if let currentIndex { return items[currentIndex].id }

        // 没有任何样本越过顶部：若第一条已实测且在顶部之下，说明已滚到最前 → 第一条；
        // 否则（视口正处在长回复中段，锚点行未实例化）维持上一次的值。
        if minYs[items[0].id] != nil { return items[0].id }
        return validatedFallback(fallback, items: items)
    }

    /// 校验 fallback 是否仍在列表中。
    static func validatedFallback(_ fallback: UUID?, items: [UserFenceItem]) -> UUID? {
        guard let fallback else { return items.last?.id }
        return items.contains(where: { $0.id == fallback }) ? fallback : items.last?.id
    }
}

// MARK: - 纯 AppKit 定位栅栏(CALayer 刻度 + 原生悬停预览卡)

@MainActor
final class UserFenceRailNSView: FlippedNSView {
    private let style: UserFenceRail.Style
    private let scrollView = NSScrollView()
    private let trackView = FlippedNSView()
    private let fadeMask = CAGradientLayer()
    private var tickLayers: [CALayer] = []

    private var previewCardView: FencePreviewCardNSView?
    private var previewTipView: FencePreviewTipNSView?

    private var items: [UserFenceItem] = []
    private weak var observedState: FenceGeometryStore?
    private var stateCancellable: AnyCancellable?
    private var currentID: UUID?
    private var hoveredID: UUID?
    private var onSelect: ((UUID) -> Void)?
    private var tracking: NSTrackingArea?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    private static let desktopPitch: CGFloat = 12
    private static let heightRatio: CGFloat = 2.0 / 3.0
    var railWidth: CGFloat { style == .desktop ? 30 : 18 }

    init(style: UserFenceRail.Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false

        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.wantsLayer = true
        scrollView.documentView = trackView

        trackView.wantsLayer = true
        trackView.clipsToBounds = false

        fadeMask.colors = [
            NSColor.clear.cgColor,
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.clear.cgColor,
        ]
        fadeMask.startPoint = CGPoint(x: 0.5, y: 0)
        fadeMask.endPoint = CGPoint(x: 0.5, y: 1)

        addSubview(scrollView)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTickLayers() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard scrollView.frame.contains(local) else { return nil }
        return self
    }

    func configure(items: [UserFenceItem], state: FenceGeometryStore, onSelect: @escaping (UUID) -> Void) {
        let itemsChanged = self.items != items
        let firstChanged = self.items.first?.id != items.first?.id
        self.items = items
        self.onSelect = onSelect

        if observedState !== state {
            observedState = state
            currentID = state.currentID
            stateCancellable = state.$currentID
                .dropFirst()
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] next in
                    guard let self else { return }
                    self.currentID = next
                    self.updateTickLayers()
                    self.centerCurrentIfNeeded()
                }
        } else if currentID != state.currentID {
            currentID = state.currentID
        }

        if itemsChanged {
            rebuildTickLayers()
            needsLayout = true
            if firstChanged { centerCurrentIfNeeded() }
        } else {
            updateTickLayers()
            updatePreview()
        }
    }

    private var activeHoverID: UUID? {
        hoveredID ?? UserFenceRail.snapshotHoverIndex.flatMap { items.indices.contains($0) ? items[$0].id : nil }
    }

    private func railMetrics() -> (railHeight: CGFloat, pitch: CGFloat, railY: CGFloat) {
        let h = bounds.height
        let railHeight: CGFloat
        let pitch: CGFloat
        if style == .desktop {
            railHeight = min(Self.desktopPitch * CGFloat(min(items.count, UserFenceRail.visibleTickCount)), h)
            pitch = Self.desktopPitch
        } else {
            railHeight = (h * Self.heightRatio).rounded()
            pitch = railHeight / CGFloat(UserFenceRail.visibleTickCount)
        }
        let railY = floor((h - railHeight) / 2)
        return (railHeight, pitch, railY)
    }

    private func rebuildTickLayers() {
        tickLayers.forEach { $0.removeFromSuperlayer() }
        tickLayers = items.map { _ in
            let l = CALayer()
            l.cornerCurve = .continuous
            trackView.layer?.addSublayer(l)
            return l
        }
        updateTickLayers()
    }

    private func updateTickLayers() {
        let m = railMetrics()
        let activeID = UserFenceRail.validatedFallback(currentID, items: items)
        let currentIndex = items.firstIndex(where: { $0.id == activeID })
        let hoverID = activeHoverID
        let w = railWidth

        let store = ThemeStore.shared
        let fenceSpec = store.active.slot(.chatFenceRail)
            .flatMap { store.isOrnamentActive(for: $0.requiredLevel) ? $0 : nil }
        let activeTint = fenceSpec.map {
            ($0.colors?.first.flatMap(ThemeColor.init(hex:)) ?? store.active.tokens.accent).cgColor
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, layer) in tickLayers.enumerated() where i < items.count {
            let distance = currentIndex.map { abs(i - $0) } ?? 4
            let isCurrent = distance == 0
            let isHovered = items[i].id == hoverID
            let tickW = Self.tickWidth(style: style, distance: distance)
            let tickH: CGFloat = isCurrent ? 2.5 : 2.0
            let alpha = Self.tickOpacity(distance: distance, hovered: isHovered)
            let x: CGFloat = (style == .desktop) ? 0 : (w - tickW)
            let y = CGFloat(i) * m.pitch + (m.pitch - tickH) * 0.5
            layer.frame = CGRect(x: x, y: y, width: tickW, height: tickH)
            layer.cornerRadius = tickH * 0.5
            if isCurrent, let activeTint {
                layer.backgroundColor = activeTint
                layer.shadowColor = activeTint
                layer.shadowOpacity = 0.55
                layer.shadowRadius = 4
                layer.shadowOffset = .zero
            } else {
                layer.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
                layer.shadowOpacity = 0
                layer.shadowRadius = 0
            }
        }
        CATransaction.commit()
    }

    private func centerCurrentIfNeeded() {
        guard items.count > UserFenceRail.visibleTickCount else { return }
        let activeID = UserFenceRail.validatedFallback(currentID, items: items)
        guard let idx = items.firstIndex(where: { $0.id == activeID }) else { return }
        let m = railMetrics()
        let contentH = CGFloat(items.count) * m.pitch
        let maxY = max(0, contentH - m.railHeight)
        let targetY = (CGFloat(idx) + 0.5) * m.pitch - m.railHeight * (4.5 / 10.0)
        let clamped = max(0, min(targetY, maxY))
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    override func layout() {
        super.layout()
        let m = railMetrics()
        let x: CGFloat = 0
        scrollView.frame = NSRect(x: x, y: m.railY, width: railWidth, height: m.railHeight)
        let contentH = CGFloat(items.count) * m.pitch
        trackView.frame = NSRect(x: 0, y: 0, width: railWidth, height: max(m.railHeight, contentH))

        if items.count > UserFenceRail.visibleTickCount, m.railHeight > 1 {
            let edgeFrac = Double(min(0.45, (m.pitch * 0.5) / m.railHeight))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fadeMask.frame = scrollView.bounds
            fadeMask.locations = [0, NSNumber(value: edgeFrac), NSNumber(value: 1 - edgeFrac), 1]
            scrollView.layer?.mask = fadeMask
            CATransaction.commit()
        } else {
            scrollView.layer?.mask = nil
        }

        updateTickLayers()
        centerCurrentIfNeeded()
        updatePreview()
    }

    private func updatePreview() {
        guard let hoverID = activeHoverID,
              let idx = items.firstIndex(where: { $0.id == hoverID }) else {
            previewCardView?.isHidden = true
            previewTipView?.isHidden = true
            return
        }
        let item = items[idx]
        let m = railMetrics()
        let rowYInTrack = CGFloat(idx) * m.pitch + m.pitch * 0.5
        let visibleOffset = scrollView.contentView.bounds.origin.y
        let midY = m.railY + rowYInTrack - visibleOffset

        if style == .desktop {
            previewTipView?.isHidden = true
            let card = previewCardView ?? {
                let c = FencePreviewCardNSView()
                addSubview(c)
                previewCardView = c
                return c
            }()
            card.isHidden = false
            card.configure(item: item)
            let size = card.measureSize()
            card.frame = NSRect(x: railWidth + 4, y: round(midY - size.height * 0.5),
                                width: size.width, height: size.height)
        } else {
            previewCardView?.isHidden = true
            let tip = previewTipView ?? {
                let t = FencePreviewTipNSView()
                addSubview(t)
                previewTipView = t
                return t
            }()
            tip.isHidden = false
            tip.configure(text: item.preview)
            let size = tip.measureSize()
            tip.frame = NSRect(x: -2 - size.width, y: round(midY - size.height * 0.5),
                               width: size.width, height: size.height)
        }
    }

    // MARK: - Pointer & Wheel

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: scrollView.frame,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func itemIndex(at windowPoint: NSPoint) -> Int? {
        let local = convert(windowPoint, from: nil)
        guard scrollView.frame.contains(local) else { return nil }
        let m = railMetrics()
        guard m.pitch > 0 else { return nil }
        let yInTrack = (local.y - m.railY) + scrollView.contentView.bounds.origin.y
        let idx = Int(floor(yInTrack / m.pitch))
        return items.indices.contains(idx) ? idx : nil
    }

    override func mouseMoved(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        let next = itemIndex(at: event.locationInWindow).map { items[$0].id }
        if hoveredID != next {
            hoveredID = next
            updateTickLayers()
            updatePreview()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredID != nil {
            hoveredID = nil
            updateTickLayers()
            updatePreview()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let idx = itemIndex(at: event.locationInWindow) else { return }
        let id = items[idx].id
        observedState?.currentID = id
        currentID = id
        updateTickLayers()
        onSelect?(id)
    }

    override func scrollWheel(with event: NSEvent) {
        guard items.count > UserFenceRail.visibleTickCount else {
            nextResponder?.scrollWheel(with: event)
            return
        }
        scrollView.scrollWheel(with: event)
        updatePreview()
    }

    private static func tickWidth(style: UserFenceRail.Style, distance: Int) -> CGFloat {
        if style == .desktop {
            switch distance {
            case 0: return 24
            case 1: return 12
            case 2: return 10
            default: return 8
            }
        }
        switch distance {
        case 0: return 14
        case 1: return 10
        case 2: return 7
        case 3: return 5
        default: return 4
        }
    }

    private static func tickOpacity(distance: Int, hovered: Bool) -> CGFloat {
        if hovered { return 0.95 }
        switch distance {
        case 0: return 0.95
        case 1: return 0.75
        case 2: return 0.55
        case 3: return 0.40
        default: return 0.35
        }
    }
}

@MainActor
private final class FencePreviewCardNSView: FlippedNSView {
    private static let cardWidth: CGFloat = 320
    private let titleLabel = NSTextField(labelWithString: "")
    private let replyLabel = NSTextField(wrappingLabelWithString: "")
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor(srgbRed: 0x26 / 255, green: 0x26 / 255, blue: 0x28 / 255, alpha: 1).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.1).cgColor
        layer?.borderWidth = 1
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.45
        layer?.shadowRadius = 16
        layer?.shadowOffset = CGSize(width: 0, height: -6)

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        replyLabel.isEditable = false
        replyLabel.isSelectable = false
        replyLabel.drawsBackground = false
        replyLabel.isBezeled = false
        replyLabel.maximumNumberOfLines = 3
        replyLabel.lineBreakMode = .byWordWrapping
        replyLabel.cell?.wraps = true
        replyLabel.cell?.isScrollable = false
        replyLabel.cell?.truncatesLastVisibleLine = true

        addSubview(titleLabel)
        addSubview(replyLabel)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        let store = ThemeStore.shared
        let active = store.active.slot(.chatFenceRail)
            .map { store.isOrnamentActive(for: $0.requiredLevel) } ?? false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.borderColor = active
            ? store.active.tokens.userBubbleBorder.cgColor
            : NSColor.white.withAlphaComponent(0.1).cgColor
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(item: UserFenceItem) {
        titleLabel.stringValue = item.preview
        if item.reply.isEmpty {
            replyLabel.isHidden = true
        } else {
            replyLabel.isHidden = false
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 3
            para.lineBreakMode = .byWordWrapping
            replyLabel.attributedStringValue = NSAttributedString(string: item.reply, attributes: [
                .font: NSFont.systemFont(ofSize: 12.5),
                .foregroundColor: NSColor.white.withAlphaComponent(0.6),
                .paragraphStyle: para,
            ])
        }
        needsLayout = true
    }

    func measureSize() -> NSSize {
        let innerW = Self.cardWidth - 28
        let titleH = ceil(titleLabel.fittedHeight)
        var h: CGFloat = 12 + titleH + 12
        if !replyLabel.isHidden {
            let replyH = ceil(replyLabel.sizeThatFits(NSSize(width: innerW, height: .greatestFiniteMagnitude)).height)
            h += 6 + replyH
        }
        return NSSize(width: Self.cardWidth, height: h)
    }

    override func layout() {
        super.layout()
        let innerW = max(1, bounds.width - 28)
        let titleH = ceil(titleLabel.fittedHeight)
        titleLabel.frame = NSRect(x: 14, y: 12, width: innerW, height: titleH)
        if !replyLabel.isHidden {
            let replyH = ceil(replyLabel.sizeThatFits(NSSize(width: innerW, height: .greatestFiniteMagnitude)).height)
            replyLabel.frame = NSRect(x: 14, y: 12 + titleH + 6, width: innerW, height: replyH)
        }
    }
}

@MainActor
private final class FencePreviewTipNSView: FlippedNSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.92).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        layer?.borderWidth = 1
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.45
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        label.font = .systemFont(ofSize: 11)
        label.textColor = NSColor.white.withAlphaComponent(0.92)
        label.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(text: String) {
        label.stringValue = text
        needsLayout = true
    }

    func measureSize() -> NSSize {
        let textW = min(204, ceil(label.fittedWidth))
        let textH = ceil(label.fittedHeight)
        return NSSize(width: textW + 16, height: textH + 10)
    }

    override func layout() {
        super.layout()
        let textH = ceil(label.fittedHeight)
        label.frame = NSRect(x: 8, y: floor((bounds.height - textH) / 2), width: max(1, bounds.width - 16), height: textH)
    }
}
