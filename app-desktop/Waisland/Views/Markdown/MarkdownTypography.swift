import SwiftUI

/// 正文的排版参数。岛是窄面板,主窗口会话区一行更长,各用一套;代码块与表格自带样式,不随它变。
struct MarkdownTypography: Hashable {
    var bodySize: CGFloat
    /// 行与行之间额外加的距离
    var lineSpacing: CGFloat
    var listItemSpacing: CGFloat
    /// 块与块之间那一行空行的字号
    var blockGap: CGFloat
    /// 一级、二级、三级及以下标题的字号
    var headingSizes: [CGFloat]

    static let island = MarkdownTypography(bodySize: 13, lineSpacing: 1.5, listItemSpacing: 2, blockGap: 7,
                                           headingSizes: [17, 15, 14])
    static let desktop = MarkdownTypography(bodySize: 14, lineSpacing: 4.5, listItemSpacing: 8, blockGap: 10,
                                            headingSizes: [19, 17, 15])

    var bodyFont: NSFont { NSFont.systemFont(ofSize: bodySize) }

    func headingSize(_ level: Int) -> CGFloat {
        headingSizes[min(max(level, 1), headingSizes.count) - 1]
    }

    /// 进渲染缓存键:同一段原文在两套排版下各存一份
    var cacheTag: String { "\(bodySize)/\(lineSpacing)/\(listItemSpacing)/\(blockGap)" }
}

private struct MarkdownTypographyKey: EnvironmentKey {
    static let defaultValue = MarkdownTypography.island
}

extension EnvironmentValues {
    var markdownTypography: MarkdownTypography {
        get { self[MarkdownTypographyKey.self] }
        set { self[MarkdownTypographyKey.self] = newValue }
    }
}
