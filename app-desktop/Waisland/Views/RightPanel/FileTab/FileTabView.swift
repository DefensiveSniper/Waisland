import AppKit
import Combine
import QuartzCore

/// 纯 AppKit 文件标签视图：路径条 + 左边预览/编辑 + 右边原生文件树（可拖宽、可横移收展）+ 底栏。
@MainActor
final class FileTabNSView: FlippedNSView, RightPanelTabContentLifecycle {
    static let listWidthKey = "desktop.fileTab.listWidth"
    static let listCollapsedKey = "desktop.fileTab.listCollapsed"

    let session: FileTabSession
    weak var surface: SurfaceState?

    private let toolbar: FileTabToolbarNSView
    private let toolbarDivider = WaiHairlineView(color: RightPanelNSInk.softHairline)
    private let splitContainer = FlippedNSView()
    private let contentArea: FileTabContentNSView
    private let splitHandle = FileListSplitHandleView()
    private let fileListView: FileListNSView
    private let footerView: FileTabFooterNSView

    private var storedListWidth: CGFloat {
        get {
            let v = UserDefaults.standard.double(forKey: Self.listWidthKey)
            return v > 0 ? CGFloat(v) : 214
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: Self.listWidthKey) }
    }
    private var listCollapsed: Bool {
        get { UserDefaults.standard.bool(forKey: Self.listCollapsedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.listCollapsedKey) }
    }

    private var dragStartWidth: CGFloat?
    private var dragWidth: CGFloat?

    // 文件树横移收展动画状态（0 展开、1 收起）
    private var slideProgress: CGFloat
    private var slideSettled: Bool
    private nonisolated(unsafe) var slideDisplayLink: CADisplayLink?
    private var slideStartTime: CFTimeInterval = 0
    private var slideFrom: CGFloat = 0
    private var slideTo: CGFloat = 0
    private var slideTargetCollapsed = false
    private var slideHoverSuppressed = false

    init(session: FileTabSession, surface: SurfaceState?) {
        self.session = session
        self.surface = surface
        let collapsed = UserDefaults.standard.bool(forKey: Self.listCollapsedKey)
        self.slideProgress = collapsed ? 1 : 0
        self.slideSettled = collapsed

        self.toolbar = FileTabToolbarNSView(session: session, listCollapsed: collapsed)
        self.contentArea = FileTabContentNSView(session: session, surface: surface)
        self.fileListView = FileListNSView(session: session)
        self.footerView = FileTabFooterNSView(session: session)
        super.init(frame: .zero)

        clipsToBounds = true
        toolbar.onToggleListCollapsed = { [weak self] in self?.toggleListCollapsed() }

        splitContainer.clipsToBounds = true
        splitHandle.onBegin = { [weak self] in
            guard let self else { return }
            self.dragStartWidth = self.effectiveListWidth(total: self.bounds.width)
        }
        splitHandle.onDrag = { [weak self] deltaX in
            guard let self, let start = self.dragStartWidth else { return }
            self.dragWidth = Self.clampedListWidth(start - deltaX, total: self.bounds.width)
            self.layoutSplit()
        }
        splitHandle.onEnd = { [weak self] in
            guard let self else { return }
            if let dragWidth = self.dragWidth { self.storedListWidth = dragWidth }
            self.dragStartWidth = nil
            self.dragWidth = nil
            self.layoutSplit()
        }

        addSubview(toolbar)
        addSubview(toolbarDivider)
        addSubview(splitContainer)
        splitContainer.addSubview(contentArea)
        splitContainer.addSubview(fileListView)
        // 拖动手柄置于左右两栏之上，保证整条 9pt 命中区不被文件树或编辑区遮挡。
        splitContainer.addSubview(splitHandle)
        addSubview(footerView)

        updateSplitVisibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func clampedListWidth(_ proposed: CGFloat, total: CGFloat) -> CGFloat {
        min(max(proposed, 160), max(160, total - 200))
    }

    private func effectiveListWidth(total: CGFloat) -> CGFloat {
        Self.clampedListWidth(dragWidth ?? storedListWidth, total: total)
    }

    func panelTabWillHide() {
        stopSlideAnimation(snapToTarget: true)
        contentArea.panelTabWillHide()
    }

    func panelTabWillShow() {
        contentArea.panelTabWillShow()
    }

    func panelTabWillUnmount() {
        stopSlideAnimation(snapToTarget: false)
        contentArea.tearDown()
    }

    deinit {
        slideDisplayLink?.invalidate()
    }

    private func stopSlideAnimation(snapToTarget: Bool) {
        let wasRunning = slideDisplayLink != nil
        slideDisplayLink?.invalidate()
        slideDisplayLink = nil
        if wasRunning, snapToTarget {
            slideProgress = slideTo
            slideSettled = slideTargetCollapsed
            updateSplitVisibility()
            layoutSplit()
        }
        if slideHoverSuppressed {
            slideHoverSuppressed = false
            WaiHoverGate.end()
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let tbH = RightPanelNSView.toolbarHeight
        let footerH = FileTabFooterNSView.height

        toolbar.frame = NSRect(x: 0, y: 0, width: w, height: tbH)
        toolbarDivider.frame = NSRect(x: 0, y: tbH, width: w, height: 1)
        let splitY = tbH + 1
        let splitH = max(0, h - splitY - footerH)
        splitContainer.frame = NSRect(x: 0, y: splitY, width: w, height: splitH)
        footerView.frame = NSRect(x: 0, y: h - footerH, width: w, height: footerH)
        layoutSplit()
    }

    private func layoutSplit() {
        let w = splitContainer.bounds.width
        let h = splitContainer.bounds.height
        let listW = effectiveListWidth(total: w)
        let slideW = listW + 1
        let eased = RightPanelMotion.eased(slideProgress)
        let shift = slideSettled ? slideW : slideW * eased

        let contentW = max(0, w - (slideW - shift))
        contentArea.frame = NSRect(x: 0, y: 0, width: contentW, height: h)

        let listLeft = w - slideW + shift
        splitHandle.frame = NSRect(x: listLeft - 4, y: 0, width: 9, height: h)
        fileListView.frame = NSRect(x: listLeft + 1, y: 0, width: listW, height: h)

        footerView.updateSlide(listWidth: listW, progress: slideProgress, settled: slideSettled)
    }

    private func updateSplitVisibility() {
        let hidden = slideSettled
        splitHandle.isHidden = hidden
        fileListView.isHidden = hidden
    }

    private func toggleListCollapsed() {
        let next = !listCollapsed
        listCollapsed = next
        toolbar.setListCollapsed(next)
        animateListSlide(collapsed: next)
    }

    private func animateListSlide(collapsed: Bool) {
        slideDisplayLink?.invalidate()
        slideDisplayLink = nil
        if collapsed {
            dragStartWidth = nil
            dragWidth = nil
            if session.naming != nil { session.cancelNaming() }
        }
        let target: CGFloat = collapsed ? 1 : 0
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || window == nil {
            slideProgress = target
            slideSettled = collapsed
            updateSplitVisibility()
            layoutSplit()
            if slideHoverSuppressed {
                slideHoverSuppressed = false
                WaiHoverGate.end()
            }
            return
        }
        if !collapsed {
            slideSettled = false
            updateSplitVisibility()
        }
        slideFrom = slideProgress
        slideTo = target
        slideTargetCollapsed = collapsed
        slideStartTime = CACurrentMediaTime()

        if !slideHoverSuppressed {
            slideHoverSuppressed = true
            WaiHoverGate.begin()
        }
        let link = displayLink(target: self, selector: #selector(stepListSlide(_:)))
        link.add(to: .main, forMode: .common)
        slideDisplayLink = link
    }

    @objc private func stepListSlide(_ link: CADisplayLink) {
        let elapsed = CACurrentMediaTime() - slideStartTime
        let ratio = min(1, max(0, elapsed / RightPanelMotion.duration))
        slideProgress = slideFrom + (slideTo - slideFrom) * CGFloat(ratio)
        layoutSplit()
        if ratio >= 1 {
            link.invalidate()
            slideDisplayLink = nil
            slideProgress = slideTo
            slideSettled = slideTargetCollapsed
            updateSplitVisibility()
            layoutSplit()
            if slideHoverSuppressed {
                slideHoverSuppressed = false
                WaiHoverGate.end()
            }
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor else { return super.performKeyEquivalent(with: event) }
        // 正在组字或编辑器自己接管快捷键时先放行
        if let tv = window?.firstResponder as? NSTextView, tv.hasMarkedText() {
            return super.performKeyEquivalent(with: event)
        }
        if window?.firstResponder is EditorTextView {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()
        switch (flags, key) {
        case (.command, "s"):
            guard session.isDirty else { return super.performKeyEquivalent(with: event) }
            session.save()
            return true
        case (.command, "f"):
            if contentArea.handleFindShortcut() { return true }
        case (.command, "g"):
            if contentArea.handleFindStep(1) { return true }
        case ([.command, .shift], "g"):
            if contentArea.handleFindStep(-1) { return true }
        default:
            break
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - 分隔线拖动手柄

private final class FileListSplitHandleView: FlippedNSView {
    var onBegin: (() -> Void)?
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?

    private let line = WaiHairlineView(color: RightPanelNSInk.hairline)
    private var tracking: NSTrackingArea?
    private var startScreenX: CGFloat?
    private nonisolated(unsafe) var pointerMonitor: Any?
    private var wasElsewhere = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        addSubview(line)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let monitor = pointerMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return (!isHidden && bounds.contains(local)) ? self : nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let pointerMonitor {
            NSEvent.removeMonitor(pointerMonitor)
            self.pointerMonitor = nil
        }
        guard window != nil else { return }
        // 拦截悬停移动，先用 event.locationInWindow 快速拒绝区域外事件避免全树 hitTest
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .cursorUpdate]) { [weak self] event in
            guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor else { return event }
            let point = event.locationInWindow
            guard self.bounds.contains(self.convert(point, from: nil)), self.isTopmost(at: point) else {
                self.wasElsewhere = true
                return event
            }
            NSCursor.resizeLeftRight.set()
            guard self.wasElsewhere, event.type == .mouseMoved else { return nil }
            self.wasElsewhere = false
            DispatchQueue.main.async { [weak self] in
                if self?.pointerIsHere == true { NSCursor.resizeLeftRight.set() }
            }
            return event
        }
    }

    private func isTopmost(at point: NSPoint) -> Bool {
        guard let content = window?.contentView else { return false }
        return content.hitTest(content.superview?.convert(point, from: nil) ?? point) === self
    }

    private var pointerIsHere: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        let point = window.mouseLocationOutsideOfEventStream
        guard bounds.contains(convert(point, from: nil)) else { return false }
        return isTopmost(at: point)
    }

    override func layout() {
        super.layout()
        line.frame = NSRect(x: floor(bounds.width / 2), y: 0, width: 1, height: bounds.height)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.resizeLeftRight.set()
    }

    private func screenX(_ event: NSEvent) -> CGFloat {
        window?.convertPoint(toScreen: event.locationInWindow).x ?? event.locationInWindow.x
    }

    override func mouseDown(with event: NSEvent) {
        startScreenX = screenX(event)
        NSCursor.resizeLeftRight.set()
        onBegin?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startScreenX else { return }
        NSCursor.resizeLeftRight.set()
        onDrag?(screenX(event) - startScreenX)
    }

    override func mouseUp(with event: NSEvent) {
        guard startScreenX != nil else { return }
        startScreenX = nil
        onEnd?()
        window?.invalidateCursorRects(for: self)
    }
}

// MARK: - 顶部路径条与工具栏

@MainActor
private final class FileTabToolbarNSView: FlippedNSView {
    let session: FileTabSession
    var onToggleListCollapsed: (() -> Void)?

    private let breadcrumb = FileBreadcrumbNSView()
    private let marqueeButton: WaiIconButton
    private let copyButton: WaiIconButton
    private let finderButton: WaiIconButton
    private let modeToggle = FileModeToggleNSView()
    private let treeToggleButton: WaiIconButton

    private var listCollapsed: Bool
    private var copiedTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    private var target: URL { session.selection ?? session.folder }

    init(session: FileTabSession, listCollapsed: Bool) {
        self.session = session
        self.listCollapsed = listCollapsed
        marqueeButton = WaiIconButton(symbol: "", help: "框选内容",
                                      side: RightPanelNSView.controlHeight,
                                      customGlyph: WaiPixelArt.drawMarqueeGlyph)
        copyButton = WaiIconButton(symbol: "doc.on.doc", help: "复制路径", side: RightPanelNSView.controlHeight)
        finderButton = WaiIconButton(symbol: "folder", help: "在访达中显示", side: RightPanelNSView.controlHeight)
        treeToggleButton = WaiIconButton(symbol: "", help: listCollapsed ? "展开文件树" : "收起文件树",
                                         side: RightPanelNSView.controlHeight,
                                         customGlyph: WaiPixelArt.drawFileTreeToggleGlyph)
        super.init(frame: .zero)

        breadcrumb.onOpen = { [weak session] url in session?.navigate(to: url) }
        marqueeButton.action = { [weak session] in session?.marqueeOn.toggle() }
        copyButton.action = { [weak self] in self?.copyPath() }
        finderButton.action = { [weak self] in
            guard let self else { return }
            NSWorkspace.shared.activateFileViewerSelecting([self.target])
        }
        modeToggle.onSelect = { [weak session] mode in session?.mode = mode }
        treeToggleButton.isActive = !listCollapsed
        treeToggleButton.action = { [weak self] in self?.onToggleListCollapsed?() }

        addSubview(breadcrumb)
        addSubview(marqueeButton)
        addSubview(copyButton)
        addSubview(finderButton)
        addSubview(modeToggle)
        addSubview(treeToggleButton)

        bindSession()
        syncControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { copiedTask?.cancel() }

    func setListCollapsed(_ collapsed: Bool) {
        listCollapsed = collapsed
        treeToggleButton.isActive = !collapsed
        treeToggleButton.helpText = collapsed ? "展开文件树" : "收起文件树"
    }

    private func bindSession() {
        session.$folder.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncControls() }.store(in: &cancellables)
        session.$selection.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncControls() }.store(in: &cancellables)
        session.$document.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncControls() }.store(in: &cancellables)
        session.$mode.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncControls() }.store(in: &cancellables)
        session.$marqueeOn.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncControls() }.store(in: &cancellables)
    }

    private func syncControls() {
        breadcrumb.configure(url: target, isFile: session.selection != nil)
        marqueeButton.isHidden = !session.canMarquee
        marqueeButton.isActive = session.marqueeOn
        marqueeButton.helpText = session.marqueeOn ? "退出框选" : "框选内容"
        modeToggle.isHidden = !session.isEditable
        modeToggle.mode = session.mode
        needsLayout = true
    }

    private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(target.path, forType: .string)
        copyButton.symbol = "checkmark"
        copiedTask?.cancel()
        copiedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.copyButton.symbol = "doc.on.doc"
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let side = RightPanelNSView.controlHeight
        let gap = RightPanelNSView.buttonSpacing
        let y = floor((h - side) / 2)

        var rightX = w - RightPanelNSView.trailingInset
        treeToggleButton.frame = NSRect(x: rightX - side, y: y, width: side, height: side)
        rightX -= side + gap

        if !modeToggle.isHidden {
            let mw = modeToggle.intrinsicContentSize.width
            modeToggle.frame = NSRect(x: rightX - mw, y: y, width: mw, height: side)
            rightX -= mw + gap
        }

        finderButton.frame = NSRect(x: rightX - side, y: y, width: side, height: side)
        rightX -= side + gap

        copyButton.frame = NSRect(x: rightX - side, y: y, width: side, height: side)
        rightX -= side + gap

        if !marqueeButton.isHidden {
            marqueeButton.frame = NSRect(x: rightX - side, y: y, width: side, height: side)
            rightX -= side + gap
        }

        let leftX = RightPanelNSView.leadingInset
        breadcrumb.frame = NSRect(x: leftX, y: y, width: max(0, rightX - leftX), height: side)
    }
}

// MARK: - 面包屑路径条

@MainActor
private final class FileBreadcrumbNSView: FlippedNSView {
    struct Segment {
        let url: URL
        let name: String
        let symbol: String?
    }

    var onOpen: ((URL) -> Void)?
    private var segments: [Segment] = []
    private var isFile = false
    private var currentURL: URL?

    private let ellipsisLabel = NSTextField(labelWithString: "…")
    private var segmentButtons: [BreadcrumbSegmentButton] = []
    private var chevronViews: [NSImageView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        ellipsisLabel.font = .systemFont(ofSize: 12)
        ellipsisLabel.textColor = RightPanelNSInk.tertiaryText
        addSubview(ellipsisLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(url: URL, isFile: Bool) {
        guard currentURL != url || self.isFile != isFile else { return }
        currentURL = url
        self.isFile = isFile
        segments = Self.buildSegments(for: url)
        rebuildControls()
        needsLayout = true
    }

    private static var displayNameCache: [String: String] = [:]

    private static func cachedDisplayName(for path: String) -> String {
        if let hit = displayNameCache[path] { return hit }
        let name = FileManager.default.displayName(atPath: path)
        if displayNameCache.count >= 256 { displayNameCache.removeAll(keepingCapacity: true) }
        displayNameCache[path] = name
        return name
    }

    private static func buildSegments(for url: URL) -> [Segment] {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let path = url.standardizedFileURL
        var result: [Segment] = []
        var base: URL
        if path.path == home.path || path.path.hasPrefix(home.path + "/") {
            base = home
            result.append(Segment(url: home, name: "", symbol: "house"))
        } else {
            base = URL(fileURLWithPath: "/")
            result.append(Segment(url: base, name: "", symbol: "internaldrive"))
        }
        for component in path.pathComponents.dropFirst(base.pathComponents.count) {
            base.appendPathComponent(component)
            result.append(Segment(url: base, name: cachedDisplayName(for: base.path), symbol: nil))
        }
        return result
    }

    private func rebuildControls() {
        segmentButtons.forEach { $0.removeFromSuperview() }
        chevronViews.forEach { $0.removeFromSuperview() }
        segmentButtons.removeAll()
        chevronViews.removeAll()

        for (index, seg) in segments.enumerated() {
            let isLast = index == segments.count - 1
            let btn = BreadcrumbSegmentButton(segment: seg, isLast: isLast, disabled: isLast && isFile) { [weak self] in
                self?.onOpen?(seg.url)
            }
            addSubview(btn)
            segmentButtons.append(btn)

            let chev = NSImageView()
            chev.image = waiSymbolImage("chevron.right", pointSize: 9, weight: .semibold)
            chev.contentTintColor = RightPanelNSInk.disabledIcon
            chev.imageScaling = .scaleNone
            chev.imageAlignment = .alignCenter
            addSubview(chev)
            chevronViews.append(chev)
        }
    }

    override func layout() {
        super.layout()
        guard !segments.isEmpty else {
            ellipsisLabel.isHidden = true
            return
        }
        let maxW = bounds.width
        let h = bounds.height
        let spacing: CGFloat = 3
        let chevW: CGFloat = 8
        let ellW = ellipsisLabel.fittedWidth

        let widths = segmentButtons.map { $0.naturalWidth }
        func totalWidth(dropping dropped: Int) -> CGFloat {
            var total: CGFloat = 0
            if dropped > 0 {
                total += ellW + spacing + chevW + spacing
            }
            for i in dropped..<segments.count {
                if i > dropped { total += spacing + chevW + spacing }
                total += widths[i]
            }
            return total
        }

        var chosenDrop = segments.count - 1
        var shrinkLast = true
        for dropped in 0..<segments.count {
            if totalWidth(dropping: dropped) <= maxW {
                chosenDrop = dropped
                shrinkLast = false
                break
            }
        }

        for i in 0..<segments.count {
            segmentButtons[i].isHidden = i < chosenDrop
            chevronViews[i].isHidden = true
        }

        var x: CGFloat = 0
        var chevCursor = 0
        if chosenDrop > 0 {
            ellipsisLabel.isHidden = false
            let eh = ceil(ellipsisLabel.intrinsicContentSize.height)
            ellipsisLabel.frame = NSRect(x: x, y: floor((h - eh) / 2), width: ellW, height: eh)
            x += ellW + spacing
            let chev = chevronViews[chevCursor]
            chevCursor += 1
            chev.isHidden = false
            chev.frame = NSRect(x: x, y: floor((h - 12) / 2), width: chevW, height: 12)
            x += chevW + spacing
        } else {
            ellipsisLabel.isHidden = true
        }

        for i in chosenDrop..<segments.count {
            if i > chosenDrop {
                x += spacing
                let chev = chevronViews[chevCursor]
                chevCursor += 1
                chev.isHidden = false
                chev.frame = NSRect(x: x, y: floor((h - 12) / 2), width: chevW, height: 12)
                x += chevW + spacing
            }
            let btn = segmentButtons[i]
            let bw = (shrinkLast && i == segments.count - 1) ? max(0, maxW - x) : widths[i]
            btn.frame = NSRect(x: x, y: 0, width: bw, height: h)
            x += bw
        }
    }
}

private final class BreadcrumbSegmentButton: FlippedNSView {
    let segment: FileBreadcrumbNSView.Segment
    let disabled: Bool
    let action: () -> Void

    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let tooltipToken = UUID()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    var naturalWidth: CGFloat {
        if segment.symbol != nil { return RightPanelNSView.controlHeight }
        return label.fittedWidth + 12
    }

    init(segment: FileBreadcrumbNSView.Segment, isLast: Bool, disabled: Bool, action: @escaping () -> Void) {
        self.segment = segment
        self.disabled = disabled
        self.action = action
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous

        if let sym = segment.symbol {
            iconView.image = waiSymbolImage(sym, pointSize: 14, weight: .medium)
            iconView.contentTintColor = NSColor.white.withAlphaComponent(isLast ? 0.86 : 0.7)
            iconView.imageScaling = .scaleNone
            iconView.imageAlignment = .alignCenter
            addSubview(iconView)
        } else {
            label.stringValue = segment.name
            label.font = .systemFont(ofSize: 12)
            label.textColor = isLast ? RightPanelNSInk.text : RightPanelNSInk.pathText
            label.configureSingleLine(truncation: .byTruncatingMiddle)
            addSubview(label)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        if segment.symbol != nil {
            iconView.frame = bounds
        } else {
            let lh = label.fittedHeight
            label.frame = NSRect(x: 6, y: floor((bounds.height - lh) / 2),
                                 width: max(0, bounds.width - 12), height: lh)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
        if hovering, WaiHoverGate.isSuppressed || !isPointerInsideHit {
            hovering = false
            updateBg()
            WaiTooltip.shared.cancel(token: tooltipToken)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        if !disabled { hovering = true; updateBg() }
        WaiTooltip.shared.schedule(token: tooltipToken, text: segment.url.path) { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            WaiHoverGate.unregister(self)
            hovering = false
            WaiTooltip.shared.cancel(token: tooltipToken)
        } else {
            WaiHoverGate.register(self) { [weak self] in
                guard let self else { return }
                let inside = !WaiHoverGate.isSuppressed && !self.disabled && self.isPointerInsideHit
                if self.hovering != inside {
                    self.hovering = inside
                    self.updateBg()
                }
                if !inside { WaiTooltip.shared.cancel(token: self.tooltipToken) }
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateBg()
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func mouseDown(with event: NSEvent) {
        guard !disabled else { return }
        WaiTooltip.shared.cancel(token: tooltipToken)
        pressed = true
        updateBg()
    }

    override func mouseUp(with event: NSEvent) {
        guard !disabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside
        pressed = false
        hovering = inside
        updateBg()
        if fire { action() }
    }

    private func updateBg() {
        let bg: NSColor = pressed ? DeskNSInk.selection : hovering ? DeskNSInk.hover : .clear
        layer?.backgroundColor = bg.cgColor
    }
}

// MARK: - 预览 / 编辑分段切换器

private final class FileModeToggleNSView: FlippedNSView {
    var onSelect: ((FileTabSession.Mode) -> Void)?
    var mode: FileTabSession.Mode = .preview {
        didSet { updateSelection() }
    }

    private let previewSeg = ModeSegmentButton(mode: .preview, symbol: "eye", title: "预览")
    private let editSeg = ModeSegmentButton(mode: .edit, symbol: "pencil", title: "编辑")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = RightPanelNSInk.fieldFill.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = RightPanelNSInk.fieldBorder.cgColor

        previewSeg.action = { [weak self] in self?.onSelect?(.preview) }
        editSeg.action = { [weak self] in self?.onSelect?(.edit) }
        addSubview(previewSeg)
        addSubview(editSeg)
        updateSelection()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: previewSeg.naturalWidth + editSeg.naturalWidth, height: RightPanelNSView.controlHeight)
    }

    override func layout() {
        super.layout()
        let pw = previewSeg.naturalWidth
        let ew = bounds.width - pw
        previewSeg.frame = NSRect(x: 0, y: 0, width: pw, height: bounds.height)
        editSeg.frame = NSRect(x: pw, y: 0, width: ew, height: bounds.height)
    }

    private func updateSelection() {
        previewSeg.isSelected = (mode == .preview)
        editSeg.isSelected = (mode == .edit)
    }
}

private final class ModeSegmentButton: FlippedNSView {
    let mode: FileTabSession.Mode
    var action: (() -> Void)?
    var isSelected = false {
        didSet { updateAppearance() }
    }

    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    var naturalWidth: CGFloat {
        10 + 14 + 4 + label.fittedWidth + 10
    }

    init(mode: FileTabSession.Mode, symbol: String, title: String) {
        self.mode = mode
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        icon.image = waiSymbolImage(symbol, pointSize: 11.5, weight: .medium)
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)

        label.stringValue = title
        label.font = .systemFont(ofSize: 12)
        label.configureSingleLine(truncation: .byClipping)
        addSubview(label)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let h = bounds.height
        icon.frame = NSRect(x: 10, y: floor((h - 14) / 2), width: 14, height: 14)
        let lh = label.fittedHeight
        label.frame = NSRect(x: 10 + 14 + 4, y: floor((h - lh) / 2),
                             width: max(0, bounds.width - 28 - 10), height: lh)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
        if hovering, WaiHoverGate.isSuppressed || !isPointerInsideHit {
            hovering = false
            updateAppearance()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        hovering = true
        updateAppearance()
    }
    override func mouseExited(with event: NSEvent) { hovering = false; updateAppearance() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            WaiHoverGate.unregister(self)
            hovering = false
        } else {
            WaiHoverGate.register(self) { [weak self] in
                guard let self else { return }
                let inside = !WaiHoverGate.isSuppressed && self.isPointerInsideHit
                if self.hovering != inside {
                    self.hovering = inside
                    self.updateAppearance()
                }
            }
        }
    }
    override func mouseDown(with event: NSEvent) { pressed = true; updateAppearance() }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside
        pressed = false
        hovering = inside
        updateAppearance()
        if fire { action?() }
    }

    private func updateAppearance() {
        let fg = isSelected ? NSColor.white : RightPanelNSInk.secondaryText
        icon.contentTintColor = fg
        label.textColor = fg
        let bg: NSColor
        if isSelected {
            bg = mode == .edit ? RightPanelNSInk.code.withAlphaComponent(0.32) : NSColor.white.withAlphaComponent(0.14)
        } else {
            let alpha: CGFloat = pressed ? 0.12 : hovering ? 0.06 : 0
            bg = NSColor.white.withAlphaComponent(alpha)
        }
        layer?.backgroundColor = bg.cgColor
    }
}

// MARK: - 左侧预览 / 编辑主区

@MainActor
private final class FileTabContentNSView: FlippedNSView {
    let session: FileTabSession
    weak var surface: SurfaceState?

    private let findState = PreviewFindState()
    private let reply = PageReply()

    private let externalBanner = FileTabBannerNSView()
    private let errorBanner = FileTabBannerNSView()
    private let findBar: PreviewFindBarNSView
    private let stageContainer = FlippedNSView()

    private let previewHost: FilePreviewHostNSView
    private var editorView: FileEditorNSView?
    private var replyOverlay: PageReplyOverlayNSView?
    private var marqueeOverlay: PreviewMarqueeOverlayNSView?
    private let marqueeRegion = ContextMenuRegion.RegionView()
    private let skeletonView = WaiSkeletonParagraphView(lines: 10, title: true)
    private let emptyPlaceholder = FileEmptyPreviewPlaceholder()

    private var lastSelection: URL?
    private var wasEditing = false
    private var syncAllScheduled = false
    private var isTabHidden = false
    private var cancellables: Set<AnyCancellable> = []

    private var editing: Bool { session.mode == .edit && session.isEditable }

    private var supportsWebFind: Bool {
        guard let kind = session.document?.kind else { return false }
        switch kind {
        case .markdown, .code, .office: return true
        default: return false
        }
    }

    private var usesSharedReply: Bool {
        guard let kind = session.document?.kind else { return false }
        switch kind {
        case .markdown, .code: return true
        default: return false
        }
    }

    init(session: FileTabSession, surface: SurfaceState?) {
        self.session = session
        self.surface = surface
        self.findBar = PreviewFindBarNSView(state: findState)
        self.previewHost = FilePreviewHostNSView(surface: surface)
        super.init(frame: .zero)

        externalBanner.isHidden = true
        errorBanner.isHidden = true
        findBar.isHidden = true
        stageContainer.clipsToBounds = true

        addSubview(externalBanner)
        addSubview(errorBanner)
        addSubview(findBar)
        addSubview(stageContainer)

        stageContainer.addSubview(previewHost)
        stageContainer.addSubview(skeletonView)
        stageContainer.addSubview(emptyPlaceholder)

        marqueeRegion.items = { [weak session] in
            guard let session, session.canMarquee else { return [] }
            return [DeskMenuItem(title: "框选回复", icon: "rectangle.dashed") { session.marqueeOn = true }]
        }
        stageContainer.addSubview(marqueeRegion)
        ContextMenuRouter.register(marqueeRegion)

        if let surface {
            let overlay = PageReplyOverlayNSView(reply: reply, source: { [weak session] in
                "来自文件预览 \(session?.document?.url.path ?? "")"
            }, surface: surface)
            stageContainer.addSubview(overlay)
            replyOverlay = overlay
        }

        self.lastSelection = session.selection
        bindSession()
        syncAll()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func panelTabWillHide() {
        isTabHidden = true
        findState.close()
        reply.viewHidden()
        replyOverlay?.pauseForHide()
        editorView?.flushPendingScrollY()
        if let tv = editorView?.textView, tv.window?.firstResponder === tv {
            tv.window?.makeFirstResponder(nil)
        }
        if session.marqueeOn { session.marqueeOn = false }
        marqueeOverlay?.tearDown()
        marqueeOverlay?.removeFromSuperview()
        marqueeOverlay = nil
        ContextMenuRouter.unregister(marqueeRegion)
    }

    func panelTabWillShow() {
        isTabHidden = false
        ContextMenuRouter.register(marqueeRegion)
        replyOverlay?.resumeAfterShow()
        syncAll()
    }

    func tearDown() {
        isTabHidden = true
        cancellables.removeAll()
        findState.close()
        reply.viewHidden()
        replyOverlay?.pauseForHide()
        previewHost.tearDown()
        editorView?.tearDown()
        marqueeOverlay?.tearDown()
        marqueeOverlay?.removeFromSuperview()
        marqueeOverlay = nil
        ContextMenuRouter.unregister(marqueeRegion)
    }

    deinit {
        let region = marqueeRegion
        Task { @MainActor in ContextMenuRouter.unregister(region) }
    }

    func handleFindShortcut() -> Bool {
        if editing {
            editorView?.showFindInterface()
            return true
        }
        if supportsWebFind {
            findState.open()
            return true
        }
        return false
    }

    func handleFindStep(_ delta: Int) -> Bool {
        guard !editing, findState.isOpen else { return false }
        findState.step(delta)
        return true
    }

    private func scheduleSyncAll() {
        guard !syncAllScheduled else { return }
        syncAllScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncAllScheduled = false
            self.syncAll()
        }
    }

    private func bindSession() {
        session.$selection.dropFirst().sink { [weak self] next in
            guard let self else { return }
            if next != self.lastSelection {
                self.lastSelection = next
                self.findState.close()
                self.reply.close()
            }
            self.scheduleSyncAll()
        }.store(in: &cancellables)

        // 合并 document/loadToken/mode/isDirty 同帧触发，避免单次读盘跑两遍 syncAll
        session.$document.dropFirst().sink { [weak self] _ in self?.scheduleSyncAll() }.store(in: &cancellables)
        session.$mode.dropFirst().sink { [weak self] _ in self?.scheduleSyncAll() }.store(in: &cancellables)
        session.$isDirty.dropFirst().sink { [weak self] _ in self?.scheduleSyncAll() }.store(in: &cancellables)
        session.$loadToken.dropFirst().sink { [weak self] _ in self?.scheduleSyncAll() }.store(in: &cancellables)
        session.$externalChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncBanners() }.store(in: &cancellables)
        session.$saveError.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncBanners() }.store(in: &cancellables)
        session.$marqueeOn.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncMarquee() }.store(in: &cancellables)
        findState.$isOpen.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncFindBar() }.store(in: &cancellables)
    }

    private func syncBanners() {
        if let change = session.externalChange {
            externalBanner.isHidden = false
            externalBanner.configure(
                text: change == .deleted ? "这个文件在别处被删除了" : "这个文件在别处被改过",
                buttons: [
                    ("载入新版本", { [weak session] in session?.loadExternalVersion() }),
                    ("保留我的", { [weak session] in session?.keepMine() }),
                ]
            )
        } else {
            externalBanner.isHidden = true
        }

        if let error = session.saveError {
            errorBanner.isHidden = false
            errorBanner.configure(
                text: error,
                buttons: [("知道了", { [weak session] in session?.saveError = nil })]
            )
        } else {
            errorBanner.isHidden = true
        }
        needsLayout = true
    }

    private func syncFindBar() {
        let show = !editing && findState.isOpen && supportsWebFind
        findBar.isHidden = !show
        if show {
            findBar.focusFieldIfNeeded(token: findState.focusToken)
        }
        needsLayout = true
    }

    private func syncMarquee() {
        if session.marqueeOn, session.canMarquee, let url = session.document?.url {
            if marqueeOverlay?.url != url {
                marqueeOverlay?.tearDown()
                marqueeOverlay?.removeFromSuperview()
                let overlay = PreviewMarqueeOverlayNSView(url: url, surface: surface) { [weak session] in
                    session?.marqueeOn = false
                }
                stageContainer.addSubview(overlay)
                marqueeOverlay = overlay
            }
            marqueeOverlay?.isHidden = false
        } else {
            marqueeOverlay?.tearDown()
            marqueeOverlay?.removeFromSuperview()
            marqueeOverlay = nil
        }
        needsLayout = true
    }

    private func syncAll() {
        let nowEditing = editing
        if nowEditing != wasEditing {
            wasEditing = nowEditing
            if nowEditing { findState.close() }
            reply.documentSelected(nil)
        }

        syncBanners()
        syncFindBar()

        guard let selection = session.selection else {
            previewHost.isHidden = true
            editorView?.setVisible(false)
            skeletonView.isHidden = true
            emptyPlaceholder.isHidden = false
            replyOverlay?.isHidden = true
            syncMarquee()
            needsLayout = true
            return
        }

        emptyPlaceholder.isHidden = true
        guard let document = session.document, document.url == selection else {
            previewHost.isHidden = true
            editorView?.setVisible(false)
            skeletonView.isHidden = false
            replyOverlay?.isHidden = true
            syncMarquee()
            needsLayout = true
            return
        }

        skeletonView.isHidden = true

        if let existing = editorView, existing.url != document.url {
            existing.tearDown()
            existing.removeFromSuperview()
            editorView = nil
        }

        if nowEditing {
            // 编辑态隐藏预览且跳过 previewHost.update，切回预览时再一次性冲刷最新正文与 scrollY
            previewHost.isHidden = true
            if editorView == nil {
                let ed = FileEditorNSView(session: session, url: document.url,
                                          language: document.highlightLanguage, reply: reply, visible: !isTabHidden)
                stageContainer.addSubview(ed, positioned: .above, relativeTo: previewHost)
                editorView = ed
            }
            editorView?.bindReply(usesSharedReply ? reply : nil)
            editorView?.setVisible(!isTabHidden)
        } else {
            editorView?.setVisible(false)
            previewHost.isHidden = false
            previewHost.update(
                document: document,
                text: session.text,
                visible: !isTabHidden,
                isDirty: session.isDirty,
                revision: session.loadToken,
                scrollTarget: { [weak session] in session?.scrollY ?? 0 },
                onScroll: { [weak session] y in session?.scrollY = y },
                openWeb: session.openWeb,
                openFile: { [weak session] url in session?.openFromList(url) },
                reply: usesSharedReply ? reply : nil,
                findState: supportsWebFind ? findState : nil
            )
        }

        replyOverlay?.isHidden = !usesSharedReply
        if let replyOverlay {
            stageContainer.addSubview(replyOverlay, positioned: .above, relativeTo: nil)
        }
        syncMarquee()
        if let marqueeOverlay {
            stageContainer.addSubview(marqueeOverlay, positioned: .above, relativeTo: nil)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        var y: CGFloat = 0

        if !externalBanner.isHidden {
            let bh = externalBanner.height(forWidth: w)
            externalBanner.frame = NSRect(x: 0, y: y, width: w, height: bh)
            y += bh
        }
        if !errorBanner.isHidden {
            let bh = errorBanner.height(forWidth: w)
            errorBanner.frame = NSRect(x: 0, y: y, width: w, height: bh)
            y += bh
        }
        if !findBar.isHidden {
            findBar.frame = NSRect(x: 0, y: y, width: w, height: PreviewFindBarNSView.height)
            y += PreviewFindBarNSView.height
        }

        let stageRect = NSRect(x: 0, y: y, width: w, height: max(0, h - y))
        stageContainer.frame = stageRect
        let sb = stageContainer.bounds
        previewHost.frame = sb
        editorView?.frame = sb
        skeletonView.frame = sb
        emptyPlaceholder.frame = sb
        marqueeRegion.frame = sb
        replyOverlay?.frame = sb
        marqueeOverlay?.frame = sb
    }
}

private final class FileTabBannerNSView: FlippedNSView {
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private var buttons: [WaiOutlineButton] = []
    private let bottomLine = WaiHairlineView(color: WaiNSInk.waiting.withAlphaComponent(0.25))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = WaiNSInk.waiting.withAlphaComponent(0.12).cgColor

        icon.image = waiSymbolImage("exclamationmark.triangle", pointSize: 11, weight: .semibold)
        icon.contentTintColor = WaiNSInk.waiting
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)

        label.font = .systemFont(ofSize: 11.5)
        label.textColor = RightPanelNSInk.text
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        addSubview(bottomLine)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String, buttons specs: [(String, @MainActor () -> Void)]) {
        label.stringValue = text
        buttons.forEach { $0.removeFromSuperview() }
        buttons = specs.map { title, action in
            let btn = WaiOutlineButton(title: title, action: action)
            addSubview(btn)
            return btn
        }
        needsLayout = true
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        let buttonsW = buttons.reduce(CGFloat(0)) { $0 + $1.intrinsicContentSize.width + 8 }
        let textW = max(60, width - 12 - 14 - 8 - buttonsW - 8)
        label.preferredMaxLayoutWidth = textW
        let textH = ceil(label.intrinsicContentSize.height)
        return max(30, textH) + 12
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        icon.frame = NSRect(x: 12, y: floor((h - 14) / 2), width: 14, height: 14)

        var rightX = w - 8
        for btn in buttons.reversed() {
            let bw = btn.intrinsicContentSize.width
            btn.frame = NSRect(x: rightX - bw, y: floor((h - 30) / 2), width: bw, height: 30)
            rightX -= bw + 8
        }
        let textX: CGFloat = 12 + 14 + 8
        let textW = max(0, rightX - textX)
        label.preferredMaxLayoutWidth = textW
        let textH = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: textX, y: floor((h - textH) / 2), width: textW, height: textH)
        bottomLine.frame = NSRect(x: 0, y: h - 1, width: w, height: 1)
    }
}

private final class FileEmptyPreviewPlaceholder: FlippedNSView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "选一个文件在这里预览")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.image = waiSymbolImage("doc.text.magnifyingglass", pointSize: 22, weight: .light)
        icon.contentTintColor = RightPanelNSInk.tertiaryText
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter
        addSubview(icon)

        label.font = .systemFont(ofSize: 12)
        label.textColor = RightPanelNSInk.tertiaryText
        label.alignment = .center
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let lh = ceil(label.intrinsicContentSize.height)
        let totalH = 26 + 10 + lh
        let topY = floor((bounds.height - totalH) / 2)
        icon.frame = NSRect(x: floor((bounds.width - 32) / 2), y: topY, width: 32, height: 26)
        label.frame = NSRect(x: 12, y: topY + 26 + 10, width: max(0, bounds.width - 24), height: lh)
    }
}

// MARK: - 底栏

@MainActor
private final class FileTabFooterNSView: FlippedNSView {
    static let height: CGFloat = 29

    let session: FileTabSession
    private let topLine = WaiHairlineView(color: RightPanelNSInk.softHairline)
    private let leftContainer = FlippedNSView()
    private let langLabel = NSTextField(labelWithString: "")
    private let linesLabel = NSTextField(labelWithString: "")
    private let encodingLabel = NSTextField(labelWithString: "")
    private let caretLabel = NSTextField(labelWithString: "")
    private let dirtyDot = CALayer()
    private let dirtyLabel = NSTextField(labelWithString: "未保存")

    private let rightContainer = FlippedNSView()
    private let rightDivider = WaiHairlineView(color: RightPanelNSInk.hairline)
    private let countLabel = NSTextField(labelWithString: "")

    private var listWidth: CGFloat = 214
    private var slideProgress: CGFloat = 0
    private var slideSettled = false
    private var cancellables: Set<AnyCancellable> = []

    init(session: FileTabSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = RightPanelNSInk.panel.cgColor

        for lbl in [langLabel, linesLabel, encodingLabel, caretLabel, countLabel] {
            lbl.font = .systemFont(ofSize: 11)
            lbl.textColor = RightPanelNSInk.tertiaryText
            lbl.configureSingleLine(truncation: .byClipping)
        }
        dirtyLabel.font = .systemFont(ofSize: 11)
        dirtyLabel.textColor = WaiNSInk.waiting
        dirtyLabel.configureSingleLine(truncation: .byClipping)
        dirtyDot.backgroundColor = WaiNSInk.waiting.cgColor
        dirtyDot.cornerRadius = 3

        leftContainer.wantsLayer = true
        leftContainer.clipsToBounds = true
        leftContainer.addSubview(langLabel)
        leftContainer.addSubview(linesLabel)
        leftContainer.addSubview(encodingLabel)
        leftContainer.addSubview(caretLabel)
        leftContainer.layer?.addSublayer(dirtyDot)
        leftContainer.addSubview(dirtyLabel)

        rightContainer.clipsToBounds = true
        rightContainer.addSubview(rightDivider)
        rightContainer.addSubview(countLabel)

        addSubview(topLine)
        addSubview(leftContainer)
        addSubview(rightContainer)

        bindSession()
        syncText()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateSlide(listWidth: CGFloat, progress: CGFloat, settled: Bool) {
        self.listWidth = listWidth
        self.slideProgress = progress
        self.slideSettled = settled
        needsLayout = true
    }

    private func bindSession() {
        session.$document.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncText() }.store(in: &cancellables)
        session.$selection.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncText() }.store(in: &cancellables)
        session.$mode.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncText() }.store(in: &cancellables)
        session.$isDirty.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncText() }.store(in: &cancellables)
        session.$folder.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncText() }.store(in: &cancellables)
        session.caret.$line.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncText() }.store(in: &cancellables)
        session.caret.$column.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncText() }.store(in: &cancellables)
        session.caret.$lineCount.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncText() }.store(in: &cancellables)
        session.listing.$reads.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.syncText() }.store(in: &cancellables)
    }

    private func syncText() {
        if case .loaded(let entries)? = session.listing.reads[session.folder] {
            countLabel.stringValue = "\(entries.count) 项"
        } else {
            countLabel.stringValue = ""
        }

        guard let doc = session.document, doc.url == session.selection, let decoded = doc.decoded else {
            langLabel.isHidden = true
            linesLabel.isHidden = true
            encodingLabel.isHidden = true
            caretLabel.isHidden = true
            dirtyDot.isHidden = true
            dirtyLabel.isHidden = true
            needsLayout = true
            return
        }

        let isEdit = session.mode == .edit && session.isEditable
        langLabel.stringValue = doc.languageName
        linesLabel.stringValue = "\(isEdit ? session.caret.lineCount : decoded.lineCount) 行"
        encodingLabel.stringValue = decoded.encodingName
        caretLabel.stringValue = isEdit ? "第 \(session.caret.line) 行，第 \(session.caret.column) 列" : ""
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        topLine.frame = NSRect(x: 0, y: 0, width: w, height: 1)

        let rowY: CGFloat = 1
        let rowH = max(0, h - 1)
        let slideW = listWidth + 1
        let shift = slideSettled ? slideW : slideW * RightPanelMotion.eased(slideProgress)

        let leftW = max(0, w - (slideW - shift))
        leftContainer.frame = NSRect(x: 0, y: rowY, width: leftW, height: rowH)

        rightContainer.isHidden = slideSettled
        let rightLeft = w - slideW + shift
        rightContainer.frame = NSRect(x: rightLeft, y: rowY, width: slideW, height: rowH)
        rightDivider.frame = NSRect(x: 0, y: 0, width: 1, height: rowH)
        let ch = ceil(countLabel.intrinsicContentSize.height)
        countLabel.frame = NSRect(x: 13, y: floor((rowH - ch) / 2), width: max(0, listWidth - 24), height: ch)

        layoutLeftInfo(width: leftW, height: rowH)
    }

    private func layoutLeftInfo(width: CGFloat, height: CGFloat) {
        guard let doc = session.document, doc.url == session.selection, doc.decoded != nil else { return }

        let avail = max(0, width - 28)
        let isEdit = session.mode == .edit && session.isEditable
        let isDirty = session.isDirty

        let langW = langLabel.fittedWidth
        let linesW = linesLabel.fittedWidth
        let encW = encodingLabel.fittedWidth
        let caretW = isEdit ? caretLabel.fittedWidth : 0
        let dirtyW = isDirty ? (6 + 5 + dirtyLabel.fittedWidth) : 0

        var statusW: CGFloat = 0
        if isEdit { statusW += caretW }
        if isDirty { statusW += (statusW > 0 ? 12 : 0) + dirtyW }

        let fullW = langW + 12 + linesW + 12 + encW + (statusW > 0 ? 12 + statusW : 0)
        let shortW = langW + (statusW > 0 ? 12 + statusW : 0)

        let showFull = fullW <= avail
        let showShort = !showFull && shortW <= avail

        langLabel.isHidden = !(showFull || showShort)
        linesLabel.isHidden = !showFull
        encodingLabel.isHidden = !showFull
        caretLabel.isHidden = !isEdit
        dirtyDot.isHidden = !isDirty
        dirtyLabel.isHidden = !isDirty

        let lh = ceil(langLabel.intrinsicContentSize.height)
        let ty = floor((height - lh) / 2)

        var x: CGFloat = 14
        if !langLabel.isHidden {
            langLabel.frame = NSRect(x: x, y: ty, width: langW, height: lh)
            x += langW + 12
        }
        if !linesLabel.isHidden {
            linesLabel.frame = NSRect(x: x, y: ty, width: linesW, height: lh)
            x += linesW + 12
        }
        if !encodingLabel.isHidden {
            encodingLabel.frame = NSRect(x: x, y: ty, width: encW, height: lh)
        }

        // 右对齐状态区（空间只剩 status 时靠左显示，与 ViewThatFits 一致）
        var sx = (showFull || showShort) ? max(x, width - 14 - statusW) : 14
        if isEdit {
            caretLabel.frame = NSRect(x: sx, y: ty, width: caretW, height: lh)
            sx += caretW + 12
        }
        if isDirty {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dirtyDot.frame = NSRect(x: sx, y: floor((height - 6) / 2), width: 6, height: 6)
            CATransaction.commit()
            sx += 6 + 5
            dirtyLabel.frame = NSRect(x: sx, y: ty, width: dirtyLabel.fittedWidth, height: lh)
        }
    }
}
