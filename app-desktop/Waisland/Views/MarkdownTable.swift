import AppKit

// MARK: - 设计令牌(B 案「像素窗」)

/// 表格视觉常量:SwiftUI(MarkdownTableView)与 NSTextView(MarkdownNSRenderer/LayoutManager)
/// 两条渲染路径共用,保证同一张表在岛内与设置页里视觉一致。设计稿见 docs/mockups/island-md-table.html。
enum MarkdownTableStyle {
    // 几何
    static let cellHPad: CGFloat = 10
    static let cellVPad: CGFloat = 5
    /// 末行下方留白:比行间略宽,窗底的横滚条不贴着末行文字
    static let tableBottomPad: CGFloat = 9
    static let headerVPad: CGFloat = 8         // 表头行上下留白(精灵已移进窗头,表头不必再为它撑高)
    static let pixelStep: CGFloat = 4          // 阶梯像素角步长(两阶)
    static let borderWidth: CGFloat = 1.5
    static let spriteSize: CGFloat = 16
    static let spriteReserve: CGFloat = 22     // 精灵本身占的车道(16 + 右内边距)
    /// 复制按钮 18 + 与精灵的间距 7(SwiftUI 路径仍在表头右侧放精灵,要让出这条车道)。
    static let copyReserve: CGFloat = 25
    /// SwiftUI 路径表头右侧的 chrome 车道:复制按钮 + 精灵。文本视图路径已改成窗头,不占列宽。
    static var chromeReserve: CGFloat { spriteReserve + copyReserve }
    /// 列宽保底:装不下时各列先压到这里(短于它的列按自然宽),再不够就整表横滚
    static let minColumn: CGFloat = 88
    /// 已经要横滚时,文字列放宽到这里 —— 反正要滚,不必把每格压成细高条
    static let comfortColumn: CGFloat = 168
    /// 单个词(英文词、路径、id)保底宽的上限:更长的词在格内断开
    static let maxWordColumn: CGFloat = 200
    static let barLane: CGFloat = 56           // 刻度条车道宽
    static let barGap: CGFloat = 8             // 条与数字间距
    static let barHeight: CGFloat = 8
    static let barBlock: CGFloat = 4           // 4px 块 + 2px 空
    static let barSpace: CGFloat = 2

    // 字体
    static let headerFontNS = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let bodyFontNS = NSFont.systemFont(ofSize: 12)
    static let numberFontNS = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)

    // 代码块(B3 精灵窗标):同一像素窗家族,窗头带高度/字体独立
    static let codeTitleBar: CGFloat = 26
    static let codeHPad: CGFloat = 10
    static let codeFontNS = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    /// 代码行固定行高(约 1.5 倍):行距松一些,含中文的行(回退到苹方)也与纯英文行一样高
    static let codeLineHeight: CGFloat = 19
    /// 固定行高把多出的空间全加在字形上方;抬起一半,字形在行内上下居中
    static let codeBaselineRaise: CGFloat = 2
    /// 框线图的行高:字体自身行高,上下行的竖线才连得上
    static let codeGridLineHeight: CGFloat = ceil(NSLayoutManager().defaultLineHeight(for: codeFontNS))
    static let codeLangFontNS = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)

    // 色彩:灰阶 + WaiInk(running 蓝点亮榜首、standby 绿精灵),不引第五种彩色
    static let bg = NSColor(srgbRed: 0x14 / 255, green: 0x14 / 255, blue: 0x16 / 255, alpha: 1)
    static let border = NSColor(srgbRed: 0x2E / 255, green: 0x2E / 255, blue: 0x32 / 255, alpha: 1)
    static let headText = NSColor(srgbRed: 0x98 / 255, green: 0x98 / 255, blue: 0x9D / 255, alpha: 1)
    static let bodyText = NSColor.white.withAlphaComponent(0.85)
    static let numText = NSColor(srgbRed: 0xE4 / 255, green: 0xE4 / 255, blue: 0xE7 / 255, alpha: 1)
    static let headRule = NSColor(srgbRed: 0x97 / 255, green: 0x99 / 255, blue: 0x9B / 255, alpha: 0.5)
    static let rowSep = NSColor.white.withAlphaComponent(0.07)
    static let barFill = NSColor(srgbRed: 0x97 / 255, green: 0x99 / 255, blue: 0x9B / 255, alpha: 0.38)
    static let barTop = NSColor(srgbRed: 0x41 / 255, green: 0x8F / 255, blue: 0xDE / 255, alpha: 0.75)
    static let sprite = NSColor(srgbRed: 0x21 / 255, green: 0xC4 / 255, blue: 0x5E / 255, alpha: 1)
}

// MARK: - 列度量

/// 表格布局的唯一事实源:实测每列内容宽度分配列宽(修「列宽跟字符不匹配」的根因),
/// 识别数字列(auto 对齐→右对齐+等宽数字),并裁定哪一列画像素刻度条。
struct MarkdownTableMetrics {
    struct Column {
        var contentWidth: CGFloat          // 内容区宽,不含水平内边距
        var align: MarkdownTableAlign      // 已解析,不再含 .auto
        var isNumeric: Bool
        var hasBar: Bool
    }

    let columns: [Column]
    /// 表格实际总宽:内容自适应,窄表收拢、宽表钳到可用宽,不恒铺满气泡。
    let width: CGFloat
    /// 刻度条列各体行的归一化值(nil = 该行此格为空);无刻度条列时为空数组。
    let barFractions: [CGFloat?]
    /// 是否为最大值行(条用 running 蓝点亮)。
    let barHighlights: [Bool]
    /// 刻度条列里数字的右对齐车道宽(条画在车道左侧,右缘恒定不随位数抖动)。
    let barNumberLane: CGFloat

    /// `reserve`:表头右侧另需让出的车道(SwiftUI 路径放精灵用;文本视图路径为 0)。
    init(header: [String], rows: [[String]], aligns: [MarkdownTableAlign], availableWidth: CGFloat,
         reserve: CGFloat = 0) {
        let S = MarkdownTableStyle.self
        let cols = max(header.count, rows.map(\.count).max() ?? 0)
        guard cols > 0 else {
            columns = []; width = 0; barFractions = []; barHighlights = []; barNumberLane = 0
            return
        }

        func cell(_ row: [String], _ i: Int) -> String { i >= 0 && i < row.count ? row[i] : "" }

        // 数字列识别:所有非空体格都能解析为数值(允许 $/%/千分位/k/M 等常见修饰)
        var numeric = [Bool](repeating: false, count: cols)
        var values = [[Double?]](repeating: [], count: cols)
        for c in 0..<cols {
            values[c] = rows.map { Self.numericValue(cell($0, c)) }
            let nonEmpty = rows.map { cell($0, c) }.filter { !$0.isEmpty }
            numeric[c] = !nonEmpty.isEmpty && nonEmpty.allSatisfy { Self.numericValue($0) != nil }
        }

        // 自然宽:表头与体格实测取大;最长的词决定该列的保底宽
        var naturals = [CGFloat](repeating: 0, count: cols)
        var numberLanes = [CGFloat](repeating: 0, count: cols)
        var words = [CGFloat](repeating: 0, count: cols)
        for c in 0..<cols {
            var w = Self.textWidth(cell(header, c), font: S.headerFontNS)
            var word = Self.longestWordWidth(cell(header, c), font: S.headerFontNS)
            var lane: CGFloat = 0
            let font = numeric[c] ? S.numberFontNS : S.bodyFontNS
            for r in rows {
                let cw = Self.textWidth(cell(r, c), font: font)
                lane = max(lane, cw)
                w = max(w, cw)
                word = max(word, Self.longestWordWidth(cell(r, c), font: font))
            }
            naturals[c] = max(20, ceil(w) + 2)
            numberLanes[c] = max(16, ceil(lane) + 2)
            words[c] = ceil(word) + 2
        }

        // 刻度条候选:数字列、≥3 个值、≥2 个不同值、全非负、且不是 1..n 序号列
        var barCol: Int? = nil
        for c in 0..<cols where numeric[c] {
            let vs = values[c].compactMap { $0 }
            guard vs.count >= 3, Set(vs).count >= 2, vs.min() ?? -1 >= 0 else { continue }
            if vs == (1...vs.count).map(Double.init) { continue }   // 序号列不画条
            barCol = c
            break
        }
        // 装不下可以横滚,刻度条车道照开
        if let b = barCol { naturals[b] = max(naturals[b], numberLanes[b] + S.barGap + S.barLane) }

        let usable = availableWidth - CGFloat(cols) * S.cellHPad * 2 - reserve
        let sum = naturals.reduce(0, +)
        // 数字列、刻度条列不折行;文字列保底到最长的词(封顶)与 minColumn 中较大者
        let atomic = (0..<cols).map { numeric[$0] || $0 == barCol }
        let mins = (0..<cols).map { c in
            atomic[c] ? naturals[c] : min(naturals[c], max(S.minColumn, min(words[c], S.maxWordColumn)))
        }
        let minSum = mins.reduce(0, +)

        var widths = naturals
        if sum <= usable {
            // 内容自适应:装得下就按自然宽收拢,不铺满气泡
        } else if minSum <= usable {
            // 压一压装得下:各列从保底宽出发,剩余宽按「还差多少到自然宽」分
            let extra = usable - minSum
            let slack = (0..<cols).map { naturals[$0] - mins[$0] }
            let totalSlack = slack.reduce(0, +)
            widths = (0..<cols).map { c in
                totalSlack > 0 ? mins[c] + extra * slack[c] / totalSlack : mins[c]
            }
        } else {
            // 保底宽也装不下:整表宽过窗、窗内横滚,文字列放宽到舒适宽,少折几行
            widths = (0..<cols).map { c in
                atomic[c] ? naturals[c] : min(naturals[c], max(mins[c], S.comfortColumn))
            }
        }

        width = widths.reduce(0, +) + CGFloat(cols) * S.cellHPad * 2 + reserve

        columns = (0..<cols).map { c in
            let resolved: MarkdownTableAlign = {
                let a = c < aligns.count ? aligns[c] : .auto
                if a == .auto { return numeric[c] ? .trailing : .leading }
                return a
            }()
            return Column(contentWidth: widths[c], align: resolved,
                          isNumeric: numeric[c], hasBar: c == barCol)
        }

        if let b = barCol {
            let vs = values[b].compactMap { $0 }
            let maxV = vs.max() ?? 1
            barFractions = values[b].map { $0.map { CGFloat(maxV > 0 ? $0 / maxV : 0) } }
            barHighlights = values[b].map { $0 == maxV }
            barNumberLane = numberLanes[b]
        } else {
            barFractions = []; barHighlights = []; barNumberLane = 0
        }
    }

    // MARK: 数值解析与测宽

    /// 宽松数值解析:`$1,234`、`929`、`85%`、`3.5k`、`-2`、`4x` 都算数;返回换算后的量级
    /// (k/M/B 乘出,供刻度条归一化)。解析失败返回 nil。
    static func numericValue(_ raw: String) -> Double? {
        var t = raw.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, t.count <= 24 else { return nil }
        if let f = t.first, "$¥€#+".contains(f) { t.removeFirst() }
        var mult = 1.0
        if let l = t.last {
            switch l {
            case "%", "x", "×": t.removeLast()
            case "k", "K": mult = 1e3; t.removeLast()
            case "M": mult = 1e6; t.removeLast()
            case "B", "G": mult = 1e9; t.removeLast()
            default: break
            }
        }
        t = t.replacingOccurrences(of: ",", with: "")
        guard !t.isEmpty, t.rangeOfCharacter(from: .decimalDigits) != nil,
              let v = Double(t) else { return nil }
        return v * mult
    }

    private static let measureCache = NSCache<NSString, NSNumber>()

    /// 代码行等「原样文本」测宽:不剥任何标记(代码里的星号/反引号是真字符)。
    static func rawTextWidth(_ s: String, font: NSFont) -> CGFloat {
        guard !s.isEmpty else { return 0 }
        let key = "raw|\(font.pointSize)|\(font.fontName)|\(s)" as NSString
        if let n = measureCache.object(forKey: key) { return CGFloat(n.doubleValue) }
        let w = (s as NSString).size(withAttributes: [.font: font]).width
        measureCache.setObject(NSNumber(value: Double(w)), forKey: key)
        return w
    }

    /// 实测单元格渲染宽:按渲染时的同一套行内样式排出来再量(行内代码等宽、粗体加粗、
    /// 链接只留可见文字、公式成 Unicode)—— 剥掉标记按正文字体量会少算,列就窄了。
    /// 结果按「字体|内容」缓存,流式重渲染直接命中。
    static func textWidth(_ s: String, font: NSFont) -> CGFloat {
        guard !s.isEmpty else { return 0 }
        let key = "\(font.pointSize)|\(font.fontName)|\(s)" as NSString
        if let n = measureCache.object(forKey: key) { return CGFloat(n.doubleValue) }
        let w = ceil(styled(s, font: font).size().width)
        measureCache.setObject(NSNumber(value: Double(w)), forKey: key)
        return w
    }

    /// 最长的「不该被拦腰截断」的一段:空白处可断,中日韩字符每个字之间都可断,
    /// 其余连在一起的(英文词、路径、id、数字、行内代码)算一个词。同样按渲染样式量。
    static func longestWordWidth(_ s: String, font: NSFont) -> CGFloat {
        guard !s.isEmpty else { return 0 }
        let key = "word|\(font.pointSize)|\(font.fontName)|\(s)" as NSString
        if let n = measureCache.object(forKey: key) { return CGFloat(n.doubleValue) }
        let rendered = styled(s, font: font)
        let text = rendered.string as NSString
        var longest: CGFloat = 0
        var start: Int?
        func flush(_ end: Int) {
            if let from = start, end > from {
                let piece = rendered.attributedSubstring(from: NSRange(location: from, length: end - from))
                longest = max(longest, piece.size().width)
            }
            start = nil
        }
        var i = 0
        while i < text.length {
            let range = text.rangeOfComposedCharacterSequence(at: i)
            let ch = text.substring(with: range)
            if ch.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) || $0 == "\u{2028}" }) {
                flush(range.location)
            } else if ch.unicodeScalars.contains(where: { $0.value >= 0x2E80 }) {
                flush(range.location)
                longest = max(longest, rendered.attributedSubstring(from: range).size().width)
            } else if start == nil {
                start = range.location
            }
            i = NSMaxRange(range)
        }
        flush(text.length)
        let w = ceil(longest)
        measureCache.setObject(NSNumber(value: Double(w)), forKey: key)
        return w
    }

    private static func styled(_ s: String, font: NSFont) -> NSAttributedString {
        MarkdownNSRenderer.inline(s, font: font, color: .white)
    }
}

/// 把解析后的表格还原成规范的 GFM 原文,供「复制表格」使用。
/// 单元格里存的就是原始行内 Markdown(`**粗**`、`$公式$`),所以还原是无损的;
/// 竖线按 GFM 规矩转义,免得粘回去把列拆坏。
enum MarkdownTableSource {
    static func markdown(header: [String], rows: [[String]],
                         aligns: [MarkdownTableAlign]) -> String {
        let cols = max(header.count, rows.map(\.count).max() ?? 0)
        guard cols > 0 else { return "" }

        func cell(_ row: [String], _ i: Int) -> String {
            let raw = i >= 0 && i < row.count ? row[i] : ""
            return raw.replacingOccurrences(of: "|", with: "\\|")
        }
        func line(_ row: [String]) -> String {
            "| " + (0..<cols).map { cell(row, $0) }.joined(separator: " | ") + " |"
        }
        let ruler = (0..<cols).map { c -> String in
            switch c < aligns.count ? aligns[c] : .auto {
            case .auto: return "---"
            case .leading: return ":---"
            case .center: return ":---:"
            case .trailing: return "---:"
            }
        }
        return ([line(header), "| " + ruler.joined(separator: " | ") + " |"]
                + rows.map(line)).joined(separator: "\n")
    }
}
