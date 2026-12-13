import AppKit

/// 分段回复的增量组合器:把「步骤车道 + 封板段 + 流式尾巴」拼进**同一个** NSTextStorage,
/// 让整条回复共享一个选择域(跨 circle 拖选/复制连续),同时保住分段渲染的性能账:
/// 封板段各自渲染并缓存,逐 token 更新只替换尾段的字符范围 —— 前缀的排版、
/// 用户选区、代码块按钮几何全部原地存活。
///
/// 结构约定:storage = piece(0) ⧺ J ⧺ piece(1) ⧺ … ⧺ piece(n-1)。piece 是段渲染
/// 结果(块以 \n 收尾)或步骤车道占位行,J 是与块间距同高的段间隔行 —— 带「复制剔除」
/// 标记:跨段拖选复制只留上一段行尾的单个换行(不多出空行),选区高亮也跳过该行。
@MainActor
final class MarkdownSegmentComposer {
    /// 组合单元:正文段,或排在某段之前的步骤车道。
    enum Item: Equatable {
        case text(String)
        case lane(MarkdownStepLaneSpec)
        /// 答过的询问卡 / 审批卡,排在它那一段正文之前
        case receipt(MarkdownReceiptSpec)

        static func == (lhs: Item, rhs: Item) -> Bool {
            switch (lhs, rhs) {
            case let (.text(a), .text(b)): return a == b
            case let (.lane(a), .lane(b)): return a.isEqual(b)
            case let (.receipt(a), .receipt(b)): return a.isEqual(b)
            default: return false
            }
        }
    }

    /// 一次更新的落账,供调用方决定子控件(代码块按钮/引用角标)是否重建、重建到哪。
    struct Update {
        /// 本次替换的起始字符位;该位置之前的内容与几何未被触碰。
        let replacedFrom: Int
        /// 稳定前缀长度 = 封板部分的字符数(不含尾巴及其前导间隔)。
        let stablePrefixLength: Int
        /// 稳定前缀是否变化(新段封板/宽度变化/首次组合);逐 token 尾巴更新为 false。
        let stablePrefixChanged: Bool
    }

    private var items: [Item] = []
    /// 各项渲染时实际用到的可用宽(车道为 0);宽度变化而它们都没变时不动 storage,只重新折行。
    private var renderWidths: [CGFloat] = []
    private var pieceLengths: [Int] = []
    private var stableCount = 0
    private(set) var stableLength = 0
    private var cacheResult = true
    private var hasComposed = false
    /// 当前组合所用宽度;sizeThatFits 据此判断是否需要按真宽重组。
    private(set) var width: CGFloat = -1
    private var typography = MarkdownTypography.island

    /// 组合/增量更新。`stable` 是封板部分(车道与正文段交替),`tail` 是仍在流式的尾巴。
    /// 返回 nil 表示输入与上次完全一致,storage 未被触碰(历史气泡重复 update 不清用户选区)。
    func update(storage: NSTextStorage, stable: [Item], tail: String,
                cacheResult: Bool, width: CGFloat, typography: MarkdownTypography = .island) -> Update? {
        let newItems = tail.isEmpty ? stable : stable + [.text(tail)]
        guard !hasComposed || newItems != items || cacheResult != self.cacheResult
                || width != self.width || typography != self.typography else { return nil }

        // Skip effectiveWidth checks for unchanged stable segments when width is unchanged.
        let widthChanged = !hasComposed || width != self.width
        var common = 0
        if hasComposed, typography == self.typography {
            let limit = min(items.count, newItems.count)
            while common < limit, items[common] == newItems[common] {
                if widthChanged {
                    let isTail = !tail.isEmpty && common == newItems.count - 1
                    let effWidth = Self.effectiveWidth(newItems[common],
                                                       cacheResult: isTail ? cacheResult : true,
                                                       width: width)
                    if effWidth != renderWidths[common] { break }
                }
                common += 1
            }
            // 缓存档位翻转(turn 收尾):最后一段按定稿档重渲一次,让最终结果落缓存。
            if cacheResult != self.cacheResult { common = min(common, max(0, newItems.count - 1)) }
            if common == newItems.count, newItems.count == items.count {
                self.width = width
                return nil
            }
        }

        let joiner = MarkdownNSRenderer.segmentJoiner(typography)
        let jLen = joiner.length
        var lengths = Array(pieceLengths.prefix(common))
        var newWidths = Array(renderWidths.prefix(common))
        let suffix = NSMutableAttributedString()
        for i in common..<newItems.count {
            var span = 0
            // 车道、回执自带上下留白,两侧再叠段间隔会把它推离正文;正文段之间照旧。
            if i > 0, !Self.isLane(newItems[i]), !Self.isLane(newItems[i - 1]) {
                suffix.append(joiner)
                span += jLen
            }
            let isTail = !tail.isEmpty && i == newItems.count - 1
            let (piece, effWidth) = Self.renderWithWidth(newItems[i],
                                                         cacheResult: isTail ? cacheResult : true,
                                                         width: width, typography: typography)
            span += piece.length
            lengths.append(span)          // 每项含其前导间隔,前缀长度才能直接求和
            newWidths.append(effWidth)
            suffix.append(piece)
        }
        Self.detachCodeFrames(in: suffix)
        // 替换点落在第 common 项的前导间隔上(common=0 即整条);前缀分毫不动。
        let start = lengths.prefix(common).reduce(0, +)
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: start, length: storage.length - start),
                                  with: suffix)
        storage.endEditing()

        // 前缀内容变了、或前缀边界后移(尾巴原文封板成段,piece 原地复用)都算变化:
        // 两种情况下调用方都要按新前缀重建代码块按钮/角标。
        let newStable = lengths.prefix(stable.count).reduce(0, +)
        let prefixChanged = common < stable.count || newStable != stableLength
        items = newItems
        renderWidths = newWidths
        pieceLengths = lengths
        stableCount = stable.count
        stableLength = newStable
        self.cacheResult = cacheResult
        self.width = width
        self.typography = typography
        hasComposed = true
        return Update(replacedFrom: start,
                      stablePrefixLength: newStable,
                      stablePrefixChanged: prefixChanged)
    }

    /// 路径小标签插入或移除图标占位符后同步各段长度，保证下次流式增量替换起点准确。
    func applyLengthEdits(_ edits: [(location: Int, delta: Int)]) {
        guard !edits.isEmpty, !pieceLengths.isEmpty else { return }
        for edit in edits {
            var offset = 0
            for i in pieceLengths.indices {
                let end = offset + pieceLengths[i]
                if edit.location >= offset && (edit.location < end || i == pieceLengths.count - 1) {
                    pieceLengths[i] = max(0, pieceLengths[i] + edit.delta)
                    break
                }
                offset = end
            }
        }
        stableLength = pieceLengths.prefix(stableCount).reduce(0, +)
    }

    /// 代码块、表格的窗宽与横滚位置随视图走:换成本视图自己的一份,同块的窗头行与正文仍共用同一实例。
    private static func detachCodeFrames(in text: NSMutableAttributedString) {
        var copies: [ObjectIdentifier: MarkdownScrollFrame] = [:]
        let whole = NSRange(location: 0, length: text.length)
        for key in [NSAttributedString.Key.mdCodeFrame, .mdCodeTitleRow,
                    .mdTableFrame, .mdTableTitleRow, .mdScrollFrame] {
            text.enumerateAttribute(key, in: whole, options: []) { value, range, _ in
                guard let spec = value as? MarkdownScrollFrame else { return }
                let copy = copies[ObjectIdentifier(spec)] ?? spec.detachedCopy()
                copies[ObjectIdentifier(spec)] = copy
                text.addAttribute(key, value: copy, range: range)
            }
        }
    }

    /// 自带留白的占位项(步骤车道、回执卡)
    private static func isLane(_ item: Item) -> Bool {
        switch item {
        case .lane, .receipt: return true
        case .text: return false
        }
    }

    private static func effectiveWidth(_ item: Item, cacheResult: Bool, width: CGFloat) -> CGFloat {
        switch item {
        case .receipt:
            return MarkdownReceiptSpec.cardWidth(available: width)
        case .text(let raw):
            return MarkdownNSRenderer.effectiveWidth(raw, available: width, cacheResult: cacheResult)
        case .lane:
            return 0
        }
    }

    private static func renderWithWidth(_ item: Item, cacheResult: Bool, width: CGFloat,
                                        typography: MarkdownTypography) -> (NSAttributedString, CGFloat) {
        switch item {
        case .text(let raw):
            return MarkdownNSRenderer.renderWithWidth(raw, cacheResult: cacheResult,
                                                      availableWidth: width, typography: typography)
        case .lane(let spec):
            return (MarkdownNSRenderer.stepLanePlaceholder(spec), 0)
        case .receipt(let spec):
            return (MarkdownNSRenderer.receiptPlaceholder(spec, width: width),
                    MarkdownReceiptSpec.cardWidth(available: width))
        }
    }
}
