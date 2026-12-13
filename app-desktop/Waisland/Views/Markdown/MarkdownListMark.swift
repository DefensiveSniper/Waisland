import AppKit

extension NSAttributedString.Key {
    /// 列表条目的行首记号(圆点、序号、勾选框),值为 `MarkdownListMark`,挂在整段上。
    /// 记号不进文本:选不中、复制不到,由 LayoutManager 画在首行左侧的留白里。
    static let mdListMark = NSAttributedString.Key("mdListMark")
    /// 段落左侧的悬挂留白不属于正文:选区高亮从该行第一个字开始,富文本复制不带这段缩进。
    static let mdHangingIndent = NSAttributedString.Key("mdHangingIndent")
}

/// 一个列表记号。每个条目一份(按对象身份比较),相邻条目的属性不会被并成一段。
final class MarkdownListMark: NSObject {
    /// 记号左缘到行框左缘的距离
    let lead: CGFloat
    private let label: NSAttributedString
    private let bullet: (diameter: CGFloat, centerAboveBaseline: CGFloat, color: NSColor)?

    /// 无序圆点直径占正文字号的比例；iPhone 与手表端用同一比例
    static let bulletScale: CGFloat = 0.4

    init(marker: String, lead: CGFloat, font: NSFont, color: NSColor) {
        self.lead = lead
        label = NSAttributedString(string: marker, attributes: [.font: font, .foregroundColor: color])
        // 圆点自绘成实心圆，竖直居中在大写字母高度中线（与中文字面中心一致）
        bullet = marker == "•"
            ? (ceil(font.pointSize * Self.bulletScale), font.capHeight / 2, color)
            : nil
    }

    /// `baseline` 为翻转坐标里的基线起点
    func draw(at baseline: NSPoint) {
        if let bullet {
            let d = bullet.diameter
            let rect = NSRect(x: baseline.x + 1, y: baseline.y - bullet.centerAboveBaseline - d / 2, width: d, height: d)
            bullet.color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return
        }
        label.draw(with: NSRect(x: baseline.x, y: baseline.y, width: 200, height: 40), options: [])
    }

    // MARK: 度量

    /// 流式时整张列表每次刷新都重渲,同一记号同一字号只量一次
    private static let metrics: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 512
        return cache
    }()

    private static func measured(_ key: String, _ measure: () -> CGFloat) -> CGFloat {
        if let hit = metrics.object(forKey: key as NSString) { return CGFloat(hit.doubleValue) }
        let value = measure()
        metrics.setObject(NSNumber(value: Double(value)), forKey: key as NSString)
        return value
    }

    /// 记号占的宽度,列表据此留出左侧空位
    static func width(of marker: String, font: NSFont) -> CGFloat {
        measured("w|\(marker)|\(font.pointSize)") {
            NSAttributedString(string: marker, attributes: [.font: font]).size().width
        }
    }

    /// 勾选框落在备用字体上,和正文同行时行高会多一点。记号不在文本里了,
    /// 这点高度由段后距补回,下一条的位置不变。
    static func extraLineHeight(of marker: String, font: NSFont, style: NSParagraphStyle) -> CGFloat {
        measured("x|\(marker)|\(font.pointSize)|\(style.lineSpacing)") {
            let sample = NSAttributedString(string: "字", attributes: [.font: font])
            let withMark = NSMutableAttributedString(string: marker + "\t", attributes: [.font: font])
            withMark.append(sample)
            return max(0, firstLineHeight(of: withMark, style: style) - firstLineHeight(of: sample, style: style))
        }
    }

    private static func firstLineHeight(of text: NSAttributedString, style: NSParagraphStyle) -> CGFloat {
        let line = NSMutableAttributedString(attributedString: text)
        line.append(NSAttributedString(string: "\n"))
        line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
        let storage = NSTextStorage(attributedString: line)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 100_000, height: 1_000))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return layout.lineFragmentUsedRect(forGlyphAt: 0, effectiveRange: nil).height
    }
}
