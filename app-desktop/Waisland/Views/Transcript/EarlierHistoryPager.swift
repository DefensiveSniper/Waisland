import AppKit
import Combine

/// 会话区顶端「坚持向上翻阅」的判定：触控板上拉越过阈值、松手后放出更早一页；
/// 鼠标滚轮没有手势相位，顶端连续向上滚够距离即放出。惯性滚动不计入。
@MainActor
final class EarlierHistoryPager: ObservableObject {
    /// 触控板上拉已越过阈值、等松手；提示行据此改成「松开查看更多」。
    @Published private(set) var armed = false
    /// 已松手但视口还在回弹：等偏移回到顶端再改内容，否则弹性状态会把位置拽乱。
    var revealPending = false
    /// 放出前视口首条：窗口变化的同一次更新里钉回顶部。
    var keepAtTopID: UUID?

    static let pullThreshold: CGFloat = 70
    private var pull: CGFloat = 0
    private var lastWheelTimestamp: TimeInterval = 0

    /// 喂入一次滚轮事件；返回 true 表示该放出更早一页。
    func feed(_ event: NSEvent, atTop: Bool) -> Bool {
        guard event.momentumPhase.isEmpty else { return false }
        if event.phase.isEmpty { return feedWheel(event, atTop: atTop) }

        if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
            pull = 0
            setArmed(false)
        }
        if event.phase.contains(.changed) {
            let delta = event.scrollingDeltaY
            if atTop, delta > 0 {
                pull += delta
            } else if delta < 0 {
                pull = max(0, pull + delta)
            }
            setArmed(pull >= Self.pullThreshold)
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            let fire = armed && !event.phase.contains(.cancelled)
            pull = 0
            setArmed(false)
            return fire
        }
        return false
    }

    /// 松手、回弹等流程被打断（窗口切换、会话切换）时清空进行中的上拉。
    func reset() {
        pull = 0
        revealPending = false
        setArmed(false)
    }

    private func feedWheel(_ event: NSEvent, atTop: Bool) -> Bool {
        if event.timestamp - lastWheelTimestamp > 0.8 { pull = 0 }
        lastWheelTimestamp = event.timestamp
        guard atTop, event.scrollingDeltaY > 0 else {
            pull = 0
            return false
        }
        pull += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
        guard pull >= Self.pullThreshold else { return false }
        pull = 0
        return true
    }

    private func setArmed(_ value: Bool) {
        if armed != value { armed = value }
    }
}

/// 旁听落在会话滚动区内的滚轮事件（不吞事件，滚动照常交给 NSScrollView）。
enum TranscriptWheelListener {
    final class ListenerView: NSView {
        var onScroll: ((NSEvent) -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopListening()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      !self.isHiddenOrHasHiddenAncestor,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                self.onScroll?(event)
                return event
            }
        }

        func stopListening() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
