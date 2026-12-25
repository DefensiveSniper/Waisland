import AppKit
import SwiftUI

// 自绘的下拉菜单、确认框与右键入口。不用系统菜单与系统确认框,样子跟着桌面版走。

/// 菜单里的一项
struct DeskMenuItem: Identifiable {
    struct HoverAction {
        let icon: NSImage
        let title: String
        let action: () -> Void
    }

    var id = UUID()
    let title: String
    let icon: String
    /// 删除这类:平时红字,悬停红底
    var destructive = false
    /// 这一项上面画一条分隔线
    var separatorBefore = false
    /// 分组小标题:只显示,不能点
    var isHeader = false
    var hoverAction: HoverAction? = nil
    let action: () -> Void

    static func header(_ title: String, separatorBefore: Bool = false) -> DeskMenuItem {
        DeskMenuItem(title: title, icon: "", separatorBefore: separatorBefore, isHeader: true) {}
    }

    /// 单选列表的一项:选中的打勾,没选中的留出同样的位置
    static func choice(_ title: String, checked: Bool, separatorBefore: Bool = false,
                       action: @escaping () -> Void) -> DeskMenuItem {
        DeskMenuItem(title: title, icon: checked ? "checkmark" : "", separatorBefore: separatorBefore, action: action)
    }
}

/// 弹一个菜单:`anchor` 是「…」按钮(或右键那一点)在主窗口坐标系(`HomeExitEffects.space`)里的位置
struct DeskMenuRequest: Identifiable {
    /// 谁弹的(侧边栏行的键):那一行的「…」在菜单开着时保持按下的样子
    let id: String
    let anchor: CGRect
    let items: [DeskMenuItem]
    /// 先往哪边展开:只有左侧面板的菜单传 `.trailing`(向左)
    var align: DropdownMenu.Alignment = .leading
    /// 每次弹出各不相同:同一行连着右键两次也是两个菜单
    let token = UUID()
}

/// 主窗口菜单布局工具与离屏快照内联绘制开关。
@MainActor
enum DeskMenuLayer {
    /// 离屏截图没有真窗口可弹:菜单直接画在这一层
    static var drawsInline = false

    /// 与悬浮窗口同一套摆放;`anchor` 左上为原点,摆放按左下为原点算
    static func inlineFrame(_ menu: DeskMenuRequest, in size: CGSize) -> NSRect {
        let anchor = NSRect(x: menu.anchor.minX, y: size.height - menu.anchor.maxY,
                            width: menu.anchor.width, height: menu.anchor.height)
        let content = CGSize(width: DeskMenu.width(menu.items), height: DeskMenu.contentHeight(menu.items))
        return FloatingMenu.frame(contentSize: content, anchor: anchor, placement: FloatingMenu.Placement(align: menu.align),
                                  visible: NSRect(origin: .zero, size: size)).frame
    }
}

/// 自绘下拉菜单:深灰底、细描边、圆角 10;高亮蓝底白字,删除平时红字、高亮红底。
/// 这里只按状态画,指针和键盘由 `FloatingMenu` 接。
struct DeskMenu: View {
    let items: [DeskMenuItem]
    var highlighted: UUID? = nil
    var hovered: UUID? = nil
    /// 悬浮窗口定好的尺寸;不给就按内容
    var size: CGSize? = nil
    var scroll: CGFloat = 0
    var castsShadow = true

    static let width: CGFloat = 156
    static let maxWidth: CGFloat = 420
    static let rowHeight: CGFloat = 26
    static let hoverActionWidth: CGFloat = 30
    static let headerHeight: CGFloat = 24
    static let padding: CGFloat = 5
    static let separatorHeight: CGFloat = 11
    /// 行内:左右边距、图标位、图标与字的间距
    private static let rowChrome: CGFloat = 8 + 8 + 16 + 8

    /// 指针横坐标与绘制共用行内尺寸。键盘激活和未悬停的行只执行主动作。
    static func action(for item: DeskMenuItem, pointerX: CGFloat?, width: CGFloat) -> () -> Void {
        let right = width - padding
        if let pointerX, let extra = item.hoverAction, (right - hoverActionWidth..<right).contains(pointerX) {
            return extra.action
        }
        return item.action
    }

    /// 一项在内容里的上下边,从菜单顶边量起
    struct RowSpan {
        let item: DeskMenuItem
        let top: CGFloat
        let bottom: CGFloat
    }

    static func rowSpans(_ items: [DeskMenuItem]) -> [RowSpan] {
        var y = padding
        return items.map { item in
            if item.separatorBefore { y += separatorHeight }
            let height = item.isHeader ? headerHeight : rowHeight
            defer { y += height }
            return RowSpan(item: item, top: y, bottom: y + height)
        }
    }

    static func contentHeight(_ items: [DeskMenuItem]) -> CGFloat {
        (rowSpans(items).last?.bottom ?? padding) + padding
    }

    /// 按最长的一行定宽,不窄于 156,也不宽过 420(再长就省略)
    static func width(_ items: [DeskMenuItem], atLeast minimum: CGFloat = 0) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13)
        let text = items.map { ($0.title as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let needed = (text + padding * 2 + rowChrome).rounded(.up)
        return min(maxWidth, max(width, minimum, needed))
    }

    var body: some View {
        let content = Self.contentHeight(items)
        let width = size?.width ?? Self.width(items)
        let height = size?.height ?? content
        VStack(spacing: 0) {
            ForEach(items) { item in
                if item.separatorBefore {
                    Rectangle()
                        .fill(Color.white.opacity(0.12))
                        .frame(height: 0.5)
                        .padding(.horizontal, 6)
                        .frame(height: Self.separatorHeight)
                }
                DeskMenuRow(item: item, highlighted: item.id == highlighted, hovered: item.id == hovered)
            }
        }
        .padding(Self.padding)
        .frame(width: width, height: content, alignment: .top)
        .offset(y: -scroll)
        .frame(width: width, height: height, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DeskMenuInk.background))
        .overlay(alignment: .topTrailing) {
            if content > height { scrollThumb(content: content, height: height) }
        }
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(castsShadow ? 0.45 : 0), radius: 16, y: 8)
    }

    /// 列表放不下时右边一道细滚动条
    private func scrollThumb(content: CGFloat, height: CGFloat) -> some View {
        let track = height - 8
        let thumb = max(24, track * height / content)
        let progress = scroll / max(content - height, 1)
        return Capsule()
            .fill(Color.white.opacity(0.28))
            .frame(width: 3, height: thumb)
            .padding(.trailing, 2)
            .offset(y: 4 + (track - thumb) * progress)
    }
}

enum DeskMenuInk {
    static let background = Color(red: 0x2C / 255, green: 0x2C / 255, blue: 0x2C / 255)
    static let highlight = Color(red: 0x2F / 255, green: 0x6F / 255, blue: 0xD0 / 255)
    static let danger = Color(red: 0xFF / 255, green: 0x5F / 255, blue: 0x57 / 255)
    static let dangerFill = Color(red: 0xE5 / 255, green: 0x48 / 255, blue: 0x4D / 255)
}

private struct DeskMenuRow: View {
    let item: DeskMenuItem
    let highlighted: Bool
    let hovered: Bool

    var body: some View {
        if item.isHeader {
            Text(item.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.5))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: DeskMenu.headerHeight)
        } else {
            let extra = hovered ? item.hoverAction : nil
            HStack(spacing: 8) {
                // 空图标只占位:勾选类菜单里没选中的那几项与打勾的那项文字对齐
                Group {
                    if item.icon.isEmpty { Color.clear } else { Image(systemName: item.icon) }
                }
                .font(.system(size: 12.5, weight: .medium))
                .frame(width: 16)
                Text(item.title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(item.hoverAction == nil ? .tail : .middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 8)
            .padding(.trailing, extra == nil ? 8 : DeskMenu.hoverActionWidth)
            .frame(height: DeskMenu.rowHeight)
            .overlay(alignment: .trailing) {
                if let extra {
                    Image(nsImage: extra.icon)
                        .resizable().scaledToFit()
                        .frame(width: 18, height: 18)
                        .frame(width: DeskMenu.hoverActionWidth, height: DeskMenu.rowHeight)
                        .accessibilityLabel(extra.title)
                }
            }
            .foregroundStyle(highlighted ? Color.white : item.destructive ? DeskMenuInk.danger : Color.white.opacity(0.9))
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(highlighted ? (item.destructive ? DeskMenuInk.dangerFill : DeskMenuInk.highlight) : .clear))
        }
    }
}

// MARK: - 确认框

/// 自绘确认框(删除之类做了就回不去的事):在弹窗子窗口里正中弹出
struct ConfirmRequest: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmTitle: String
    var destructive = true
    /// 第三个按钮(「不保存」这类),排在「取消」左边
    var secondaryTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil
    /// 点「取消」、按 Esc 或点框外收起时
    var onCancel: (() -> Void)? = nil
    let action: () -> Void
}

struct DesktopConfirmOverlay: View {
    @ObservedObject var navigation: DesktopNavigation

    var body: some View {
        ZStack {
            if let request = navigation.confirm {
                ModalBackdrop { cancel() }
                    .transition(.opacity)
                ConfirmCard(request: request, onCancel: cancel, onSecondary: {
                    navigation.confirm = nil
                    request.secondaryAction?()
                }) {
                    navigation.confirm = nil
                    request.action()
                }
                .background(SettingsEscapeCatcher { cancel() })
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(.easeOut(duration: 0.14), value: navigation.confirm?.id)
    }

    private func cancel() {
        let request = navigation.confirm
        navigation.confirm = nil
        request?.onCancel?()
    }
}

private struct ConfirmCard: View {
    let request: ConfirmRequest
    let onCancel: () -> Void
    let onSecondary: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text(request.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.95))
            Text(request.message)
                .font(.system(size: 12))
                .foregroundStyle(Color.white.opacity(0.7))
                .lineSpacing(3)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .padding(.bottom, 16)
            HStack(spacing: 8) {
                if let secondary = request.secondaryTitle {
                    ConfirmButton(title: secondary, fill: Color.white.opacity(0.12), hoverFill: Color.white.opacity(0.18),
                                  action: onSecondary)
                }
                ConfirmButton(title: "取消", fill: Color.white.opacity(0.12), hoverFill: Color.white.opacity(0.18),
                              action: onCancel)
                ConfirmButton(title: request.confirmTitle,
                              fill: request.destructive ? DeskMenuInk.dangerFill : DeskMenuInk.highlight,
                              hoverFill: request.destructive ? DeskMenuInk.danger : WaiInk.running,
                              action: onConfirm)
            }
        }
        .padding(EdgeInsets(top: 18, leading: 18, bottom: 16, trailing: 18))
        .frame(width: 300)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(DeskMenuInk.background))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.55), radius: 30, y: 12)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

private struct ConfirmButton: View {
    let title: String
    let fill: Color
    let hoverFill: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(Color.white.opacity(0.95))
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovering ? hoverFill : fill))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - 右键

/// 盖在一行上的透明层:只接右键(左键与悬停照常落到下面),报出点在这一层里的位置(左上为原点)
struct RightClickCatcher: NSViewRepresentable {
    let onRightClick: (CGPoint) -> Void

    func makeNSView(context: Context) -> RightClickView {
        let view = RightClickView()
        view.onRightClick = onRightClick
        return view
    }

    func updateNSView(_ view: RightClickView, context: Context) {
        view.onRightClick = onRightClick
    }

    final class RightClickView: NSView {
        var onRightClick: (CGPoint) -> Void = { _ in }

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard Self.isResolvingContextMenu || NSApp.currentEvent?.type == .rightMouseDown else { return nil }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) {
            onRightClick(convert(event.locationInWindow, from: nil))
        }
    }
}
