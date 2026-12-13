import AppKit
import SwiftUI

/// 设置页的下拉选择器:样子同系统的弹出按钮(当前值 + 上下箭头小方块),
/// 点开的列表在按钮下方隔一段弹出、带出现动画,下方放不下才朝上。
/// 系统的弹出按钮会把列表盖在按钮上、也改不了出现方式,所以设置页不用 `Picker` 的菜单样式。
struct DropdownPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    @State private var anchor = PillAnchorBox()
    @State private var hovering = false

    init(selection: Binding<Value>, options: [(value: Value, title: String)]) {
        _selection = selection
        self.options = options
    }

    private var title: String { options.first { $0.value == selection }?.title ?? "" }

    var body: some View {
        DropdownButton(anchor: anchor, hovering: $hovering, action: present) {
            Text(title).lineLimit(1)
        }
    }

    private func present() {
        guard let view = anchor.view else { return }
        let binding = $selection
        let items = options.map { option in
            DeskMenuItem.choice(option.title, checked: option.value == selection) { binding.wrappedValue = option.value }
        }
        DropdownMenu.present(items, from: view)
    }
}

/// 下拉选择器的按钮外观:内容 + 16×16 圆角框里的上下箭头。设置页的几种下拉(选值、选模型、填入提供商)共用。
///
/// 悬停时整块铺一层浅底、箭头框加亮。浅底画在布局之外(负内缩),控件尺寸不变,
/// 弹出位置与列表宽度仍按 `anchor` 量到的内容边界算。
struct DropdownButton<Label: View>: View {
    let anchor: PillAnchorBox
    @Binding var hovering: Bool
    let action: () -> Void
    @ViewBuilder var label: Label
    @Environment(\.isEnabled) private var isEnabled

    private var lit: Bool { hovering && isEnabled }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                label
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 16, height: 16)
                    // 图标自带的基线比文字高,不改的话整个控件的基线跟了图标,值会比左边说明低 2pt
                    .alignmentGuide(.firstTextBaseline) { $0.height - 3 }
            }
            // 同系统弹出按钮:值用文本色(比 .primary 亮),停用时转灰
            .foregroundStyle(isEnabled ? Color(nsColor: .textColor) : Color.secondary)
            .background(PillAnchorView(box: anchor))
            .contentShape(Rectangle())
        }
        // 悬停由调用方记(菜单收起后要按鼠标位置重算),样式只取按下;停用自己画,不再叠系统那层变暗
        .buttonStyle(PhaseButtonStyle(ownsDisabled: true) { [lit, isEnabled] label, phase in
            label
                // 箭头框垫在末尾 16×16 处
                .background(alignment: .trailing) {
                    RoundedRectangle(cornerRadius: 4.5)
                        .fill(Color.primary.opacity(!isEnabled ? 0.06 : phase.pressed ? 0.22 + ButtonInk.pressStep : lit ? 0.22 : 0.12))
                        .frame(width: 16, height: 16)
                }
                .background {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(phase.pressed ? 0.09 + ButtonInk.pressStep : lit ? 0.09 : 0))
                        .padding(.leading, -8)
                        .padding(.trailing, -4)
                        .padding(.vertical, -4)
                }
        })
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: lit)
    }
}

/// 设置行:左边说明、右边控件,控件与说明首行同一条基线(同系统 `Picker` 的行)。
/// `LabeledContent` 会把控件对到首行中线并多撑出一点行高,和旁边的原生行对不齐。
struct SettingRow<Label: View, Content: View>: View {
    @ViewBuilder var content: Content
    @ViewBuilder var label: Label

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            label
            Spacer(minLength: 0)
            content
        }
    }
}

/// 下拉选择器弹出的列表:自绘悬浮菜单,这里决定它弹在选择器的哪一侧。
@MainActor
enum DropdownMenu {
    enum Edge { case above, below }
    enum Alignment { case leading, trailing }

    /// 列表与选择器之间的空隙
    nonisolated static let gap: CGFloat = 6

    /// 优先弹在选择器下方、向右展开,放不下再换边(见 `FloatingMenu.frame`)。列表至少和选择器一样宽。
    static func present(_ items: [DeskMenuItem], from view: NSView) {
        guard let window = view.window else { return }
        let anchor = window.convertToScreen(view.convert(view.bounds, to: nil))
        FloatingMenu.present(items, anchor: anchor, host: window,
                             placement: FloatingMenu.Placement(minWidth: anchor.width))
    }

    nonisolated static func side(prefer: Edge, needed: CGFloat, above: CGFloat, below: CGFloat) -> Edge {
        let other: Edge = prefer == .above ? .below : .above
        let room = prefer == .above ? above : below
        let otherRoom = prefer == .above ? below : above
        if room >= needed { return prefer }
        if otherRoom >= needed { return other }
        return room >= otherRoom ? prefer : other
    }
}
