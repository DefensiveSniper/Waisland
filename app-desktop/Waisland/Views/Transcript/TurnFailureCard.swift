import SwiftUI

/// 报错卡尺寸常量（纯 AppKit 渲染见 `TurnFailureCardNSView`）。
enum TurnFailureCard {
    static let maxWidth: CGFloat = 560
    static let rawLines = 3
}

private struct TurnRetryKey: EnvironmentKey {
    static let defaultValue: ((UUID) -> Void)? = nil
}

private struct ConversationPaneWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// 报错卡点重试交给谁（按回复 id）；nil 时卡上不放按钮。
    var turnRetry: ((UUID) -> Void)? {
        get { self[TurnRetryKey.self] }
        set { self[TurnRetryKey.self] = newValue }
    }

    /// 主窗口会话区的宽（按 10pt 取整）；岛里为 nil。
    var conversationPaneWidth: CGFloat? {
        get { self[ConversationPaneWidthKey.self] }
        set { self[ConversationPaneWidthKey.self] = newValue }
    }
}
