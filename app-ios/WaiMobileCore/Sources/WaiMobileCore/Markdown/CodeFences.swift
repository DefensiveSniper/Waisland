import Foundation

/// 代码围栏的开合规则，解析器、流式切块与引用归一共用同一套判定。
public enum CodeFences {
    public struct Fence: Equatable, Sendable {
        public let marker: Character
        public let length: Int
        public let info: String

        public init(marker: Character, length: Int, info: String) {
            self.marker = marker
            self.length = length
            self.info = info
        }

        public func isClosed(by other: Fence) -> Bool {
            other.marker == marker && other.length >= length && other.info.isEmpty
        }

        public var holdsNestedFences: Bool {
            let word = info.split(separator: " ").first.map { $0.lowercased() } ?? ""
            return word == "markdown" || word == "md"
        }
    }

    public enum Kind: Equatable, Sendable {
        case text, open, code, close
    }

    public static func fence(_ line: some StringProtocol) -> Fence? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let run = trimmed.prefix { $0 == first }.count
        guard run >= 3 else { return nil }
        let info = trimmed.dropFirst(run).trimmingCharacters(in: .whitespaces)
        if first == "`", info.contains("`") { return nil }
        return Fence(marker: first, length: run, info: info)
    }

    public static func classify(_ lines: [String]) -> [Kind] {
        var kinds = [Kind](repeating: .text, count: lines.count)
        var i = 0
        while i < lines.count {
            guard let open = fence(lines[i]) else { i += 1; continue }
            kinds[i] = .open
            let close = closingIndex(lines, after: i, open: open)
            let end = close ?? lines.count
            for j in (i + 1)..<max(i + 1, end) { kinds[j] = .code }
            if let close {
                kinds[close] = .close
                i = close + 1
            } else {
                i = lines.count
            }
        }
        return kinds
    }

    private static func closingIndex(_ lines: [String], after start: Int, open: Fence) -> Int? {
        let fences: [(index: Int, fence: Fence)] = ((start + 1)..<lines.count).compactMap { j in
            fence(lines[j]).map { (j, $0) }
        }
        let firstClose = fences.first { open.isClosed(by: $0.fence) }?.index
        guard open.holdsNestedFences else { return firstClose }
        for p in fences.indices.reversed() where open.isClosed(by: fences[p].fence) {
            let before = fences[..<p].map(\.fence)
            let after = fences[(p + 1)...].map(\.fence)
            if pairsUp(before, allowOpenTail: false), pairsUp(after, allowOpenTail: true) {
                return fences[p].index
            }
        }
        return firstClose
    }

    private static func pairsUp(_ fences: [Fence], allowOpenTail: Bool) -> Bool {
        var k = 0
        while k < fences.count {
            guard k + 1 < fences.count else { return allowOpenTail }
            guard fences[k].isClosed(by: fences[k + 1]) else { return false }
            k += 2
        }
        return true
    }
}
