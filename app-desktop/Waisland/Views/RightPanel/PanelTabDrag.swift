import AppKit

/// 盖在标签条上的一层透明框：指针进入时暂禁窗口拖动，避免按住标签拖拽变成拖窗口。
final class TitlebarNoDragBoxView: NSView {
    private var tracking: NSTrackingArea?
    private weak var pinned: NSWindow?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // macOS 14+ 默认 clipsToBounds=false，必须开启以防 .inVisibleRect 扩到整窗
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard let window, window.isMovable else { return }
        window.isMovable = false
        pinned = window
    }

    override func mouseExited(with event: NSEvent) {
        release()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { release() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func release() {
        pinned?.isMovable = true
        pinned = nil
    }
}

/// 标签栏里每个标签的位置，放在引用里避免引起重排。
final class PanelTabFrames {
    var values: [RightPanelTab.ID: CGRect] = [:]
}

/// 拖动一个标签时的摆位：只在所在组（网页/文件）内重排，其余标签让出占位，松手再改顺序。
struct PanelTabDrag: Equatable {
    static let spacing: CGFloat = 4

    let id: RightPanelTab.ID
    let group: [RightPanelTab.ID]
    let width: CGFloat
    private(set) var settling = false
    private(set) var position: Int

    private let others: [RightPanelTab.ID]
    private let frames: [RightPanelTab.ID: CGRect]
    private let origin: CGFloat
    private let grab: CGFloat
    private var x: CGFloat

    init?(id: RightPanelTab.ID, tabs: [RightPanelTab], frames: [RightPanelTab.ID: CGRect], pointer: CGFloat) {
        guard let tab = tabs.first(where: { $0.id == id }), let frame = frames[id] else { return nil }
        let group = tabs.filter { $0.isFileTab == tab.isFileTab }.map(\.id)
        guard group.count > 1, group.allSatisfy({ frames[$0] != nil }), let first = frames[group[0]],
              let position = group.firstIndex(of: id) else { return nil }
        self.id = id
        self.group = group
        self.frames = frames
        self.position = position
        width = frame.width
        others = group.filter { $0 != id }
        origin = first.minX
        grab = pointer - frame.minX
        x = frame.minX
    }

    var slotX: CGFloat { left(ofOther: position) }

    func offset(of tab: RightPanelTab.ID) -> CGFloat {
        guard let frame = frames[tab] else { return 0 }
        if tab == id { return x - frame.minX }
        guard let index = others.firstIndex(of: tab) else { return 0 }
        return left(ofOther: index) + (index >= position ? width + Self.spacing : 0) - frame.minX
    }

    mutating func move(to pointer: CGFloat) {
        x = min(max(pointer - grab, origin), left(ofOther: others.count))
        let center = x + width / 2
        var target = 0
        for index in others.indices {
            let other = frames[others[index]]?.width ?? 0
            if center > left(ofOther: index) + other / 2 { target = index + 1 }
        }
        position = target
    }

    mutating func settle() {
        x = slotX
        settling = true
    }

    private func left(ofOther index: Int) -> CGFloat {
        others.prefix(index).reduce(origin) { $0 + (frames[$1]?.width ?? 0) + Self.spacing }
    }
}
