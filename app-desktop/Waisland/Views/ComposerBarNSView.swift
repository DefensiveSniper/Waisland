import AppKit
import Combine
import QuartzCore

/// 纯 AppKit 输入栏：引用条、附件条、排队消息条、原生 `SubmittableTextView` 多行输入框与底部工具栏。
@MainActor
final class ComposerBarNSView: FlippedNSView {
    private static let maxInputLines = 4
    private static let inputLineHeight: CGFloat =
        ceil(NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 15)))
    private static let inputBaseline: CGFloat =
        NSLayoutManager().defaultBaselineOffset(for: .systemFont(ofSize: 15))
    private static let toolbarHeight: CGFloat = 34
    private static let stackSpacing: CGFloat = 10

    private let vm: SurfaceState
    private let fixedChat: ChatSession?
    private let slashPalette: Bool
    private let tabMentions: TabMentionPicker?
    private var linkRouter: TranscriptLinkRouter?

    private var targetChat: ChatSession { fixedChat ?? vm.selectedChat }

    private let quoteChip = ReplyQuoteChipNSView()
    private let attachmentStrip = ComposerAttachmentStripNSView()
    private let queuedStrip = QueuedInputStripNSView()
    private let textHost: GrowingTextHost
    private let placeholderLabel = PassThroughPlaceholderField(labelWithString: "")

    // Toolbar controls
    private let attachButton = CircleIconNSButton(symbol: "plus", size: 15, weight: .regular)
    private let permissionPill = ComposerCapsuleButton()
    private let planModePill = PlanModePillNSView()
    private let incognitoModePill = IncognitoModePillNSView()
    private let modelPill = ComposerCapsuleButton()
    private let effortPill = ComposerCapsuleButton()
    private let wirePill = ComposerCapsuleButton()
    private let micButton = MicCircleNSButton()
    private let sendButton = SendCircleNSButton()

    private struct RefreshSnapshot: Equatable {
        let replyQuote: String?
        let attachmentIDs: [UUID]
        let queuedChatID: UUID
        let queuedIDs: [UUID]
        let input: String
        let hasText: Bool
        let skillSlugs: Set<String>
        let composerIsLive: Bool
        let listening: Bool
        let planMode: Bool
        let memoryEnabled: Bool
        let isEmptySideChat: Bool
        let isReconfiguring: Bool
        let permissionMode: PermissionMode
        let model: String
        let effort: String
        let wireLabel: String
        let isBusy: Bool
    }

    private var cancellables: Set<AnyCancellable> = []
    private var chatCancellable: AnyCancellable?
    private var transcriptCancellable: AnyCancellable?
    private weak var observedChat: ChatSession?
    private nonisolated(unsafe) var pasteMonitor: Any?
    private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private var refreshScheduled = false
    private var lastMeasuredHeight: CGFloat = 0
    private var lastSnapshot: RefreshSnapshot?

    var onHeightChanged: (() -> Void)?

    init(vm: SurfaceState, chat: ChatSession? = nil, slashPalette: Bool = false,
         tabMentions: TabMentionPicker? = nil, linkRouter: TranscriptLinkRouter? = nil) {
        self.vm = vm
        self.fixedChat = chat
        self.slashPalette = slashPalette
        self.tabMentions = tabMentions
        self.linkRouter = linkRouter
        self.textHost = GrowingTextHost(initialText: vm.input, maxLines: Self.maxInputLines) { [weak vm] next in
            vm?.input = next
        }
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false

        quoteChip.isHidden = true
        attachmentStrip.isHidden = true
        queuedStrip.isHidden = true
        quoteChip.onClear = { [weak vm] in vm?.replyQuote = nil }
        attachmentStrip.onRemove = { [weak vm] att in vm?.removeAttachment(att) }
        queuedStrip.onEdit = { [weak vm] item, chat in vm?.editQueued(item, from: chat) }
        queuedStrip.onRemove = { [weak vm] item, chat in vm?.center.removeQueued(item, from: chat) }

        placeholderLabel.font = .systemFont(ofSize: 15)
        placeholderLabel.configureSingleLine(truncation: .byTruncatingTail)
        placeholderLabel.isEditable = false
        placeholderLabel.isSelectable = false

        attachButton.action = { [weak vm] in vm?.attachDocument() }
        permissionPill.onPresent = { [weak self] anchor in
            guard let self else { return }
            DropdownMenu.present(self.permissionMenuItems(), from: anchor)
        }
        planModePill.action = { [weak vm] in vm?.togglePlanMode() }
        incognitoModePill.action = { [weak self] in
            guard let self else { return }
            self.vm.toggleNewSideChatPrivacy(on: self.targetChat)
        }
        modelPill.onPresent = { [weak self] anchor in
            guard let self else { return }
            DropdownMenu.present(self.modelMenuItems(), from: anchor)
        }
        effortPill.onPresent = { [weak self] anchor in
            guard let self else { return }
            let current = EffortCatalog.effective(self.targetChat.posture.effort)
            EffortPopover.present(from: anchor, current: current) { [weak vm = self.vm] val in
                vm?.selectEffort(val)
            }
        }
        wirePill.onPresent = { [weak self] anchor in
            guard let self else { return }
            DropdownMenu.present(self.wireMenuItems(), from: anchor)
        }
        micButton.action = { [weak vm] in vm?.toggleVoice() }
        sendButton.action = { [weak self] in
            guard let self else { return }
            let hasText = !self.vm.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if self.targetChat.isBusy && !hasText {
                self.vm.cancel()
            } else {
                if hasText { self.triggerSendSparkle() }
                self.vm.submit()
            }
        }

        textHost.onHeightChanged = { [weak self] h in
            guard let self else { return }
            let extra = max(0, h - Self.inputLineHeight)
            if abs(extra - self.vm.composerExtraHeight) > 0.5 {
                self.vm.composerExtraHeight = extra
            }
            self.notifyHeightIfNeeded()
        }
        textHost.onMarkedTextChanged = { [weak self] in
            self?.updatePlaceholderVisibility()
        }

        addSubview(quoteChip)
        addSubview(attachmentStrip)
        addSubview(queuedStrip)
        addSubview(textHost.scrollView)
        addSubview(placeholderLabel)
        addSubview(attachButton)
        addSubview(permissionPill)
        addSubview(planModePill)
        addSubview(incognitoModePill)
        addSubview(modelPill)
        addSubview(effortPill)
        addSubview(wirePill)
        addSubview(micButton)
        addSubview(sendButton)

        observeState()
        refreshAll()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func focusInput() {
        guard let tv = textHost.textView, tv.isEditable, let window else { return }
        if window.firstResponder !== tv {
            window.makeFirstResponder(tv)
        }
    }

    override func mouseDown(with event: NSEvent) {
        focusInput()
    }

    func setLinkRouter(_ router: TranscriptLinkRouter?) {
        linkRouter = router
        syncTextHost()
    }

    override func cancelOperation(_ sender: Any?) {
        vm.dismissComposer()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installPasteMonitor()
            textHost.recomputeHeightNow()
        } else {
            removePasteMonitor()
        }
    }

    // MARK: - Observations

    private func observeState() {
        vm.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &cancellables)
        vm.voice.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &cancellables)
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        rebindSelectedChat()
    }

    private func applyTheme() {
        if vm.input.isEmpty, vm.voice.state != .listening, !targetChat.planMode, targetChat.memoryEnabled {
            let text = resolvedDefaultPlaceholder()
            if placeholderLabel.stringValue != text {
                placeholderLabel.stringValue = text
                needsLayout = true
            }
        }
        sendButton.applyTheme()
    }

    private func resolvedDefaultPlaceholder() -> String {
        let store = ThemeStore.shared
        if store.isOrnamentActive(for: .subtle),
           let custom = store.active.copy.composerPlaceholder,
           !custom.isEmpty {
            return custom
        }
        return "有问题，尽管问"
    }

    private func triggerSendSparkle() {
        let store = ThemeStore.shared
        guard let spec = store.active.slot(.composerSendFeedback),
              store.isOrnamentActive(for: spec.requiredLevel),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let hostLayer = layer else { return }
        let center = CGPoint(x: sendButton.frame.midX, y: sendButton.frame.midY)
        let tokens = store.active.tokens
        let palette: [CGColor] = [
            tokens.accent.cgColor,
            tokens.sendForeground.cgColor,
            tokens.accentSecondary.cgColor,
        ]
        for idx in 0..<6 {
            let angle = CGFloat(idx) * (.pi / 3) + 0.35
            let dist: CGFloat = (idx % 2 == 0) ? 16 : 12
            let size: CGFloat = (idx % 2 == 0) ? 3.5 : 2.5
            let dot = CALayer()
            dot.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            dot.position = center
            dot.cornerRadius = size * 0.5
            dot.backgroundColor = palette[idx % palette.count]
            dot.opacity = 0
            hostLayer.addSublayer(dot)

            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = center
            move.toValue = CGPoint(x: center.x + cos(angle) * dist, y: center.y + sin(angle) * dist)

            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = [0.4, 1.15, 0.2]
            scale.keyTimes = [0, 0.35, 1]

            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 0.95, 0]
            fade.keyTimes = [0, 0.28, 1]

            let group = CAAnimationGroup()
            group.animations = [move, scale, fade]
            group.duration = 0.46
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.isRemovedOnCompletion = true
            dot.add(group, forKey: "sendSparkle")

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                dot.removeFromSuperlayer()
            }
        }
    }

    private func rebindSelectedChat() {
        let chat = targetChat
        guard observedChat !== chat else { return }
        observedChat = chat
        chatCancellable = chat.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }
        transcriptCancellable = chat.transcript.objectWillChange.sink { [weak self, weak chat] _ in
            guard let self, let chat, chat.role == .side else { return }
            // objectWillChange 在 willSet 触发，首条消息写入或清空时延后一拍重算空态
            if self.lastSnapshot?.isEmptySideChat == true || chat.messages.count <= 1 {
                self.scheduleRefresh()
            }
        }
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.rebindSelectedChat()
            self.refreshAll()
        }
    }

    private func refreshAll() {
        let chat = targetChat
        let input = vm.input
        let hasText = !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let listening = vm.voice.state == .listening
        let reconfig = chat.isReconfiguring
        let effort = EffortCatalog.effective(chat.posture.effort)
        let wireLabel = WireRouting.label(chat.posture.wireApi)

        let next = RefreshSnapshot(
            replyQuote: vm.replyQuote,
            attachmentIDs: vm.attachments.map(\.id),
            queuedChatID: chat.id,
            queuedIDs: chat.queuedInputs.map(\.id),
            input: input,
            hasText: hasText,
            skillSlugs: vm.skillSlugs,
            composerIsLive: vm.composerIsLive,
            listening: listening,
            planMode: chat.planMode,
            memoryEnabled: chat.memoryEnabled,
            isEmptySideChat: chat.role == .side && chat.messages.isEmpty,
            isReconfiguring: reconfig,
            permissionMode: chat.permissionMode,
            model: chat.posture.model,
            effort: effort,
            wireLabel: wireLabel,
            isBusy: chat.isBusy
        )
        let prev = lastSnapshot
        guard prev != next else { return }
        lastSnapshot = next

        var layoutDirty = prev == nil

        if prev == nil || prev?.replyQuote != next.replyQuote {
            if let quote = next.replyQuote {
                quoteChip.isHidden = false
                quoteChip.configure(quote: quote)
            } else {
                quoteChip.isHidden = true
            }
            layoutDirty = true
        }

        if prev == nil || prev?.attachmentIDs != next.attachmentIDs {
            if !next.attachmentIDs.isEmpty {
                attachmentStrip.isHidden = false
                attachmentStrip.configure(attachments: vm.attachments)
            } else {
                attachmentStrip.isHidden = true
            }
            layoutDirty = true
        }

        if prev == nil || prev?.queuedIDs != next.queuedIDs || prev?.queuedChatID != next.queuedChatID {
            if !next.queuedIDs.isEmpty {
                queuedStrip.isHidden = false
                queuedStrip.configure(items: chat.queuedInputs, chat: chat)
            } else {
                queuedStrip.isHidden = true
            }
            layoutDirty = true
        }

        if prev == nil || prev?.input != next.input || prev?.skillSlugs != next.skillSlugs
            || prev?.composerIsLive != next.composerIsLive {
            syncTextHost()
        }

        if prev == nil || prev?.input.isEmpty != next.input.isEmpty
            || prev?.listening != next.listening
            || prev?.planMode != next.planMode
            || prev?.memoryEnabled != next.memoryEnabled {
            updatePlaceholderVisibility()
            if next.input.isEmpty {
                placeholderLabel.stringValue = listening ? "聆听中…"
                    : (next.planMode ? "计划模式：描述你的目标"
                       : (!next.memoryEnabled ? "无痕提问，不会被记住" : resolvedDefaultPlaceholder()))
                placeholderLabel.textColor = listening
                    ? NSColor.white.withAlphaComponent(0.7)
                    : (!next.memoryEnabled && !next.planMode
                       ? IncognitoInk.silver.withAlphaComponent(0.56)
                       : NSColor.white.withAlphaComponent(0.42))
            }
            layoutDirty = true
        }

        if prev == nil || prev?.permissionMode != next.permissionMode || prev?.isReconfiguring != next.isReconfiguring {
            let perm = next.permissionMode
            let permTint: NSColor = switch perm {
            case .ask: .systemGreen
            case .auto: .systemBlue
            case .bypass: .systemOrange
            }
            let permIcon: String = switch perm {
            case .ask: "eye"
            case .auto: "sparkles"
            case .bypass: "bolt.fill"
            }
            permissionPill.configure(title: perm.label, icon: permIcon, tint: permTint, enabled: !reconfig)
            layoutDirty = true
        }

        if prev == nil || prev?.planMode != next.planMode || prev?.isReconfiguring != next.isReconfiguring {
            planModePill.isHidden = !next.planMode
            planModePill.isEnabled = !reconfig
            layoutDirty = true
        }

        if prev == nil || prev?.memoryEnabled != next.memoryEnabled
            || prev?.isEmptySideChat != next.isEmptySideChat
            || prev?.isReconfiguring != next.isReconfiguring {
            incognitoModePill.isHidden = next.memoryEnabled
            incognitoModePill.configure(dismissible: next.isEmptySideChat, enabled: !reconfig)
            layoutDirty = true
        }

        if prev == nil || prev?.model != next.model || prev?.isReconfiguring != next.isReconfiguring {
            let model = next.model
            let displayModel = model.count <= 24 ? model : model.prefix(14) + "…" + model.suffix(8)
            modelPill.configure(title: displayModel, icon: nil, tint: .white, enabled: !reconfig)
            layoutDirty = true
        }

        if prev == nil || prev?.effort != next.effort {
            effortPill.configure(title: effort.isEmpty ? EffortCatalog.defaultLabel : effort, icon: nil, tint: .white, enabled: true)
            layoutDirty = true
        }

        if prev == nil || prev?.wireLabel != next.wireLabel || prev?.isReconfiguring != next.isReconfiguring {
            wirePill.configure(title: wireLabel, icon: nil, tint: .white, enabled: !reconfig)
            layoutDirty = true
        }

        if prev == nil || prev?.listening != next.listening || prev?.isReconfiguring != next.isReconfiguring {
            micButton.configure(listening: listening, enabled: !reconfig)
        }

        if prev == nil || prev?.hasText != next.hasText || prev?.isBusy != next.isBusy || prev?.isReconfiguring != next.isReconfiguring {
            sendButton.configure(hasText: hasText, isBusy: next.isBusy, enabled: !reconfig && (hasText || next.isBusy))
        }

        if layoutDirty {
            needsLayout = true
            notifyHeightIfNeeded()
        }
    }

    private func updatePlaceholderVisibility() {
        let marked = textHost.textView?.hasMarkedText() == true
        placeholderLabel.isHidden = !vm.input.isEmpty || marked
    }

    private func syncTextHost() {
        let router = linkRouter
        let mentions = tabMentions
        let slash = slashPalette
        textHost.update(
            text: vm.input,
            maxLines: Self.maxInputLines,
            onSubmit: { [weak self] in
                guard let self else { return }
                if !self.vm.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.triggerSendSparkle()
                }
                self.vm.submit()
            },
            onSlashUpdate: { [weak vm] text in
                if slash { vm?.slashUpdate(for: text) }
            },
            isSlashOpen: { [weak vm] in
                mentions?.isOpen == true || (slash && vm?.slashOpen == true)
            },
            onSlashNav: { [weak vm] nav in
                if let mentions, mentions.isOpen { return mentions.handle(nav) }
                return slash && (vm?.slashNav(nav) == true)
            },
            codeTokens: vm.skillSlugs,
            openPath: router.map { r in { r.openFileTab($0) } },
            openWeb: mentions.map { picker in { picker.panel.open(.web($0)) } },
            openSpace: mentions != nil ? { _ = SpacesModel.openLink($0) } : nil,
            tabMentions: mentions,
            isActive: vm.composerIsLive,
            isActiveNow: { [weak vm] in vm?.composerIsLive == true },
            onAttachFile: { [weak vm] in vm?.attachDocument() },
            pasteAttachment: { [weak self] in self?.pasteAttachment() ?? false }
        )
    }

    // MARK: - Height & Layout

    func measureHeight(width: CGFloat) -> CGFloat {
        let w = max(1, width)
        var y: CGFloat = 0
        var hasAbove = false
        func addSpacing() {
            if hasAbove { y += Self.stackSpacing }
            hasAbove = true
        }
        if !quoteChip.isHidden {
            addSpacing()
            y += quoteChip.measureHeight(width: w)
        }
        if !attachmentStrip.isHidden {
            addSpacing()
            y += Layout.attachmentStripHeight
        }
        if !queuedStrip.isHidden {
            addSpacing()
            y += queuedStrip.measureHeight(width: w)
        }
        addSpacing()
        y += max(Self.inputLineHeight, textHost.contentHeight)
        addSpacing()
        y += Self.toolbarHeight
        return ceil(y)
    }

    private func notifyHeightIfNeeded() {
        let w = bounds.width > 1 ? bounds.width : 600
        let h = measureHeight(width: w)
        if abs(h - lastMeasuredHeight) > 0.5 {
            lastMeasuredHeight = h
            onHeightChanged?()
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 1 else { return }
        var y: CGFloat = 0
        var hasAbove = false
        func addSpacing() {
            if hasAbove { y += Self.stackSpacing }
            hasAbove = true
        }

        if !quoteChip.isHidden {
            addSpacing()
            let h = quoteChip.measureHeight(width: w)
            quoteChip.frame = NSRect(x: 0, y: y, width: w, height: h)
            y += h
        }
        if !attachmentStrip.isHidden {
            addSpacing()
            attachmentStrip.frame = NSRect(x: 0, y: y, width: w, height: Layout.attachmentStripHeight)
            y += Layout.attachmentStripHeight
        }
        if !queuedStrip.isHidden {
            addSpacing()
            let h = queuedStrip.measureHeight(width: w)
            queuedStrip.frame = NSRect(x: 0, y: y, width: w, height: h)
            y += h
        }

        addSpacing()
        let inputH = max(Self.inputLineHeight, textHost.contentHeight)
        textHost.scrollView.frame = NSRect(x: 0, y: y, width: w, height: inputH)
        textHost.syncTextViewFrame()
        if !placeholderLabel.isHidden {
            let phH = placeholderLabel.fittedHeight
            // 与首行基线对齐
            let ascender = NSFont.systemFont(ofSize: 15).ascender
            let phY = y + Self.inputBaseline - ascender
            placeholderLabel.frame = NSRect(x: 0, y: phY, width: w, height: phH)
        }
        y += inputH

        addSpacing()
        layoutToolbar(y: y, width: w)
        let total = ceil(y + Self.toolbarHeight)
        if abs(total - lastMeasuredHeight) > 0.5 {
            lastMeasuredHeight = total
            onHeightChanged?()
        }
    }

    private func layoutToolbar(y: CGFloat, width: CGFloat) {
        let th = Self.toolbarHeight
        var leftX: CGFloat = 0

        attachButton.frame = NSRect(x: leftX, y: y + floor((th - 30) / 2), width: 30, height: 30)
        leftX += 30 + 4

        let permSize = permissionPill.preferredSize
        permissionPill.frame = NSRect(x: leftX, y: y + floor((th - permSize.height) / 2),
                                      width: permSize.width, height: permSize.height)
        leftX += permSize.width + 4

        if !planModePill.isHidden {
            let planSize = planModePill.preferredSize
            planModePill.frame = NSRect(x: leftX, y: y + floor((th - planSize.height) / 2),
                                        width: planSize.width, height: planSize.height)
            leftX += planSize.width + 4
        }

        if !incognitoModePill.isHidden {
            let incSize = incognitoModePill.preferredSize
            incognitoModePill.frame = NSRect(x: leftX, y: y + floor((th - incSize.height) / 2),
                                             width: incSize.width, height: incSize.height)
            leftX += incSize.width + 4
        }

        var rightX = width
        rightX -= 34
        sendButton.frame = NSRect(x: rightX, y: y, width: 34, height: 34)
        rightX -= 4

        rightX -= 30
        micButton.frame = NSRect(x: rightX, y: y + floor((th - 30) / 2), width: 30, height: 30)
        rightX -= 4

        let wireSize = wirePill.preferredSize
        rightX -= wireSize.width
        wirePill.frame = NSRect(x: rightX, y: y + floor((th - wireSize.height) / 2),
                                width: wireSize.width, height: wireSize.height)
        rightX -= 4

        let effortSize = effortPill.preferredSize
        rightX -= effortSize.width
        effortPill.frame = NSRect(x: rightX, y: y + floor((th - effortSize.height) / 2),
                                  width: effortSize.width, height: effortSize.height)
        rightX -= 4

        let modelSize = modelPill.preferredSize
        let maxModelW = max(40, rightX - leftX - 4)
        let modelW = min(modelSize.width, maxModelW)
        rightX -= modelW
        modelPill.frame = NSRect(x: rightX, y: y + floor((th - modelSize.height) / 2),
                                 width: modelW, height: modelSize.height)
    }

    // MARK: - Menus

    private func permissionMenuItems() -> [DeskMenuItem] {
        let current = targetChat.permissionMode
        return PermissionMode.allCases.map { mode in
            let title: String = switch mode {
            case .ask: "Ask：只读，只提建议不动手"
            case .auto: "Auto：在沙箱里自主改文件、写代码"
            case .bypass: "Bypass：全权限，可以操控整台电脑"
            }
            return .choice(title, checked: current == mode) { [weak vm] in vm?.setPermission(mode) }
        }
    }

    private func modelMenuItems() -> [DeskMenuItem] {
        let posture = targetChat.posture
        let model = posture.model
        let providers = ModelProviderStore.load().filter { !$0.enabledModels.isEmpty }
        guard providers.isEmpty else {
            let current = posture.providerID
            var its: [DeskMenuItem] = []
            for (index, p) in providers.enumerated() {
                its.append(.header(p.name, separatorBefore: index > 0))
                for m in p.enabledModels {
                    its.append(.choice(m, checked: m == model && p.id == current) { [weak vm] in
                        vm?.selectModel(m, providerID: p.id)
                    })
                }
            }
            its.append(DeskMenuItem(title: "管理模型提供商…", icon: "gearshape", separatorBefore: true) { [weak vm] in
                vm?.openSettings(section: .model)
            })
            return its
        }
        let raw = UserDefaults.standard.string(forKey: SettingsKeys.fetchedModels) ?? ""
        let fetched = raw.split(separator: "\n").map(String.init)
        let options = fetched.contains(model) ? fetched : [model] + fetched
        var its = options.map { id in
            DeskMenuItem.choice(id, checked: id == model) { [weak vm] in vm?.selectModel(id) }
        }
        if raw.isEmpty {
            its.append(DeskMenuItem(title: "前往设置获取模型列表…", icon: "gearshape", separatorBefore: true) { [weak vm] in
                vm?.openSettings()
            })
        }
        return its
    }

    private func wireMenuItems() -> [DeskMenuItem] {
        let current = targetChat.posture.wireApi
        return WireRouting.all.map { w in
            .choice(WireRouting.label(w), checked: w == current) { [weak vm] in vm?.selectWire(w) }
        }
    }

    var displayedModelTitleForTesting: String { modelPill.title }
    func modelMenuItemsForTesting() -> [DeskMenuItem] { modelMenuItems() }
    var isIncognitoPillVisibleForTesting: Bool { !incognitoModePill.isHidden }
    var isIncognitoPillDismissibleForTesting: Bool { incognitoModePill.isDismissible }
    var placeholderForTesting: String { placeholderLabel.stringValue }

    // MARK: - Paste Monitor

    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard event.modifierFlags.contains(.command),
                  event.charactersIgnoringModifiers?.lowercased() == "v",
                  self.vm.acceptsPaste(keyWindow: NSApp.keyWindow) else { return event }
            return self.pasteAttachment() ? nil : event
        }
    }

    private func removePasteMonitor() {
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor); self.pasteMonitor = nil }
    }

    private func pasteAttachment() -> Bool {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            vm.attach(urls: urls)
            return true
        }
        let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty, let image = NSImage(pasteboard: pb) {
            vm.attachPastedImage(image)
            return true
        }
        return false
    }
}

// MARK: - 透传点击的占位文字

/// 不截获鼠标事件,点击空输入框任意位置直接落入底层 `SubmittableTextView`。
@MainActor
private final class PassThroughPlaceholderField: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - 输入框上方引用条

@MainActor
private final class ReplyQuoteChipNSView: FlippedNSView {
    private let iconView = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let clearBtn = FlippedNSView()
    private let clearIcon = NSImageView()
    private var clearHovering = false
    private var tracking: NSTrackingArea?
    var onClear: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor

        iconView.image = waiSymbolImage("arrowshape.turn.up.left", pointSize: 10.5, weight: .semibold)
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.45)
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter

        label.font = .systemFont(ofSize: 12.5)
        label.textColor = NSColor.white.withAlphaComponent(0.62)
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBezeled = false

        clearBtn.wantsLayer = true
        clearBtn.layer?.cornerRadius = 9
        clearIcon.image = waiSymbolImage("xmark", pointSize: 9.5, weight: .semibold)
        clearIcon.imageScaling = .scaleNone
        clearIcon.imageAlignment = .alignCenter
        clearBtn.addSubview(clearIcon)

        addSubview(iconView)
        addSubview(label)
        addSubview(clearBtn)
        applyClearHover()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(quote: String) {
        let collapsed = quote.split(whereSeparator: \.isNewline).joined(separator: " ")
        if label.stringValue != collapsed {
            label.stringValue = collapsed
            needsLayout = true
        }
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        let textW = max(20, width - 10 - 12 - 8 - 8 - 18 - 6)
        let th = ceil(label.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
        return max(18, th) + 14
    }

    private func applyClearHover() {
        clearIcon.contentTintColor = NSColor.white.withAlphaComponent(clearHovering ? 0.85 : 0.45)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clearBtn.layer?.backgroundColor = NSColor.white.withAlphaComponent(clearHovering ? 0.1 : 0).cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        iconView.frame = NSRect(x: 10, y: 9, width: 12, height: 12)
        clearBtn.frame = NSRect(x: w - 6 - 18, y: 7, width: 18, height: 18)
        clearIcon.frame = clearBtn.bounds
        let textX: CGFloat = 10 + 12 + 8
        let textW = max(1, clearBtn.frame.minX - 8 - textX)
        let th = ceil(label.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
        label.frame = NSRect(x: textX, y: 7, width: textW, height: min(bounds.height - 14, th))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let over = clearBtn.frame.contains(convert(event.locationInWindow, from: nil))
        if over != clearHovering { clearHovering = over; applyClearHover() }
    }

    override func mouseExited(with event: NSEvent) {
        if clearHovering { clearHovering = false; applyClearHover() }
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if clearBtn.frame.insetBy(dx: -3, dy: -3).contains(p) { onClear?() }
    }
}

// MARK: - 附件条

@MainActor
private final class ComposerAttachmentStripNSView: FlippedNSView {
    private let scrollView = NSScrollView()
    private let docView = FlippedNSView()
    private var attachments: [Attachment] = []
    private var thumbViews: [AttachmentThumbNSView] = []
    var onRemove: ((Attachment) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.documentView = docView
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(attachments: [Attachment]) {
        guard self.attachments.map(\.id) != attachments.map(\.id) else { return }
        self.attachments = attachments
        thumbViews.forEach { $0.removeFromSuperview() }
        thumbViews = attachments.map { att in
            AttachmentThumbNSView(url: att.url) { [weak self] in self?.onRemove?(att) }
        }
        for v in thumbViews { docView.addSubview(v) }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        let side = Layout.attachmentThumbSize
        var x: CGFloat = 0
        for v in thumbViews {
            v.frame = NSRect(x: x, y: 1, width: side, height: side)
            x += side + 8
        }
        docView.frame = NSRect(x: 0, y: 0, width: max(bounds.width, max(0, x - 8)), height: bounds.height)
    }
}

// MARK: - 排队消息条

@MainActor
private final class QueuedInputStripNSView: FlippedNSView {
    private static let rowHeight: CGFloat = 24
    private static let rowSpacing: CGFloat = 4
    private var rows: [QueuedInputRowNSView] = []
    private var lastIDs: [UUID] = []
    var onEdit: ((QueuedInput, ChatSession) -> Void)?
    var onRemove: ((QueuedInput, ChatSession) -> Void)?

    func configure(items: [QueuedInput], chat: ChatSession) {
        let ids = items.map(\.id)
        if ids == lastIDs { return }
        lastIDs = ids
        rows.forEach { $0.removeFromSuperview() }
        rows = items.map { item in
            let rv = QueuedInputRowNSView(item: item, onEdit: { [weak self, weak chat] in
                if let chat { self?.onEdit?(item, chat) }
            }, onRemove: { [weak self, weak chat] in
                if let chat { self?.onRemove?(item, chat) }
            })
            addSubview(rv)
            return rv
        }
        needsLayout = true
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        guard !rows.isEmpty else { return 0 }
        return CGFloat(rows.count) * Self.rowHeight + CGFloat(max(0, rows.count - 1)) * Self.rowSpacing
    }

    override func layout() {
        super.layout()
        var y: CGFloat = 0
        for r in rows {
            r.frame = NSRect(x: 0, y: y, width: bounds.width, height: Self.rowHeight)
            y += Self.rowHeight + Self.rowSpacing
        }
    }
}

@MainActor
private final class QueuedInputRowNSView: FlippedNSView {
    private let arrowIcon = NSImageView()
    private let textLabel = NSTextField(labelWithString: "")
    private let xIcon = NSImageView()
    private let onEdit: () -> Void
    private let onRemove: () -> Void
    private var tracking: NSTrackingArea?
    private let tooltipToken = UUID()

    init(item: QueuedInput, onEdit: @escaping () -> Void, onRemove: @escaping () -> Void) {
        self.onEdit = onEdit
        self.onRemove = onRemove
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor

        arrowIcon.image = waiSymbolImage("arrow.turn.down.right", pointSize: 10, weight: .semibold)
        arrowIcon.contentTintColor = NSColor.white.withAlphaComponent(0.4)
        arrowIcon.imageScaling = .scaleNone
        arrowIcon.imageAlignment = .alignCenter

        textLabel.font = .systemFont(ofSize: 12.5)
        textLabel.textColor = NSColor.white.withAlphaComponent(0.7)
        textLabel.stringValue = item.text.isEmpty ? "附件 ×\(item.attachments.count)" : item.text
        textLabel.configureSingleLine(truncation: .byTruncatingTail)

        xIcon.image = waiSymbolImage("xmark", pointSize: 9, weight: .bold)
        xIcon.contentTintColor = NSColor.white.withAlphaComponent(0.45)
        xIcon.imageScaling = .scaleNone
        xIcon.imageAlignment = .alignCenter

        addSubview(arrowIcon)
        addSubview(textLabel)
        addSubview(xIcon)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        let token = tooltipToken
        DispatchQueue.main.async { WaiTooltip.shared.cancel(token: token) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { WaiTooltip.shared.cancel(token: tooltipToken) }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        arrowIcon.frame = NSRect(x: 8, y: floor((h - 12) / 2), width: 12, height: 12)
        xIcon.frame = NSRect(x: bounds.width - 8 - 14, y: floor((h - 14) / 2), width: 14, height: 14)
        let tx: CGFloat = 8 + 12 + 6
        let tw = max(1, xIcon.frame.minX - 6 - tx)
        let th = textLabel.fittedHeight
        textLabel.frame = NSRect(x: tx, y: floor((h - th) / 2), width: tw, height: th)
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
        WaiTooltip.shared.schedule(token: tooltipToken, text: "排在本轮之后发送，点击修改") { [weak self] in
            guard let self else { return nil }
            return WaiTooltipAnchorView.screenAnchor(for: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        WaiTooltip.shared.cancel(token: tooltipToken)
    }

    override func mouseUp(with event: NSEvent) {
        WaiTooltip.shared.cancel(token: tooltipToken)
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        if xIcon.frame.insetBy(dx: -4, dy: -4).contains(p) {
            onRemove()
        } else {
            onEdit()
        }
    }
}

// MARK: - 工具栏原生控件

@MainActor
private final class CircleIconNSButton: FlippedNSView {
    private let iconView = NSImageView()
    private var hovering = false
    private var pressed = false
    private var tracking: NSTrackingArea?
    var action: (() -> Void)?

    init(symbol: String, size: CGFloat, weight: NSFont.Weight) {
        super.init(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 15

        iconView.image = waiSymbolImage(symbol, pointSize: size, weight: weight)
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func applyAppearance() {
        iconView.contentTintColor = NSColor.white.withAlphaComponent((hovering || pressed) ? 0.95 : 0.7)
        let bgAlpha: CGFloat = pressed ? 0.18 : (hovering ? 0.12 : 0)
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

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        hovering = true; applyAppearance()
    }
    override func mouseExited(with event: NSEvent) { hovering = false; pressed = false; applyAppearance() }
    override func mouseDown(with event: NSEvent) { pressed = true; applyAppearance() }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false; applyAppearance()
        if inside { action?() }
    }
}

@MainActor
private final class ComposerCapsuleButton: FlippedNSView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var tintColor: NSColor = .white
    private var hasIcon = false
    private var isEnabled = true
    private var hovering = false
    private var tracking: NSTrackingArea?
    var onPresent: ((NSView) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerCurve = .continuous

        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.configureSingleLine(truncation: .byTruncatingTail)

        addSubview(iconView)
        addSubview(label)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var title: String { label.stringValue }

    var preferredSize: NSSize {
        let iconW: CGFloat = hasIcon ? 12 + 4 : 0
        let w = 10 + iconW + ceil(label.fittedWidth) + 10
        let h = max(25, ceil(label.fittedHeight) + 10)
        return NSSize(width: w, height: h)
    }

    func configure(title: String, icon: String?, tint: NSColor, enabled: Bool) {
        self.tintColor = tint
        self.isEnabled = enabled
        self.hasIcon = icon != nil
        label.stringValue = title
        if let icon {
            iconView.isHidden = false
            iconView.image = waiSymbolImage(icon, pointSize: 10, weight: .bold)
        } else {
            iconView.isHidden = true
        }
        applyAppearance()
        needsLayout = true
    }

    private func applyAppearance() {
        let fgAlpha: CGFloat = isEnabled ? (hovering ? 1.0 : 0.82) : 0.4
        let color = tintColor.withAlphaComponent(fgAlpha)
        label.textColor = color
        iconView.contentTintColor = color
        let bgAlpha: CGFloat = (isEnabled && hovering) ? 0.14 : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = tintColor.withAlphaComponent(bgAlpha).cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height * 0.5
        var x: CGFloat = 10
        if hasIcon {
            iconView.frame = NSRect(x: x, y: floor((bounds.height - 12) / 2), width: 12, height: 12)
            x += 12 + 4
        }
        let lh = label.fittedHeight
        label.frame = NSRect(x: x, y: floor((bounds.height - lh) / 2),
                             width: max(1, bounds.width - x - 10), height: lh)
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
        guard !WaiHoverGate.isSuppressed else { return }
        hovering = true; applyAppearance()
    }
    override func mouseExited(with event: NSEvent) { hovering = false; applyAppearance() }
    override func mouseUp(with event: NSEvent) {
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPresent?(self)
    }
}

@MainActor
private final class PlanModePillNSView: FlippedNSView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "计划模式")
    private let xIcon = NSImageView()
    private var hovering = false
    private var tracking: NSTrackingArea?
    var isEnabled = true { didSet { alphaValue = isEnabled ? 1 : 0.45 } }
    var action: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.16).cgColor

        iconView.image = waiSymbolImage("list.bullet.clipboard", pointSize: 10, weight: .bold)
        iconView.contentTintColor = .systemPurple
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter

        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .systemPurple
        label.configureSingleLine(truncation: .byClipping)

        xIcon.image = waiSymbolImage("xmark", pointSize: 8, weight: .bold)
        xIcon.contentTintColor = NSColor.systemPurple.withAlphaComponent(0.5)
        xIcon.imageScaling = .scaleNone
        xIcon.imageAlignment = .alignCenter

        addSubview(iconView)
        addSubview(label)
        addSubview(xIcon)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var preferredSize: NSSize {
        let w = 9 + 12 + 4 + ceil(label.fittedWidth) + 4 + 10 + 9
        let h = max(25, ceil(label.fittedHeight) + 10)
        return NSSize(width: w, height: h)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height * 0.5
        iconView.frame = NSRect(x: 9, y: floor((bounds.height - 12) / 2), width: 12, height: 12)
        let lw = ceil(label.fittedWidth)
        let lh = label.fittedHeight
        label.frame = NSRect(x: 9 + 12 + 4, y: floor((bounds.height - lh) / 2), width: lw, height: lh)
        xIcon.frame = NSRect(x: label.frame.maxX + 4, y: floor((bounds.height - 10) / 2), width: 10, height: 10)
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
        xIcon.contentTintColor = NSColor.systemPurple.withAlphaComponent(0.9)
    }
    override func mouseExited(with event: NSEvent) {
        hovering = false
        xIcon.contentTintColor = NSColor.systemPurple.withAlphaComponent(0.5)
    }
    override func mouseUp(with event: NSEvent) {
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action?()
    }
}

@MainActor
private final class IncognitoModePillNSView: FlippedNSView {
    private let badge = IncognitoHatBadgeNSView(size: 11)
    private let label = NSTextField(labelWithString: "无痕模式")
    private let xIcon = NSImageView()
    private let dashedBorder = DashedBorderHelper.makeLayer(dash: [3, 2.5], lineWidth: 1)
    private var hovering = false
    private var tracking: NSTrackingArea?
    private(set) var isDismissible = false
    private var isEnabled = true
    var action: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        layer?.addSublayer(dashedBorder)

        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = IncognitoInk.pillText
        label.configureSingleLine(truncation: .byClipping)

        xIcon.image = waiSymbolImage("xmark", pointSize: 8, weight: .bold)
        xIcon.contentTintColor = IncognitoInk.silver.withAlphaComponent(0.55)
        xIcon.imageScaling = .scaleNone
        xIcon.imageAlignment = .alignCenter

        addSubview(badge)
        addSubview(label)
        addSubview(xIcon)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isDismissible }

    override func resetCursorRects() {
        if isDismissible {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    func configure(dismissible: Bool, enabled: Bool) {
        isDismissible = dismissible
        isEnabled = enabled
        xIcon.isHidden = !dismissible
        alphaValue = enabled ? 1 : 0.45
        toolTip = dismissible ? "点击切回普通模式" : "当前会话已关闭记忆；输入 /memories 可切换"
        applyAppearance()
        window?.invalidateCursorRects(for: self)
        needsLayout = true
    }

    var preferredSize: NSSize {
        let closeBlock: CGFloat = isDismissible ? (4 + 10) : 0
        let w = 9 + 11 + 5 + ceil(label.fittedWidth) + closeBlock + 9
        let h = max(25, ceil(label.fittedHeight) + 10)
        return NSSize(width: w, height: h)
    }

    private func applyAppearance() {
        let activeHover = isDismissible && isEnabled && hovering
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = (activeHover ? IncognitoInk.pillHoverFill : IncognitoInk.pillFill).cgColor
        DashedBorderHelper.sync(
            dashedBorder, in: bounds, cornerRadius: bounds.height * 0.5,
            color: activeHover ? IncognitoInk.silver.withAlphaComponent(0.48) : IncognitoInk.pillBorder,
            visible: true
        )
        CATransaction.commit()
        xIcon.contentTintColor = IncognitoInk.silver.withAlphaComponent(activeHover ? 0.92 : 0.55)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        layer?.cornerRadius = h * 0.5
        applyAppearance()
        badge.frame = NSRect(x: 9, y: floor((h - 11) / 2), width: 11, height: 11)
        let lw = ceil(label.fittedWidth)
        let lh = label.fittedHeight
        label.frame = NSRect(x: 9 + 11 + 5, y: floor((h - lh) / 2), width: lw, height: lh)
        if !xIcon.isHidden {
            xIcon.frame = NSRect(x: label.frame.maxX + 4, y: floor((h - 10) / 2), width: 10, height: 10)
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
    }

    override func mouseEntered(with event: NSEvent) {
        guard isDismissible, !WaiHoverGate.isSuppressed else { return }
        hovering = true
        applyAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        guard hovering else { return }
        hovering = false
        applyAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        guard isDismissible, isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action?()
    }
}

@MainActor
private final class MicCircleNSButton: FlippedNSView {
    private let iconView = NSImageView()
    private var listening = false
    private var isEnabled = true
    private var hovering = false
    private var pressed = false
    private var tracking: NSTrackingArea?
    var action: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 15

        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(listening: Bool, enabled: Bool) {
        self.listening = listening
        self.isEnabled = enabled
        iconView.image = waiSymbolImage(listening ? "mic.fill" : "mic",
                                        pointSize: 15, weight: listening ? .semibold : .regular)
        applyAppearance()
    }

    private func applyAppearance() {
        alphaValue = isEnabled ? 1 : 0.45
        if listening {
            iconView.contentTintColor = NSColor.systemRed.withAlphaComponent(0.95)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(pressed ? 0.24 : 0.18).cgColor
            CATransaction.commit()
        } else {
            iconView.contentTintColor = NSColor.white.withAlphaComponent((hovering || pressed) ? 0.95 : 0.7)
            let bgAlpha: CGFloat = pressed ? 0.18 : (hovering ? 0.12 : 0)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor
            CATransaction.commit()
        }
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

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        hovering = true; applyAppearance()
    }
    override func mouseExited(with event: NSEvent) { hovering = false; pressed = false; applyAppearance() }
    override func mouseDown(with event: NSEvent) { guard isEnabled else { return }; pressed = true; applyAppearance() }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false; applyAppearance()
        if isEnabled, inside { action?() }
    }
}

@MainActor
private final class SendCircleNSButton: FlippedNSView {
    private let iconView = NSImageView()
    private var hasText = false
    private var isBusy = false
    private var isEnabled = false
    private var hovering = false
    private var pressed = false
    private var tracking: NSTrackingArea?
    var action: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 34, height: 34))
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 17

        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(hasText: Bool, isBusy: Bool, enabled: Bool) {
        self.hasText = hasText
        self.isBusy = isBusy
        self.isEnabled = enabled
        iconView.image = waiSymbolImage((isBusy && !hasText) ? "stop.fill" : "arrow.up",
                                        pointSize: 13, weight: .bold)
        applyAppearance()
    }

    func applyTheme() {
        applyAppearance()
    }

    private func applyAppearance() {
        let store = ThemeStore.shared
        // 仅在有文本待发送时走主题色；忙碌停止态与空态保持原中性样式
        let themed = hasText
            && store.active.slot(.composerSendFeedback).map { store.isOrnamentActive(for: $0.requiredLevel) } == true
        if themed {
            let tokens = store.active.tokens
            iconView.contentTintColor = tokens.sendForeground.nsColor
            let bgAlpha: CGFloat = pressed ? 0.82 : (hovering ? 1.0 : 0.94)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = tokens.sendFill.withAlpha(Double(bgAlpha)).cgColor
            CATransaction.commit()
            alphaValue = isEnabled ? 1 : 0.55
            return
        }
        let live = hasText || isBusy
        iconView.contentTintColor = live
            ? NSColor.black.withAlphaComponent(0.8)
            : NSColor.white.withAlphaComponent(0.55)
        let bgAlpha: CGFloat = live ? (pressed ? 0.8 : (hovering ? 1.0 : 0.92)) : 0.22
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor
        CATransaction.commit()
        alphaValue = isEnabled ? 1 : 0.55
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

    override func mouseEntered(with event: NSEvent) {
        guard !WaiHoverGate.isSuppressed else { return }
        hovering = true; applyAppearance()
    }
    override func mouseExited(with event: NSEvent) { hovering = false; pressed = false; applyAppearance() }
    override func mouseDown(with event: NSEvent) { guard isEnabled else { return }; pressed = true; applyAppearance() }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false; applyAppearance()
        if isEnabled, inside { action?() }
    }
}
