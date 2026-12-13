import SwiftUI

/// 首页卡片的外框:标题行 + 可滚动的行列表。
private struct BoardPanel<Content: View>: View {
    let title: String
    var titleColor: Color = DeskInk.muted
    var tint: Color?
    /// 截图用(离场特效):不套滚动区,离屏渲染才画得出行
    var scrolls = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(titleColor)
                .frame(height: 28)
            if scrolls {
                // 滚动区左右各外扩 8pt、内容再缩回,行的圆角 hover 底不会被滚动区裁掉
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) { content() }
                        .padding(.horizontal, 8)
                }
                .padding(.horizontal, -8)
            } else {
                VStack(alignment: .leading, spacing: 0) { content() }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background((tint ?? .white).opacity(tint == nil ? 0.045 : 0.05),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(tint.map { $0.opacity(0.28) } ?? DeskInk.hairline))
    }
}

/// 面板里的小按钮;`prominent` 为橙底主按钮。悬停提亮一档,按下再深一点。
struct BoardButton: View {
    let title: String
    var prominent = false
    var tint: Color = WaiInk.waiting
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: prominent ? .semibold : .regular))
                .foregroundStyle(prominent ? DeskInk.onAccent : DeskInk.primary)
        }
        .buttonStyle(BoardButtonStyle(prominent: prominent, tint: tint))
    }
}

private struct BoardButtonStyle: ButtonStyle {
    let prominent: Bool
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        Face(label: configuration.label, pressed: configuration.isPressed, prominent: prominent, tint: tint)
    }

    private struct Face: View {
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        let prominent: Bool
        let tint: Color
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            label
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background {
                    shape.fill(prominent ? tint : Color.white.opacity(pressed ? 0.24 : hovering ? 0.17 : 0.1))
                    if prominent {
                        // 橙底:悬停叠一层白提亮,按下叠一层黑压暗
                        shape.fill(pressed ? Color.black.opacity(0.12) : Color.white.opacity(hovering ? 0.14 : 0))
                    }
                }
                .contentShape(shape)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}

// MARK: - 等你处理

struct NeedsYouPanel: View {
    /// 还在等你的条目(点过、正在离场的已由上层滤掉)
    let items: [NeedsYouItem]
    let router: HomeRouter
    @ObservedObject var wikiHeld: WikiHeldQueue
    /// 各行在主窗口里的位置(离场特效从这里起)
    @State private var rowFrames: [String: CGRect] = [:]
    @ObservedObject private var effects = HomeExitEffects.shared

    /// 投稿条目的离场方式:先放着、不收录碎成粒子,收录飞向主会话
    enum Exit { case dissolve, reject, absorb }

    /// 放进整页滚动区时的高度:标题加每行,超过五行在卡片里自己滚
    static func height(rows: Int) -> CGFloat { 34 + CGFloat(min(rows, 5)) * 32 }

    var body: some View {
        BoardPanel(title: "等你处理 \(items.count)", titleColor: WaiInk.waiting, tint: WaiInk.waiting) {
            ForEach(items) { item in
                NeedsYouRow(item: item, router: router, wikiHeld: wikiHeld,
                            onFrame: { rowFrames[item.id] = $0 }) { exit in
                    leave(item, exit)
                }
                // 离场画面交给特效层:点了先原位隐身,让位时直接撤掉,下面的弹性上移补位
                .opacity(effects.vanishing.contains(item.id) ? 0 : 1)
                .allowsHitTesting(!effects.vanishing.contains(item.id))
                .transition(.asymmetric(insertion: .opacity,
                                        removal: AnyTransition.opacity.animation(.linear(duration: 0.04))))
            }
        }
        // 最后一条走了,整张卡由特效层碎掉,原位只留空位
        .opacity(items.allSatisfy { effects.vanishing.contains($0.id) } ? 0 : 1)
        .onDesktopRootFrameChange {
            HomeExitEffects.shared.panelFrame = $0
        }
        .onReceive(HomeExitEffects.shared.requests) { request in
            guard let item = items.first(where: { $0.held?.id == request.heldID }) else { return }
            leave(item, request.absorb ? .absorb : .dissolve)
        }
    }

    /// 整张卡碎成粒子:最后一条处理完时用(`rows` 是卡上最后还显示着的条目)
    func dissolveWhole(rows: [NeedsYouItem]) {
        let frame = HomeExitEffects.shared.panelFrame
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        guard frame.width > 1,
              let image = HomeExitEffects.snapshot(face(title: "等你处理 \(rows.count)", rows: rows),
                                                   size: frame.size, scale: scale) else { return }
        HomeExitEffects.shared.dissolve(image, scale: scale, frame: frame, cell: 4)
    }

    /// 先截图、交给特效层,原位隐身,稍后再从列表里拿掉并真正执行。最后一条走了,整张卡跟着碎掉。
    private func leave(_ item: NeedsYouItem, _ exit: Exit) {
        guard let held = item.held, let rowFrame = rowFrames[item.id], !effects.vanishing.contains(item.id) else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        // 其余的都已在离场中,这一条就是最后一条
        let staying = items.filter { !effects.vanishing.contains($0.id) }
        let last = staying.count == 1
        let frame = effects.panelFrame
        if last { effects.panelTaken = true }
        switch exit {
        case .dissolve, .reject:
            if last {
                dissolveWhole(rows: staying)
            } else if let image = HomeExitEffects.snapshot(rowFace(item), size: rowFrame.size, scale: scale) {
                effects.dissolve(image, scale: scale, frame: rowFrame)
            }
            effects.vanish(item.id, heldID: held.id, approve: false, hold: HomeExitEffects.dissolveHold) {
                if exit == .reject { wikiHeld.reject(held.id) } else { wikiHeld.deferItem(held.id) }
            }
        case .absorb:
            // 抽出来的那一条带上卡片底色,飞起来才看得出是一张条子
            let strip = rowFrame.insetBy(dx: -8, dy: -1)
            if let image = HomeExitEffects.snapshot(stripFace(item), size: strip.size, scale: scale) {
                effects.absorb(image, scale: scale, frame: strip)
            }
            if last, let shell = HomeExitEffects.snapshot(face(title: "等你处理 \(staying.count)", rows: []),
                                                          size: frame.size, scale: scale) {
                effects.dissolve(shell, scale: scale, frame: frame, cell: 4)
            }
            effects.vanish(item.id, heldID: held.id, approve: true, hold: HomeExitEffects.absorbHold) {
                wikiHeld.approve(held.id)
            }
        }
    }

    private func rowFace(_ item: NeedsYouItem) -> some View {
        NeedsYouRow(item: item, router: router, wikiHeld: wikiHeld, onFrame: { _ in }) { _ in }
    }

    private func stripFace(_ item: NeedsYouItem) -> some View {
        rowFace(item)
            .padding(.horizontal, 8)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(nsColor: NSColor(srgbRed: 0.17, green: 0.15, blue: 0.12, alpha: 1))))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(WaiInk.waiting.opacity(0.45)))
    }

    /// 整张卡的样子(截图用,不套滚动区)
    private func face(title: String, rows: [NeedsYouItem]) -> some View {
        BoardPanel(title: title, titleColor: WaiInk.waiting, tint: WaiInk.waiting, scrolls: false) {
            ForEach(rows) { rowFace($0) }
        }
    }
}

private struct NeedsYouRow: View {
    let item: NeedsYouItem
    let router: HomeRouter
    @ObservedObject var wikiHeld: WikiHeldQueue
    /// 这一行在主窗口里的位置(离场特效从这里起)
    let onFrame: (CGRect) -> Void
    /// 投稿条目点了先放着 / 不收录 / 收录
    let onExit: (NeedsYouPanel.Exit) -> Void
    @State private var hovering = false
    @State private var pressed = false

    var body: some View {
        HStack(spacing: 8) {
            if item.kind == .external {
                HookSourceMark(source: item.external?.source, size: 14)
            }
            if let held = item.held {
                // 投稿行点开看正文(右侧预览区)
                Button { router.openHeld(held.id) } label: {
                    label
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressReportingStyle(pressed: $pressed))
                .waiTooltip("查看详情")
            } else {
                label
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            actions
        }
        .frame(height: 32)
        // 能点开的行(投稿)整行一层悬停底,右边的按钮也在这层底里;底色向两侧各伸 8pt,文字仍和标题对齐
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(item.held == nil ? .clear : pressed ? DeskInk.selection : hovering ? DeskInk.hover : .clear))
        .padding(.horizontal, -8)
        .onHover { hovering = $0 }
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1) }
        .onDesktopRootFrameChange { onFrame($0) }
    }

    private var label: some View {
        var text = Text(item.text).font(.system(size: 12.5))
        if let code = item.code, !code.isEmpty {
            text = text + Text(" ") + Text(code).font(.system(size: 11.5, design: .monospaced))
        }
        return text
            .foregroundStyle(DeskInk.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .waiTooltip(item.code.map { item.text + " " + $0 } ?? item.text)
    }

    @ViewBuilder private var actions: some View {
        switch item.kind {
        case .approval:
            if let card = item.approval {
                BoardButton(title: "拒绝") { router.center.resolveCard(card, approve: false) }
                BoardButton(title: "允许", prominent: true) { router.center.resolveCard(card, approve: true) }
            }
        case .question:
            if item.question != nil, let target = item.target {
                BoardButton(title: "去回答") { router.open(target) }
            }
        case .ticket:
            if let ticket = item.ticket {
                BoardButton(title: "打开工单") { router.openTicket(ticket) }
            }
        case .external:
            if let session = item.external {
                BoardButton(title: "去处理") { router.openExternal(session) }
            }
        case .held:
            if let held = item.held {
                if wikiHeld.approving.contains(held.id) {
                    ProgressView().controlSize(.small)
                } else if held.conflict == true {
                    BoardButton(title: "对比三份…") { router.navigation.presentSettings(.learned) }
                } else {
                    BoardButton(title: "先放着") { onExit(.dissolve) }
                    BoardButton(title: "不收录") { onExit(.reject) }
                    BoardButton(title: "收录") { onExit(.absorb) }
                }
            }
        }
    }
}

/// 只把按下状态报出去、自己不画任何东西的按钮样式:悬停底由外层整行来画。
private struct PressReportingStyle: ButtonStyle {
    @Binding var pressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, isPressed in pressed = isPressed }
    }
}

/// 面板里可点的一行:hover 同侧边栏会话行,按下再深一点。
struct BoardRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.deskRowHover(pressed: configuration.isPressed)
    }
}

/// 卡片里的一行:hover 铺一层圆角浅底,与侧边栏会话行同形同色;底色向两侧各伸 8pt,文字仍和标题对齐。
/// 行放在滚动区里时,滚动区要左右各外扩 8pt,不然圆角被裁成直角。
struct DeskRowHover: ViewModifier {
    var pressed = false
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(pressed ? DeskInk.selection : hovering ? DeskInk.hover : .clear))
            .padding(.horizontal, -8)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// 轻量可点击行:用纯 SwiftUI 绘制悬停底色与点击响应,不创建 AppKit Button 焦点环代理视图;滚动期间忽略新悬停避免逐帧状态重绘。
struct DeskTapRow: ViewModifier {
    let action: () -> Void
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovering ? DeskInk.hover : .clear))
            .padding(.horizontal, -8)
            .contentShape(Rectangle())
            .onHover { if !$0 || !HomeScrollActivity.isScrolling { hovering = $0 } }
            .onTapGesture(perform: action)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, action)
    }
}

extension View {
    func deskRowHover(pressed: Bool = false) -> some View {
        modifier(DeskRowHover(pressed: pressed))
    }

    func deskTapRow(action: @escaping () -> Void) -> some View {
        modifier(DeskTapRow(action: action))
    }
}
