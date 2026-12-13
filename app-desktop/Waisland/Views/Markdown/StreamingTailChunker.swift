import Foundation

/// 流式尾巴分块:把仍在增长的长回复切成「已写完的块组」+「最后正在写的那块」。
///
/// 为什么:单段回复的尾巴就是全文,每 80ms 一次 flush 都要整段重新解析、重排版 ——
/// 12k 字时一次就要二十多毫秒,流式越到后面越卡(O(n²))。切块后已写完的块各自
/// 渲染一次并进缓存,组合器的公共前缀比较让它们原地不动,每次只重渲最后一块。
///
/// 切点必须让「分开渲染」与「整段渲染」等价,所以只在满足下列条件的空行处切:
/// - 前文的代码围栏、`$$` 公式、`<details>` 都已闭合;
/// - 空行后的下一行顶格且不是列表项 / 引用 / 表格 —— 否则可能是列表续行或同一列表的下一项
///   (有序列表从中间切开会重新编号)。
/// 含引用角标的回复整段不切:角标编号与来源列表按渲染单元各算一份,切开会冒出多份来源。
/// 块间隔与块内间距同高,切开前后视觉一致;turn 收尾后回到整段渲染(定稿入缓存)。
enum StreamingTailChunker {
    /// 每块至少这么长(UTF-16)才切出来:块太碎时组合器的段间比较与段数都会膨胀。
    static let minChunk = 1500

    private struct MemoEntry {
        let minChunk: Int
        let prefix: String
        let prefixUTF16Length: Int
        let sealedChunks: [String]
        let hasCitation: Bool
    }

    private final class MemoStore: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [MemoEntry] = []

        func match(_ tail: String, ns: NSString, minChunk: Int) -> MemoEntry? {
            lock.lock()
            defer { lock.unlock() }
            let n = ns.length
            // Prefer the longest matching prefix for this minChunk.
            var best: MemoEntry?
            for entry in entries where entry.minChunk == minChunk && n >= entry.prefixUTF16Length {
                if let current = best, entry.prefixUTF16Length <= current.prefixUTF16Length { continue }
                if tail.hasPrefix(entry.prefix) {
                    best = entry
                }
            }
            return best
        }

        func record(_ entry: MemoEntry) {
            lock.lock()
            defer { lock.unlock() }
            if let idx = entries.firstIndex(where: {
                $0.minChunk == entry.minChunk && entry.prefix.hasPrefix($0.prefix)
            }) {
                entries[idx] = entry
            } else {
                entries.append(entry)
                if entries.count > 4 { entries.removeFirst() }
            }
        }
    }

    private static let memo = MemoStore()

    static func chunks(_ tail: String, minChunk: Int = minChunk) -> [String] {
        let ns = tail as NSString
        let n = ns.length
        guard n > minChunk * 2 else { return [tail] }

        // Reuse sealed prefix cuts for monotonically growing streaming tails.
        if let hit = memo.match(tail, ns: ns, minChunk: minChunk) {
            if hit.hasCitation { return [tail] }
            if hit.prefixUTF16Length < n, canStartChunk(ns, at: hit.prefixUTF16Length) {
                let remainder = ns.substring(from: hit.prefixUTF16Length)
                if remainder.contains("]("), !CitationNormalizer.normalize(remainder).references.isEmpty {
                    memo.record(MemoEntry(minChunk: minChunk, prefix: tail, prefixUTF16Length: n,
                                          sealedChunks: [], hasCitation: true))
                    return [tail]
                }
                let (newChunks, localResume) = scanChunks(remainder, minChunk: minChunk)
                if !newChunks.isEmpty {
                    let combined = hit.sealedChunks + newChunks
                    let globalResume = hit.prefixUTF16Length + localResume
                    memo.record(MemoEntry(minChunk: minChunk,
                                          prefix: ns.substring(to: globalResume),
                                          prefixUTF16Length: globalResume,
                                          sealedChunks: combined,
                                          hasCitation: false))
                    return combined + [ns.substring(from: globalResume)]
                }
                return hit.sealedChunks + [remainder]
            }
        }

        if tail.contains("]("), !CitationNormalizer.normalize(tail).references.isEmpty {
            memo.record(MemoEntry(minChunk: minChunk, prefix: tail, prefixUTF16Length: n,
                                  sealedChunks: [], hasCitation: true))
            return [tail]
        }

        let (sealed, resume) = scanChunks(tail, minChunk: minChunk)
        guard !sealed.isEmpty else { return [tail] }
        memo.record(MemoEntry(minChunk: minChunk,
                              prefix: ns.substring(to: resume),
                              prefixUTF16Length: resume,
                              sealedChunks: sealed,
                              hasCitation: false))
        return sealed + [ns.substring(from: resume)]
    }

    private static func scanChunks(_ text: String, minChunk: Int) -> (sealed: [String], resume: Int) {
        let ns = text as NSString
        let n = ns.length
        let newline: unichar = 10
        var result: [String] = []
        var chunkStart = 0
        // 哪几行是代码由 CodeFences 统一判定(与解析器同一套规则,含 markdown 块里的嵌套)
        let fenceKinds = CodeFences.classify(text.components(separatedBy: "\n"))
        var lineNo = 0
        var mathOpen = false
        var detailsDepth = 0
        var lineStart = 0

        while lineStart < n {
            let lineRange = ns.lineRange(for: NSRange(location: lineStart, length: 0))
            let line = ns.substring(with: lineRange)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = lineNo < fenceKinds.count ? fenceKinds[lineNo] : .text
            lineNo += 1
            // 开栏行算进代码块:它之后到收栏为止都不能切;收栏行之后才回到正文
            let inFence = kind == .open || kind == .code
            if kind == .text {
                var search = line[...]
                while let r = search.range(of: "$$") {
                    mathOpen.toggle()
                    search = search[r.upperBound...]
                }
                let lower = line.lowercased()
                if lower.contains("<details") { detailsDepth += 1 }
                if lower.contains("</details>") { detailsDepth = max(0, detailsDepth - 1) }
            }
            let next = NSMaxRange(lineRange)

            // 当前行是空行 → 候选切点(块的末尾 = 本空行之前)。
            if trimmed.isEmpty, !inFence, !mathOpen, detailsDepth == 0,
               lineStart - chunkStart >= minChunk,
               canStartChunk(ns, at: skipBlankLines(ns, from: next)) {
                var end = lineStart
                while end > chunkStart, ns.character(at: end - 1) == newline { end -= 1 }
                let resume = skipBlankLines(ns, from: next)
                // 剩下的部分太短就不切:最后一块就是流式中的那块,留着别动。
                if end > chunkStart, n - resume >= 1 {
                    result.append(ns.substring(with: NSRange(location: chunkStart, length: end - chunkStart)))
                    chunkStart = resume
                }
            }
            lineStart = next
        }
        return (result, chunkStart)
    }

    private static func skipBlankLines(_ ns: NSString, from start: Int) -> Int {
        var i = start
        while i < ns.length {
            let r = ns.lineRange(for: NSRange(location: i, length: 0))
            if !ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return i }
            i = NSMaxRange(r)
        }
        return i
    }

    /// 空行之后那一行能否作为新渲染单元的开头:顶格,且不是列表项/引用/表格行。
    private static func canStartChunk(_ ns: NSString, at index: Int) -> Bool {
        guard index < ns.length else { return false }
        let r = ns.lineRange(for: NSRange(location: index, length: 0))
        let line = ns.substring(with: r)
        guard let first = line.first, !first.isWhitespace else { return false }
        if first == ">" || first == "|" { return false }
        if "-*+".contains(first), line.dropFirst().first == " " { return false }
        if first.isNumber {
            let digits = line.prefix { $0.isNumber }
            let rest = line.dropFirst(digits.count)
            if let mark = rest.first, mark == "." || mark == ")" { return false }
        }
        return true
    }
}
