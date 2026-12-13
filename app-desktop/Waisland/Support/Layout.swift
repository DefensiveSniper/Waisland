import CoreGraphics

/// Central place for the island's geometry. Tune these to taste.
enum Layout {
    // Collapsed = a pure-black bar wrapping the notch. Content lives in the wings:
    // logo + status on the LEFT, a single eye on the RIGHT (the center is the
    // camera-occluded notch). Bar width = leftWing + notchWidth + rightWing.
    static let leftWing: CGFloat = 170           // logo + status, left of the notch
    static let rightWing: CGFloat = 30           // the eye, right of the notch (→ right edge ≈ notch+30)
    static let collapsedHeight: CGFloat = 40

    static let expandedWidth: CGFloat = 680
    /// 多会话会话条(标题栏下一行 chips)的固定高度;显示时窗口同步增高这一段。
    static let sessionStripHeight: CGFloat = 28
    static let composerHeight: CGFloat = 116     // just the input + toolbar
    static let answeringHeight: CGFloat = 280    // grows downward to show the reply
    /// 会话区覆盖层（「/」面板 / 会话选择器 / 问答卡 / 展开的审批卡）在 composer 之上的统一预留高度。
    /// 下限由最高的一张卡决定：审批卡最坏 239pt（命令 5 行 + 理由 2 行）。
    static let overlayHeight: CGFloat = 240

    // 会话气泡内附件缩略图条的最大宽度（≈消息框宽度量级）。气泡两侧各 10pt 内
    // 边距、对侧留 ≥36pt 空白、会话区左右合计扣 30pt(16+12 外边距 + 2 收尾)，
    // 三者相加约 86pt，再留 4pt 余量 → expandedWidth − 90。WAI 用 send_image 连续
    // 堆叠多图时，缩略图条最宽也被钳在此值内不外溢撑形，超出即横向滚动回看。
    static let bubbleAttachmentsMaxWidth: CGFloat = expandedWidth - 90   // 680 → 590

    /// 附件方块边长：图片缩略图与文件图标块同尺寸，输入框与会话气泡共用（放不下
    /// 文件名，名字走悬停提示）。
    static let attachmentThumbSize: CGFloat = 32
    /// 输入框上方附件条高度 = 方块 + 上下各 1pt 内边距 + 2pt 松弛。窗口按此值 +
    /// composer 竖排间距(10) 让位。
    static let attachmentStripHeight: CGFloat = attachmentThumbSize + 4

    static let maxCornerRadius: CGFloat = 26
}
