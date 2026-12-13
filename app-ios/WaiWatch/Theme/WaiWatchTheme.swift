import SwiftUI

/// watchOS 侧方案 B（OLED 极黑呼吸态）配色与与 Mac/iOS 同源的 Pantone 语义色令牌。
enum WaiWatchInk {
    static let window = Color.black
    static let card = Color.white.opacity(0.08)
    static let surface = Color.white.opacity(0.085)
    static let aiBubble = Color(red: 43 / 255, green: 43 / 255, blue: 45 / 255)
    static let hairline = Color.white.opacity(0.10)
    static let primaryText = Color.white.opacity(0.94)
    static let secondaryText = Color.white.opacity(0.64)
    static let tertiaryText = Color.white.opacity(0.46)

    // Pantone 语义色：279 C / 137 C / 7479 C / Standby / Cool Gray 7 C / 178 C 警报红
    static let running = Color(red: 0x41 / 255, green: 0x8F / 255, blue: 0xDE / 255)
    static let waiting = Color(red: 0xFF / 255, green: 0xA3 / 255, blue: 0x00 / 255)
    static let done = Color(red: 0x26 / 255, green: 0xD0 / 255, blue: 0x7C / 255)
    static let standby = Color(red: 0x21 / 255, green: 0xC4 / 255, blue: 0x5E / 255)
    static let mute = Color(red: 0x97 / 255, green: 0x99 / 255, blue: 0x9B / 255)
    static let danger = Color(red: 0xFF / 255, green: 0x5F / 255, blue: 0x57 / 255)
    static let onAccent = Color(red: 0x10 / 255, green: 0x18 / 255, blue: 0x20 / 255)

    static let denySurface = danger.opacity(0.18)
    static let denyBorder = danger.opacity(0.34)
    static let denyText = Color(red: 0xFF / 255, green: 0x83 / 255, blue: 0x7D / 255)
    static let softRunSurface = running.opacity(0.20)
    static let softRunBorder = running.opacity(0.34)
    static let softRunText = Color(red: 0x8A / 255, green: 0xC3 / 255, blue: 0xFA / 255)
}

/// OLED 纯黑画布与顶部克制 Pantone 语义环境光，消除屏幕黑边割裂感。
struct WaiWatchAmbientBackground: View {
    let accent: Color

    var body: some View {
        ZStack(alignment: .top) {
            WaiWatchInk.window
            RadialGradient(
                colors: [accent.opacity(0.20), accent.opacity(0.0)],
                center: .top,
                startRadius: 4,
                endRadius: 150
            )
            .frame(height: 156)
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
    }
}

/// 手表端胶囊动作按钮：使用显式触控热区避免横排双胶囊被系统样式截断。
struct WaiWatchActionPill: View {
    enum Tone {
        case ok
        case deny
        case run
        case softRun
        case ghost
    }

    let title: String
    var systemImage: String?
    let tone: Tone
    var compact: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: compact ? 11 : 12, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: compact ? 12 : 13, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, compact ? 7 : 9)
            .frame(maxWidth: .infinity)
            .background(Capsule().fill(backgroundColor))
            .overlay(Capsule().strokeBorder(borderColor, lineWidth: borderWidth))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var foregroundColor: Color {
        switch tone {
        case .ok: return WaiWatchInk.onAccent
        case .deny: return WaiWatchInk.denyText
        case .run: return .white
        case .softRun: return WaiWatchInk.softRunText
        case .ghost: return WaiWatchInk.primaryText
        }
    }

    private var backgroundColor: Color {
        switch tone {
        case .ok: return WaiWatchInk.done
        case .deny: return WaiWatchInk.denySurface
        case .run: return WaiWatchInk.running
        case .softRun: return WaiWatchInk.softRunSurface
        case .ghost: return Color.white.opacity(0.11)
        }
    }

    private var borderColor: Color {
        switch tone {
        case .deny: return WaiWatchInk.denyBorder
        case .softRun: return WaiWatchInk.softRunBorder
        default: return .clear
        }
    }

    private var borderWidth: CGFloat {
        switch tone {
        case .deny, .softRun: return 1
        default: return 0
        }
    }
}

enum WaiWatchMascotMotion: Equatable {
    case idle
    case running
    case waiting
    case offline
}

/// 8×8 WAI 像素精灵：与桌面端 PixelLogo 同点阵，运行态复刻 220ms 两帧踏步与 3.2s 眨眼节拍。
struct WaiWatchPixelMascot: View {
    var tint: Color = WaiWatchInk.standby
    var size: CGFloat = 22
    var motion: WaiWatchMascotMotion = .idle

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let standArt = [
        ".@....@.",
        "...##...",
        ".######.",
        "#.@##@.#",
        "########",
        ".######.",
        ".##..##.",
        "..#..#..",
    ]

    private static let stepArt = [
        "..@..@..",
        "...##...",
        ".######.",
        "#.@##@.#",
        "########",
        ".######.",
        ".#.##.#.",
        "#......#",
    ]

    var body: some View {
        Group {
            if !reduceMotion && motion == .running {
                TimelineView(.periodic(from: .now, by: 0.22)) { tl in
                    drawFrame(at: tl.date.timeIntervalSinceReferenceDate)
                }
            } else if !reduceMotion && motion == .waiting {
                TimelineView(.periodic(from: .now, by: 0.55)) { tl in
                    drawFrame(at: tl.date.timeIntervalSinceReferenceDate)
                }
            } else {
                drawFrame(at: nil)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func drawFrame(at timestamp: TimeInterval?) -> some View {
        Canvas { ctx, canvasSize in
            let stepping = motion == .running && timestamp.map { Int($0 / 0.22) % 2 == 0 } == true
            let art = stepping ? Self.stepArt : Self.standArt
            let blinking = timestamp.map { $0.truncatingRemainder(dividingBy: 3.2) < 0.13 } == true
            let lull: Double = (motion == .waiting && timestamp.map { $0.truncatingRemainder(dividingBy: 1.1) > 0.55 } == true) ? 0.5 : 1.0

            let useDesktopTwoTier = (motion == .running || motion == .waiting)
            let bodyAlpha = (motion == .idle ? 0.44 : 0.52) * lull
            let glowAlpha = (blinking ? bodyAlpha : 1.0) * lull

            let cols = 8
            let rows = art.count
            let cell = min(canvasSize.width / CGFloat(cols), canvasSize.height / CGFloat(rows))
            let ox = (canvasSize.width - cell * CGFloat(cols)) / 2
            let oy = (canvasSize.height - cell * CGFloat(rows)) / 2
            for (r, row) in art.enumerated() {
                for (c, ch) in row.enumerated() where ch == "#" || ch == "@" {
                    let rect = CGRect(
                        x: ox + CGFloat(c) * cell + 0.1,
                        y: oy + CGFloat(r) * cell + 0.1,
                        width: cell - 0.2,
                        height: cell - 0.2
                    )
                    let color: Color
                    if useDesktopTwoTier {
                        color = tint.opacity(ch == "@" ? glowAlpha : bodyAlpha)
                    } else {
                        color = ch == "@" ? Color.white : tint
                    }
                    ctx.fill(Path(rect), with: .color(color))
                }
            }
        }
    }
}

struct WaiWatchSkeletonCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -1

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.12)).frame(width: 72, height: 9)
            RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.11)).frame(height: 14)
            RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.10)).frame(width: 112, height: 11)
            HStack(spacing: 6) {
                Capsule().fill(Color.white.opacity(0.10)).frame(height: 30)
                Capsule().fill(Color.white.opacity(0.12)).frame(height: 30)
            }
            .padding(.top, 2)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(WaiWatchInk.card))
        .overlay {
            if !reduceMotion {
                GeometryReader { geo in
                    LinearGradient(
                        colors: [.clear, Color.white.opacity(0.16), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: geo.size.width * 0.6)
                    .offset(x: phase * geo.size.width * 1.4)
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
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
