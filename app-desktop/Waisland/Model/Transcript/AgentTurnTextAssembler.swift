import Foundation

/// 按 agent message item 组装一轮助手正文，并在完成态文本与流式文本不一致时产出整体替换。
struct AgentTurnTextAssembler {
    enum Update: Equatable {
        case append(String)
        case replace(String)
    }

    private struct Segment {
        let itemID: String
        var text: String
        var isVisible: Bool
    }

    private var segments: [Segment] = []
    private var emittedText = ""

    /// 追加一个 item 的流式增量；纯省略号段会暂存，直到出现实质内容才整体显示。
    mutating func appendDelta(_ delta: String, itemID: String) -> Update? {
        guard !delta.isEmpty else { return nil }
        let index = segmentIndex(for: itemID)
        segments[index].text += delta
        if !segments[index].isVisible {
            guard !Self.isEllipsisPlaceholder(segments[index].text) else { return nil }
            segments[index].isVisible = true
        }
        return updateForRenderedText(preferAppend: true)
    }

    /// 以 item/completed 的权威文本覆盖对应段落，返回整轮正文替换事件。
    mutating func complete(itemID: String, text: String) -> Update? {
        let index = segmentIndex(for: itemID)
        segments[index].text = text
        segments[index].isVisible = !Self.isEllipsisPlaceholder(text)
        return updateForRenderedText(preferAppend: false)
    }

    /// 查找既有段落；首次出现的 item 按事件顺序追加到本轮末尾。
    private mutating func segmentIndex(for itemID: String) -> Int {
        if let index = segments.firstIndex(where: { $0.itemID == itemID }) {
            return index
        }
        segments.append(Segment(itemID: itemID, text: "", isVisible: false))
        return segments.index(before: segments.endIndex)
    }

    /// 比较当前已上屏正文，流式只增长时返回 append，否则返回完整 replace。
    private mutating func updateForRenderedText(preferAppend: Bool) -> Update? {
        let rendered = segments.filter(\.isVisible).map(\.text).joined(separator: "\n\n")
        guard rendered != emittedText else { return nil }
        defer { emittedText = rendered }
        if preferAppend, rendered.hasPrefix(emittedText) {
            return .append(String(rendered.dropFirst(emittedText.count)))
        }
        return .replace(rendered)
    }

    /// 判断文本是否仍是无信息量的短省略号占位段。internal:bridge 在封板正文段时
    /// 复用同一判定 —— 被隐藏的占位段不发 segmentSealed,保证封板序列与合并正文一致。
    static func isEllipsisPlaceholder(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 12 else { return false }
        if trimmed.isEmpty { return true }
        let dots = CharacterSet(charactersIn: ".…。·∙⋯")
        return trimmed.unicodeScalars.allSatisfy { dots.contains($0) }
    }
}
