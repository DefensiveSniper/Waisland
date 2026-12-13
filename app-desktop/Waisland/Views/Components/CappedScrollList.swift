import SwiftUI

/// 逐行上报高度，用于按真实行高限制列表可见数量。
private struct CappedRowHeightsKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] { [:] }

    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// 上报滚动内容底部位置，用于控制底部渐隐提示。
private struct CappedScrollMaxYKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 超过指定条数时限制高度并允许滚动，否则按内容自然展开。
struct CappedScrollList<Data: RandomAccessCollection, Row: View>: View
where Data.Element: Identifiable {
    let data: Data
    var visibleCount = 5
    var spacing: CGFloat = 10
    @State private var rowHeights: [Int: CGFloat] = [:]
    @State private var atBottom = false
    @ViewBuilder var row: (Data.Element) -> Row

    private let scrollSpace = "capped-scroll"

    /// 计算前 N 行的真实总高度，数据不足时保持自然布局。
    private var cappedHeight: CGFloat? {
        guard data.count > visibleCount else { return nil }
        let firsts = (0..<visibleCount).compactMap { rowHeights[$0] }
        guard firsts.count == visibleCount else { return nil }
        return firsts.reduce(0, +) + spacing * CGFloat(visibleCount - 1)
    }

    var body: some View {
        let rows = LazyVStack(spacing: spacing) {
            ForEach(Array(data.enumerated()), id: \.element.id) { index, item in
                row(item)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        if index < visibleCount {
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: CappedRowHeightsKey.self,
                                    value: [index: geo.size.height]
                                )
                            }
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onPreferenceChange(CappedRowHeightsKey.self) { rowHeights = $0 }

        if let height = cappedHeight {
            ScrollView(.vertical) {
                rows.background(GeometryReader { geo in
                    Color.clear.preference(
                        key: CappedScrollMaxYKey.self,
                        value: geo.frame(in: .named(scrollSpace)).maxY
                    )
                })
            }
            .coordinateSpace(.named(scrollSpace))
            .frame(height: height)
            .onPreferenceChange(CappedScrollMaxYKey.self) { atBottom = $0 <= height + 1 }
            .overlay(alignment: .bottom) {
                if !atBottom {
                    LinearGradient(
                        colors: [Color.settingsCard.opacity(0), Color.settingsCard],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 22)
                    .allowsHitTesting(false)
                }
            }
        } else {
            rows
        }
    }
}
