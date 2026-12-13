import AppKit
import QuartzCore

// MARK: - 顶栏圆形图标按钮

/// 展开态顶栏 30×30 圆形图标按钮：悬停渐显白底与 WaiTooltip，支持非激活面板首次点击。
@MainActor
final class IslandTitleIconButtonNSView: FlippedNSView {
    private let iconView = NSImageView()
    private let tooltipToken = UUID()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressed = false

    private var symbolName: String
    private var pointSize: CGFloat
    private var weight: NSFont.Weight
    private let restOpacity: CGFloat
    private let hoverOpacity: CGFloat

    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            if !isEnabled {
                hovering = false
                pressed = false
            }
            applyAppearance()
        }
    }

    var helpText: String {
        didSet {
            guard helpText != oldValue else { return }
            setAccessibilityLabel(helpText)
            WaiTooltip.shared.updateText(token: tooltipToken, text: helpText)
        }
    }

    var action: (() -> Void)?

    init(symbol: String, size: CGFloat, weight: NSFont.Weight = .medium,
         restOpacity: CGFloat = 0.9, hoverOpacity: CGFloat = 1.0,
         help: String, action: (() -> Void)? = nil) {
        self.symbolName = symbol
        self.pointSize = size
        self.weight = weight
        self.restOpacity = restOpacity
        self.hoverOpacity = hoverOpacity
        self.helpText = help
        self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 30, height: 30))

        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 15

        iconView.image = waiSymbolImage(symbol, pointSize: size, weight: weight)
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(help)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        let token = tooltipToken
        Task { @MainActor in WaiTooltip.shared.cancel(token: token) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 30, height: 30) }

    func setSymbol(_ name: String) {
        guard name != symbolName else { return }
        symbolName = name
        iconView.image = waiSymbolImage(name, pointSize: pointSize, weight: weight)
    }

    private func applyAppearance() {
        let fgAlpha = isEnabled ? ((hovering || pressed) ? hoverOpacity : restOpacity) : 0.35
        iconView.contentTintColor = NSColor.white.withAlphaComponent(fgAlpha)
        let bgAlpha: CGFloat = isEnabled ? (pressed ? 0.18 : (hovering ? 0.12 : 0)) : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        iconView.frame = bounds
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hovering = false
            pressed = false
            WaiTooltip.shared.cancel(token: tooltipToken)
            applyAppearance()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if isEnabled {
            hovering = true
            applyAppearance()
        }
        guard !helpText.isEmpty else { return }
        WaiTooltip.shared.schedule(token: tooltipToken, text: helpText) { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hovering || pressed {
            hovering = false
            pressed = false
            applyAppearance()
        }
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        WaiTooltip.shared.cancel(token: tooltipToken)
        pressed = true
        applyAppearance()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if pressed != inside {
            pressed = inside
            applyAppearance()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let shouldFire = pressed && inside
        pressed = false
        hovering = inside
        applyAppearance()
        if shouldFire { action?() }
    }
}

// MARK: - 展开态刘海顶栏

/// 展开态顶栏：左翼品牌精灵与状态，右翼音效、新建会话与设置，中央让出刘海区。
@MainActor
final class NotchTitleBarNSView: FlippedNSView {
    private let vm: IslandViewModel
    private let logoView = PixelLogoNSView(state: .idle, size: 20)
    private let statusLabel = NSTextField(labelWithString: "")
    private let soundButton: IslandTitleIconButtonNSView
    private let newButton: IslandTitleIconButtonNSView
    private let settingsButton: IslandTitleIconButtonNSView

    private struct Snapshot: Equatable {
        let dotState: SessionDotState
        let status: String
        let statusBright: Bool
        let soundOn: Bool
        let reconfiguring: Bool
    }
    private var lastSnapshot: Snapshot?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    init(viewModel: IslandViewModel) {
        self.vm = viewModel
        self.soundButton = IslandTitleIconButtonNSView(
            symbol: "speaker.wave.2.fill", size: 13, weight: .medium,
            restOpacity: 0.9, hoverOpacity: 1.0, help: "关闭音效"
        )
        self.newButton = IslandTitleIconButtonNSView(
            symbol: "square.and.pencil", size: 13, weight: .medium,
            restOpacity: 0.9, hoverOpacity: 1.0, help: "新建会话"
        )
        self.settingsButton = IslandTitleIconButtonNSView(
            symbol: "gearshape.fill", size: 14, weight: .medium,
            restOpacity: 0.9, hoverOpacity: 1.0, help: "设置"
        )
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false

        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.configureSingleLine(truncation: .byTruncatingTail)
        statusLabel.isEditable = false
        statusLabel.isSelectable = false

        soundButton.action = { [weak self] in self?.toggleSound() }
        newButton.action = { [weak vm] in vm?.newConversation() }
        settingsButton.action = { [weak vm] in vm?.openSettings() }

        addSubview(logoView)
        addSubview(statusLabel)
        addSubview(soundButton)
        addSubview(newButton)
        addSubview(settingsButton)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncNow() }
        }
        syncNow()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func toggleSound() {
        let current = UserDefaults.standard.object(forKey: SettingsKeys.soundEnabled) as? Bool ?? true
        UserDefaults.standard.set(!current, forKey: SettingsKeys.soundEnabled)
        syncNow()
    }

    func syncNow() {
        let soundOn = UserDefaults.standard.object(forKey: SettingsKeys.soundEnabled) as? Bool ?? true
        let snap = Snapshot(
            dotState: vm.activeChat.dotState,
            status: vm.statusLabel,
            statusBright: vm.isBusy || vm.isReconfiguringAgent,
            soundOn: soundOn,
            reconfiguring: vm.isReconfiguringAgent
        )
        guard snap != lastSnapshot else { return }
        lastSnapshot = snap

        logoView.state = snap.dotState
        statusLabel.stringValue = snap.status
        statusLabel.textColor = NSColor.white.withAlphaComponent(snap.statusBright ? 0.9 : 0.6)
        soundButton.setSymbol(snap.soundOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
        soundButton.helpText = snap.soundOn ? "关闭音效" : "打开音效"
        newButton.isEnabled = !snap.reconfiguring
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        logoView.frame = NSRect(x: 18, y: floor((h - 20) / 2), width: 20, height: 20)

        let btnY = floor((h - 30) / 2)
        var rightX = w - 8 - 30
        settingsButton.frame = NSRect(x: rightX, y: btnY, width: 30, height: 30)
        rightX -= 2 + 30
        newButton.frame = NSRect(x: rightX, y: btnY, width: 30, height: 30)
        rightX -= 2 + 30
        soundButton.frame = NSRect(x: rightX, y: btnY, width: 30, height: 30)

        let labelX: CGFloat = 18 + 20 + 7
        let notchClearance = vm.notchWidth > 0 ? max(0, (w - vm.notchWidth) / 2 - labelX - 6) : (rightX - 8 - labelX)
        let labelW = max(0, min(rightX - 8 - labelX, notchClearance > 60 ? notchClearance : rightX - 8 - labelX))
        let labelH = statusLabel.fittedHeight
        statusLabel.frame = NSRect(x: labelX, y: floor((h - labelH) / 2), width: labelW, height: labelH)
    }
}

// MARK: - 展开态多会话会话条

/// 展开态顶栏下的多会话 chip 条：主会话固定首位、侧聊 hover 显关闭钮、末尾「＋」新建。
@MainActor
final class IslandSessionStripNSView: FlippedNSView {
    private let vm: IslandViewModel
    private var chipViews: [IslandSessionChipNSView] = []
    private let addButton = IslandSessionAddButtonNSView()

    private struct ChipSpec: Equatable {
        let id: UUID
        let isMain: Bool
        let isBot: Bool
        let dotState: SessionDotState
        let title: String
        let active: Bool
        let dormant: Bool
    }

    private var lastSpecs: [ChipSpec] = []
    private var lastShowsAdd = false
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    init(viewModel: IslandViewModel) {
        self.vm = viewModel
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true

        addButton.action = { [weak vm] in vm?.newConversation() }
        addSubview(addButton)
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        syncNow()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        chipViews.forEach { $0.applyChrome() }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func syncNow() {
        var chats: [(chat: ChatSession, isBotChip: Bool)] = vm.chatSessions.map { ($0, false) }
        if vm.activeChat.role == .bot {
            chats.append((vm.activeChat, true))
        }
        let specs = chats.map { entry in
            ChipSpec(
                id: entry.chat.id,
                isMain: entry.chat.role == .main,
                isBot: entry.isBotChip,
                dotState: entry.chat.dotState,
                title: entry.chat.displayTitle,
                active: entry.chat === vm.activeChat,
                dormant: entry.chat.isDormant
            )
        }
        let showsAdd = vm.center.liveSideSessions.count < SessionCenter.maxParallelSessions
        guard specs != lastSpecs || showsAdd != lastShowsAdd else { return }

        let idsChanged = specs.map(\.id) != lastSpecs.map(\.id)
        lastSpecs = specs
        lastShowsAdd = showsAdd
        addButton.isHidden = !showsAdd

        if idsChanged {
            chipViews.forEach { $0.removeFromSuperview() }
            chipViews = zip(chats, specs).map { entry, spec in
                let chat = entry.chat
                let chip = IslandSessionChipNSView(
                    isMain: spec.isMain,
                    onSelect: { [weak vm] in
                        guard !entry.isBotChip else { return }
                        vm?.switchTo(chat)
                    },
                    onClose: { [weak vm] in
                        guard let vm else { return }
                        if entry.isBotChip {
                            vm.switchTo(vm.mainChat)
                        } else {
                            vm.center.closeSession(chat)
                        }
                    }
                )
                chip.configure(dotState: spec.dotState, title: spec.title,
                               active: spec.active, dormant: spec.dormant)
                addSubview(chip)
                return chip
            }
        } else {
            for (chip, spec) in zip(chipViews, specs) {
                chip.configure(dotState: spec.dotState, title: spec.title,
                               active: spec.active, dormant: spec.dormant)
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let maxRight = bounds.width - 16
        guard h > 1, maxRight > 16 else { return }

        var x: CGFloat = 16
        for chip in chipViews {
            let size = chip.preferredSize
            let remaining = maxRight - x - (addButton.isHidden ? 0 : (27 + 6))
            guard remaining > 20 else {
                chip.frame = .zero
                continue
            }
            let cw = min(size.width, remaining)
            chip.frame = NSRect(x: x, y: floor((h - size.height) / 2), width: cw, height: size.height)
            x += cw + 6
        }
        if !addButton.isHidden {
            let s = addButton.preferredSize
            addButton.frame = NSRect(x: x, y: floor((h - s.height) / 2), width: s.width, height: s.height)
        }
    }
}

@MainActor
private final class IslandSessionChipNSView: FlippedNSView {
    private let isMain: Bool
    private let dotView = IslandSessionDotNSView(state: .idle, size: 6)
    private let titleLabel = NSTextField(labelWithString: "")
    private let closeIcon: NSImageView?
    private let onSelect: () -> Void
    private let onClose: () -> Void

    private var active = false
    private var dormant = false
    private var hovering = false
    private var tracking: NSTrackingArea?

    init(isMain: Bool, onSelect: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.isMain = isMain
        self.onSelect = onSelect
        self.onClose = onClose
        self.closeIcon = isMain ? nil : NSImageView()
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = true
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        titleLabel.configureSingleLine(truncation: .byTruncatingTail)
        titleLabel.isEditable = false
        titleLabel.isSelectable = false

        addSubview(dotView)
        addSubview(titleLabel)
        if let closeIcon {
            closeIcon.image = waiSymbolImage("xmark", pointSize: 8, weight: .bold)
            closeIcon.contentTintColor = NSColor.white.withAlphaComponent(0.45)
            closeIcon.imageScaling = .scaleNone
            closeIcon.imageAlignment = .alignCenter
            closeIcon.alphaValue = 0
            addSubview(closeIcon)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var preferredSize: NSSize {
        let closeW: CGFloat = isMain ? 0 : (6 + 10)
        let w = 10 + 6 + 6 + titleLabel.fittedWidth + closeW + 10
        let h = max(21, ceil(titleLabel.fittedHeight) + 7)
        return NSSize(width: ceil(w), height: h)
    }

    func configure(dotState: SessionDotState, title: String, active: Bool, dormant: Bool) {
        self.active = active
        self.dormant = dormant
        dotView.configure(state: dotState, size: 6)
        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 11, weight: active ? .medium : .regular)
        titleLabel.textColor = NSColor.white.withAlphaComponent(active ? 0.95 : (dormant ? 0.4 : 0.65))
        applyChrome()
        needsLayout = true
    }

    func applyChrome() {
        let bgAlpha: CGFloat = isMain ? (active ? 0.12 : 0.0) : (active ? 0.13 : 0.05)
        let borderAlpha: CGFloat = isMain ? 0.18 : (active ? 0.16 : 0.06)
        let store = ThemeStore.shared
        let useThemeBorder = active && !store.active.isDefault && store.isOrnamentActive(for: .subtle)
        let borderColor = useThemeBorder
            ? store.active.tokens.accent.withAlpha(0.55).cgColor
            : NSColor.white.withAlphaComponent(borderAlpha).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor
        layer?.borderColor = borderColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        layer?.cornerRadius = h / 2
        dotView.frame = NSRect(x: 10, y: floor((h - 6) / 2), width: 6, height: 6)

        let titleX: CGFloat = 10 + 6 + 6
        let rightLimit: CGFloat
        if let closeIcon {
            closeIcon.frame = NSRect(x: bounds.width - 10 - 10, y: floor((h - 10) / 2), width: 10, height: 10)
            rightLimit = closeIcon.frame.minX - 6
        } else {
            rightLimit = bounds.width - 10
        }
        let lh = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: titleX, y: floor((h - lh) / 2),
                                  width: max(1, rightLimit - titleX), height: lh)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        closeIcon?.alphaValue = 1
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        closeIcon?.alphaValue = 0
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        if hovering, let closeIcon, closeIcon.frame.insetBy(dx: -4, dy: -4).contains(p) {
            onClose()
        } else {
            onSelect()
        }
    }
}

@MainActor
private final class IslandSessionAddButtonNSView: FlippedNSView {
    private let iconView = NSImageView()
    private var hovering = false
    private var tracking: NSTrackingArea?
    var action: (() -> Void)?

    var preferredSize: NSSize { NSSize(width: 27, height: 19) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor

        iconView.image = waiSymbolImage("plus", pointSize: 9, weight: .semibold)
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.5)
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        iconView.frame = bounds
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.85)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.5)
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action?()
    }
}

// MARK: - 展开态 /resume 会话选择器

/// 纯 AppKit `/resume` 会话选择器：固定每页 4 条翻页、骨架加载与未读蓝点。
@MainActor
final class IslandSessionPickerNSView: FlippedNSView {
    static let maxHeight: CGFloat = Layout.overlayHeight - 8
    private static let perPage = 4
    private static let rowHeight: CGFloat = 42
    private static let rowSpacing: CGFloat = 2
    private static let headerHeight: CGFloat = 22
    private static let footerHeight: CGFloat = 24

    private let vm: SurfaceState
    private let headerIcon = NSImageView()
    private let headerLabel = NSTextField(labelWithString: "恢复会话")
    private let closeButton = NSImageView()
    private let emptyLabel = NSTextField(labelWithString: "没有可恢复的岛内会话")

    private var skeletonRows: [PickerSkeletonRowNSView] = []
    private var rowViews: [PickerSessionRowNSView] = []
    private var displayedSessions: [SessionSummary] = []

    private let prevButton = PickerPageButtonNSView(title: "上一页")
    private let pageLabel = NSTextField(labelWithString: "")
    private let nextButton = PickerPageButtonNSView(title: "下一页")

    private var page = 0
    private var hoveredIndex: Int?
    private var pressedIndex: Int?
    private var tracking: NSTrackingArea?

    private struct Snapshot: Equatable {
        let loading: Bool
        let sessions: [SessionSummary]
        let activeThreadID: String?
        let page: Int
    }
    private var lastSnapshot: Snapshot?

    init(vm: SurfaceState) {
        self.vm = vm
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        layer?.borderWidth = 1

        headerIcon.image = waiSymbolImage("clock.arrow.circlepath", pointSize: 11, weight: .regular)
        headerIcon.contentTintColor = NSColor.white.withAlphaComponent(0.8)
        headerIcon.imageScaling = .scaleNone
        headerIcon.imageAlignment = .alignCenter

        headerLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        headerLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        headerLabel.configureSingleLine()

        closeButton.image = waiSymbolImage("xmark", pointSize: 10, weight: .bold)
        closeButton.contentTintColor = NSColor.white.withAlphaComponent(0.55)
        closeButton.imageScaling = .scaleNone
        closeButton.imageAlignment = .alignCenter

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        emptyLabel.alignment = .center
        emptyLabel.configureSingleLine()
        emptyLabel.isHidden = true

        pageLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        pageLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        pageLabel.alignment = .center
        pageLabel.configureSingleLine()

        prevButton.action = { [weak self] in
            guard let self, self.page > 0 else { return }
            self.page -= 1
            self.syncNow()
        }
        nextButton.action = { [weak self] in
            guard let self else { return }
            let pages = max(1, Int(ceil(Double(self.vm.sessions.count) / Double(Self.perPage))))
            guard self.page + 1 < pages else { return }
            self.page += 1
            self.syncNow()
        }

        addSubview(headerIcon)
        addSubview(headerLabel)
        addSubview(closeButton)
        addSubview(emptyLabel)
        addSubview(prevButton)
        addSubview(pageLabel)
        addSubview(nextButton)

        for _ in 0..<4 {
            let sk = PickerSkeletonRowNSView()
            sk.isHidden = true
            addSubview(sk)
            skeletonRows.append(sk)
        }
        syncNow()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var pageCount: Int {
        max(1, Int(ceil(Double(vm.sessions.count) / Double(Self.perPage))))
    }

    func resetPage() {
        page = 0
        hoveredIndex = nil
        lastSnapshot = nil
    }

    func syncNow() {
        let clampedPage = min(max(0, page), pageCount - 1)
        page = clampedPage
        let snap = Snapshot(
            loading: vm.sessionsLoading,
            sessions: vm.sessions,
            activeThreadID: vm.selectedChat.threadID,
            page: clampedPage
        )
        guard snap != lastSnapshot else { return }
        lastSnapshot = snap
        hoveredIndex = nil

        rowViews.forEach { $0.removeFromSuperview() }
        rowViews.removeAll()
        displayedSessions = []

        if snap.loading {
            emptyLabel.isHidden = true
            skeletonRows.forEach { $0.isHidden = false }
            setPagerVisible(false)
        } else if snap.sessions.isEmpty {
            skeletonRows.forEach { $0.isHidden = true }
            emptyLabel.isHidden = false
            setPagerVisible(false)
        } else {
            skeletonRows.forEach { $0.isHidden = true }
            emptyLabel.isHidden = true
            let start = clampedPage * Self.perPage
            let end = min(start + Self.perPage, snap.sessions.count)
            let slice = Array(snap.sessions[start..<end])
            displayedSessions = slice
            for s in slice {
                let unread = snap.activeThreadID != s.id
                    && SessionReadMarks.isUnread(id: s.id, lastActivity: s.lastActivityAt)
                let row = PickerSessionRowNSView(session: s, unread: unread)
                addSubview(row)
                rowViews.append(row)
            }
            let showPager = pageCount > 1
            setPagerVisible(showPager)
            if showPager {
                pageLabel.stringValue = "\(clampedPage + 1) / \(pageCount)"
                prevButton.isEnabled = clampedPage > 0
                nextButton.isEnabled = clampedPage + 1 < pageCount
            }
        }
        needsLayout = true
    }

    private func setPagerVisible(_ visible: Bool) {
        prevButton.isHidden = !visible
        pageLabel.isHidden = !visible
        nextButton.isHidden = !visible
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        var y: CGFloat = 8 + Self.headerHeight + 6
        if vm.sessionsLoading {
            y += 4 * 40 + 3 * 2
        } else if vm.sessions.isEmpty {
            y += 52
        } else {
            let count = displayedSessions.count
            y += CGFloat(count) * Self.rowHeight + CGFloat(max(0, count - 1)) * Self.rowSpacing
            if pageCount > 1 { y += 6 + Self.footerHeight }
        }
        return min(Self.maxHeight, ceil(y + 8))
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 24 else { return }

        let hx: CGFloat = 12
        let hy: CGFloat = 8
        headerIcon.frame = NSRect(x: hx, y: hy + floor((Self.headerHeight - 14) / 2), width: 14, height: 14)
        let lh = headerLabel.fittedHeight
        headerLabel.frame = NSRect(x: hx + 14 + 6, y: hy + floor((Self.headerHeight - lh) / 2),
                                   width: max(1, w - hx - 20 - 30), height: lh)
        closeButton.frame = NSRect(x: w - 12 - 18, y: hy + floor((Self.headerHeight - 18) / 2), width: 18, height: 18)

        var y = hy + Self.headerHeight + 6
        let innerX: CGFloat = 12
        let innerW = max(1, w - 24)

        if vm.sessionsLoading {
            for sk in skeletonRows {
                sk.frame = NSRect(x: innerX, y: y, width: innerW, height: 40)
                y += 42
            }
        } else if vm.sessions.isEmpty {
            let eh = emptyLabel.fittedHeight
            emptyLabel.frame = NSRect(x: innerX, y: y + 18, width: innerW, height: eh)
        } else {
            for (i, row) in rowViews.enumerated() {
                if i > 0 { y += Self.rowSpacing }
                row.frame = NSRect(x: innerX, y: y, width: innerW, height: Self.rowHeight)
                y += Self.rowHeight
            }
            if !pageLabel.isHidden {
                y += 6
                let ps = prevButton.preferredSize
                let ns = nextButton.preferredSize
                prevButton.frame = NSRect(x: innerX, y: y + floor((Self.footerHeight - ps.height) / 2),
                                          width: ps.width, height: ps.height)
                nextButton.frame = NSRect(x: innerX + innerW - ns.width, y: y + floor((Self.footerHeight - ns.height) / 2),
                                          width: ns.width, height: ns.height)
                let plh = pageLabel.fittedHeight
                pageLabel.frame = NSRect(x: prevButton.frame.maxX + 6, y: y + floor((Self.footerHeight - plh) / 2),
                                         width: max(1, nextButton.frame.minX - prevButton.frame.maxX - 12), height: plh)
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            tracking = area
        }
    }

    private func rowIndex(at point: NSPoint) -> Int? {
        for (i, row) in rowViews.enumerated() where row.frame.contains(point) { return i }
        return nil
    }

    private func setHovered(_ next: Int?) {
        guard next != hoveredIndex else { return }
        if let old = hoveredIndex, rowViews.indices.contains(old) { rowViews[old].setHovered(false) }
        hoveredIndex = next
        if let next, rowViews.indices.contains(next) { rowViews[next].setHovered(true) }
    }

    override func mouseMoved(with event: NSEvent) {
        setHovered(rowIndex(at: convert(event.locationInWindow, from: nil)))
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(rowIndex(at: convert(event.locationInWindow, from: nil)))
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(nil)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        pressedIndex = rowIndex(at: p)
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if closeButton.frame.insetBy(dx: -4, dy: -4).contains(p) {
            pressedIndex = nil
            vm.closeSessionPicker()
            return
        }
        let idx = rowIndex(at: p)
        let shouldOpen = idx != nil && idx == pressedIndex
        pressedIndex = nil
        if shouldOpen, let idx, displayedSessions.indices.contains(idx) {
            vm.resumeSession(displayedSessions[idx])
        }
    }
}

@MainActor
private final class PickerSessionRowNSView: FlippedNSView {
    private let dotView = FlippedNSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

    init(session: SessionSummary, unread: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        dotView.wantsLayer = true
        dotView.layer?.backgroundColor = NSColor.systemBlue.cgColor
        dotView.layer?.cornerRadius = 3
        dotView.alphaValue = unread ? 1 : 0

        titleLabel.stringValue = session.title.isEmpty ? "（无标题会话）" : session.title
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        subtitleLabel.stringValue = session.subtitle
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        subtitleLabel.configureSingleLine(truncation: .byTruncatingTail)

        addSubview(dotView)
        addSubview(titleLabel)
        addSubview(subtitleLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setHovered(_ hovered: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(hovered ? 0.10 : 0).cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        dotView.frame = NSRect(x: 10, y: floor((h - 6) / 2), width: 6, height: 6)
        let tx: CGFloat = 10 + 6 + 8
        let tw = max(1, bounds.width - tx - 10)
        let th = titleLabel.fittedHeight
        let sh = subtitleLabel.fittedHeight
        let topY = floor((h - (th + 1 + sh)) / 2)
        titleLabel.frame = NSRect(x: tx, y: topY, width: tw, height: th)
        subtitleLabel.frame = NSRect(x: tx, y: topY + th + 1, width: tw, height: sh)
    }
}

@MainActor
private final class PickerSkeletonRowNSView: WaiAnimatedNSView {
    private let dot = FlippedNSView()
    private let line1 = FlippedNSView()
    private let line2 = FlippedNSView()
    private let shimmerLayer = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        let fill = NSColor.white.withAlphaComponent(0.08).cgColor
        for v in [dot, line1, line2] {
            v.wantsLayer = true
            v.layer?.backgroundColor = fill
            addSubview(v)
        }
        dot.layer?.cornerRadius = 3
        line1.layer?.cornerRadius = 4
        line2.layer?.cornerRadius = 3.5

        shimmerLayer.colors = [
            NSColor.clear.cgColor,
            NSColor.white.withAlphaComponent(0.09).cgColor,
            NSColor.clear.cgColor,
        ]
        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.addSublayer(shimmerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func visibilityDidChange() {
        syncShimmer()
    }

    private func syncShimmer() {
        let active = isEffectivelyVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && bounds.width > 1
        guard active else {
            shimmerLayer.removeAnimation(forKey: "sweep")
            shimmerLayer.isHidden = true
            return
        }
        shimmerLayer.isHidden = false
        let w = bounds.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.frame = CGRect(x: -w * 0.4, y: 0, width: w * 0.4, height: bounds.height)
        CATransaction.commit()
        guard shimmerLayer.animation(forKey: "sweep") == nil else { return }
        let anim = CABasicAnimation(keyPath: "position.x")
        anim.fromValue = -w * 0.2
        anim.toValue = w * 1.2
        anim.duration = 1.4
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        shimmerLayer.add(anim, forKey: "sweep")
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        dot.frame = NSRect(x: 10, y: floor((h - 6) / 2), width: 6, height: 6)
        let tx: CGFloat = 24
        let avail = max(40, bounds.width - tx - 10)
        line1.frame = NSRect(x: tx, y: floor((h - 21) / 2), width: avail * 0.56, height: 10)
        line2.frame = NSRect(x: tx, y: line1.frame.maxY + 4, width: avail * 0.36, height: 7)
        syncShimmer()
    }
}

@MainActor
private final class PickerPageButtonNSView: FlippedNSView {
    private let label = NSTextField(labelWithString: "")
    var isEnabled = true {
        didSet {
            label.textColor = NSColor.white.withAlphaComponent(isEnabled ? 0.72 : 0.25)
        }
    }
    var action: (() -> Void)?

    init(title: String) {
        super.init(frame: .zero)
        label.stringValue = title
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.72)
        label.configureSingleLine()
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var preferredSize: NSSize {
        NSSize(width: label.fittedWidth + 10, height: max(20, label.fittedHeight + 4))
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 5, y: floor((bounds.height - lh) / 2), width: max(1, bounds.width - 10), height: lh)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action?()
    }
}
