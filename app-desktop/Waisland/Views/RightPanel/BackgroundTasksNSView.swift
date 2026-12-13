import AppKit
import Combine

/// 右侧「后台任务」面板:所有会话转到后台的命令,一条一张卡,默认折叠,点开看命令与日志末尾。
@MainActor
final class BackgroundTasksNSView: DetailScrollHostNSView, RightPanelTabContentLifecycle {
    private let store: BackgroundTaskStore
    private let onStop: (String) -> Void
    private let onOpenLog: (URL) -> Void

    private var cards: [String: BackgroundTaskCardNSView] = [:]
    private var order: [String] = []
    private var focusedID: String?
    private let placeholder = DetailPlaceholderNSView(text: "还没有后台任务")
    private var cancellables: Set<AnyCancellable> = []
    private var isTabHidden = false
    private var tick = 0
    private nonisolated(unsafe) var timer: Timer?

    private static let inset: CGFloat = 12
    private static let gap: CGFloat = 10

    init(store: BackgroundTaskStore, focus: AnyPublisher<String?, Never>,
         onStop: @escaping (String) -> Void, onOpenLog: @escaping (URL) -> Void) {
        self.store = store
        self.onStop = onStop
        self.onOpenLog = onOpenLog
        super.init(frame: .zero)
        documentView.addSubview(placeholder)
        store.promoteBackgrounded()
        sync(store.records)
        store.$records.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] records in self?.sync(records) }
            .store(in: &cancellables)
        focus.receive(on: DispatchQueue.main)
            .sink { [weak self] id in self?.focus(id) }
            .store(in: &cancellables)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { timer?.invalidate() }

    func panelTabWillHide() {
        isTabHidden = true
        syncTimer()
    }

    func panelTabWillShow() {
        isTabHidden = false
        refresh(readLogs: true)
        syncTimer()
    }

    func panelTabWillUnmount() {
        isTabHidden = true
        cancellables.removeAll()
        syncTimer()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncTimer()
    }

    /// 展开并圈出这一条,滚到看得见的地方;nil 时去掉圈。
    private func focus(_ id: String?) {
        focusedID = id
        store.promoteBackgrounded()
        sync(store.records)
        for (key, card) in cards { card.isFocused = key == id }
        guard let id, let card = cards[id] else { return }
        layoutSubtreeIfNeeded()
        card.setExpanded(true)
        relayoutDocument()
        documentView.layoutSubtreeIfNeeded()
        documentView.scrollToVisible(card.frame.insetBy(dx: 0, dy: -Self.inset))
    }

    private func sync(_ records: [BackgroundTaskRecord]) {
        order = records.map(\.id)
        let ids = Set(order)
        for (id, card) in cards where !ids.contains(id) {
            card.removeFromSuperview()
            cards[id] = nil
        }
        for record in records {
            if let card = cards[record.id] {
                card.record = record
            } else {
                let card = BackgroundTaskCardNSView(record: record)
                card.isFocused = record.id == focusedID
                card.onStop = { [weak self] in self?.onStop(record.id) }
                card.onOpenLog = { [weak self] in self?.onOpenLog($0) }
                card.onToggle = { [weak self] in self?.relayoutDocument() }
                documentView.addSubview(card)
                cards[record.id] = card
            }
        }
        placeholder.isHidden = !records.isEmpty
        relayoutDocument()
    }

    /// 收着面板时视图仍在窗口里但宽度为 0 或被藏起,这时不读日志。
    private var isShowing: Bool {
        !isTabHidden && window != nil && !isHiddenOrHasHiddenAncestor && bounds.width > 1
    }

    private func syncTimer() {
        let wanted = !isTabHidden && window != nil
        if wanted, timer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isShowing else { return }
                    self.tick &+= 1
                    self.refresh(readLogs: self.tick % 2 == 0)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else if !wanted {
            timer?.invalidate()
            timer = nil
        }
    }

    private func refresh(readLogs: Bool) {
        if readLogs { store.promoteBackgrounded() }
        var resized = false
        for card in cards.values where card.record.isRunning {
            if card.tick(readLog: readLogs) { resized = true }
        }
        if resized { relayoutDocument() }
    }

    override func layoutDocument(width: CGFloat) -> CGFloat {
        guard !order.isEmpty else {
            let h = placeholder.measureHeight(width: width)
            placeholder.frame = NSRect(x: 0, y: 0, width: width, height: h)
            return h
        }
        let w = max(1, width - Self.inset * 2)
        var y = Self.inset
        for id in order {
            guard let card = cards[id] else { continue }
            let h = card.measureHeight(width: w)
            card.frame = NSRect(x: Self.inset, y: y, width: w, height: h)
            y += h + Self.gap
        }
        return y - Self.gap + Self.inset
    }
}

// MARK: - 一张卡

@MainActor
private final class BackgroundTaskCardNSView: FlippedNSView {
    var record: BackgroundTaskRecord {
        didSet { if record != oldValue { apply() } }
    }
    var isFocused = false { didSet { updateBorder() } }
    var onStop: (() -> Void)?
    var onOpenLog: ((URL) -> Void)?
    var onToggle: (() -> Void)?

    private var expanded = false
    private var liveTail: String?
    private var shownLog = ""

    private let header = BackgroundTaskHeaderNSView()
    private let divider = WaiHairlineView(color: RightPanelNSInk.softHairline)
    private let commandField: NSTextField
    private let logBox = FlippedNSView()
    private let logField: NSTextField
    private let openLogButton = BackgroundTaskLinkNSView(title: "打开完整日志")
    private let copyButton = BackgroundTaskLinkNSView(title: "复制命令")
    private let sessionLabel = NSTextField(labelWithString: "")

    private static let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    init(record: BackgroundTaskRecord) {
        self.record = record
        commandField = DetailTextFactory.label("", font: Self.mono, color: RightPanelNSInk.secondaryText,
                                               selectable: true, lineSpacing: 2, maxLines: 12)
        logField = DetailTextFactory.label("", font: Self.mono, color: RightPanelNSInk.icon,
                                           selectable: true, lineSpacing: 3)
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.03).cgColor

        logBox.wantsLayer = true
        logBox.layer?.cornerRadius = 7
        logBox.layer?.cornerCurve = .continuous
        logBox.layer?.backgroundColor = RightPanelNSInk.fieldFill.cgColor
        logBox.addSubview(logField)

        sessionLabel.font = .systemFont(ofSize: 11)
        sessionLabel.textColor = RightPanelNSInk.tertiaryText
        sessionLabel.configureSingleLine()

        header.onToggle = { [weak self] in
            guard let self else { return }
            self.setExpanded(!self.expanded)
            self.onToggle?()
        }
        header.onStop = { [weak self] in self?.onStop?() }
        openLogButton.action = { [weak self] in
            guard let self, let path = self.record.logPath else { return }
            self.onOpenLog?(URL(fileURLWithPath: path))
        }
        copyButton.action = { [weak self] in
            guard let self else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(self.record.command, forType: .string)
        }
        [header, divider, commandField, logBox, openLogButton, copyButton, sessionLabel].forEach(addSubview)
        updateBorder()
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setExpanded(_ value: Bool) {
        expanded = value
        apply()
    }

    /// 走秒;`readLog` 时重读日志末尾。卡片高度可能变了返回 true。
    func tick(readLog: Bool) -> Bool {
        if readLog {
            let next = BackgroundTaskLog.tail(of: record.logPath)
            if next != liveTail {
                liveTail = next
                apply()
                return expanded
            }
        }
        header.setClock(Self.clock(record))
        return false
    }

    private func apply() {
        if record.isRunning, liveTail == nil { liveTail = BackgroundTaskLog.tail(of: record.logPath) }
        let tail = record.isRunning ? liveTail : record.tail
        let subtitle = record.isRunning
            ? (tail?.split(separator: "\n").last.map(String.init) ?? record.command)
            : Self.outcome(record)
        header.configure(title: record.title, subtitle: subtitle, dot: Self.color(record.status),
                         clock: Self.clock(record), showsStop: record.isRunning, expanded: expanded)

        for view in [divider, commandField, logBox, openLogButton, copyButton, sessionLabel] { view.isHidden = !expanded }
        guard expanded else { return }
        if commandField.stringValue != record.command {
            DetailTextFactory.applyAttributed(to: commandField, text: record.command, font: Self.mono,
                                              color: RightPanelNSInk.secondaryText, lineSpacing: 2)
        }
        let log = tail ?? (record.isRunning ? "还没有输出" : "这条命令没有输出")
        // 正在选日志里的字时不换内容,免得选区丢掉
        if shownLog != log, logField.currentEditor() == nil {
            shownLog = log
            DetailTextFactory.applyAttributed(to: logField, text: log, font: Self.mono,
                                              color: tail == nil ? RightPanelNSInk.tertiaryText : RightPanelNSInk.icon,
                                              lineSpacing: 3)
        }
        openLogButton.isHidden = !(record.logPath.map(FileManager.default.fileExists(atPath:)) ?? false)
        sessionLabel.stringValue = "来自「\(record.sessionTitle)」"
        needsLayout = true
    }

    private func updateBorder() {
        layer?.borderColor = isFocused
            ? WaiNSInk.running.withAlphaComponent(0.55).cgColor
            : NSColor.white.withAlphaComponent(0.1).cgColor
    }

    func measureHeight(width: CGFloat) -> CGFloat { place(width: width, apply: false) }

    override func layout() {
        super.layout()
        _ = place(width: bounds.width, apply: true)
    }

    private func place(width: CGFloat, apply: Bool) -> CGFloat {
        let headerH = BackgroundTaskHeaderNSView.height
        if apply { header.frame = NSRect(x: 0, y: 0, width: width, height: headerH) }
        guard expanded else { return headerH }
        let w = max(1, width - 24)
        let commandH = DetailTextFactory.measure(commandField, width: w)
        let logH = DetailTextFactory.measure(logField, width: w - 20)
        let footerH = copyButton.intrinsicContentSize.height
        let commandY = headerH + 1 + 10
        let logY = commandY + commandH + 8
        let footerY = logY + logH + 18 + 9
        if apply {
            divider.frame = NSRect(x: 0, y: headerH, width: width, height: 1)
            commandField.frame = NSRect(x: 12, y: commandY, width: w, height: commandH)
            logBox.frame = NSRect(x: 12, y: logY, width: w, height: logH + 18)
            logField.frame = NSRect(x: 10, y: 9, width: w - 20, height: logH)
            var x: CGFloat = 12
            for button in [openLogButton, copyButton] where !button.isHidden {
                let bw = button.intrinsicContentSize.width
                button.frame = NSRect(x: x, y: footerY, width: bw, height: footerH)
                x += bw + 10
            }
            let sessionW = min(sessionLabel.fittedWidth, max(0, width - 12 - x))
            sessionLabel.frame = NSRect(x: width - 12 - sessionW, y: footerY, width: sessionW,
                                        height: sessionLabel.fittedHeight)
        }
        return ceil(footerY + footerH + 10)
    }

    // MARK: 文案与颜色

    private static func clock(_ record: BackgroundTaskRecord) -> String {
        if record.isRunning { return LiveRun.clock(Date().timeIntervalSince(record.startedAt)) }
        return record.duration.map(TranscriptTime.stepDuration) ?? ""
    }

    private static func color(_ status: BackgroundTaskRecord.Status) -> NSColor {
        switch status {
        case .running: return WaiNSInk.running
        case .completed, .matched: return WaiNSInk.done
        case .failed: return PixelCardNSInk.homeDanger
        case .timeout: return WaiNSInk.waiting
        case .stopped, .interrupted: return WaiNSInk.mute
        }
    }

    private static func outcome(_ record: BackgroundTaskRecord) -> String {
        let time = TranscriptTime.stamp(record.endedAt ?? record.startedAt) + " "
        switch record.status {
        case .running: return ""
        case .completed: return time + "完成"
        case .matched: return time + "等到了"
        case .timeout: return time + "等待超时"
        case .stopped: return time + (record.stoppedByUser ? "被你停止" : "已停止")
        case .interrupted: return time + "中断，内核进程已结束"
        case .failed:
            if let code = record.exitCode, code > 0 { return time + "失败，退出码 \(code)" }
            return time + "失败" + (record.failureNote.map { "，" + $0 } ?? "")
        }
    }
}

// MARK: - 卡片头

/// 圆点、名称、末行日志或结果、时长、停止、展开箭头。
@MainActor
private final class BackgroundTaskHeaderNSView: FlippedNSView {
    static let height: CGFloat = 52

    var onToggle: (() -> Void)?
    var onStop: (() -> Void)?

    private let dot = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let clockLabel = NSTextField(labelWithString: "")
    private let stopButton = BackgroundTaskLinkNSView(title: "停止", color: PixelCardNSInk.homeDangerText)
    private let chevron = NSImageView()
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        titleLabel.font = .systemFont(ofSize: 12.5)
        titleLabel.textColor = RightPanelNSInk.text
        titleLabel.configureSingleLine()
        subtitleLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        subtitleLabel.configureSingleLine(truncation: .byTruncatingMiddle)
        clockLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        clockLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        clockLabel.configureSingleLine(truncation: .byClipping)
        chevron.contentTintColor = NSColor.white.withAlphaComponent(0.4)
        chevron.imageScaling = .scaleNone
        chevron.imageAlignment = .alignCenter
        stopButton.action = { [weak self] in self?.onStop?() }
        [dot, titleLabel, subtitleLabel, clockLabel, stopButton, chevron].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(title: String, subtitle: String, dot color: NSColor, clock: String,
                   showsStop: Bool, expanded: Bool) {
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        dot.layer?.backgroundColor = color.cgColor
        clockLabel.stringValue = clock
        stopButton.isHidden = !showsStop
        chevron.image = waiSymbolImage(expanded ? "chevron.down" : "chevron.right", pointSize: 9, weight: .semibold)
        setAccessibilityLabel(title)
        needsLayout = true
    }

    func setClock(_ text: String) {
        guard clockLabel.stringValue != text else { return }
        clockLabel.stringValue = text
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        dot.frame = NSRect(x: 12, y: floor((h - 6) / 2), width: 6, height: 6)
        var right = bounds.width - 12 - 10
        chevron.frame = NSRect(x: right, y: floor((h - 12) / 2), width: 10, height: 12)
        right -= 9
        if !stopButton.isHidden {
            let size = stopButton.intrinsicContentSize
            right -= size.width
            stopButton.frame = NSRect(x: right, y: floor((h - size.height) / 2), width: size.width, height: size.height)
            right -= 5
        }
        let cw = clockLabel.fittedWidth, ch = clockLabel.fittedHeight
        right -= cw
        clockLabel.frame = NSRect(x: right, y: floor((h - ch) / 2), width: cw, height: ch)
        right -= 9
        let x: CGFloat = 12 + 6 + 9
        let w = max(1, right - x)
        let th = titleLabel.fittedHeight, sh = subtitleLabel.fittedHeight
        let top = floor((h - th - 2 - sh) / 2)
        titleLabel.frame = NSRect(x: x, y: top, width: w, height: th)
        subtitleLabel.frame = NSRect(x: x, y: top + th + 2, width: w, height: sh)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        layer?.backgroundColor = RightPanelNSInk.hoverFill.cgColor
    }
    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = nil }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onToggle?() }
    }
    override func accessibilityPerformPress() -> Bool { onToggle?(); return true }
}

/// 卡片里的文字按钮,悬停变亮。
@MainActor
private final class BackgroundTaskLinkNSView: FlippedNSView {
    var action: (() -> Void)?
    private let label: NSTextField
    private let color: NSColor
    private var tracking: NSTrackingArea?

    init(title: String, color: NSColor = RightPanelNSInk.pathText) {
        self.label = NSTextField(labelWithString: title)
        self.color = color
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: 11)
        label.textColor = color
        label.configureSingleLine(truncation: .byClipping)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: label.fittedWidth, height: label.fittedHeight) }

    override func layout() {
        super.layout()
        label.frame = bounds
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        label.textColor = NSColor.white.withAlphaComponent(0.95)
    }
    override func mouseExited(with event: NSEvent) { label.textColor = color }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
    override func accessibilityPerformPress() -> Bool { action?(); return true }
}
