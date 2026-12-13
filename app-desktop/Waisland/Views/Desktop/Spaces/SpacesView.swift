import AppKit
import SwiftUI

/// 主窗口的空间页:左边一列 45×45 的空间图标(四周留 10,悬停显示名称),右边是选中的空间本身(一个常驻的网页)。
/// 重新载入与「…」放在顶栏右侧,紧挨着右侧面板开关。
struct SpacesView: View {
    @ObservedObject var model: SpacesModel
    let navigation: DesktopNavigation
    let surface: SurfaceState

    /// 图标 45×45,四周与图标之间都留 10
    static let iconSize: CGFloat = 45
    static let railPadding: CGFloat = 10
    static let railWidth: CGFloat = iconSize + railPadding * 2

    var body: some View {
        VStack(spacing: 0) {
            HomeHeader(title: "空间", detail: model.loaded ? "\(model.spaces.count) 个" : "",
                       summary: summary, panel: navigation.rightPanel,
                       actions: model.selected.map { AnyView(SpaceHeaderActions(space: $0, model: model,
                                                                                navigation: navigation)) })
            HStack(spacing: 0) {
                SpaceRail(model: model, navigation: navigation)
                    .frame(width: Self.railWidth)
                Rectangle().fill(DeskInk.hairline).frame(width: 1)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .sidebarFill()
        }
        .onAppear { model.start() }
    }

    private var summary: String {
        guard let latest = model.spaces.map(\.updated).max() else { return "" }
        return "最近一次更新是\(WikiLibrary.dateText(latest))"
    }

    @ViewBuilder private var detail: some View {
        if let space = model.selected {
            ZStack(alignment: .bottom) {
                SpaceWebSlot(space: space, host: model.host)
                if let error = model.errors[space.id] {
                    SpaceErrorBar(message: error) { fix(space, error: error) }
                        .padding(12)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .animation(.easeOut(duration: 0.18), value: model.errors[space.id])
        } else if model.loaded {
            SpacesEmptyState()
        } else {
            Color.clear
        }
    }

    /// 「让 WAI 修」:空间编号、目录和报错原文作为一条用户消息发给主会话,并切过去
    private func fix(_ space: SpaceInfo, error: String) {
        let text = """
            空间「\(space.name)」的页面出错了，帮我修一下。
            空间编号：\(space.id)
            目录：\(space.folder.path)
            报错：
            \(error)
            """
        let center = surface.center
        center.sendBoardDispatch(.init(text: text))
        model.clearError(space.id)
        navigation.page = .session
        surface.switchTo(center.mainChat)
    }
}

/// 列表行与细栏「…」共用的菜单
@MainActor
private func spaceMenuItems(_ space: SpaceInfo, model: SpacesModel, navigation: DesktopNavigation) -> [DeskMenuItem] {
    [
        DeskMenuItem(title: "重新载入", icon: "arrow.clockwise") { [model] in model.reload(space.id) },
        DeskMenuItem(title: "在 Finder 中显示", icon: "folder") { [model] in model.reveal(space.id) },
        DeskMenuItem(title: "删除", icon: "trash", destructive: true, separatorBefore: true) { [model, navigation] in
            navigation.confirm = ConfirmRequest(
                title: "删除「\(space.name)」？",
                message: "空间文件夹会移到废纸篓，绑定它的定时任务也一起删掉。",
                confirmTitle: "删除") { model.delete(space.id) }
        },
    ]
}

// MARK: - 左栏

/// 一列空间图标:45×45,整列竖直居中,新建的排在下面;按住拖动换顺序(记在偏好里)。
/// 选中的描一圈蓝边;悬停在右边浮出名称;右键同顶栏「…」的菜单
private struct SpaceRail: View {
    @ObservedObject var model: SpacesModel
    let navigation: DesktopNavigation
    /// 正在拖的空间与它跟着指针挪了多少
    @State private var dragging: String?
    @State private var dragOffset: CGFloat = 0

    private static let step = SpacesView.iconSize + SpacesView.railPadding

    var body: some View {
        GeometryReader { geo in
            ScrollView(.vertical) {
                VStack(spacing: SpacesView.railPadding) {
                    ForEach(Array(model.spaces.enumerated()), id: \.element.id) { index, space in
                        SpaceRailIcon(space: space, selected: space.id == model.selectedID,
                                      lifted: dragging == space.id, labelHidden: dragging != nil) {
                            model.select(space.id)
                        }
                        .offset(y: offset(of: space.id, at: index))
                        .zIndex(dragging == space.id ? 1 : 0)
                        .animation(dragging == space.id ? nil : .easeOut(duration: 0.15), value: target)
                        .simultaneousGesture(reorder(space.id))
                        .deskContextMenu { spaceMenuItems(space, model: model, navigation: navigation) }
                    }
                }
                .padding(SpacesView.railPadding)
                .frame(minHeight: geo.size.height)   // 内容不满一屏时整列居中
            }
            .scrollIndicators(.never)
        }
    }

    private var draggedIndex: Int? {
        dragging.flatMap { id in model.spaces.firstIndex { $0.id == id } }
    }

    /// 拖到现在会落在第几个位置
    private var target: Int? {
        guard let from = draggedIndex else { return nil }
        let moved = Int((dragOffset / Self.step).rounded())
        return min(max(from + moved, 0), model.spaces.count - 1)
    }

    /// 被拖的跟着指针;它经过的那几个各让出一格
    private func offset(of id: String, at index: Int) -> CGFloat {
        guard let from = draggedIndex, let to = target else { return 0 }
        if id == dragging { return dragOffset }
        if from < to, index > from, index <= to { return -Self.step }
        if from > to, index >= to, index < from { return Self.step }
        return 0
    }

    private func reorder(_ id: String) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                if dragging == nil { dragging = id }
                guard dragging == id else { return }
                dragOffset = value.translation.height
            }
            .onEnded { _ in
                guard dragging == id else { return }
                let to = target
                withAnimation(.easeOut(duration: 0.18)) {
                    if let to { model.move(id, to: to) }
                    dragging = nil
                    dragOffset = 0
                }
            }
    }
}

private struct SpaceRailIcon: View {
    let space: SpaceInfo
    let selected: Bool
    /// 正被拖着:放大一点、带阴影
    var lifted = false
    /// 拖动时不浮名称
    var labelHidden = false
    let action: () -> Void
    @State private var hovering = false

    static let size = SpacesView.iconSize

    var body: some View {
        Button(action: action) {
            SpaceIcon(space: space, size: Self.size)
        }
        .buttonStyle(PhaseButtonStyle { label, phase in
            label
                .brightness(phase.pressed ? -0.08 : phase.hovering && !selected ? 0.06 : 0)
                .overlay(RoundedRectangle(cornerRadius: SpaceIcon.corner(Self.size), style: .continuous)
                    .strokeBorder(selected ? WaiInk.running : .clear, lineWidth: 2))
                .contentShape(Rectangle())
        })
        .scaleEffect(lifted ? 1.06 : 1)
        .shadow(color: .black.opacity(lifted ? 0.45 : 0), radius: 8, y: 3)
        .animation(.easeOut(duration: 0.12), value: lifted)
        .onHover { hovering = $0 }
        .background(SpaceNameAnchor(name: space.name, hovering: hovering && !labelHidden))
        .accessibilityLabel(space.name)
    }
}

/// WAI 设计的 icon.svg;没有时用 space.json 里的 SF Symbol 画一块圆角图标
struct SpaceIcon: View {
    let space: SpaceInfo
    let size: CGFloat

    static func corner(_ size: CGFloat) -> CGFloat { size * 0.24 }

    var body: some View {
        Group {
            if let image = SpaceIconCache.image(for: space) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            } else {
                Image(systemName: space.icon)
                    .font(.system(size: size * 0.44))
                    .foregroundStyle(DeskInk.primary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white.opacity(0.07))
                    .background(DeskInk.window)   // 不透明垫底:拖动时压住下面的图标
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: Self.corner(size), style: .continuous))
    }
}

@MainActor
enum SpaceIconCache {
    private static var images: [String: (data: Data, image: NSImage)] = [:]

    static func image(for space: SpaceInfo) -> NSImage? {
        guard let data = space.iconData else { return nil }
        if let hit = images[space.id], hit.data == data { return hit.image }
        guard let image = NSImage(data: data) else { return nil }
        images[space.id] = (data, image)
        return image
    }
}

/// 悬停时在图标右边浮出空间名称:画在一个跟着主窗口的小窗里,压得住右边的网页
private struct SpaceNameAnchor: NSViewRepresentable {
    let name: String
    let hovering: Bool

    final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> AnchorView { AnchorView() }

    func updateNSView(_ view: AnchorView, context: Context) {
        if hovering {
            SpaceNameLabel.show(name, beside: view)
        } else {
            SpaceNameLabel.hide(owner: view)
        }
    }

    static func dismantleNSView(_ view: AnchorView, coordinator: ()) {
        SpaceNameLabel.hide(owner: view)
    }
}

@MainActor
private enum SpaceNameLabel {
    private static var panel: NSPanel?
    private static var container: NSView?
    private static var field: NSTextField?
    private static weak var owner: NSView?

    static func show(_ name: String, beside view: NSView) {
        guard let window = view.window else { return }
        let (panel, container, field) = ensureViews()
        field.stringValue = name
        let textSize = field.fittingSize
        let width = ceil(textSize.width) + 20
        let height: CGFloat = 26
        let size = NSSize(width: width, height: height)
        container.frame = NSRect(origin: .zero, size: size)
        field.frame = NSRect(x: 10, y: floor((height - textSize.height) / 2),
                             width: ceil(textSize.width), height: ceil(textSize.height))
        let anchor = window.convertToScreen(view.convert(view.bounds, to: nil))
        let frame = NSRect(x: anchor.maxX + 8, y: anchor.midY - size.height / 2, width: size.width, height: size.height)
        panel.setFrame(frame, display: true)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
        owner = view
    }

    static func hide(owner view: NSView) {
        guard owner === view, let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        owner = nil
    }

    private static func ensureViews() -> (NSPanel, NSView, NSTextField) {
        if let panel, let container, let field { return (panel, container, field) }
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
                            defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)

        let container = NSView(frame: .zero)
        container.wantsLayer = true
        container.layer?.cornerRadius = 7
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        container.layer?.backgroundColor = NSColor(srgbRed: 0x2C / 255, green: 0x2C / 255, blue: 0x2E / 255, alpha: 1).cgColor
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.1).cgColor

        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 12.5, weight: .medium)
        field.textColor = NSColor.white.withAlphaComponent(0.92)
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        container.addSubview(field)
        panel.contentView = container

        Self.panel = panel
        Self.container = container
        Self.field = field
        return (panel, container, field)
    }
}

// MARK: - 顶栏

/// 顶栏右侧的重新载入与「…」,样子同右侧面板开关
private struct SpaceHeaderActions: View {
    let space: SpaceInfo
    @ObservedObject var model: SpacesModel
    let navigation: DesktopNavigation
    @State private var menuFrame: CGRect = .zero

    private var menuID: String { "space-bar-" + space.id }

    var body: some View {
        HStack(spacing: 2) {
            DeskIconButton(system: "arrow.clockwise", help: "刷新", size: 30, glyph: 15) {
                model.reload(space.id)
            }
            .accessibilityLabel("刷新")
            DeskIconButton(system: "ellipsis", help: "更多", size: 30, glyph: 15) {
                navigation.rowMenu = DeskMenuRequest(id: menuID, anchor: menuFrame,
                                                     items: spaceMenuItems(space, model: model, navigation: navigation))
            }
            .onDesktopRootFrameChange { menuFrame = $0 }
            .accessibilityLabel("更多")
        }
    }
}

/// 页面脚本报错:网页底部浮一条,露出第一条报错原文
private struct SpaceErrorBar: View {
    let message: String
    let onFix: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 14))
                .foregroundStyle(WaiInk.waiting)
            VStack(alignment: .leading, spacing: 2) {
                Text("这个空间的页面出错了")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(DeskInk.primary)
                Text(message.split(separator: "\n").first.map(String.init) ?? message)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.5))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button(action: onFix) {
                Text("让 WAI 修").font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(PhaseButtonStyle { label, phase in
                label
                    .foregroundStyle(DeskInk.onAccent)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(WaiInk.waiting.opacity(phase.pressed ? 0.8 : phase.hovering ? 0.92 : 1)))
                    .contentShape(Rectangle())
            })
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color(red: 0x2C / 255, green: 0x2C / 255, blue: 0x2E / 255)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.white.opacity(0.1)))
        .frame(maxWidth: 560)
    }
}

private struct SpacesEmptyState: View {
    @ObservedObject private var themeStore = ThemeStore.shared

    var body: some View {
        let theme = themeStore.active
        ZStack {
            if !theme.isDefault {
                ThemeSlotSwiftUIView(slotID: .wikiAndSpacesEmptyAndCss)
                    .allowsHitTesting(false)
            }
            VStack(spacing: 10) {
                Image(systemName: SpaceLibrary.defaultIcon)
                    .font(.system(size: 26))
                    .foregroundStyle(theme.isDefault ? DeskInk.secondary : theme.tokens.accent.withAlpha(0.78).swiftUIColor)
                Text("还没有空间")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(DeskInk.primary)
                Text("在会话里让 WAI 做一个，比如：做一个每天早上更新的科技新闻看板。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(DeskInk.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 把常驻的空间网页挂进这里;换空间或离开空间页时,原来那个停回常驻层,不卸载
private struct SpaceWebSlot: NSViewRepresentable {
    let space: SpaceInfo
    let host: SpaceWebHost

    final class Slot: NSView {
        weak var web: SpaceWebView?
        weak var host: SpaceWebHost?
    }

    func makeNSView(context: Context) -> Slot {
        let slot = Slot()
        slot.host = host
        return slot
    }

    func updateNSView(_ slot: Slot, context: Context) {
        let web = host.view(for: space)
        guard slot.web !== web else { return }
        if let old = slot.web { host.park(old) }
        web.removeFromSuperview()
        web.frame = slot.bounds
        slot.addSubview(web)
        slot.web = web
    }

    static func dismantleNSView(_ slot: Slot, coordinator: ()) {
        if let web = slot.web { slot.host?.park(web) }
    }
}
