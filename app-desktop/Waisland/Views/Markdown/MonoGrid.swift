import AppKit

/// 代码块的「终端网格」：把每个字形吸附到 ASCII 单元宽的整数倍。
///
/// ASCII 图表按终端约定绘制（一个汉字占两列），而 `monospacedSystemFont` 不含 CJK 字形，
/// 回退到 PingFang 后中文实测只有 1.6 倍 ASCII 宽 —— 每出现一个汉字，同列的竖线就漂一次。
/// 这里按实测宽吸附到最近的整数格，差值用 `.kern` 补回；不查 UAX #11 表，因为真正要对齐的
/// 是当前回退字体的**实际**步进，硬表反而会和回退字体打架。
enum MonoGrid {
    /// 只有要靠列对齐的文本才吸附网格:框线字符画的图,或有两行以上在中文之后还要对齐
    /// (后面跟着连续空格、制表符或 `|`)。中文宽度只影响它**后面**的列 —— 行尾注释里的中文
    /// (`x = 1  # 计数`)不必对齐,普通代码、中文说明与提示词按字体自然宽排,
    /// 吸附会把每个汉字撑到两格,字与字之间空出一截。纯 ASCII 吸附与否结果相同,直接不吸附。
    static func needsGrid(_ text: String) -> Bool {
        guard text.unicodeScalars.contains(where: { $0.value >= 0x80 }) else { return false }
        if hasBoxDrawing(text) { return true }
        var aligned = 0
        for line in text.split(separator: "\n") {
            let scalars = Array(line.unicodeScalars)
            var end = scalars.count
            while end > 0, scalars[end - 1] == " " || scalars[end - 1] == "\t" { end -= 1 }
            guard let wide = scalars[..<end].firstIndex(where: { $0.value >= 0x80 }) else { continue }
            let after = scalars[(wide + 1)..<end]
            let marked = after.contains("\t") || after.contains("|")
                || zip(after, after.dropFirst()).contains { $0 == " " && $1 == " " }
            if marked {
                aligned += 1
                if aligned >= 2 { return true }
            }
        }
        return false
    }

    /// 含框线字符(U+2500–U+259F):这类图上下行的竖线要接上,行高得收紧到字体本身的。
    static func hasBoxDrawing(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x2500...0x259F).contains($0.value) }
    }

    /// 代码块正文:要对齐列的走网格,其余按自然宽。
    static func codeAttributed(_ text: String, font: NSFont,
                               attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        needsGrid(text) ? attributed(text, font: font, attributes: attributes)
            : NSAttributedString(string: text, attributes: attributes)
    }

    /// 代码块最宽一行的实际宽度,与 `codeAttributed` 同一口径(窗宽、溢出量都按它算)。
    static func codeWidth(_ text: String, font: NSFont) -> CGFloat {
        guard !needsGrid(text) else { return maxGridWidth(text, font: font) }
        return text.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) {
            max($0, (String($1) as NSString).size(withAttributes: [.font: font]).width)
        }
    }

    /// 一格 = ASCII 步进。等宽字体里所有 ASCII 同宽，取 "0" 即可。
    static func cellWidth(_ font: NSFont) -> CGFloat {
        cached("\u{1}cell", font: font) { ("0" as NSString).size(withAttributes: [.font: font]).width }
    }

    /// 该字符占几格。近零宽（组合记号）记 0，其余至少 1 格。
    static func cells(_ ch: Character, font: NSFont) -> Int {
        let cell = cellWidth(font)
        guard cell > 0 else { return 1 }
        if isPlainASCII(ch) { return 1 }
        let measured = advance(ch, font: font)
        if measured < cell * 0.25 { return 0 }
        return max(1, Int((measured / cell).rounded()))
    }

    /// 一行的网格宽 = 格数 × 单元宽。代码块窗宽/溢出量都按它算，才与 kern 后的实际排版一致。
    static func gridWidth(_ line: String, font: NSFont) -> CGFloat {
        guard !line.isEmpty else { return 0 }
        return CGFloat(line.reduce(0) { $0 + cells($1, font: font) }) * cellWidth(font)
    }

    /// 多行文本里最宽一行的网格宽。
    static func maxGridWidth(_ text: String, font: NSFont) -> CGFloat {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { max($0, gridWidth(String($1), font: font)) }
    }

    /// 按网格吸附后的富文本：连续同补偿量的字符合成一个 run，纯 ASCII 代码零额外 run。
    static func attributed(_ text: String, font: NSFont,
                           attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let cell = cellWidth(font)
        let out = NSMutableAttributedString()
        var buffer = ""
        var bufferKern: CGFloat = 0

        func flush() {
            guard !buffer.isEmpty else { return }
            var attrs = attributes
            if bufferKern != 0 { attrs[.kern] = bufferKern }
            out.append(NSAttributedString(string: buffer, attributes: attrs))
            buffer.removeAll(keepingCapacity: true)
        }

        for ch in text {
            let k = kern(ch, font: font, cell: cell)
            if k != bufferKern { flush(); bufferKern = k }
            buffer.append(ch)
        }
        flush()
        return out
    }

    // MARK: 内部

    /// 该字符要补多少横向间距才落到整格。ASCII/换行天然对齐，直接 0。
    private static func kern(_ ch: Character, font: NSFont, cell: CGFloat) -> CGFloat {
        guard cell > 0, !isPlainASCII(ch), !ch.isNewline else { return 0 }
        let measured = advance(ch, font: font)
        guard measured > 0 else { return 0 }
        let target = CGFloat(max(1, Int((measured / cell).rounded()))) * cell
        let delta = target - measured
        return abs(delta) < 0.01 ? 0 : delta
    }

    /// 单个字符在该字体下的实测步进（含回退字体）。
    private static func advance(_ ch: Character, font: NSFont) -> CGFloat {
        cached(String(ch), font: font) { (String(ch) as NSString).size(withAttributes: [.font: font]).width }
    }

    private static func isPlainASCII(_ ch: Character) -> Bool {
        ch.unicodeScalars.count == 1 && ch.unicodeScalars.first!.value < 0x80
    }

    private static let cache = NSCache<NSString, NSNumber>()

    private static func cached(_ key: String, font: NSFont, _ make: () -> CGFloat) -> CGFloat {
        let k = "\(font.fontName)|\(font.pointSize)|\(key)" as NSString
        if let hit = cache.object(forKey: k) { return CGFloat(hit.doubleValue) }
        let value = make()
        cache.setObject(NSNumber(value: Double(value)), forKey: k)
        return value
    }
}
