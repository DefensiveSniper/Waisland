import AppKit
import QuartzCore
import SwiftUI

/// 骨架加载:内容还没到时,用与成品同形的灰色圆角块占位,一道微光从左往右扫过。
/// 只用在「一块区域在等内容」的地方;某个操作正在进行(测试连接、安装、重写、收录)仍用转圈,
/// 那里没有要占位的内容。
///
/// 一组骨架共用一道光:`.shimmering()` 挂在整组外面,不要每块各挂一个(各扫各的会花)。
/// 系统开了「减弱动态效果」时不扫,只留静止的灰块。

// MARK: - 单块

/// 一条灰色圆角块。`fraction` 是占可用宽度的比例,`width` 给了就用定宽。
struct SkeletonBar: View {
    var fraction: CGFloat = 1
    var width: CGFloat? = nil
    var height: CGFloat = 10
    var radius: CGFloat? = nil
    @Environment(\.shimmerSpaceID) private var shimmerSpaceID

    var body: some View {
        let cornerRadius = radius ?? min(height / 2, 6)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let bar = shape.fill(SkeletonInk.fill(false)).background {
            if let spaceID = shimmerSpaceID {
                SkeletonMaskReporter(spaceID: spaceID, cornerRadius: cornerRadius)
            }
        }
        if let width {
            bar.frame(width: width, height: height)
        } else {
            FractionWidth(fraction: fraction) {
                bar
            }
            .frame(height: height)
        }
    }
}

/// 一个灰色圆点(列表行、时间轴前面那颗)
struct SkeletonDot: View {
    var size: CGFloat = 7
    @Environment(\.shimmerSpaceID) private var shimmerSpaceID

    var body: some View {
        Circle()
            .fill(SkeletonInk.fill(false))
            .frame(width: size, height: size)
            .background {
                if let spaceID = shimmerSpaceID {
                    SkeletonMaskReporter(spaceID: spaceID, cornerRadius: size / 2)
                }
            }
    }
}

enum SkeletonInk {
    /// 平时是淡灰;给扫光当遮罩那一遍画成不透明,光带才不会被灰块的低透明度一起压暗
    static func fill(_ maskPass: Bool) -> Color { maskPass ? .black : Color.white.opacity(0.07) }
    static let shine = Color.white.opacity(0.11)
    /// 各行宽度轮着用,看着像参差的真实文字,又每次都一样(不随机闪)
    static let widths: [CGFloat] = [0.72, 0.5, 0.84, 0.61, 0.46, 0.78, 0.56, 0.68]
    static func width(_ i: Int) -> CGFloat { widths[i % widths.count] }
}

/// 占可用宽度的一定比例,靠左
private struct FractionWidth: SwiftUI.Layout {
    let fraction: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 100, height: proposal.height ?? 10)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {
        let width = max(1, bounds.width * fraction)
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: width, height: bounds.height))
    }
}

// MARK: - 微光

/// 一道 GPU 扫光从左往右连续扫过整组骨架，仅亮在已上报的灰块区域内。
/// 外层已经挂了扫光时，内层自动复用外层扫光。
struct Shimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shimmerSpaceID) private var parentSpaceID
    @State private var spaceID = UUID()
    /// 扫过一遍的时长
    static let period: Double = 1.5

    func body(content: Content) -> some View {
        if reduceMotion || parentSpaceID != nil {
            content
        } else {
            content
                .coordinateSpace(name: spaceID)
                .environment(\.shimmerSpaceID, spaceID)
                .overlayPreferenceValue(SkeletonMaskKey.self) { pieces in
                    ShimmerOverlayRepresentable(pieces: pieces)
                        .allowsHitTesting(false)
                }
        }
    }
}

private struct SkeletonMaskPiece: Equatable {
    let rect: CGRect
    let cornerRadius: CGFloat
}

private struct SkeletonMaskKey: PreferenceKey {
    static let defaultValue: [SkeletonMaskPiece] = []
    static func reduce(value: inout [SkeletonMaskPiece], nextValue: () -> [SkeletonMaskPiece]) {
        value.append(contentsOf: nextValue())
    }
}

private struct SkeletonMaskReporter: View {
    let spaceID: UUID
    let cornerRadius: CGFloat

    var body: some View {
        GeometryReader { geo in
            let rect = geo.frame(in: .named(spaceID))
            Color.clear.preference(
                key: SkeletonMaskKey.self,
                value: rect.width > 0 && rect.height > 0
                    ? [SkeletonMaskPiece(rect: rect, cornerRadius: cornerRadius)]
                    : []
            )
        }
    }
}

private struct ShimmerOverlayRepresentable: NSViewRepresentable {
    let pieces: [SkeletonMaskPiece]

    func makeNSView(context: Context) -> ShimmerOverlayNSView {
        let view = ShimmerOverlayNSView()
        view.update(pieces: pieces)
        return view
    }

    func updateNSView(_ nsView: ShimmerOverlayNSView, context: Context) {
        nsView.update(pieces: pieces)
    }
}

@MainActor
private final class ShimmerOverlayNSView: WaiAnimatedNSView {
    private let shimmerLayer = CAGradientLayer()
    private let maskLayer = CALayer()
    private var maskBars: [CALayer] = []
    private var currentPieces: [SkeletonMaskPiece] = []
    private var animatedBandRatio: Double = 0
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true

        shimmerLayer.locations = [0, 0.5, 1]
        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmerLayer.mask = maskLayer
        shimmerLayer.isHidden = true
        layer?.addSublayer(shimmerLayer)

        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        let store = ThemeStore.shared
        let themed = store.active.slot(.chatSlashAndSkeleton)
            .map { store.isOrnamentActive(for: $0.requiredLevel) } ?? false
        let peak = themed
            ? store.active.tokens.accent.withAlpha(0.16).cgColor
            : NSColor.white.withAlphaComponent(0.11).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.colors = [NSColor.clear.cgColor, peak, NSColor.clear.cgColor]
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(pieces: [SkeletonMaskPiece]) {
        guard pieces != currentPieces else { return }
        currentPieces = pieces
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while maskBars.count < pieces.count {
            let bar = CALayer()
            bar.backgroundColor = NSColor.black.cgColor
            bar.cornerCurve = .continuous
            maskLayer.addSublayer(bar)
            maskBars.append(bar)
        }
        while maskBars.count > pieces.count {
            maskBars.removeLast().removeFromSuperlayer()
        }
        for (i, piece) in pieces.enumerated() {
            maskBars[i].frame = piece.rect
            maskBars[i].cornerRadius = piece.cornerRadius
        }
        CATransaction.commit()
        updateShimmerAnimation()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.frame = bounds
        maskLayer.frame = bounds
        CATransaction.commit()
        updateShimmerAnimation()
    }

    override func visibilityDidChange() {
        updateShimmerAnimation()
    }

    private func updateShimmerAnimation() {
        let shouldAnimate = isEffectivelyVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && bounds.width > 0
            && !currentPieces.isEmpty
        guard shouldAnimate else {
            shimmerLayer.removeAnimation(forKey: "shimmer")
            shimmerLayer.isHidden = true
            animatedBandRatio = 0
            return
        }
        shimmerLayer.isHidden = false
        let ratio = Double(max(0.45, 120 / max(bounds.width, 1)))
        if shimmerLayer.animation(forKey: "shimmer") != nil, abs(ratio - animatedBandRatio) < 0.05 {
            return
        }
        animatedBandRatio = ratio
        shimmerLayer.removeAnimation(forKey: "shimmer")
        let anim = CABasicAnimation(keyPath: "locations")
        anim.fromValue = [-ratio, -ratio / 2, 0.0]
        anim.toValue = [1.0, 1.0 + ratio / 2, 1.0 + ratio]
        anim.duration = Shimmer.period
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        shimmerLayer.add(anim, forKey: "shimmer")
    }
}

private struct ShimmerSpaceIDKey: EnvironmentKey { static let defaultValue: UUID? = nil }

extension EnvironmentValues {
    /// 外层扫光的坐标空间标识，非空表示已在扫光作用域内。
    fileprivate var shimmerSpaceID: UUID? {
        get { self[ShimmerSpaceIDKey.self] }
        set { self[ShimmerSpaceIDKey.self] = newValue }
    }
}

extension View {
    /// 给一整组骨架挂上同一道扫光
    func shimmering() -> some View { modifier(Shimmer()) }
}

// MARK: - 常用形状

/// 列表行:可带前置圆点或方块图标,一行标题加一行副标题
struct SkeletonRows: View {
    var count = 6
    var subtitle = true
    var leading: Leading = .none
    var rowHeight: CGFloat = 44
    var spacing: CGFloat = 2
    var horizontalPadding: CGFloat = 10

    enum Leading { case none, dot, icon }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(0..<count, id: \.self) { i in
                HStack(spacing: 10) {
                    switch leading {
                    case .none: EmptyView()
                    case .dot: SkeletonDot()
                    case .icon: SkeletonBar(width: 16, height: 16, radius: 4)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        SkeletonBar(fraction: SkeletonInk.width(i), height: 10)
                        if subtitle {
                            SkeletonBar(fraction: SkeletonInk.width(i + 3) * 0.55, height: 8)
                        }
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .frame(height: rowHeight)
            }
        }
        .shimmering()
    }
}

/// 一段正文:几行参差的文字,末行短一些;`title` 时先来一条粗一点的标题
struct SkeletonParagraph: View {
    var lines = 5
    var title = false
    var lineHeight: CGFloat = 10
    var spacing: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if title {
                SkeletonBar(fraction: 0.42, height: 14)
                    .padding(.bottom, 6)
            }
            ForEach(0..<lines, id: \.self) { i in
                SkeletonBar(fraction: i == lines - 1 ? 0.45 : 0.86 + 0.14 * CGFloat(i % 2), height: lineHeight)
            }
        }
        .shimmering()
    }
}

/// 对话预览:右边一个用户气泡、左边几行回复,交替几轮
struct SkeletonChat: View {
    var rounds = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(0..<rounds, id: \.self) { i in
                HStack {
                    Spacer(minLength: 0)
                    SkeletonBar(width: i % 2 == 0 ? 180 : 120, height: 28, radius: 10)
                }
                VStack(alignment: .leading, spacing: 8) {
                    SkeletonBar(fraction: 0.92, height: 9)
                    SkeletonBar(fraction: 0.8, height: 9)
                    SkeletonBar(fraction: SkeletonInk.width(i + 1), height: 9)
                }
            }
        }
        .shimmering()
    }
}
