import AppKit
import Combine

/// 选取时由回复浮层把指针交给这里，避免点击链接或拖选网页文字。
final class BrowserPickerView: FlippedNSView {
    weak var webHost: NSView?
    private let reply: PageReply
    private let watcher: PageReplyWatcher
    private let box = MarqueeArt.makeBox()
    private var start: CGPoint?
    private var pendingPoint: CGPoint?
    private var hover: Task<Void, Never>?
    private var selection: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()

    init(reply: PageReply, watcher: PageReplyWatcher) {
        self.reply = reply
        self.watcher = watcher
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.addSublayer(box)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
            .mouseEnteredAndExited, .mouseMoved], owner: self, userInfo: nil))
        reply.$picking.sink { [weak self] active in
            guard let self else { return }
            if !active {
                start = nil
                stopHover()
                selection?.cancel()
                selection = nil
                MarqueeArt.update(box, rect: nil)
            }
            window?.invalidateCursorRects(for: self)
        }.store(in: &subscriptions)
        reply.$anchor.sink { [weak self] anchor in
            guard let self else { return }
            MarqueeArt.update(box, rect: anchor?.boxRect)
        }.store(in: &subscriptions)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        if reply.picking { addCursorRect(bounds, cursor: MarqueeArt.cursor) }
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        guard reply.picking, start == nil, selection == nil else { return }
        // 合并移动事件，最多一组命中查询在途，连续移动时也能更新高亮。
        pendingPoint = convert(event.locationInWindow, from: nil)
        guard hover == nil else { return }
        hover = Task { [weak self, watcher] in
            while !Task.isCancelled, let point = self?.pendingPoint {
                self?.pendingPoint = nil
                let hit = await watcher.hit(at: point)
                guard !Task.isCancelled, let self else { return }
                MarqueeArt.update(box, rect: hit?.rect)
            }
            if !Task.isCancelled { self?.hover = nil }
        }
    }

    private func stopHover() {
        pendingPoint = nil
        hover?.cancel()
        hover = nil
    }

    override func mouseExited(with event: NSEvent) {
        guard reply.picking, start == nil, selection == nil else { return }
        stopHover()
        MarqueeArt.update(box, rect: nil)
    }

    override func mouseDown(with event: NSEvent) {
        guard reply.picking, selection == nil else { return }
        stopHover()
        start = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let rect = MarqueeArt.rect(from: start, to: convert(event.locationInWindow, from: nil), in: bounds)
        MarqueeArt.update(box, rect: rect)
    }

    override func mouseUp(with event: NSEvent) {
        guard let start else { return }
        self.start = nil
        let rect = MarqueeArt.rect(from: start, to: convert(event.locationInWindow, from: nil), in: bounds)
        // 取消或换页后，迟到的命中与截图不能覆盖下一次选取。
        selection = Task { [weak self, watcher, size = bounds.size] in
            guard !Task.isCancelled else { return }
            let anchor: PageReply.Anchor?
            if max(rect.width, rect.height) < MarqueeArt.minimumSide {
                if let hit = await watcher.hit(at: start), !Task.isCancelled,
                   let element = await watcher.describe(hit.node) {
                    anchor = .init(target: .element(element), first: hit.rect, last: hit.rect)
                } else { anchor = nil }
            } else if min(rect.width, rect.height) >= MarqueeArt.minimumSide,
                      let png = await watcher.capture(rect, in: size), !Task.isCancelled,
                      let file = await Task.detached(priority: .userInitiated, operation: { PastedImageStore.savePNG(png) }).value {
                anchor = .init(target: .region(label: "框选区域", text: "", image: file), first: rect, last: rect)
            } else { anchor = nil }
            guard !Task.isCancelled, let self, reply.picking else {
                if case .region(_, _, let file)? = anchor?.target { try? FileManager.default.removeItem(at: file) }
                return
            }
            selection = nil
            if let anchor { reply.finishPicking(anchor) }
            else { MarqueeArt.update(box, rect: nil) }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard start == nil, selection == nil, let webHost else { return }
        mouseExited(with: event)
        let point = convert(event.locationInWindow, from: nil)
        webHost.hitTest(convert(point, to: webHost.superview))?.scrollWheel(with: event)
    }
}
