import AppKit
import SwiftTerm

/// 内置终端的字体与配色:底色 #191919 与 RightPanelInk.panel 对齐,前景白 0.88,ANSI 16 色按 Pantone 取色。
enum TerminalTheme {
    static let fontSize: CGFloat = 12
    static let scrollback = 10_000

    static let background = rgb(0x191919)
    static let foreground = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.88)
    static let caret = NSColor(srgbRed: 0.89, green: 0.89, blue: 0.89, alpha: 1)
    static let selection = rgb(0x418FDE, alpha: 0.35)          // 279 C

    /// 顺序:黑红绿黄蓝品青白,再接亮色八个
    static let ansi: [UInt32] = [
        0x333F48,  // 432 C
        0xF9423A,  // Warm Red C
        0x00B74F,  // 7481 C
        0xF0B323,  // 7409 C
        0x418FDE,  // 279 C
        0x8246AF,  // 2587 C
        0x00AEC7,  // 3125 C
        0xD9D9D6,  // Cool Gray 1 C
        0x75787B,  // Cool Gray 9 C
        0xFF585D,  // 178 C
        0x26D07C,  // 7479 C
        0xF6EB61,  // 7404 C
        0x69B3E7,  // 292 C
        0xA77BCA,  // 2577 C
        0x6AD1E3,  // 3105 C
        0xFFFFFF,
    ]

    static let fontFamilyKey = "desktop.terminal.fontFamily"
    static let fontSizeKey = "desktop.terminal.fontSize"
    static let fontSizeRange: ClosedRange<CGFloat> = 10...24

    static func preferredFont(defaults: UserDefaults = .standard) -> NSFont {
        let size = (defaults.object(forKey: fontSizeKey) as? Double).map { CGFloat($0) } ?? fontSize
        let family = defaults.string(forKey: fontFamilyKey).flatMap { $0.isEmpty ? nil : $0 }
        return font(family: family, size: min(max(size, fontSizeRange.lowerBound), fontSizeRange.upperBound))
    }

    @MainActor
    static func apply(to view: TerminalView) {
        view.font = preferredFont()
        view.changeScrollback(scrollback)
        view.installColors(ansi.map(terminalColor))
        view.nativeBackgroundColor = background
        view.nativeForegroundColor = foreground
        view.wantsLayer = true
        view.layer?.backgroundColor = background.cgColor
        view.caretColor = caret
        view.setCursorStyle(.steadyBlock)
        view.selectedTextBackgroundColor = selection
        // 自带的旧式滚动条常驻右侧一条浅色竖条;滚动走触控板与滚轮,不需要它
        view.subviews.compactMap { $0 as? NSScroller }.forEach { $0.isHidden = true }
    }

    /// 中文回退字体放大到正好占满两格:SwiftTerm 按列号摆字形,系统回退的苹方只有约 1.6 格宽,每个字后面会空一截。
    /// Menlo 排在苹方前面接走 ★ ✻ 这类单格符号;不用字符集限定,那会让每帧绘制慢十几倍。粗体由 SwiftTerm 另行派生,不带这层设置。
    static func font(size: CGFloat) -> NSFont {
        font(family: nil, size: size)
    }

    /// `family` 为空或本机没有时用 SF Mono(退回 Menlo / 系统等宽);中文回退按这个字体的格宽放大
    static func font(family: String?, size: CGFloat) -> NSFont {
        let base = family.flatMap { NSFontManager.shared.font(withFamily: $0, traits: [], weight: 5, size: size) }
            ?? NSFont(name: "SFMono-Regular", size: size)
            ?? NSFont(name: "Menlo-Regular", size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let glyph = base.glyph(withName: "W")
        let cell = glyph != 0 ? base.advancement(forGlyph: glyph).width : size * 0.6
        // 按回退后实际排出的字宽算倍数:按名字单独建的苹方实例与回退用的实例字宽不同
        let unscaled = cascading(base, scale: 1)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "中", attributes: [.font: unscaled]))
        let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        guard cell > 0, advance > 0 else { return unscaled }
        return cascading(base, scale: min(max(2 * cell / advance, 1), 1.3))
    }

    private static func cascading(_ base: NSFont, scale: CGFloat) -> NSFont {
        var matrix = CGAffineTransform(scaleX: scale, y: scale)
        let symbols = CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute: "Menlo-Regular"] as CFDictionary)
        let cjk = CTFontDescriptorCreateWithAttributes([
            kCTFontNameAttribute: cjkFontName,
            kCTFontMatrixAttribute: Data(bytes: &matrix, count: MemoryLayout<CGAffineTransform>.size),
        ] as CFDictionary)
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(base), [kCTFontCascadeListAttribute: [symbols, cjk]] as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, base.pointSize, nil) as NSFont
    }

    private static let cjkFontName = "PingFangSC-Regular"

    static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: alpha)
    }

    /// SwiftTerm 的颜色分量是 16 位,8 位值乘 257 才是同一色
    static func terminalColor(_ hex: UInt32) -> SwiftTerm.Color {
        SwiftTerm.Color(red: UInt16((hex >> 16) & 0xff) * 257,
                        green: UInt16((hex >> 8) & 0xff) * 257,
                        blue: UInt16(hex & 0xff) * 257)
    }
}

extension Notification.Name {
    static let terminalFontDidChange = Notification.Name("wai.terminalFontDidChange")
}
