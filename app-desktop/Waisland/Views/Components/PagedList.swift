import SwiftUI

/// 翻页列表:每页固定条数,底部一行页码 + 上/下一页。
///
/// 与 `CappedScrollList`(定高滚动)的分工:条目多且需要逐条操作(采纳/删除)时用翻页,
/// 滚动会让操作目标一直移动;只是浏览用滚动。数据变化(如删掉当前页最后一条)后页码
/// 自动收敛到有效范围,不会停在空页。
struct PagedList<Data: RandomAccessCollection, Row: View>: View
where Data.Element: Identifiable, Data.Index == Int {
    let data: Data
    var perPage = 5
    var spacing: CGFloat = 10
    /// 当前页元素变化时回调(首次出现与翻页各一次)。给「只为看得见的行做重活」用:
    /// 列表可以先给一份廉价数据,再按页补齐昂贵字段。
    var onVisible: (([Data.Element]) -> Void)?
    @ViewBuilder var row: (Data.Element) -> Row

    @State private var page = 0

    private var pageCount: Int { max(1, Int(ceil(Double(data.count) / Double(perPage)))) }
    /// 数据缩短后把页码夹回有效区间(删完当前页最后一条时不停在空页)。
    private var current: Int { min(page, pageCount - 1) }

    private var slice: [Data.Element] {
        let start = current * perPage
        guard start < data.count else { return [] }
        return Array(data[start..<min(start + perPage, data.count)])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(slice) { row($0) }
            if pageCount > 1 {
                HStack(spacing: 10) {
                    Text("第 \(current + 1)/\(pageCount) 页，共 \(data.count) 条")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    Spacer()
                    Button("上一页") { page = max(0, current - 1) }
                        .buttonStyle(.plain).font(.system(size: 11))
                        .disabled(current == 0)
                        .foregroundStyle(current == 0 ? Color.secondary.opacity(0.5)
                                                      : Color.blue.opacity(0.9))
                    Button("下一页") { page = min(pageCount - 1, current + 1) }
                        .buttonStyle(.plain).font(.system(size: 11))
                        .disabled(current >= pageCount - 1)
                        .foregroundStyle(current >= pageCount - 1 ? Color.secondary.opacity(0.5)
                                                                  : Color.blue.opacity(0.9))
                }
                .padding(.top, 2)
            }
        }
        .onAppear { onVisible?(slice) }
        .onChange(of: current) { _, _ in onVisible?(slice) }
        .onChange(of: data.count) { _, _ in onVisible?(slice) }
    }
}
