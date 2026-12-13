import AppKit
import WaiMobileCore

/// 桌面端行内公式回填入口：复用 WaiMobileCore 引擎并附加复制还原用的 `.mdMathSource`。
enum MathInline {
    typealias Span = WaiMobileCore.MathInline.Span

    static func mask(_ s: String) -> (masked: String, spans: [Span]) {
        WaiMobileCore.MathInline.mask(s)
    }

    static func restoreLineBreaks(_ target: NSMutableAttributedString) {
        WaiMobileCore.MathInline.restoreLineBreaks(target)
    }

    static func substitute(_ target: NSMutableAttributedString, spans: [Span],
                           font: NSFont, color: NSColor) {
        WaiMobileCore.MathInline.substitute(
            target, spans: spans, font: font, color: color, sourceAttributeKey: .mdMathSource
        )
    }
}
