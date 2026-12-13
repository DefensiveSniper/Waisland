import SwiftUI

/// 分段滑块:几个选项排成一条,选中的那段垫一块滑块。选项个数由 `items` 决定,二选一、三选一都用它;
/// 各段等宽,按最长的那段算。
///
/// - 点一段,滑块滑过去:朝目标那侧的边先用 0.26 秒快出缓入冲过去,另一侧的边晚 0.04 秒出发、
///   用 0.42 秒跟上,中途被拉长再收回,像拖着尾巴。
/// - 按住滑块可以拖,滑块跟手走,文字随滑块中心变亮;松手按位置加一点惯性落到最近的一段。
/// - 不是从滑块上按下去的拖动当点按处理,松手时落在哪段就选哪段。
struct SlidingSegments<Value: Hashable>: View {
    let items: [(value: Value, label: String)]
    @Binding var selection: Value
    /// 每段文字左右的留白:段数多、位置窄时调小
    var segmentPadding: CGFloat = 14
    /// 铺满给到的宽度(默认按文字收拢)
    var fillsWidth = false

    /// 滑块两条边的位置,以段为单位:停稳时都等于选中段的序号;滑动途中前缘先到、后缘后到。
    @State private var lo: CGFloat = 0
    @State private var hi: CGFloat = 0
    /// 滑块正在去的那段;外部改了选中值、和它不一致时才需要滑过去
    @State private var target = 0
    @State private var width: CGFloat = 0
    @State private var hovered: Int?
    /// 这次按下是不是按在滑块上(nil:还没判定)
    @State private var grabbed: Bool?
    @State private var dragging = false

    private static var inset: CGFloat { 2 }
    private static var gap: CGFloat { 2 }
    /// 前缘:快出缓入
    private static var lead: Animation { .timingCurve(0.16, 1, 0.3, 1, duration: 0.26) }
    /// 后缘:晚一点出发、慢一点跟上
    private static var trail: Animation { .timingCurve(0.16, 1, 0.3, 1, duration: 0.42).delay(0.04) }

    private var count: Int { items.count }
    private var index: Int { items.firstIndex { $0.value == selection } ?? 0 }
    private var segment: CGFloat {
        guard count > 0 else { return 0 }
        return max(0, (width - Self.inset * 2 - Self.gap * CGFloat(count - 1)) / CGFloat(count))
    }
    private var unit: CGFloat { segment + Self.gap }
    /// 发亮的那段:跟着滑块中心走
    private var lit: Int { min(max(Int(((lo + hi) / 2).rounded()), 0), max(count - 1, 0)) }

    var body: some View {
        EqualSegments(spacing: Self.gap, fills: fillsWidth) {
            ForEach(items.indices, id: \.self) { i in
                label(i)
            }
        }
        .padding(Self.inset)
        .background { thumb }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { width = geo.size.width }
                    .onChange(of: geo.size.width) { _, w in width = w }
            }
        }
        .fixedSize(horizontal: !fillsWidth, vertical: true)
        .contentShape(Rectangle())
        .gesture(press)
        .onAppear {
            lo = CGFloat(index)
            hi = CGFloat(index)
            target = index
        }
        .onChange(of: selection) { _, _ in
            if index != target { slide(to: index) }
        }
        .accessibilityRepresentation {
            Picker("", selection: $selection) {
                ForEach(items.indices, id: \.self) { i in
                    Text(items[i].label).tag(items[i].value)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    private func label(_ i: Int) -> some View {
        let on = i == lit
        return ZStack {
            // 按粗体量宽,选中换粗细时各段不跟着变宽
            Text(items[i].label).fontWeight(.medium).hidden()
            Text(items[i].label)
                .fontWeight(on ? .medium : .regular)
                .foregroundStyle(on ? Color.primary : Color.secondary)
        }
        .font(.system(size: 12.5))
        .lineLimit(1)
        .padding(.horizontal, segmentPadding)
        .frame(maxWidth: .infinity)
        .frame(height: 22)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hovered == i && !on && !dragging ? Color.primary.opacity(0.05) : .clear)
        )
        .onHover { inside in
            if inside { hovered = i } else if hovered == i { hovered = nil }
        }
        .animation(.easeOut(duration: 0.15), value: on)
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    private var thumb: some View {
        let x0 = Self.inset + lo * unit
        let x1 = Self.inset + hi * unit + segment
        return RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.primary.opacity(0.16))
            .frame(width: max(0, x1 - x0))
            .padding(.vertical, Self.inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .offset(x: x0)
            .opacity(width > 0 ? 1 : 0)
    }

    /// 横坐标换成以段为单位的位置(段中心是整数)
    private func position(atX x: CGFloat) -> CGFloat {
        guard unit > 0 else { return 0 }
        return (x - Self.inset - segment / 2) / unit
    }

    private func clamp(_ p: CGFloat) -> CGFloat { min(max(p, 0), CGFloat(max(count - 1, 0))) }

    private var press: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                if grabbed == nil {
                    let p = position(atX: g.startLocation.x)
                    grabbed = abs(p - (lo + hi) / 2) <= 0.5
                }
                guard grabbed == true, dragging || abs(g.translation.width) > 2 else { return }
                dragging = true
                let p = clamp(CGFloat(target) + g.translation.width / max(unit, 1))
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    lo = p
                    hi = p
                }
            }
            .onEnded { g in
                defer {
                    grabbed = nil
                    dragging = false
                }
                let to: Int
                if dragging {
                    to = Int(clamp(CGFloat(target) + g.predictedEndTranslation.width / max(unit, 1)).rounded())
                } else {
                    to = Int(clamp(position(atX: g.location.x)).rounded())
                }
                slide(to: to)
                if items.indices.contains(to), items[to].value != selection { selection = items[to].value }
            }
    }

    /// 两条边分开动:朝目标那侧的边先走、快;另一侧晚一点、慢一点
    private func slide(to j: Int) {
        target = j
        let goal = CGFloat(j)
        if goal >= (lo + hi) / 2 {
            withAnimation(Self.lead) { hi = goal }
            withAnimation(Self.trail) { lo = goal }
        } else {
            withAnimation(Self.lead) { lo = goal }
            withAnimation(Self.trail) { hi = goal }
        }
    }
}

/// 各段等宽:按最宽的那段算,依次排开
private struct EqualSegments: SwiftUI.Layout {
    var spacing: CGFloat
    var fills = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let n = CGFloat(subviews.count)
        let w = sizes.map(\.width).max() ?? 0
        let h = sizes.map(\.height).max() ?? 0
        let natural = w * n + spacing * max(0, n - 1)
        if fills, let width = proposal.width, width.isFinite { return CGSize(width: width, height: h) }
        return CGSize(width: natural, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {
        let n = CGFloat(subviews.count)
        guard n > 0 else { return }
        let w = (bounds.width - spacing * (n - 1)) / n
        for (i, view) in subviews.enumerated() {
            view.place(at: CGPoint(x: bounds.minX + CGFloat(i) * (w + spacing), y: bounds.midY), anchor: .leading,
                       proposal: ProposedViewSize(width: w, height: bounds.height))
        }
    }
}
