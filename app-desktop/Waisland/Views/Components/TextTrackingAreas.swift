import AppKit

/// 同一文本视图上的气泡、引用和复制按钮按各自的键识别鼠标事件。
@MainActor
final class TextTrackingAreas {
    private let indexKey: String
    private var areas: [NSTrackingArea] = []

    init(indexKey: String) {
        self.indexKey = indexKey
    }

    var count: Int { areas.count }

    func index(from event: NSEvent) -> Int? {
        event.trackingArea?.userInfo?[indexKey] as? Int
    }

    func rebuild(in textView: NSTextView, frames: some Sequence<NSRect>) {
        remove(from: textView)
        // 保留原始下标，横向滚出可视区的空矩形也占一个位置。
        for (index, frame) in frames.enumerated() where !frame.isEmpty {
            let area = NSTrackingArea(
                rect: frame,
                options: [.mouseEnteredAndExited, .activeAlways],
                owner: textView,
                userInfo: [indexKey: index]
            )
            textView.addTrackingArea(area)
            areas.append(area)
        }
    }

    func remove(from textView: NSTextView?) {
        for area in areas { textView?.removeTrackingArea(area) }
        areas.removeAll(keepingCapacity: true)
    }
}
