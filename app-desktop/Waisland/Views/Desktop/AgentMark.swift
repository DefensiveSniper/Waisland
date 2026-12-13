import SwiftUI

/// WAI 自己与经 hook 上报会话的三家外部智能体。
enum AgentKind: String, Codable, CaseIterable, Sendable {
    case wai, claude, codex, deepseek

    var displayName: String {
        switch self {
        case .wai: return "WAI"
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .deepseek: return "DeepSeek"
        }
    }

    /// 拿不到标题时的行文案。
    var untitled: String {
        switch self {
        case .wai: return "WAI 会话"
        case .claude: return "Claude Code 会话"
        case .codex: return "Codex 会话"
        case .deepseek: return "DeepSeek 会话"
        }
    }
}

/// 智能体 logo:Claude 星芒、Codex 用 OpenAI 结、DeepSeek 鲸,都是官方图形只留图案;WAI 用像素小人。
/// 侧边栏行、设置 ▸ 智能体、首页全景画布共用;不取本机 App 图标,各机器上看到的一样。
struct AgentMark: View {
    let kind: AgentKind?
    var size: CGFloat = 15

    var body: some View {
        if kind == .wai {
            PixelSpriteStatic(tint: .white, size: size)
        } else if let logo = kind.flatMap(AgentLogo.official) {
            AgentLogoShape(logo: logo)
                .fill(logo.color)
                .frame(width: size, height: size)
        } else {
            UnknownAgentTile()
                .frame(width: size, height: size)
        }
    }
}

/// 一枚官方图形:路径、它自己的画布与颜色。
struct AgentLogo {
    let path: CGPath
    let viewBox: CGRect
    let color: Color

    /// 颜色:Claude 取 Claude.app 图标的橙,DeepSeek 取品牌蓝;Codex 在深色界面上用白
    static let claude = make(AgentMarkPaths.claude, AgentMarkPaths.claudeViewBox, 0xEC7B4F)
    static let openAI = make(AgentMarkPaths.openAI, AgentMarkPaths.openAIViewBox, 0xFFFFFF)
    static let deepseek = make(AgentMarkPaths.deepseek, AgentMarkPaths.deepseekViewBox, 0x4D6BFE)

    static func official(_ kind: AgentKind) -> AgentLogo? {
        switch kind {
        case .claude: return claude
        case .codex: return openAI
        case .deepseek: return deepseek
        case .wai: return nil
        }
    }

    private static func make(_ d: String, _ viewBox: CGRect, _ hex: UInt32) -> AgentLogo? {
        guard let path = SVGPath.parse(d) else { return nil }
        return AgentLogo(path: path, viewBox: viewBox, color: Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                                      blue: Double(hex & 0xFF) / 255))
    }
}

/// 把官方图形按它的画布等比缩放进方框,居中。
struct AgentLogoShape: Shape {
    let logo: AgentLogo

    func path(in rect: CGRect) -> Path {
        let box = logo.viewBox
        let scale = min(rect.width / box.width, rect.height / box.height)
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                          tx: rect.midX - box.midX * scale, ty: rect.midY - box.midY * scale)
        return Path(logo.path).applying(transform)
    }
}

/// 来源不明的会话:灰色终端块。
private struct UnknownAgentTile: View {
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / 14
            context.scaleBy(x: scale, y: scale)
            context.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: 14, height: 14), cornerRadius: 3.5),
                         with: .color(Color.white.opacity(0.18)))
            var prompt = Path()
            prompt.move(to: CGPoint(x: 3.6, y: 4.6))
            prompt.addLine(to: CGPoint(x: 6.2, y: 7))
            prompt.addLine(to: CGPoint(x: 3.6, y: 9.4))
            prompt.move(to: CGPoint(x: 7.4, y: 9.6))
            prompt.addLine(to: CGPoint(x: 10.6, y: 9.6))
            context.stroke(prompt, with: .color(Color.white.opacity(0.8)),
                           style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
    }
}
