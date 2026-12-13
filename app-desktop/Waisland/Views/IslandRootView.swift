import SwiftUI

/// Root of the island. The surface always fills the window; the window itself
/// resizes (driven by IslandWindowController), so the corner radius is derived
/// from the live height — capsule when collapsed, rounded card when expanded.
struct IslandRootView: View {
    @ObservedObject var vm: IslandViewModel

    var body: some View {
        GeometryReader { geo in
            let radius = min(geo.size.height / 2, Layout.maxCornerRadius)
            // 顶部对齐：内容自然高度小于窗口时（如空白 composer），顶栏必须仍
            // 紧贴屏幕顶沿——与收束态胶囊的品牌位置严格重合，不允许垂直居中漂移。
            ZStack(alignment: .top) {
                IslandSurface(cornerRadius: radius)

                Group {
                    if vm.mode == .expanded {
                        ExpandedView(vm: vm).transition(.opacity)
                    } else {
                        CollapsedPill(vm: vm).transition(.opacity)
                    }
                }
                .padding(contentPadding)
                .animation(.easeInOut(duration: 0.2), value: vm.mode)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipShape(UnevenRoundedRectangle(
                topLeadingRadius: 0, bottomLeadingRadius: radius,
                bottomTrailingRadius: radius, topTrailingRadius: 0,
                style: .continuous))
        }
        .ignoresSafeArea()
    }

    // Both states manage their own internal padding (ExpandedView puts a title bar in
    // the notch row; CollapsedPill lays into the wing), so the root adds none.
    private var contentPadding: EdgeInsets { EdgeInsets() }
}
