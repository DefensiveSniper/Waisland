import AppKit
import Combine

/// 详情窗、会话区找子智能体所在会话的登记表。由 SessionCenter 绑定后台事件时登记。
@MainActor
enum SubagentDirectory {
    static weak var center: SessionCenter?

    static func chat(for thread: String) -> ChatSession? {
        center?.chatSessions.first { $0.subagent(thread) != nil }
    }
}

@MainActor
final class SubagentViewerWindowController: ViewerWindowController {
    static let shared = SubagentViewerWindowController()

    private var contentController: SubagentViewerViewController?

    private init() {
        super.init(contentSize: NSSize(width: 760, height: 640),
                   minimumSize: NSSize(width: 520, height: 400))
    }

    /// 打开某个子智能体的纯 AppKit 详情窗；找不到记录时返回 false。
    @discardableResult
    func show(thread: String) -> Bool {
        guard let chat = SubagentDirectory.chat(for: thread) else { return false }
        show(title: chat.subagent(thread)?.name ?? "子智能体",
             refresh: { contentController?.viewerView.configure(chat: chat, thread: thread) },
             makeContent: {
                 let controller = SubagentViewerViewController(chat: chat, thread: thread)
                 contentController = controller
                 return controller
             })
        return true
    }
}

@MainActor
final class SubagentViewerViewController: NSViewController {
    let viewerView: SubagentViewerNSView

    init(chat: ChatSession, thread: String) {
        self.viewerView = SubagentViewerNSView(chat: chat, thread: thread)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = viewerView
    }
}

/// 子智能体详情纯 AppKit 视图：任务原文、过程时间线、完整结果，跟随记录实时刷新。
@MainActor
final class SubagentViewerNSView: FlippedNSView {
    private struct RenderedSnapshot: Equatable {
        let name: String
        let state: SubagentRecord.State
        let tags: [String]
        let prompt: String?
        let steps: [AgentStep]
        let result: String?
        let failure: String?
    }

    private var chat: ChatSession
    private var thread: String
    private var cancellable: AnyCancellable?
    private var refreshScheduled = false
    private nonisolated(unsafe) var tickTimer: Timer?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private var lastSnapshot: RenderedSnapshot?

    private let emptyLabel = NSTextField(labelWithString: "这个子智能体的记录已经不在了")
    private let headerView = FlippedNSView()
    private let logoView = PixelLogoNSView(state: .idle, size: 20)
    private let nameLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let stopButton = ViewerHeaderTextButtonNSView(
        title: "停止", color: NSColor(srgbRed: 1, green: 0.54, blue: 0.54, alpha: 1)
    )
    private let copyButton = ViewerHeaderTextButtonNSView(
        title: "复制", color: NSColor.white.withAlphaComponent(0.55)
    )
    private let hairline = WaiHairlineView(color: NSColor.white.withAlphaComponent(0.08))
    private let hairlineTheme = ThemeSlotNSView(slotID: .windowHeaderHairline)
    private let leftFiligree = ThemeSlotNSView(slotID: .viewerHeaderAndMargins)
    private let rightFiligree = ThemeSlotNSView(slotID: .viewerHeaderAndMargins)

    private let scrollView = NSScrollView()
    private let documentView = FlippedNSView()
    private var metaChips: [SubagentTagNSView] = []
    private var promptTitle: NSTextField?
    private var promptBox: SubagentBoxNSView?
    private var processTitle = NSTextField(labelWithString: "过程")
    private var processEmptyBox: SubagentBoxNSView?
    private var processTimeline: StepTimelineNSView?
    private var resultTitle = NSTextField(labelWithString: "结果")
    private var resultBoxes: [SubagentBoxNSView] = []
    private var lastScrollWidth: CGFloat = 0

    init(chat: ChatSession, thread: String) {
        self.chat = chat
        self.thread = thread
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = StepViewerNSView.backgroundColor.cgColor

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        emptyLabel.alignment = .center
        emptyLabel.configureSingleLine()
        addSubview(emptyLabel)

        addSubview(headerView)
        headerView.addSubview(logoView)

        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        nameLabel.configureSingleLine(truncation: .byTruncatingTail)
        headerView.addSubview(nameLabel)

        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        subtitleLabel.configureSingleLine(truncation: .byTruncatingTail)
        headerView.addSubview(subtitleLabel)

        headerView.addSubview(stopButton)
        headerView.addSubview(copyButton)
        addSubview(hairline)
        addSubview(hairlineTheme)

        rightFiligree.mirrorsHorizontally = true
        addSubview(leftFiligree)
        addSubview(rightFiligree)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = documentView
        addSubview(scrollView)

        processTitle.font = .systemFont(ofSize: 11.5, weight: .semibold)
        processTitle.textColor = NSColor.white.withAlphaComponent(0.45)
        processTitle.configureSingleLine()
        resultTitle.font = .systemFont(ofSize: 11.5, weight: .semibold)
        resultTitle.textColor = NSColor.white.withAlphaComponent(0.45)
        resultTitle.configureSingleLine()

        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        configure(chat: chat, thread: thread)
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        tickTimer?.invalidate()
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        let hasRecord = !headerView.isHidden
        guard hasRecord else {
            hairline.isHidden = true
            hairlineTheme.isHidden = true
            leftFiligree.isHidden = true
            rightFiligree.isHidden = true
            return
        }
        hairlineTheme.applyTheme()
        hairline.isHidden = !hairlineTheme.isHidden
        leftFiligree.applyTheme()
        rightFiligree.applyTheme()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            detachObserver()
            logoView.state = .idle
            syncTimer()
        } else {
            attachObserver()
            rebuild()
            syncTimer()
        }
    }

    func configure(chat: ChatSession, thread: String) {
        self.chat = chat
        self.thread = thread
        lastSnapshot = nil
        if window != nil {
            attachObserver()
        } else {
            detachObserver()
        }
        rebuild()
    }

    private func attachObserver() {
        detachObserver()
        cancellable = chat.objectWillChange.sink { [weak self] _ in
            self?.scheduleRebuild()
        }
    }

    private func detachObserver() {
        cancellable = nil
        refreshScheduled = false
    }

    private func scheduleRebuild() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            guard self.window != nil else { return }
            self.rebuild()
        }
    }

    private func syncTimer() {
        let active = window != nil && (chat.subagent(thread)?.state.isActive == true)
        if active {
            guard tickTimer == nil else { return }
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateClockOnly() }
            }
            RunLoop.main.add(t, forMode: .common)
            tickTimer = t
        } else {
            tickTimer?.invalidate()
            tickTimer = nil
        }
    }

    private func updateClockOnly() {
        guard let record = chat.subagent(thread) else { return }
        subtitleLabel.stringValue = Self.subtitle(record, now: Date())
    }

    private func rebuild() {
        guard let record = chat.subagent(thread) else {
            lastSnapshot = nil
            logoView.state = .idle
            emptyLabel.isHidden = false
            headerView.isHidden = true
            scrollView.isHidden = true
            applyTheme()
            syncTimer()
            needsLayout = true
            return
        }

        emptyLabel.isHidden = true
        headerView.isHidden = false
        scrollView.isHidden = false
        applyTheme()

        let tags = [record.model.map { "模型 \($0)" }, record.effort.map { "思考强度 \($0)" }, "由主会话派出"]
            .compactMap { $0 }
        let snapshot = RenderedSnapshot(
            name: record.name,
            state: record.state,
            tags: tags,
            prompt: record.prompt,
            steps: record.steps,
            result: record.result,
            failure: record.failure
        )

        logoView.state = window != nil ? Self.logoState(record.state) : .idle
        subtitleLabel.stringValue = Self.subtitle(record, now: Date())

        // Unrelated chat updates only refresh the clock; skip subtree rebuild.
        if let prev = lastSnapshot, prev == snapshot {
            syncTimer()
            return
        }

        let prev = lastSnapshot
        lastSnapshot = snapshot

        nameLabel.stringValue = record.name
        stopButton.isHidden = !record.state.isActive
        stopButton.onTap = { [weak chat, thread] in
            if let chat { SubagentDirectory.center?.stopSubagent(chat, thread) }
        }
        copyButton.onTap = {
            let text = [record.prompt, record.result].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        // 1. Meta tags
        if prev?.tags != tags {
            metaChips.forEach { $0.removeFromSuperview() }
            metaChips.removeAll(keepingCapacity: true)
            for tag in tags {
                let chip = SubagentTagNSView(text: tag)
                documentView.addSubview(chip)
                metaChips.append(chip)
            }
        }

        // 2. Prompt
        if prev == nil || prev?.prompt != record.prompt {
            promptTitle?.removeFromSuperview()
            promptBox?.removeFromSuperview()
            promptTitle = nil
            promptBox = nil
            if let prompt = record.prompt, !prompt.isEmpty {
                let title = NSTextField(labelWithString: "任务")
                title.font = .systemFont(ofSize: 11.5, weight: .semibold)
                title.textColor = NSColor.white.withAlphaComponent(0.45)
                title.configureSingleLine()
                let box = SubagentBoxNSView(text: prompt)
                documentView.addSubview(title)
                documentView.addSubview(box)
                promptTitle = title
                promptBox = box
            }
        }

        // 3. Process (update StepTimelineNSView in place when steps exist)
        if processTitle.superview !== documentView {
            documentView.addSubview(processTitle)
        }
        if record.steps.isEmpty {
            processTimeline?.removeFromSuperview()
            processTimeline = nil
            let emptyText = record.state.isActive ? "正在启动，还没有开始做事。" : "它没有调用任何工具。"
            let emptyChanged = prev == nil || !(prev?.steps.isEmpty ?? true)
                || (prev?.state.isActive != record.state.isActive)
            if emptyChanged || processEmptyBox == nil {
                processEmptyBox?.removeFromSuperview()
                let box = SubagentBoxNSView(text: emptyText, faint: true)
                documentView.addSubview(box)
                processEmptyBox = box
            }
        } else {
            processEmptyBox?.removeFromSuperview()
            processEmptyBox = nil
            let tl = processTimeline ?? {
                let v = StepTimelineNSView()
                documentView.addSubview(v)
                processTimeline = v
                return v
            }()
            tl.configure(steps: record.steps, followsLatest: record.state.isActive, desktopStepPresenter: nil)
        }

        // 4. Result
        if resultTitle.superview !== documentView {
            documentView.addSubview(resultTitle)
        }
        let resultChanged = prev == nil
            || prev?.state != record.state
            || prev?.result != record.result
            || prev?.failure != record.failure
        if resultChanged {
            resultBoxes.forEach { $0.removeFromSuperview() }
            switch record.state {
            case .running, .waiting:
                resultBoxes = [SubagentBoxNSView(
                    text: record.result ?? "还在运行，完成后这里显示它的完整收尾。",
                    faint: record.result == nil
                )]
            case .done:
                resultBoxes = [SubagentBoxNSView(
                    text: record.result ?? "它没有留下收尾文字。",
                    faint: record.result == nil
                )]
            case .failed, .stopped:
                var boxes = [SubagentBoxNSView(text: record.failure ?? "已停止", tint: WaiNSInk.waiting)]
                if let result = record.result { boxes.append(SubagentBoxNSView(text: result)) }
                resultBoxes = boxes
            }
            resultBoxes.forEach { documentView.addSubview($0) }
        }

        syncTimer()
        lastScrollWidth = 0
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        if !emptyLabel.isHidden {
            hairlineTheme.frame = .zero
            leftFiligree.frame = .zero
            rightFiligree.frame = .zero
            let eh = emptyLabel.fittedHeight
            emptyLabel.frame = NSRect(x: 24, y: floor((h - eh) / 2), width: max(1, w - 48), height: eh)
            return
        }

        headerView.frame = NSRect(x: 0, y: 0, width: w, height: 52)
        let hlFrame = NSRect(x: 0, y: 52, width: w, height: 1)
        hairline.frame = hlFrame
        if hairlineTheme.frame != hlFrame {
            hairlineTheme.frame = hlFrame
            hairlineTheme.needsDisplay = true
        }

        let bodyH = max(0, h - 53)
        let colW = min(900, max(40, w - 56))
        let gutter = max(0, (w - colW) / 2)
        let effectiveGutter: CGFloat = gutter >= 72 ? gutter : 0
        leftFiligree.currentGutter = effectiveGutter
        rightFiligree.currentGutter = effectiveGutter
        leftFiligree.frame = NSRect(x: 0, y: 53, width: min(130, w), height: bodyH)
        rightFiligree.frame = NSRect(x: max(0, w - 130), y: 53, width: min(130, w), height: bodyH)

        logoView.frame = NSRect(x: 82, y: floor((52 - 20) / 2), width: 20, height: 20)
        var rightX = w - 24
        let copyS = copyButton.intrinsicContentSize
        rightX -= copyS.width
        copyButton.frame = NSRect(x: rightX, y: floor((52 - copyS.height) / 2), width: copyS.width, height: copyS.height)
        if !stopButton.isHidden {
            let stopS = stopButton.intrinsicContentSize
            rightX -= 9 + stopS.width
            stopButton.frame = NSRect(x: rightX, y: floor((52 - stopS.height) / 2),
                                      width: stopS.width, height: stopS.height)
        }

        let titleX: CGFloat = 82 + 20 + 9
        let titleW = max(20, rightX - 9 - titleX)
        let nh = nameLabel.fittedHeight
        let sh = subtitleLabel.fittedHeight
        let stackY = floor((52 - (nh + 1 + sh)) / 2)
        nameLabel.frame = NSRect(x: titleX, y: stackY, width: titleW, height: nh)
        subtitleLabel.frame = NSRect(x: titleX, y: stackY + nh + 1, width: titleW, height: sh)

        scrollView.frame = NSRect(x: 0, y: 53, width: w, height: max(0, h - 53))
        let sw = max(1, scrollView.contentSize.width)
        if abs(sw - lastScrollWidth) > 0.5 || documentView.frame.height < 1 {
            lastScrollWidth = sw
            layoutDocument(width: sw)
        }
    }

    private func layoutDocument(width: CGFloat) {
        let colW = min(900, max(40, width - 56))
        let colX = floor((width - colW) / 2)
        var y: CGFloat = 24

        if !metaChips.isEmpty {
            var cx = colX
            var lineH: CGFloat = 0
            for chip in metaChips {
                let s = chip.intrinsicContentSize
                if cx > colX && cx + s.width > colX + colW {
                    cx = colX
                    y += lineH + 6
                    lineH = 0
                }
                chip.frame = NSRect(x: cx, y: y, width: s.width, height: s.height)
                cx += s.width + 8
                lineH = max(lineH, s.height)
            }
            y += lineH
        }

        if let pTitle = promptTitle, let pBox = promptBox {
            y += 22
            let th = pTitle.fittedHeight
            pTitle.frame = NSRect(x: colX, y: y, width: colW, height: th)
            y += th + 8
            let bh = pBox.measureHeight(width: colW)
            pBox.frame = NSRect(x: colX, y: y, width: colW, height: bh)
            y += bh
        }

        y += 22
        let ptH = processTitle.fittedHeight
        processTitle.frame = NSRect(x: colX, y: y, width: colW, height: ptH)
        y += ptH + 8
        if let emptyBox = processEmptyBox {
            let bh = emptyBox.measureHeight(width: colW)
            emptyBox.frame = NSRect(x: colX, y: y, width: colW, height: bh)
            y += bh
        } else if let tl = processTimeline {
            let th = StepTimeline.height(chat.subagent(thread)?.steps ?? [])
            tl.frame = NSRect(x: colX, y: y, width: colW, height: th)
            y += th
        }

        y += 22
        let rtH = resultTitle.fittedHeight
        resultTitle.frame = NSRect(x: colX, y: y, width: colW, height: rtH)
        y += rtH + 8
        for (i, box) in resultBoxes.enumerated() {
            if i > 0 { y += 10 }
            let bh = box.measureHeight(width: colW)
            box.frame = NSRect(x: colX, y: y, width: colW, height: bh)
            y += bh
        }

        documentView.frame = NSRect(x: 0, y: 0, width: width, height: max(scrollView.contentSize.height, y + 24))
    }

    static func logoState(_ state: SubagentRecord.State) -> SessionDotState {
        switch state {
        case .running: return .running
        case .waiting, .failed: return .waiting
        case .done: return .unreadDone
        case .stopped: return .idle
        }
    }

    static func subtitle(_ record: SubagentRecord, now: Date) -> String {
        let time = SubagentRecord.clock(record.elapsed(now: now))
        switch record.state {
        case .running: return "正在运行，第 \(max(record.steps.count, 1)) 步，已用时 \(time)"
        case .waiting: return "等你确认，已用时 \(time)"
        case .done:    return "已完成，共 \(record.steps.count) 步，用时 \(time)"
        case .failed:  return "运行失败，用时 \(time)"
        case .stopped: return "已停止，用时 \(time)"
        }
    }
}

@MainActor
private final class SubagentTagNSView: FlippedNSView {
    private let label = NSTextField(labelWithString: "")

    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor

        label.stringValue = text
        label.font = .systemFont(ofSize: 11)
        label.textColor = NSColor.white.withAlphaComponent(0.5)
        label.configureSingleLine()
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.fittedWidth + 18, height: label.fittedHeight + 6)
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 9, y: floor((bounds.height - lh) / 2), width: max(0, bounds.width - 18), height: lh)
    }
}

@MainActor
private final class SubagentBoxNSView: FlippedNSView {
    private let field: NSTextField

    init(text: String, faint: Bool = false, tint: NSColor? = nil) {
        self.field = DetailTextFactory.label(
            text,
            font: .systemFont(ofSize: 13),
            color: tint ?? NSColor.white.withAlphaComponent(faint ? 0.35 : 0.82),
            selectable: true,
            lineSpacing: 3
        )
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
        addSubview(field)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func measureHeight(width: CGFloat) -> CGFloat {
        let innerW = max(20, width - 28)
        return ceil(DetailTextFactory.measure(field, width: innerW) + 22)
    }

    override func layout() {
        super.layout()
        let innerW = max(20, bounds.width - 28)
        let fh = DetailTextFactory.measure(field, width: innerW)
        field.frame = NSRect(x: 14, y: 11, width: innerW, height: fh)
    }
}
