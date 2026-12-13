import SwiftUI

/// 与桌面端 WaiInk / DeskInk 一致的 Pantone 暗黑与四状态语义色令牌。
enum WaiMobileInk {
    static let window = Color(red: 0x19 / 255, green: 0x19 / 255, blue: 0x19 / 255)
    static let card = Color(red: 0x2B / 255, green: 0x2B / 255, blue: 0x2D / 255)
    static let surface = Color(red: 0x22 / 255, green: 0x22 / 255, blue: 0x24 / 255)
    static let hairline = Color.white.opacity(0.09)
    static let primaryText = Color.white.opacity(0.93)
    static let secondaryText = Color.white.opacity(0.62)
    static let tertiaryText = Color.white.opacity(0.45)

    // Pantone 语义色：279 C / 137 C / 7479 C / Cool Gray 7 C / Danger
    static let running = Color(red: 0x41 / 255, green: 0x8F / 255, blue: 0xDE / 255)
    static let waiting = Color(red: 0xFF / 255, green: 0xA3 / 255, blue: 0x00 / 255)
    static let done = Color(red: 0x26 / 255, green: 0xD0 / 255, blue: 0x7C / 255)
    static let standby = Color(red: 0x21 / 255, green: 0xC4 / 255, blue: 0x5E / 255)
    static let mute = Color(red: 0x97 / 255, green: 0x99 / 255, blue: 0x9B / 255)
    static let danger = Color(red: 0xFF / 255, green: 0x5F / 255, blue: 0x57 / 255)
    static let onAccent = Color(red: 0x10 / 255, green: 0x18 / 255, blue: 0x20 / 255)
    /// 科研会话青色（Pantone 321 C），与桌面侧边栏科研图标同色
    static let research = Color(red: 0x00 / 255, green: 0x8C / 255, blue: 0x95 / 255)
    static let rowPressed = Color.white.opacity(0.06)
}

/// 8×8 WAI 像素精灵（与桌面端 WaiSpriteStand 同点阵）。
struct WaiPixelMascot: View {
    var tint: Color = WaiMobileInk.standby
    var size: CGFloat = 20

    private static let art = [
        ".@....@.",
        "...##...",
        ".######.",
        "#.@##@.#",
        "########",
        ".######.",
        ".##..##.",
        "..#..#..",
    ]

    var body: some View {
        Canvas { ctx, canvasSize in
            let cols = 8
            let rows = Self.art.count
            let cell = min(canvasSize.width / CGFloat(cols), canvasSize.height / CGFloat(rows))
            let ox = (canvasSize.width - cell * CGFloat(cols)) / 2
            let oy = (canvasSize.height - cell * CGFloat(rows)) / 2

            for (r, row) in Self.art.enumerated() {
                for (c, ch) in row.enumerated() where ch == "#" || ch == "@" {
                    let rect = CGRect(
                        x: ox + CGFloat(c) * cell + 0.15,
                        y: oy + CGFloat(r) * cell + 0.15,
                        width: cell - 0.3,
                        height: cell - 0.3
                    )
                    ctx.fill(Path(rect), with: .color(ch == "@" ? Color.white : tint))
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - 骨架屏与扫光

struct WaiSkeletonShimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -1

    func body(content: Content) -> some View {
        content
            .overlay {
                if !reduceMotion {
                    GeometryReader { geo in
                        LinearGradient(
                            colors: [.clear, Color.white.opacity(0.14), .clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .frame(width: geo.size.width * 0.7)
                        .offset(x: phase * geo.size.width * 1.4)
                    }
                    .mask(content)
                    .allowsHitTesting(false)
                    .onAppear {
                        withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) {
                            phase = 1.2
                        }
                    }
                }
            }
    }
}

extension View {
    func waiShimmering() -> some View {
        modifier(WaiSkeletonShimmer())
    }
}

struct WaiSkeletonBar: View {
    var width: CGFloat? = nil
    var height: CGFloat = 12
    var cornerRadius: CGFloat = 6

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.white.opacity(0.10))
            .frame(maxWidth: width ?? .infinity)
            .frame(height: height)
    }
}

struct WaiSkeletonCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                WaiSkeletonBar(width: 72, height: 14, cornerRadius: 7)
                Spacer()
                WaiSkeletonBar(width: 48, height: 12)
            }
            WaiSkeletonBar(height: 15)
            WaiSkeletonBar(width: 210, height: 12)
            HStack(spacing: 10) {
                WaiSkeletonBar(height: 36, cornerRadius: 10)
                WaiSkeletonBar(height: 36, cornerRadius: 10)
            }
            .padding(.top, 4)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(WaiMobileInk.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(WaiMobileInk.hairline))
    }
}

struct WaiSkeletonChatRows: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Spacer(minLength: 80)
                WaiSkeletonBar(width: 180, height: 34, cornerRadius: 14)
            }
            VStack(alignment: .leading, spacing: 8) {
                WaiSkeletonBar(height: 13)
                WaiSkeletonBar(height: 13)
                WaiSkeletonBar(width: 190, height: 13)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(WaiMobileInk.card))
            HStack {
                Spacer(minLength: 110)
                WaiSkeletonBar(width: 140, height: 30, cornerRadius: 14)
            }
        }
        .waiShimmering()
    }
}
