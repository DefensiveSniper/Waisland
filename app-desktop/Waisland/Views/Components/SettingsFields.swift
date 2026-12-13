import SwiftUI

// MARK: - 设置窗口的输入框
//
// 按用途分几种,共用一套外观:圆角 7、正文 13pt、只有一层框(输入框一律 `.plain`,
// 外观全由 `FieldChrome` 画,不再叠系统的圆角框)。四种状态:
// 静止是深底细边;悬停细边变亮;聚焦是 1pt 强调色边加一圈淡光晕;出错把强调色换成红色。
//
// - 行内值 `InlineField`:已经有值、偶尔才改的(提供商名称与地址、向量模型、网络代理)。
//   值放在行右侧固定宽的一栏里;平时靠右、输入时靠左,聚焦失焦时文字平移过去。
//   给了候选就是能自己输入的下拉。
// - 密钥 `SecretField`:Key。平时显示掩码和「更换/填写」,点开后输入框从按钮处向左展开,
//   按钮换成「取消」「保存」。输入直接写进调用方的草稿,「保存」只是收起,落库仍靠所在分区的保存。
// - 框式 `BoxField`、`BoxSecretField`:从头填写的(添加提供商向导、主会话目标、手动添加模型、任务标题)。
// - 标签 `TokenField`:逗号分隔的名单,每项显示成一个小标签。
// - 时间 `ClockField`(时:分两段,方向键增减)、数字 `NumberField`(每隔几分钟)。
// - 搜索 `SearchField`。
// - 多行 `MultilineField`:跟着内容长高。
// - 原地改名:改名输入框挂 `.inlineEditChrome(focused:)`。

enum FieldInk {
    static let radius: CGFloat = 7
    static let font = Font.system(size: 13)
    static let monoFont = Font.system(size: 12, design: .monospaced)
    static let fill = Color.black.opacity(0.22)
    static let focusFill = Color.black.opacity(0.32)
    static let hoverFill = Color.white.opacity(0.055)
    static let stroke = Color.white.opacity(0.13)
    static let hoverStroke = Color.white.opacity(0.26)
    static let error = Color(red: 1, green: 0.27, blue: 0.23)
    /// 状态切换(悬停、聚焦、出错)
    static let state = Animation.easeOut(duration: 0.16)
    /// 密钥输入框展开与收起:起步慢、收尾稳
    static let unfold = Animation.timingCurve(0.45, 0, 0.2, 1, duration: 0.38)
}

enum FieldCheck {
    /// 地址没以 http:// 或 https:// 开头时的提示;还在敲协议头的半截(「htt」)不算错。只提示,不拦保存。
    static func url(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty else { return nil }
        if t.hasPrefix("http://") || t.hasPrefix("https://") { return nil }
        if "https://".hasPrefix(t) || "http://".hasPrefix(t) { return nil }
        return "地址要以 http:// 或 https:// 开头。"
    }
}

// MARK: - 外观

private struct FieldForceFocusKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// 离屏图用:把输入框画成聚焦的样子(离屏窗口拿不到真实焦点)
    var fieldForceFocus: Bool {
        get { self[FieldForceFocusKey.self] }
        set { self[FieldForceFocusKey.self] = newValue }
    }
}

/// 输入框的那一层框。`inline` 平时没有底和边,悬停只浮出浅底;`box` 平时就是深底细边。
struct FieldChrome: ViewModifier {
    enum Kind { case box, inline }
    let kind: Kind
    let focused: Bool
    var hovered = false
    var invalid = false
    @Environment(\.fieldForceFocus) private var forceFocus

    func body(content: Content) -> some View {
        let focus = focused || forceFocus
        let shape = RoundedRectangle(cornerRadius: FieldInk.radius, style: .continuous)
        let ring: Color = invalid ? FieldInk.error : .accentColor
        let lit = invalid || focus
        content
            .background(shape.fill(fill(focus)))
            .overlay(shape.strokeBorder(lit ? ring : edge, lineWidth: lit ? 1 : 0.5))
            .overlay(shape.inset(by: -1.5).stroke(ring.opacity(lit ? 0.26 : 0), lineWidth: 3))
            .animation(FieldInk.state, value: focus)
            .animation(FieldInk.state, value: hovered)
            .animation(FieldInk.state, value: invalid)
    }

    private func fill(_ focus: Bool) -> Color {
        if focus { return FieldInk.focusFill }
        switch kind {
        case .box: return FieldInk.fill
        case .inline: return hovered ? FieldInk.hoverFill : .clear
        }
    }

    private var edge: Color {
        switch kind {
        case .box: return hovered ? FieldInk.hoverStroke : FieldInk.stroke
        case .inline: return .clear
        }
    }
}

extension View {
    /// 原地改名的输入框:文字位置不动,四周浮出聚焦框
    func inlineEditChrome(focused: Bool) -> some View {
        self.textFieldStyle(.plain)
            .focusEffectDisabled()
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .modifier(FieldChrome(kind: .inline, focused: focused))
            .padding(.horizontal, -6)
    }
}

/// 框里那一行字:系统输入框去掉自己的框和聚焦环
struct PlainInput: View {
    @Binding var text: String
    var prompt: String
    var secure = false
    var alignment: TextAlignment = .leading
    var monospaced = false
    var focus: FocusState<Bool>.Binding
    var onSubmit: () -> Void = {}
    /// 字由别处代画时(行内值聚焦前后文字在挪动),输入框自己的字和占位字都透明
    var hidesText = false

    var body: some View {
        Group {
            // 代画期间不传 prompt，避免 macOS 忽略透明前景色导致占位字双层重影
            if secure {
                SecureField("", text: $text, prompt: hidesText ? nil : Text(prompt).foregroundStyle(.tertiary))
            } else {
                TextField("", text: $text, prompt: hidesText ? nil : Text(prompt).foregroundStyle(.tertiary))
            }
        }
        .foregroundStyle(hidesText ? Color.clear : Color.primary)
        .textFieldStyle(.plain)
        .labelsHidden()
        .font(monospaced ? FieldInk.monoFont : FieldInk.font)
        .multilineTextAlignment(alignment)
        .focused(focus)
        .focusEffectDisabled()
        .onSubmit(onSubmit)
    }
}

/// 出错时左右抖一下
private struct Shake: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 4 * sin(amount * .pi * 4), y: 0))
    }
}

/// 输入框旁的小按钮:灰底,`prominent` 时强调色底白字;两种之间渐变,换文字不跳
struct FieldButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        PhaseButtonStyle { [prominent] label, phase in
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            label
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .padding(.horizontal, 10)
                .frame(height: 22)
                .background {
                    if prominent {
                        shape.fill(Color.accentColor)
                            .overlay(shape.fill(phase.hovering && !phase.pressed ? ButtonInk.solidHover : .clear))
                    } else {
                        shape.fill(Color.white.opacity(phase.pressed ? 0.17 : phase.hovering ? 0.14 : 0.1))
                    }
                }
                .opacity(phase.pressed && prominent ? 0.85 : 1)
                .scaleEffect(phase.pressed ? 0.96 : 1)
                .contentShape(Rectangle())
                .animation(.easeOut(duration: 0.12), value: phase.pressed)
                .animation(.easeOut(duration: 0.12), value: phase.hovering)
                .animation(FieldInk.state, value: prominent)
        }
        .makeBody(configuration: configuration)
    }
}

// MARK: - 行内值

/// 「获取模型」这类拉到的候选,按组列在行内值的下拉菜单里
struct FieldSuggestions {
    var title: String?
    var items: [String]
}

/// 表单里的一行:左边标题,右侧一栏是值。平时看着就是一行字,悬停浮出浅底,点进去才出框。
/// - 文字位置分平时与聚焦两种(`restAlignment`、`editAlignment`),默认平时靠右、输入时靠左;
///   两者不同时,聚焦和失焦的那一下文字平移过去。
/// - 给了 `suggestions` 就是可以自己输入的下拉:框右边多一个上下箭头,点开从候选里挑,也能直接改字。
/// - `error` 非空时框变红,行下面滑出这句说明。
struct InlineField<Accessory: View>: View {
    let title: String
    var caption: String?
    @Binding var text: String
    var prompt: String
    var error: String?
    var restAlignment: TextAlignment
    var editAlignment: TextAlignment
    var suggestions: [FieldSuggestions]
    @ViewBuilder var accessory: Accessory

    @FocusState private var focused: Bool
    @State private var hovered = false
    /// 代画的文字此刻在聚焦那一侧
    @State private var atEditSide = false
    /// 文字已经交还给输入框自己画
    @State private var handedOver = false
    @State private var anchor = PillAnchorBox()

    init(_ title: String, caption: String? = nil, text: Binding<String>, prompt: String = "",
         error: String? = nil, restAlignment: TextAlignment = .trailing, editAlignment: TextAlignment = .leading,
         suggestions: [FieldSuggestions] = [], @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.caption = caption
        self._text = text
        self.prompt = prompt
        self.error = error
        self.restAlignment = restAlignment
        self.editAlignment = editAlignment
        self.suggestions = suggestions
        self.accessory = accessory()
    }

    /// 平时与聚焦的文字位置不同,要代画文字来做平移
    private var moves: Bool { restAlignment != editAlignment }
    private var hasSuggestions: Bool { suggestions.contains { !$0.items.isEmpty } }
    private static var shift: Animation { .smooth(duration: 0.28) }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack(spacing: 12) {
                SettingLabel(title: title, caption: caption)
                    .layoutPriority(1)
                Spacer(minLength: 12)
                field
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(PillAnchorView(box: anchor))
                    .frame(minWidth: 160, idealWidth: 300, maxWidth: 300)
                    .modifier(FieldChrome(kind: .inline, focused: focused, hovered: hovered, invalid: error != nil))
                    .onHover { hovered = $0 }
                    .simultaneousGesture(TapGesture().onEnded { focused = true })
                    // 没有右侧附件时,值的右缘和别的行的控件对齐
                    .padding(.trailing, Accessory.self == EmptyView.self ? -8 : 0)
                accessory
            }
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(FieldInk.error)
                    .padding(.top, 6)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.22), value: error)
        .onChange(of: focused) { _, now in shiftText(now) }
    }

    private var field: some View {
        HStack(spacing: 6) {
            ZStack {
                PlainInput(text: $text, prompt: prompt, alignment: moves ? editAlignment : restAlignment,
                           focus: $focused, hidesText: moves && !handedOver)
                if moves {
                    Text(text.isEmpty ? prompt : text)
                        .font(FieldInk.font)
                        .foregroundStyle(text.isEmpty ? .tertiary : .primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: Self.frameAlignment(atEditSide ? editAlignment : restAlignment))
                        .opacity(handedOver ? 0 : 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            if hasSuggestions {
                Button(action: presentSuggestions) {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .animation(.easeOut(duration: 0.2), value: hasSuggestions)
    }

    /// 聚焦:代画的文字先平移到输入那一侧,到了再交给输入框;失焦:立刻收回代画,再平移回平时那一侧。
    private func shiftText(_ now: Bool) {
        guard moves else { return }
        if now {
            withAnimation(Self.shift) {
                atEditSide = true
            } completion: {
                if focused { handedOver = true }
            }
        } else {
            handedOver = false
            withAnimation(Self.shift) { atEditSide = false }
        }
    }

    private static func frameAlignment(_ a: TextAlignment) -> Alignment {
        switch a {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private func presentSuggestions() {
        guard let view = anchor.view else { return }
        var items: [DeskMenuItem] = []
        for group in suggestions where !group.items.isEmpty {
            let startsGroup = !items.isEmpty
            if let t = group.title { items.append(.header(t, separatorBefore: startsGroup)) }
            for (index, item) in group.items.enumerated() {
                items.append(.choice(item, checked: item == text,
                                     separatorBefore: startsGroup && group.title == nil && index == 0) { text = item })
            }
        }
        DropdownMenu.present(items, from: view)
    }
}

extension InlineField where Accessory == EmptyView {
    init(_ title: String, caption: String? = nil, text: Binding<String>, prompt: String = "", error: String? = nil,
         restAlignment: TextAlignment = .trailing, editAlignment: TextAlignment = .leading,
         suggestions: [FieldSuggestions] = []) {
        self.init(title, caption: caption, text: text, prompt: prompt, error: error, restAlignment: restAlignment,
                  editAlignment: editAlignment, suggestions: suggestions) { EmptyView() }
    }
}

// MARK: - 框式

/// 始终可见的输入框
struct BoxField: View {
    @Binding var text: String
    var prompt = ""
    var invalid = false
    var monospaced = false
    var onSubmit: () -> Void = {}

    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        PlainInput(text: $text, prompt: prompt, monospaced: monospaced, focus: $focused, onSubmit: onSubmit)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .modifier(FieldChrome(kind: .box, focused: focused, hovered: hovered, invalid: invalid))
            .onHover { hovered = $0 }
            .simultaneousGesture(TapGesture().onEnded { focused = true })
    }
}

/// 输 Key 的框:显示/隐藏的眼睛放在框里
struct BoxSecretField: View {
    @Binding var text: String
    var prompt = "粘贴 API Key"
    var invalid = false
    var onSubmit: () -> Void = {}
    var onCancel: (() -> Void)?
    /// 由外面控制焦点时传进来(密钥展开后自动聚焦)
    var focusRequest: Int = 0

    @FocusState private var focused: Bool
    @State private var hovered = false
    @State private var revealed = false

    var body: some View {
        HStack(spacing: 6) {
            PlainInput(text: $text, prompt: prompt, secure: !revealed, monospaced: revealed,
                       focus: $focused, onSubmit: onSubmit)
                .onExitCommand { onCancel?() }
            SecretRevealButton(revealed: $revealed) {
                DispatchQueue.main.async { focused = true }   // 换了输入框,焦点放回去
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .modifier(FieldChrome(kind: .box, focused: focused, hovered: hovered, invalid: invalid))
        .onHover { hovered = $0 }
        .simultaneousGesture(TapGesture().onEnded { focused = true })
        .onChange(of: focusRequest) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { focused = true }
        }
    }
}

/// 密钥框里显示 / 隐藏原文的眼睛:无边框无底的小图标。`BoxSecretField` 与凭证存储页的输入框共用。
struct SecretRevealButton: View {
    @Binding var revealed: Bool
    /// 切换之后调用方要做的事(通常是把焦点放回输入框)
    var onToggle: () -> Void = {}

    var body: some View {
        Button {
            revealed.toggle()
            onToggle()
        } label: {
            Image(systemName: revealed ? "eye.slash" : "eye")
                .font(.system(size: 12))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        // 静止次要色,悬停转主色,按下回落一级
        .buttonStyle(PhaseButtonStyle { label, phase in
            label.foregroundStyle(phase.pressed ? AnyShapeStyle(Color.primary.opacity(ButtonInk.pressGlyph))
                                  : phase.hovering ? AnyShapeStyle(Color.primary) : AnyShapeStyle(.secondary))
        })
        .waiTooltip(revealed ? "隐藏" : "显示")
    }
}

// MARK: - 密钥

/// 一行 Key:平时显示「前 5 位…后 4 位」或「未填写」,右边「更换/填写」。点开后输入框从按钮处向左展开,
/// 按钮换成「取消」「保存」:取消还原成点开前的值,保存只收起(输入已经在 `text` 里)。
/// 回车等同保存,Esc 等同取消。什么都没填就点保存,输入框抖一下。
struct SecretField: View {
    let title: String
    var caption: String?
    @Binding var text: String
    @Binding var editing: Bool
    var prompt = "粘贴 API Key"

    @State private var original = ""
    @State private var focusRequest = 0
    @State private var shakes: CGFloat = 0
    @State private var flagged = false
    @State private var boxID = 0

    init(_ title: String, caption: String? = nil, text: Binding<String>, editing: Binding<Bool>,
         prompt: String = "粘贴 API Key") {
        self.title = title
        self.caption = caption
        self._text = text
        self._editing = editing
        self.prompt = prompt
    }

    static func masked(_ key: String) -> String {
        guard key.count > 9 else { return String(repeating: "•", count: key.count) }
        return "\(key.prefix(5))…\(key.suffix(4))"
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        HStack(spacing: 8) {
            SettingLabel(title: title, caption: caption)
                .layoutPriority(2)
            Spacer(minLength: 12)
            BoxSecretField(text: $text, prompt: prompt, invalid: flagged,
                           onSubmit: commit, onCancel: cancel, focusRequest: focusRequest)
                .id(boxID)   // 收回后换一个新的,显示/隐藏复位
                .modifier(Shake(amount: shakes))
                .padding(4)            // 给聚焦光晕留地方,不被裁掉
                .frame(maxWidth: editing ? 348 : 0)
                .clipped()
                .padding(-4)
                .opacity(editing ? 1 : 0)
                .layoutPriority(1)
                .disabled(!editing)   // 收起时不在 Tab 顺序里,免得跳进看不见的框改掉 Key
                .accessibilityHidden(!editing)
            if !editing {
                Text(trimmed.isEmpty ? "未填写" : Self.masked(trimmed))
                    .font(trimmed.isEmpty ? FieldInk.font : FieldInk.monoFont)
                    .foregroundStyle(trimmed.isEmpty ? .tertiary : .secondary)
                    .lineLimit(1)
                    .transition(.opacity)
            }
            if editing {
                Button("取消", action: cancel)
                    .buttonStyle(FieldButtonStyle())
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
            Button(editing ? "保存" : (trimmed.isEmpty ? "填写" : "更换"), action: editing ? commit : open)
                .buttonStyle(FieldButtonStyle(prominent: editing))
        }
        .animation(FieldInk.unfold, value: editing)
        .onChange(of: editing) { _, now in
            flagged = false
            if now {
                focusRequest += 1
            } else {
                // 收回动画放完再换新框(显示/隐藏复位);立刻换会把旧框直接拿掉,看不到收回
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    if !editing { boxID += 1 }
                }
            }
        }
        .onChange(of: text) { _, _ in flagged = false }
    }

    private func open() {
        original = text
        editing = true
    }

    private func cancel() {
        text = original
        editing = false
    }

    private func commit() {
        if trimmed.isEmpty && original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            flagged = true
            withAnimation(.linear(duration: 0.32)) { shakes += 1 }
            return
        }
        editing = false
    }
}

// MARK: - 标签

/// 逗号分隔的名单,每项一个小标签。回车或敲逗号把输入变成标签,标签右边的小叉号删掉它。
/// 读取按逗号、顿号、分号、换行切分,写回用「, 」连接(与 `ActivityObserver.isExcluded` 的切分一致)。
struct TokenField: View {
    @Binding var text: String
    var prompt = "添加"

    @State private var draft = ""
    @FocusState private var focused: Bool
    @State private var hovered = false

    static func tokens(_ raw: String) -> [String] {
        raw.split(whereSeparator: { ",，、;；\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        let items = Self.tokens(text)
        TokenFlow(spacing: 5, lineSpacing: 5) {
            ForEach(items, id: \.self) { item in
                TokenChip(title: item) { remove(item) }
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
            TextField("", text: $draft, prompt: Text(items.isEmpty ? prompt : "添加").foregroundStyle(.tertiary))
                .textFieldStyle(.plain)
                .labelsHidden()
                .font(FieldInk.font)
                .focused($focused)
                .focusEffectDisabled()
                .padding(.horizontal, 3)
                .onSubmit(addDraft)
                .onChange(of: draft) { _, value in
                    if let last = value.last, ",，、;；".contains(last) { addDraft() }
                }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        .modifier(FieldChrome(kind: .box, focused: focused, hovered: hovered))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture { focused = true }
        .animation(.spring(response: 0.28, dampingFraction: 0.72), value: items)
    }

    private func addDraft() {
        let fresh = Self.tokens(draft)
        draft = ""
        guard !fresh.isEmpty else { return }
        var all = Self.tokens(text)
        for f in fresh where !all.contains(where: { $0.caseInsensitiveCompare(f) == .orderedSame }) {
            all.append(f)
        }
        text = all.joined(separator: ", ")
    }

    private func remove(_ item: String) {
        text = Self.tokens(text).filter { $0 != item }.joined(separator: ", ")
    }
}

private struct TokenChip: View {
    let title: String
    let onRemove: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 12))
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(hovered ? Color.primary : Color.secondary)
                    .frame(width: 10, height: 10)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .waiTooltip("移除")
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(height: 21)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.white.opacity(0.1)))
    }
}

/// 从左往右排、排不下换行;最后一个(输入框)占满所在行剩下的宽度,剩下不到 90pt 就换到下一行
private struct TokenFlow: SwiftUI.Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat
    var lastMinWidth: CGFloat = 90

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        let frames = arrange(width: width, subviews: subviews)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {
        let frames = arrange(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                       proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    /// 先按行排,再把每行里的元素在行高内上下居中
    private func arrange(width: CGFloat, subviews: LayoutSubviews) -> [CGRect] {
        var lines: [[CGRect]] = [[]]
        var x: CGFloat = 0
        for (i, view) in subviews.enumerated() {
            var size = view.sizeThatFits(.unspecified)
            if i == subviews.count - 1 {
                if width - x < lastMinWidth && x > 0 { lines.append([]); x = 0 }
                size.width = width - x
                size.height = view.sizeThatFits(ProposedViewSize(width: size.width, height: nil)).height
            } else if x > 0 && x + size.width > width {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append(CGRect(x: x, y: 0, width: min(size.width, width), height: size.height))
            x += size.width + spacing
        }
        var out: [CGRect] = []
        var y: CGFloat = 0
        for line in lines where !line.isEmpty {
            let h = line.map(\.height).max() ?? 0
            out += line.map { CGRect(x: $0.minX, y: y + (h - $0.height) / 2, width: $0.width, height: $0.height) }
            y += h + lineSpacing
        }
        return out
    }
}

// MARK: - 时间与数字

/// 「时:分」两段。点一段选中,上下方向键增减(分钟按 `minuteStep` 一档),左右方向键换段,
/// 也可以直接打数字,打满两位跳到下一段。读写都是 `HH:MM`(`ScheduledJob.parseClock` 认的格式),
/// 读进来的值不取整。
struct ClockField: View {
    @Binding var text: String
    var minuteStep = 5

    @FocusState private var focused: Bool
    @State private var hovered = false
    @State private var segment = 0
    @State private var typed = ""
    @Environment(\.fieldForceFocus) private var forceFocus

    private var parts: (Int, Int) { ScheduledJob.parseClock(text) ?? (0, 0) }

    var body: some View {
        let (h, m) = parts
        HStack(spacing: 0) {
            segmentView(h, index: 0)
            Text(":").foregroundStyle(.secondary).padding(.horizontal, 0.5)
            segmentView(m, index: 1)
        }
        .font(.system(size: 12.5, design: .monospaced))
        .padding(.horizontal, 5)
        .padding(.vertical, 4)
        .modifier(FieldChrome(kind: .box, focused: focused, hovered: hovered))
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onHover { hovered = $0 }
        .onKeyPress(.upArrow) { bump(1); return .handled }
        .onKeyPress(.downArrow) { bump(-1); return .handled }
        .onKeyPress(.leftArrow) { select(0); return .handled }
        .onKeyPress(.rightArrow) { select(1); return .handled }
        .onKeyPress(characters: .decimalDigits) { press in type(press.characters); return .handled }
        .onChange(of: focused) { _, now in if !now { typed = "" } }
    }

    private func segmentView(_ value: Int, index: Int) -> some View {
        let on = (focused || forceFocus) && segment == index
        return Text(String(format: "%02d", value))
            .contentTransition(.numericText(value: Double(value)))
            .foregroundStyle(on ? Color.white : Color.primary)
            .padding(.horizontal, 3)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(on ? Color.accentColor : .clear))
            .contentShape(Rectangle())
            .onTapGesture {
                select(index)
                focused = true
            }
    }

    private func select(_ index: Int) {
        segment = index
        typed = ""
    }

    private func write(_ h: Int, _ m: Int) {
        withAnimation(.snappy(duration: 0.22)) { text = String(format: "%02d:%02d", h, m) }
    }

    private func bump(_ d: Int) {
        var (h, m) = parts
        if segment == 0 { h = (h + d + 24) % 24 } else { m = ((m + d * minuteStep) % 60 + 60) % 60 }
        write(h, m)
    }

    private func type(_ digits: String) {
        typed += digits
        var (h, m) = parts
        let v = Int(typed) ?? 0
        if segment == 0 { h = min(v, 23) } else { m = min(v, 59) }
        write(h, m)
        if typed.count >= 2 {
            typed = ""
            if segment == 0 { segment = 1 }
        }
    }
}

/// 一个整数的小框:只收数字,上下方向键按 `step` 增减
struct NumberField: View {
    @Binding var text: String
    var step = 5
    var range: ClosedRange<Int> = 1...10_000

    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        PlainInput(text: $text, prompt: "", alignment: .center, monospaced: true, focus: $focused)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .modifier(FieldChrome(kind: .box, focused: focused, hovered: hovered))
            .onHover { hovered = $0 }
            .onKeyPress(.upArrow) { bump(1); return .handled }
            .onKeyPress(.downArrow) { bump(-1); return .handled }
            .onChange(of: text) { _, value in
                let digits = value.filter(\.isNumber)
                if digits != value { text = digits }
            }
    }

    private func bump(_ d: Int) {
        let v = (Int(text) ?? range.lowerBound) + d * step
        text = String(min(max(v, range.lowerBound), range.upperBound))
    }
}

// MARK: - 搜索

/// 搜索框:放大镜、输入、命中数与清除按钮都在同一层框里;Esc 清空。
struct SearchField: View {
    @Binding var text: String
    var prompt = "搜索"
    /// 有搜索词时显示「N 个」
    var count: Int?

    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
            PlainInput(text: $text, prompt: prompt, focus: $focused)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                if let count {
                    Text("\(count) 个")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
                Button {
                    text = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .waiTooltip("清除")
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .modifier(FieldChrome(kind: .box, focused: focused, hovered: hovered))
        .onHover { hovered = $0 }
        .simultaneousGesture(TapGesture().onEnded { focused = true })
        .animation(.easeOut(duration: 0.15), value: text.isEmpty)
    }
}

// MARK: - 多行

/// 多行输入:跟着内容长高(最少 `minLines` 行,超过 `maxHeight` 在框里滚动),右下角写已写字数。
struct MultilineField: View {
    @Binding var text: String
    var prompt = ""
    var minLines = 3
    var maxHeight: CGFloat = 260
    var monospaced = false
    var showsCount = true

    @FocusState private var focused: Bool
    @State private var hovered = false

    private var font: Font { monospaced ? FieldInk.monoFont : FieldInk.font }
    private var lineHeight: CGFloat { monospaced ? 15 : 16 }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            ZStack(alignment: .topLeading) {
                // 撑高用:与编辑区同字体、同行内边距的隐形文字,编辑区跟着它长高
                Text(text + " ")
                    .font(font)
                    .padding(.horizontal, 5)
                    .frame(maxWidth: .infinity, minHeight: CGFloat(minLines) * lineHeight, alignment: .topLeading)
                    .opacity(0)
                    .accessibilityHidden(true)
                TextEditor(text: $text)
                    .font(font)
                    .scrollContentBackground(.hidden)
                    .focused($focused)
                    .focusEffectDisabled()
                if text.isEmpty {
                    Text(prompt)
                        .font(font)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxHeight: maxHeight)
            if showsCount {
                Text("已写 \(text.filter { !$0.isWhitespace }.count) 字")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 5)
        .padding(.top, 6)
        .padding(.bottom, showsCount ? 5 : 6)
        .modifier(FieldChrome(kind: .box, focused: focused, hovered: hovered))
        .onHover { hovered = $0 }
    }
}
