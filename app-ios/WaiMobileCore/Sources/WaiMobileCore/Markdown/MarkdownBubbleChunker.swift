import Foundation

/// 移动端单条助手回复分泡后的一个气泡单元，保留块 AST 与末尾引用来源。
public struct MarkdownBubbleSegment: Equatable, Sendable {
    public let blocks: [MarkdownBlock]
    public let references: [CitationNormalizer.Reference]

    public init(blocks: [MarkdownBlock], references: [CitationNormalizer.Reference] = []) {
        self.blocks = blocks
        self.references = references
    }
}

/// 基于 MarkdownBlock AST 与水位合泡的移动端气泡切分器，兼顾流式单调稳定性与结构完整。
public enum MarkdownBubbleChunker {
    public static let shortReplyThreshold = 80
    public static let minBubbleChars = 90
    public static let coalesceMaxChars = 220
    public static let maxBubbles = 5

    private struct Unit {
        var blocks: [MarkdownBlock]
        var forcedBreakBefore: Bool
        var startsWithTitle: Bool
        var isHeavy: Bool
        var charCount: Int
    }

    public static func split(_ raw: String, isStreaming: Bool = false) -> [MarkdownBubbleSegment] {
        let normalized = CitationNormalizer.normalize(raw)
        let blocks = MarkdownParser.cachedParse(normalized.text, cacheResult: !isStreaming)
        guard !blocks.isEmpty else { return [] }

        let trimmedLen = normalized.text.trimmingCharacters(in: .whitespacesAndNewlines).count
        let hasHeavyOrRule = blocks.contains { isHeavyBlock($0) || isRule($0) }
        if blocks.count == 1 || (trimmedLen <= shortReplyThreshold && !hasHeavyOrRule) {
            return [MarkdownBubbleSegment(blocks: blocks, references: normalized.references)]
        }

        let units = buildSemanticUnits(from: blocks)
        guard !units.isEmpty else {
            return [MarkdownBubbleSegment(blocks: blocks, references: normalized.references)]
        }

        var groups = coalesceUnits(units)
        if groups.count > maxBubbles {
            groups = clampBubbleCount(groups, limit: maxBubbles)
        }

        return groups.enumerated().map { idx, group in
            MarkdownBubbleSegment(
                blocks: group,
                references: idx == groups.count - 1 ? normalized.references : []
            )
        }
    }

    // MARK: - 1. 语义原子单元（标题/粗体小标题/短引导句绑定下文，绝不产生孤立标题泡）

    private static func buildSemanticUnits(from blocks: [MarkdownBlock]) -> [Unit] {
        var units: [Unit] = []
        var i = 0
        var pendingBreak = false

        while i < blocks.count {
            let block = blocks[i]
            if isRule(block) {
                pendingBreak = true
                i += 1
                continue
            }

            if case .heading = block {
                var group: [MarkdownBlock] = [block]
                var heavy = false
                i += 1
                if i < blocks.count, !isRule(blocks[i]), !isHeading(blocks[i]) {
                    let next = blocks[i]
                    group.append(next)
                    heavy = isHeavyBlock(next)
                    i += 1
                    // 标题后的短引导句再紧跟代码/表格/列表时一并留在同泡。
                    if case .paragraph(let p) = next, isShortLeadIn(p, maxChars: 36),
                       i < blocks.count, isCodeOrTableOrList(blocks[i]) {
                        group.append(blocks[i])
                        heavy = true
                        i += 1
                    }
                }
                units.append(Unit(
                    blocks: group,
                    forcedBreakBefore: pendingBreak,
                    startsWithTitle: true,
                    isHeavy: heavy,
                    charCount: totalChars(of: group)
                ))
                pendingBreak = false
                continue
            }

            if case .paragraph(let text) = block {
                if isStandaloneBoldLabel(text), i + 1 < blocks.count, isBindableAfterBoldLabel(blocks[i + 1]) {
                    let next = blocks[i + 1]
                    let group = [block, next]
                    units.append(Unit(
                        blocks: group,
                        forcedBreakBefore: pendingBreak,
                        startsWithTitle: true,
                        isHeavy: isHeavyBlock(next),
                        charCount: totalChars(of: group)
                    ))
                    pendingBreak = false
                    i += 2
                    continue
                }

                if i + 1 < blocks.count {
                    let next = blocks[i + 1]
                    let bindsCodeOrTable = isShortLeadIn(text, maxChars: 36) && isCodeOrTable(next)
                    let bindsList = isShortLeadIn(text, maxChars: 18) && isList(next)
                    if bindsCodeOrTable || bindsList {
                        let group = [block, next]
                        units.append(Unit(
                            blocks: group,
                            forcedBreakBefore: pendingBreak,
                            startsWithTitle: false,
                            isHeavy: true,
                            charCount: totalChars(of: group)
                        ))
                        pendingBreak = false
                        i += 2
                        continue
                    }
                }
            }

            units.append(Unit(
                blocks: [block],
                forcedBreakBefore: pendingBreak,
                startsWithTitle: false,
                isHeavy: isHeavyBlock(block),
                charCount: blockChars(block)
            ))
            pendingBreak = false
            i += 1
        }

        return units
    }

    // MARK: - 2. 水位合泡（OpenClaw 风格 minChars / maxChars 区间合并）

    private static func coalesceUnits(_ units: [Unit]) -> [[MarkdownBlock]] {
        var result: [(blocks: [MarkdownBlock], chars: Int, endedHeavy: Bool)] = []

        for unit in units {
            guard var current = result.last else {
                result.append((unit.blocks, unit.charCount, unit.isHeavy))
                continue
            }

            let mustSplit = unit.forcedBreakBefore
                || unit.startsWithTitle
                || unit.isHeavy
                || current.endedHeavy
                || current.chars >= minBubbleChars
                || (current.chars + unit.charCount) > coalesceMaxChars

            if mustSplit {
                result.append((unit.blocks, unit.charCount, unit.isHeavy))
            } else {
                current.blocks.append(contentsOf: unit.blocks)
                current.chars += unit.charCount
                current.endedHeavy = unit.isHeavy
                result[result.count - 1] = current
            }
        }

        return result.map(\.blocks)
    }

    // MARK: - 3. 气泡数量封顶（防止长篇报告刷出十几条气泡）

    private static func clampBubbleCount(_ groups: [[MarkdownBlock]], limit: Int) -> [[MarkdownBlock]] {
        var working = groups
        while working.count > limit {
            var bestIdx = 0
            var bestCost = Int.max
            for idx in 0..<(working.count - 1) {
                let left = working[idx]
                let right = working[idx + 1]
                var cost = totalChars(of: left) + totalChars(of: right)
                if left.contains(where: isCodeOrTable) || right.contains(where: isCodeOrTable) {
                    cost += 600
                }
                if cost < bestCost {
                    bestCost = cost
                    bestIdx = idx
                }
            }
            working[bestIdx].append(contentsOf: working[bestIdx + 1])
            working.remove(at: bestIdx + 1)
        }
        return working
    }

    // MARK: - 辅助判定

    private static func isRule(_ block: MarkdownBlock) -> Bool {
        if case .rule = block { return true }
        return false
    }

    private static func isHeading(_ block: MarkdownBlock) -> Bool {
        if case .heading = block { return true }
        return false
    }

    private static func isList(_ block: MarkdownBlock) -> Bool {
        if case .list = block { return true }
        return false
    }

    private static func isCodeOrTable(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .code, .table: return true
        default: return false
        }
    }

    private static func isCodeOrTableOrList(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .code, .table, .list: return true
        default: return false
        }
    }

    private static func isBindableAfterBoldLabel(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .list, .code, .table, .quote, .paragraph: return true
        case .heading, .rule: return false
        }
    }

    private static func isHeavyBlock(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .code, .table, .quote:
            return true
        case .list(let items):
            return items.count >= 2 || blockChars(block) >= 60
        case .heading, .paragraph, .rule:
            return false
        }
    }

    private static func isStandaloneBoldLabel(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n"), trimmed.count <= 48 else { return false }
        var body = trimmed
        if body.hasSuffix("：") || body.hasSuffix(":") {
            body.removeLast()
            body = body.trimmingCharacters(in: .whitespaces)
        }
        for delim in ["**", "__"] where body.hasPrefix(delim) && body.hasSuffix(delim) && body.count > 4 {
            let inner = String(body.dropFirst(2).dropLast(2))
            if !inner.contains(delim) && !inner.trimmingCharacters(in: .whitespaces).isEmpty {
                return true
            }
        }
        return false
    }

    private static func isShortLeadIn(_ raw: String, maxChars: Int) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n"), trimmed.count <= maxChars else { return false }
        return trimmed.hasSuffix("：") || trimmed.hasSuffix(":")
    }

    private static func blockChars(_ block: MarkdownBlock) -> Int {
        switch block {
        case .heading(_, let text), .paragraph(let text):
            return text.count
        case .list(let items):
            return items.reduce(0) { $0 + $1.text.count }
        case .code(_, let code):
            return code.count
        case .quote(let lines):
            return lines.reduce(0) { $0 + $1.count }
        case .table(let header, let rows, _):
            let h = header.reduce(0) { $0 + $1.count }
            let r = rows.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } }
            return h + r
        case .rule:
            return 0
        }
    }

    private static func totalChars(of blocks: [MarkdownBlock]) -> Int {
        blocks.reduce(0) { $0 + blockChars($1) }
    }
}
