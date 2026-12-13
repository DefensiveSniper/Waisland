import SwiftUI

/// 大标题行：标题居左、右侧控件与标题同一行垂直居中，挂在 `.largeTitle` 工具栏位。
struct LargeTitleRow<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.largeTitle.bold())
            Spacer(minLength: 12)
            trailing()
        }
    }
}
