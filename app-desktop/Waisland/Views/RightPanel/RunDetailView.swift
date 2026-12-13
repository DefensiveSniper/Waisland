import AppKit
import Combine

/// 右侧的运行详情纯 AppKit 视图：定时任务或记忆固结的过程、结果与操作。
/// 运行中以 1 秒轻量定时器推进走秒与活跃行，替代 SwiftUI `TimelineView`。
@MainActor
final class RunDetailNSView: DetailScrollHostNSView, RightPanelTabContentLifecycle {
    private struct StructuralSnapshot: Equatable {
        let run: LiveRun?
        let canRetry: Bool
        let stalledMinutes: Int?
        let allSteps: Bool
        let stepsOpen: Bool?
        let promptOpen: Bool
    }

    private let key: String
    private let fallbackTitle: String
    private let tracker = RunTracker.shared

    private static let recent = 6

    private var allSteps = false
    private var stepsOpen: Bool?
    private var promptOpen = false
    private var lastSnapshot: StructuralSnapshot?
    private var syncScheduled = false
    private var isTabHidden = false
    private var cancellable: AnyCancellable?
    private nonisolated(unsafe) var tickTimer: Timer?

    // 动态子树引用
    private var headerView: DetailHeaderNSView?
    private var chipViews: [NSView] = []
    private var bannerView: RunBannerNSView?
    private var resultSection: DetailSectionNSView?
    private var stepsHeaderView: NSView?
    private var noStepsLabel: NSTextField?
    private var expandEarlierButton: RunLinkButtonNSView?
    private var stepRowViews: [RunStepRowNSView] = []
    private var liveRowView: RunLiveRowNSView?
    private var liveSkeleton: WaiSkeletonParagraphView?
    private var promptTitleLabel: NSTextField?
    private var promptBodyLabel: NSTextField?
    private var promptToggleButton: RunLinkButtonNSView?
    private var emptyPlaceholder: DetailPlaceholderNSView?

    init(key: String, title: String) {
        self.key = key
        self.fallbackTitle = title
        super.init(frame: .zero)

        cancellable = tracker.objectWillChange.sink { [weak self] _ in
            self?.scheduleSync()
        }
        syncFromTracker()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        tickTimer?.invalidate()
    }

    func panelTabWillHide() {
        isTabHidden = true
        syncTimer()
    }

    func panelTabWillShow() {
        isTabHidden = false
        syncFromTracker()
        if tracker.run(key)?.outcome == .running { tickClock() }
    }

    func panelTabWillUnmount() {
        isTabHidden = true
        cancellable?.cancel()
        cancellable = nil
        tickTimer?.invalidate()
        tickTimer = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncTimer()
    }

    private func scheduleSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncScheduled = false
            self.syncFromTracker()
        }
    }

    private func syncTimer() {
        let shouldTick = !isTabHidden && window != nil && tracker.run(key)?.outcome == .running
        if shouldTick {
            guard tickTimer == nil else { return }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tickClock() }
            }
            RunLoop.main.add(timer, forMode: .common)
            tickTimer = timer
        } else {
            tickTimer?.invalidate()
            tickTimer = nil
        }
    }

    /// 1 秒走秒只原地更新副标题与活跃行计时，仅在 stalled 状态变化时触发结构重建。
    private func tickClock() {
        guard let run = tracker.run(key), run.outcome == .running else {
            syncFromTracker()
            return
        }
        let now = Date()
        if Self.stalledMinutes(for: run, now: now) != lastSnapshot?.stalledMinutes {
            syncFromTracker(now: now)
            return
        }
        headerView?.updateSubtitle(Self.subtitle(run, now: now))
        liveRowView?.updateOffset(LiveRun.offset(now.timeIntervalSince(run.startedAt)))
    }

    private func syncFromTracker(now: Date = Date()) {
        let run = tracker.run(key)
        let snapshot = StructuralSnapshot(
            run: run,
            canRetry: run.map { tracker.canRetry($0.key) } ?? false,
            stalledMinutes: run.flatMap { Self.stalledMinutes(for: $0, now: now) },
            allSteps: allSteps,
            stepsOpen: stepsOpen,
            promptOpen: promptOpen
        )
        if snapshot == lastSnapshot {
            syncTimer()
            return
        }
        lastSnapshot = snapshot
        rebuild(run: run, now: now)
    }

    private static func stalledMinutes(for run: LiveRun, now: Date) -> Int? {
        guard run.outcome == .running, run.activity != .waiting, run.stalled(now: now) else { return nil }
        return Int(now.timeIntervalSince(run.lastProgressAt) / 60)
    }

    private func rebuild(run: LiveRun?, now: Date) {
        documentView.subviews.forEach { $0.removeFromSuperview() }
        headerView = nil
        chipViews.removeAll()
        bannerView = nil
        resultSection = nil
        stepsHeaderView = nil
        noStepsLabel = nil
        expandEarlierButton = nil
        stepRowViews.removeAll()
        liveRowView = nil
        liveSkeleton = nil
        promptTitleLabel = nil
        promptBodyLabel = nil
        promptToggleButton = nil
        emptyPlaceholder = nil

        guard let run else {
            let hdr = DetailHeaderNSView(title: fallbackTitle, subtitle: "")
            let ph = DetailPlaceholderNSView(text: "这次运行没有留下记录", loading: false)
            documentView.addSubview(hdr)
            documentView.addSubview(ph)
            headerView = hdr
            emptyPlaceholder = ph
            syncTimer()
            relayoutDocument()
            return
        }

        let effectiveNow = run.outcome == .running ? now : (run.finishedAt ?? run.lastProgressAt)

        // 1. Header + Actions
        var actionButtons: [NSView] = []
        if run.kind == .job {
            if run.outcome == .failed, tracker.canRetry(run.key) {
                let retryBtn = WaiOutlineButton(title: "重试") { [weak tracker] in tracker?.retry(run.key) }
                actionButtons.append(retryBtn)
            }
            actionButtons.append(WaiOutlineButton(title: "去主会话") { [weak tracker] in tracker?.openMain() })
            if run.outcome == .running {
                actionButtons.append(WaiOutlineButton(title: "停止") { [weak tracker] in tracker?.stop(run.key) })
            }
        }
        let hdr = DetailHeaderNSView(title: run.title, subtitle: Self.subtitle(run, now: effectiveNow),
                                     trailing: actionButtons)
        documentView.addSubview(hdr)
        headerView = hdr

        // 2. Chips
        let count = run.steps.count
        let chipLabels = [run.model,
                          count == 0 ? nil : (run.outcome == .running ? "第 \(count) 步" : "\(count) 步")].compactMap { $0 }
        for text in chipLabels {
            let chip = RunChipNSView(text: text)
            documentView.addSubview(chip)
            chipViews.append(chip)
        }

        // 3. Banner
        if let banner = makeBanner(run, now: effectiveNow) {
            documentView.addSubview(banner)
            bannerView = banner
        }

        // 4. Done result
        if run.outcome == .done {
            let sec = DetailSectionNSView(label: "结果", text: run.reply ?? "没有需要告诉你的事，安静结束了")
            documentView.addSubview(sec)
            resultSection = sec
        }

        // 5. Steps
        let running = run.outcome == .running
        let isOpen = running || (stepsOpen ?? (run.outcome != .done))
        if running {
            let lbl = makeSectionLabel("过程")
            documentView.addSubview(lbl)
            stepsHeaderView = lbl
        } else if !run.steps.isEmpty {
            let toggle = RunStepsToggleHeaderNSView(
                title: "过程 \(run.steps.count) 步",
                durationText: LiveRun.offset(Self.end(run, now: effectiveNow).timeIntervalSince(run.startedAt)),
                open: isOpen
            ) { [weak self] in
                guard let self else { return }
                self.stepsOpen = !isOpen
                self.syncFromTracker()
            }
            documentView.addSubview(toggle)
            stepsHeaderView = toggle
        } else {
            let lbl = makeSectionLabel("过程")
            documentView.addSubview(lbl)
            stepsHeaderView = lbl
            let empty = DetailTextFactory.label("这一轮没有调用工具。", font: .systemFont(ofSize: 12.5),
                                                color: RightPanelNSInk.secondaryText)
            documentView.addSubview(empty)
            noStepsLabel = empty
        }

        if isOpen {
            let hidden = running && !allSteps ? max(0, run.steps.count - Self.recent) : 0
            if hidden > 0 {
                let btn = RunLinkButtonNSView(prefix: "更早的 \(hidden) 步  ", link: "展开") { [weak self] in
                    self?.allSteps = true
                    self?.syncFromTracker()
                }
                documentView.addSubview(btn)
                expandEarlierButton = btn
            }
            for step in run.steps.dropFirst(hidden) {
                let row = RunStepRowNSView(step: step, start: run.startedAt, live: running)
                documentView.addSubview(row)
                stepRowViews.append(row)
            }
            if running, let liveText = Self.liveActivityText(run) {
                let row = RunLiveRowNSView(text: liveText,
                                           offsetText: LiveRun.offset(effectiveNow.timeIntervalSince(run.startedAt)))
                documentView.addSubview(row)
                liveRowView = row
                if run.steps.isEmpty {
                    let sk = WaiSkeletonParagraphView(lines: 3, title: false, inset: 0)
                    documentView.addSubview(sk)
                    liveSkeleton = sk
                }
            }
        }

        // 6. Prompt section
        if let prompt = run.prompt, !prompt.isEmpty {
            let lbl = makeSectionLabel("这次交代的事")
            documentView.addSubview(lbl)
            promptTitleLabel = lbl

            let body = DetailTextFactory.label(prompt, font: .systemFont(ofSize: 12.5),
                                               color: RightPanelNSInk.secondaryText,
                                               selectable: true, maxLines: promptOpen ? 0 : 2)
            documentView.addSubview(body)
            promptBodyLabel = body

            if prompt.count > 60 || prompt.contains("\n") {
                let btn = RunLinkButtonNSView(prefix: "", link: promptOpen ? "收起" : "展开") { [weak self] in
                    self?.promptOpen.toggle()
                    self?.syncFromTracker()
                }
                documentView.addSubview(btn)
                promptToggleButton = btn
            }
        }

        syncTimer()
        relayoutDocument()
    }

    override func layoutDocument(width: CGFloat) -> CGFloat {
        let pad: CGFloat = 20
        let innerW = max(40, width - pad * 2)
        var y: CGFloat = pad

        if let hdr = headerView {
            let hh = hdr.measureHeight(width: innerW)
            hdr.frame = NSRect(x: pad, y: y, width: innerW, height: hh)
            y += hh
        }

        if let ph = emptyPlaceholder {
            y += 16
            let phH = ph.measureHeight(width: innerW)
            ph.frame = NSRect(x: pad, y: y, width: innerW, height: phH)
            return y + phH + pad
        }

        if !chipViews.isEmpty {
            y += 12
            var cx = pad
            var maxH: CGFloat = 0
            for chip in chipViews {
                let s = chip.intrinsicContentSize
                chip.frame = NSRect(x: cx, y: y, width: s.width, height: s.height)
                cx += s.width + 6
                maxH = max(maxH, s.height)
            }
            y += maxH
        }

        if let banner = bannerView {
            y += 16
            let bh = banner.measureHeight(width: innerW)
            banner.frame = NSRect(x: pad, y: y, width: innerW, height: bh)
            y += bh
        }

        if let res = resultSection {
            y += 16
            let rh = res.measureHeight(width: innerW)
            res.frame = NSRect(x: pad, y: y, width: innerW, height: rh)
            y += rh
        }

        if let sh = stepsHeaderView {
            y += 16
            let h: CGFloat = (sh as? RunStepsToggleHeaderNSView)?.preferredHeight ?? (sh as? NSTextField)?.fittedHeight ?? 16
            sh.frame = NSRect(x: pad, y: y, width: innerW, height: h)
            y += h + 8
        }

        if let noSteps = noStepsLabel {
            let nh = DetailTextFactory.measure(noSteps, width: innerW)
            noSteps.frame = NSRect(x: pad, y: y, width: innerW, height: nh)
            y += nh
        }

        if let btn = expandEarlierButton {
            let s = btn.intrinsicContentSize
            btn.frame = NSRect(x: pad, y: y, width: min(innerW, s.width), height: s.height)
            y += s.height + 6
        }

        for row in stepRowViews {
            let rh = row.measureHeight(width: innerW)
            row.frame = NSRect(x: pad, y: y, width: innerW, height: rh)
            y += rh
        }

        if let live = liveRowView {
            let lh = live.preferredHeight
            live.frame = NSRect(x: pad, y: y, width: innerW, height: lh)
            y += lh
            if let sk = liveSkeleton {
                y += 10
                sk.frame = NSRect(x: pad, y: y, width: innerW, height: 60)
                y += 60
            }
        }

        if let pTitle = promptTitleLabel, let pBody = promptBodyLabel {
            y += 16
            let th = pTitle.fittedHeight
            pTitle.frame = NSRect(x: pad, y: y, width: innerW, height: th)
            y += th + 8
            let bh = DetailTextFactory.measure(pBody, width: innerW)
            pBody.frame = NSRect(x: pad, y: y, width: innerW, height: bh)
            y += bh
            if let toggle = promptToggleButton {
                y += 6
                let s = toggle.intrinsicContentSize
                toggle.frame = NSRect(x: pad, y: y, width: min(innerW, s.width), height: s.height)
                y += s.height
            }
        }

        return y + pad
    }

    // MARK: - 文本与构建辅助

    private func makeSectionLabel(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = .systemFont(ofSize: 11.5, weight: .medium)
        lbl.textColor = RightPanelNSInk.tertiaryText
        lbl.configureSingleLine()
        return lbl
    }

    private func makeBanner(_ run: LiveRun, now: Date) -> RunBannerNSView? {
        switch run.outcome {
        case .failed:
            let raw = run.error ?? ""
            let reason = TimelineEntry.Failure.reason(raw)
                ?? NeedsYou.firstLine(TimelineEntry.Failure.innerMessage(raw) ?? raw)
            return RunBannerNSView(
                tint: PixelCardNSInk.homeDanger,
                message: "没跑成" + (reason.isEmpty ? "" : "：" + reason),
                messageColor: PixelCardNSInk.homeDangerText,
                rawError: raw.isEmpty ? nil : raw
            )
        case .stopped:
            return RunBannerNSView(tint: nil, message: "这一轮被停下了。",
                                   messageColor: RightPanelNSInk.secondaryText, rawError: nil)
        case .running:
            if run.activity == .waiting {
                return RunBannerNSView(tint: WaiNSInk.waiting, message: "挂着一张卡在等你确认，去主会话处理。",
                                       messageColor: WaiNSInk.waiting, rawError: nil)
            } else if run.stalled(now: now) {
                let mins = Int(now.timeIntervalSince(run.lastProgressAt) / 60)
                return RunBannerNSView(tint: WaiNSInk.waiting, message: "\(mins) 分钟没有新进展。",
                                       messageColor: WaiNSInk.waiting, rawError: nil)
            }
            return nil
        case .done:
            return nil
        }
    }

    private static func end(_ run: LiveRun, now: Date) -> Date {
        if let finished = run.finishedAt { return finished }
        return run.outcome == .running ? now : run.lastProgressAt
    }

    private static func subtitle(_ run: LiveRun, now: Date) -> String {
        let start = PanelDetailFormat.time(run.startedAt) + " 开始"
        let spent = end(run, now: now).timeIntervalSince(run.startedAt)
        switch run.outcome {
        case .running:
            return "\(run.place)，\(start)，已经 \(LiveRun.clock(spent))"
        case .done:
            return "\(start)，用时 \(LiveRun.spoken(spent))"
        case .failed:
            let count = run.steps.count
            return start + (count > 0 ? "，第 \(count) 步停下" : "") + "，用时 \(LiveRun.spoken(spent))"
        case .stopped:
            return "\(start)，跑了 \(LiveRun.spoken(spent)) 后停下"
        }
    }

    private static func liveActivityText(_ run: LiveRun) -> String? {
        switch run.activity ?? .starting {
        case .starting: return "正在启动"
        case .thinking: return "正在思考"
        case .replying(let tail): return tail.isEmpty ? "正在写回复" : "正在写回复：" + tail
        case .waiting: return "在等你确认"
        case .tool: return nil
        }
    }
}

// MARK: - RunDetail 子组件

@MainActor
private final class RunChipNSView: FlippedNSView {
    private let label = NSTextField(labelWithString: "")

    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        layer?.borderWidth = 1

        label.stringValue = text
        label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        label.textColor = RightPanelNSInk.tertiaryText
        label.configureSingleLine()
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.fittedWidth + 12, height: label.fittedHeight + 2)
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 6, y: floor((bounds.height - lh) / 2), width: max(0, bounds.width - 12), height: lh)
    }
}

@MainActor
private final class RunBannerNSView: FlippedNSView {
    private let messageField: NSTextField
    private var rawField: NSTextField?

    init(tint: NSColor?, message: String, messageColor: NSColor, rawError: String?) {
        self.messageField = DetailTextFactory.label(message, font: .systemFont(ofSize: 12.5), color: messageColor)
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = (tint?.withAlphaComponent(0.08) ?? NSColor.white.withAlphaComponent(0.04)).cgColor
        layer?.borderColor = (tint?.withAlphaComponent(0.28) ?? NSColor.white.withAlphaComponent(0.10)).cgColor
        layer?.borderWidth = 1

        addSubview(messageField)
        if let rawError {
            let raw = DetailTextFactory.label(rawError, font: .monospacedSystemFont(ofSize: 11, weight: .regular),
                                              color: NSColor.white.withAlphaComponent(0.45),
                                              selectable: true, maxLines: 3)
            addSubview(raw)
            rawField = raw
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func measureHeight(width: CGFloat) -> CGFloat {
        let innerW = max(20, width - 22)
        var h = 9 + DetailTextFactory.measure(messageField, width: innerW)
        if let raw = rawField { h += 4 + DetailTextFactory.measure(raw, width: innerW) }
        return ceil(h + 9)
    }

    override func layout() {
        super.layout()
        let innerW = max(20, bounds.width - 22)
        var y: CGFloat = 9
        let mh = DetailTextFactory.measure(messageField, width: innerW)
        messageField.frame = NSRect(x: 11, y: y, width: innerW, height: mh)
        y += mh
        if let raw = rawField {
            y += 4
            let rh = DetailTextFactory.measure(raw, width: innerW)
            raw.frame = NSRect(x: 11, y: y, width: innerW, height: rh)
        }
    }
}

@MainActor
private final class RunStepsToggleHeaderNSView: FlippedNSView {
    private let onTap: () -> Void
    private let chevron = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")

    var preferredHeight: CGFloat { max(16, titleLabel.fittedHeight) }

    init(title: String, durationText: String, open: Bool, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)

        let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        chevron.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right",
                                accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        chevron.contentTintColor = RightPanelNSInk.tertiaryText

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.textColor = RightPanelNSInk.tertiaryText
        titleLabel.configureSingleLine()

        durationLabel.stringValue = durationText
        durationLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        durationLabel.textColor = RightPanelNSInk.tertiaryText
        durationLabel.alignment = .right
        durationLabel.configureSingleLine()

        addSubview(chevron)
        addSubview(titleLabel)
        addSubview(durationLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        chevron.frame = NSRect(x: 0, y: floor((h - 12) / 2), width: 12, height: 12)
        let dw = durationLabel.fittedWidth
        let dh = durationLabel.fittedHeight
        durationLabel.frame = NSRect(x: bounds.width - dw, y: floor((h - dh) / 2), width: dw, height: dh)
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: 18, y: floor((h - th) / 2),
                                  width: max(0, durationLabel.frame.minX - 8 - 18), height: th)
    }
}

@MainActor
private final class RunLinkButtonNSView: FlippedNSView {
    private let onTap: () -> Void
    private let label = NSTextField(labelWithString: "")

    init(prefix: String, link: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        let attr = NSMutableAttributedString()
        let font = NSFont.systemFont(ofSize: 11.5)
        if !prefix.isEmpty {
            attr.append(NSAttributedString(string: prefix, attributes: [
                .font: font, .foregroundColor: RightPanelNSInk.tertiaryText,
            ]))
        }
        attr.append(NSAttributedString(string: link, attributes: [
            .font: font, .foregroundColor: PixelCardNSInk.homeRunningText,
        ]))
        label.attributedStringValue = attr
        label.configureSingleLine()
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override var intrinsicContentSize: NSSize { NSSize(width: label.fittedWidth, height: label.fittedHeight) }

    override func layout() {
        super.layout()
        label.frame = bounds
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }
}

@MainActor
private final class RunStepRowNSView: FlippedNSView {
    private let topLine = NSView()
    private let iconView: NSView
    private let titleLabel = NSTextField(labelWithString: "")
    private var detailLabel: NSTextField?
    private var timeLabel: NSTextField?
    private let tooltipText: String
    private let tooltipToken = UUID()
    private var tracking: NSTrackingArea?

    init(step: RunStep, start: Date, live: Bool) {
        let unfinished = step.state == .running && !live
        self.tooltipText = step.full ?? ""
        switch step.state {
        case .running where live:
            self.iconView = StepSpinnerNSView(side: 10)
        case .running:
            self.iconView = Self.symbolIcon("minus", color: NSColor.white.withAlphaComponent(0.35))
        case .done:
            self.iconView = Self.symbolIcon("checkmark", color: NSColor.white.withAlphaComponent(0.35))
        case .failed:
            self.iconView = Self.symbolIcon("xmark", color: PixelCardNSInk.homeDanger)
        }
        super.init(frame: .zero)

        topLine.wantsLayer = true
        topLine.layer?.backgroundColor = RightPanelNSInk.softHairline.cgColor
        addSubview(topLine)
        addSubview(iconView)

        titleLabel.stringValue = LiveRun.plain(step.title)
        titleLabel.font = .systemFont(ofSize: 12.5)
        titleLabel.textColor = step.state == .failed ? PixelCardNSInk.homeDangerText
            : (step.state == .running && live ? PixelCardNSInk.homeRunningText : RightPanelNSInk.text)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(titleLabel)

        let detail = [step.detail, unfinished ? "没有等到结果" : nil].compactMap { $0 }.joined(separator: "，")
        if !detail.isEmpty {
            let lbl = DetailTextFactory.label(detail, font: .systemFont(ofSize: 11.5),
                                              color: RightPanelNSInk.tertiaryText, maxLines: 2)
            addSubview(lbl)
            detailLabel = lbl
        }

        if let at = step.at {
            let t = NSTextField(labelWithString: LiveRun.offset(at.timeIntervalSince(start)))
            t.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            t.textColor = step.state == .running && live ? PixelCardNSInk.homeRunningText : NSColor.white.withAlphaComponent(0.4)
            t.alignment = .right
            t.configureSingleLine()
            addSubview(t)
            timeLabel = t
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func symbolIcon(_ name: String, color: NSColor) -> NSImageView {
        let iv = NSImageView()
        let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        iv.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        iv.contentTintColor = color
        iv.imageScaling = .scaleNone
        iv.imageAlignment = .alignCenter
        return iv
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        let timeW: CGFloat = timeLabel.map { $0.fittedWidth + 8 } ?? 0
        let textW = max(20, width - 24 - timeW)
        var textH = titleLabel.fittedHeight
        if let d = detailLabel { textH += 1 + DetailTextFactory.measure(d, width: textW) }
        return ceil(max(16, textH) + 12)
    }

    override func layout() {
        super.layout()
        topLine.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        let iconSide: CGFloat = (iconView is StepSpinnerNSView) ? 10 : 16
        let iconOffset: CGFloat = (16 - iconSide) / 2
        iconView.frame = NSRect(x: iconOffset, y: 6 + iconOffset, width: iconSide, height: iconSide)

        let timeW: CGFloat = timeLabel.map { $0.fittedWidth } ?? 0
        let textW = max(20, bounds.width - 24 - (timeW > 0 ? timeW + 8 : 0))
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: 24, y: 6, width: textW, height: th)
        if let d = detailLabel {
            let dh = DetailTextFactory.measure(d, width: textW)
            d.frame = NSRect(x: 24, y: 6 + th + 1, width: textW, height: dh)
        }
        if let t = timeLabel {
            let tH = t.fittedHeight
            t.frame = NSRect(x: bounds.width - timeW, y: 6, width: timeW, height: tH)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil, !tooltipText.isEmpty else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { WaiTooltip.shared.cancel(token: tooltipToken) }
    }

    deinit {
        let token = tooltipToken
        Task { @MainActor in WaiTooltip.shared.cancel(token: token) }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !tooltipText.isEmpty else { return }
        WaiTooltip.shared.schedule(token: tooltipToken, text: tooltipText) { [weak self] in
            self.flatMap { WaiTooltipAnchorView.screenAnchor(for: $0) }
        }
    }

    override func mouseExited(with event: NSEvent) {
        WaiTooltip.shared.cancel(token: tooltipToken)
    }
}

@MainActor
private final class RunLiveRowNSView: FlippedNSView {
    private let topLine = NSView()
    private let spinner = StepSpinnerNSView(side: 10)
    private let textLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")

    var preferredHeight: CGFloat { ceil(max(16, textLabel.fittedHeight) + 12) }

    init(text: String, offsetText: String) {
        super.init(frame: .zero)
        topLine.wantsLayer = true
        topLine.layer?.backgroundColor = RightPanelNSInk.softHairline.cgColor
        addSubview(topLine)
        addSubview(spinner)

        textLabel.stringValue = text
        textLabel.font = .systemFont(ofSize: 12.5)
        textLabel.textColor = PixelCardNSInk.homeRunningText
        textLabel.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(textLabel)

        timeLabel.stringValue = offsetText
        timeLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        timeLabel.textColor = PixelCardNSInk.homeRunningText
        timeLabel.alignment = .right
        timeLabel.configureSingleLine()
        addSubview(timeLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateOffset(_ offsetText: String) {
        guard timeLabel.stringValue != offsetText else { return }
        timeLabel.stringValue = offsetText
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        topLine.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        spinner.frame = NSRect(x: 3, y: floor((h - 10) / 2), width: 10, height: 10)
        let tw = timeLabel.fittedWidth
        let tH = timeLabel.fittedHeight
        timeLabel.frame = NSRect(x: bounds.width - tw, y: floor((h - tH) / 2), width: tw, height: tH)
        let lh = textLabel.fittedHeight
        textLabel.frame = NSRect(x: 24, y: floor((h - lh) / 2),
                                 width: max(0, timeLabel.frame.minX - 8 - 24), height: lh)
    }
}
