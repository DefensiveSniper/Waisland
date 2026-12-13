import AppKit
import QuartzCore

/// 主窗口纯 AppKit 问答卡：精灵报讯气泡、多题分页进度条、预设单选与「其他」就地展开输入框。
@MainActor
final class DesktopAskCardNSView: FlippedNSView, SessionPendingCardView {
    let request: UserInputRequest
    var maxQuestionsHeight: CGFloat {
        didSet {
            if abs(maxQuestionsHeight - oldValue) > 0.5 {
                needsLayout = true
                onHeightInvalidated?()
            }
        }
    }
    let onSubmit: ([String: [String]]) -> Void
    var onHeightInvalidated: (() -> Void)?

    private static let customOption = "\u{E010}custom"
    private static let advanceDelay: TimeInterval = 0.28
    private static let fadeHeight: CGFloat = 20
    private static let fieldHeight: CGFloat = 32
    private static let headerHeight: CGFloat = 20

    private var selections: [String: String] = [:]
    private var texts: [String: String] = [:]
    private var page = 0
    private var pendingAdvanceToken: UUID?

    // 顶栏（窗外精灵 + 标题 + 页码）
    private let spriteView = PixelSpriteStaticNSView(tint: WaiNSInk.standby, size: 20)
    private let titleLabel = NSTextField(labelWithString: "WAI 想了解一些信息")
    private let pageLabel = NSTextField(labelWithString: "")

    // 像素气泡主体
    private let bubbleView = PixelSpeechBubbleNSView()
    private var segmentViews: [AskPageSegmentNSView] = []

    // 题目滚动区
    private let scrollClipMask = CAGradientLayer()
    private let scrollContainer = FlippedNSView()
    private let scrollView = NSScrollView()
    private let questionDocView = FlippedNSView()

    // 当前页子控件
    private let dotView = FlippedNSView()
    private let qHeaderLabel = DetailTextFactory.label("", font: .systemFont(ofSize: 11, weight: .semibold),
                                                     color: PixelCardNSInk.label)
    private let qBodyLabel = DetailTextFactory.label("", font: .systemFont(ofSize: 12),
                                                   color: NSColor.white.withAlphaComponent(0.85))
    private var optionRows: [AskOptionRowNSView] = []
    private var inputFieldView: PixelInputNSView?
    private var cachedQWidth: CGFloat = -1
    private var cachedQPage: Int = -1
    private var cachedQHasInput = false
    private var cachedQHeaderH: CGFloat = 0
    private var cachedQBodyH: CGFloat = 0
    private var cachedQTotalH: CGFloat = 0

    // 页脚
    private let dashLine = PixelDashLineNSView()
    private let prevButton = PixelCardButtonNSView(title: "上一题", style: .quiet,
                                                   font: .systemFont(ofSize: 12, weight: .medium),
                                                   horizontalPadding: 12, verticalPadding: 5)
    private let kbdHintLabel = NSTextField(labelWithString: "⌘⏎ 提交")
    private let nextButton = PixelCardButtonNSView(title: "下一题",
                                                   style: .plain(restAlpha: 0.08, hoverAlpha: 0.14),
                                                   font: .systemFont(ofSize: 12, weight: .semibold),
                                                   horizontalPadding: 12, verticalPadding: 5)
    private let submitButton = PixelCardButtonNSView(title: "提交",
                                                     style: .solid(color: WaiNSInk.standby,
                                                                   textColor: NSColor.black.withAlphaComponent(0.85)),
                                                     font: .systemFont(ofSize: 12, weight: .semibold),
                                                     horizontalPadding: 16, verticalPadding: 5)

    private var paged: Bool { request.questions.count > 1 }
    private var lastPage: Bool { page >= request.questions.count - 1 }
    private var current: UserInputQuestion? {
        request.questions.indices.contains(page) ? request.questions[page] : request.questions.first
    }

    init(request: UserInputRequest,
         maxQuestionsHeight: CGFloat = 500,
         onSubmit: @escaping ([String: [String]]) -> Void) {
        self.request = request
        self.maxQuestionsHeight = maxQuestionsHeight
        self.onSubmit = onSubmit
        super.init(frame: .zero)
        clipsToBounds = false

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        pageLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        pageLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        pageLabel.alignment = .right
        pageLabel.configureSingleLine()

        addSubview(spriteView)
        addSubview(titleLabel)
        addSubview(pageLabel)
        addSubview(bubbleView)

        if paged {
            for (idx, _) in request.questions.enumerated() {
                let seg = AskPageSegmentNSView { [weak self] in self?.go(idx) }
                bubbleView.addSubview(seg)
                segmentViews.append(seg)
            }
        }

        scrollContainer.wantsLayer = true
        scrollContainer.clipsToBounds = true
        bubbleView.addSubview(scrollContainer)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = questionDocView
        scrollContainer.addSubview(scrollView)

        dotView.wantsLayer = true
        dotView.layer?.backgroundColor = WaiNSInk.standby.cgColor
        questionDocView.addSubview(dotView)
        questionDocView.addSubview(qHeaderLabel)
        questionDocView.addSubview(qBodyLabel)

        bubbleView.addSubview(dashLine)
        prevButton.action = { [weak self] in
            guard let self else { return }
            self.go(self.page - 1)
        }
        nextButton.action = { [weak self] in
            guard let self else { return }
            self.go(self.page + 1)
        }
        submitButton.action = { [weak self] in self?.submit() }

        kbdHintLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        kbdHintLabel.textColor = NSColor.white.withAlphaComponent(0.35)
        kbdHintLabel.configureSingleLine()

        bubbleView.addSubview(prevButton)
        bubbleView.addSubview(kbdHintLabel)
        bubbleView.addSubview(nextButton)
        bubbleView.addSubview(submitButton)

        rebuildQuestionPage()
        syncHeaderAndFooter()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor else { return super.performKeyEquivalent(with: event) }
        if let tv = window?.firstResponder as? NSTextView, tv.hasMarkedText() {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command, (event.keyCode == 36 || event.keyCode == 76) {
            if allAnswered {
                submit()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - 状态判断

    private func isCustom(_ q: UserInputQuestion) -> Bool { selections[q.id] == Self.customOption }

    private func trimmedText(_ id: String) -> String {
        (texts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func answered(_ q: UserInputQuestion) -> Bool {
        if isCustom(q) { return !trimmedText(q.id).isEmpty }
        return selections[q.id] != nil || !trimmedText(q.id).isEmpty
    }

    private var allAnswered: Bool { request.questions.allSatisfy(answered) }

    // MARK: - 重建当前题页

    private func rebuildQuestionPage() {
        optionRows.forEach { $0.removeFromSuperview() }
        optionRows.removeAll()
        inputFieldView?.removeFromSuperview()
        inputFieldView = nil

        guard let q = current else { return }
        let headText = q.header.isEmpty ? q.question : q.header
        DetailTextFactory.applyAttributed(to: qHeaderLabel, text: headText,
                                          font: .systemFont(ofSize: 11, weight: .semibold),
                                          color: PixelCardNSInk.label)
        if q.header.isEmpty {
            qBodyLabel.isHidden = true
        } else {
            qBodyLabel.isHidden = false
            DetailTextFactory.applyAttributed(to: qBodyLabel, text: q.question,
                                              font: .systemFont(ofSize: 12),
                                              color: NSColor.white.withAlphaComponent(0.85))
        }

        if q.options.isEmpty || q.isSecret {
            installInputField(for: q, placeholder: "输入…")
        } else {
            for opt in q.options {
                let row = AskOptionRowNSView(label: opt.label, description: opt.description,
                                             picked: selections[q.id] == opt.label) { [weak self] in
                    self?.pick(q, opt.label)
                }
                questionDocView.addSubview(row)
                optionRows.append(row)
            }
            let customRow = AskOptionRowNSView(label: "其他（自定义回答）",
                                               description: "预设都不合适时，自己写一句",
                                               picked: isCustom(q)) { [weak self] in
                self?.pick(q, Self.customOption)
            }
            questionDocView.addSubview(customRow)
            optionRows.append(customRow)
            if isCustom(q) {
                installInputField(for: q, placeholder: "写下你的回答…")
            }
        }

        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        cachedQWidth = -1
        needsLayout = true
    }

    private func installInputField(for q: UserInputQuestion, placeholder: String) {
        let field = PixelInputNSView(placeholder: placeholder, secret: q.isSecret,
                                     initialText: texts[q.id] ?? "")
        field.onChange = { [weak self] val in
            guard let self else { return }
            self.texts[q.id] = val
            self.syncHeaderAndFooter()
        }
        field.onReturn = { [weak self] in self?.advance(from: q) }
        field.onCommandReturn = { [weak self] in self?.submit() }
        questionDocView.addSubview(field)
        inputFieldView = field
    }

    private func syncHeaderAndFooter() {
        var layoutDirty = false
        let hidePage = !paged
        if pageLabel.isHidden != hidePage { pageLabel.isHidden = hidePage; layoutDirty = true }
        if paged {
            let nextPageText = "\(page + 1) / \(request.questions.count)"
            if pageLabel.stringValue != nextPageText {
                pageLabel.stringValue = nextPageText
                layoutDirty = true
            }
            for (idx, seg) in segmentViews.enumerated() {
                let q = request.questions[idx]
                seg.mark = idx == page ? .current : (answered(q) ? .done : .pending)
            }
        }
        let hidePrev = !(paged && page > 0)
        if prevButton.isHidden != hidePrev { prevButton.isHidden = hidePrev; layoutDirty = true }
        let hideKbd = paged && !allAnswered
        if kbdHintLabel.isHidden != hideKbd { kbdHintLabel.isHidden = hideKbd; layoutDirty = true }
        let showNext = paged && !lastPage
        if nextButton.isHidden != !showNext { nextButton.isHidden = !showNext; layoutDirty = true }
        if submitButton.isHidden != showNext { submitButton.isHidden = showNext; layoutDirty = true }
        submitButton.isEnabled = allAnswered
        if layoutDirty { needsLayout = true }
    }

    // MARK: - 交互动作

    private func go(_ index: Int) {
        guard index != page, request.questions.indices.contains(index) else { return }
        pendingAdvanceToken = nil
        page = index
        rebuildQuestionPage()
        syncHeaderAndFooter()
        onHeightInvalidated?()
        if let q = current, q.options.isEmpty || q.isSecret {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.page == index else { return }
                self.inputFieldView?.focus()
            }
        }
    }

    private func advance(from q: UserInputQuestion) {
        guard let index = request.questions.firstIndex(where: { $0.id == q.id }),
              index < request.questions.count - 1, answered(q) else { return }
        go(index + 1)
    }

    private func pick(_ q: UserInputQuestion, _ value: String) {
        let was = selections[q.id]
        guard was != value else { return }
        let opening = value == Self.customOption
        let closing = was == Self.customOption
        selections[q.id] = value
        pendingAdvanceToken = nil

        // 更新选项高亮与自定义输入框显示
        for (idx, row) in optionRows.enumerated() {
            if idx < q.options.count {
                row.picked = (value == q.options[idx].label)
            } else {
                row.picked = opening
            }
        }
        if opening {
            if inputFieldView == nil {
                installInputField(for: q, placeholder: "写下你的回答…")
                cachedQWidth = -1
                needsLayout = true
            }
            syncHeaderAndFooter()
            onHeightInvalidated?()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCustom(q) else { return }
                self.layoutSubtreeIfNeeded()
                self.revealInputIfNeeded()
                self.inputFieldView?.focus()
            }
            return
        }
        if closing {
            inputFieldView?.removeFromSuperview()
            inputFieldView = nil
            cachedQWidth = -1
            needsLayout = true
            onHeightInvalidated?()
        }
        syncHeaderAndFooter()

        guard let index = request.questions.firstIndex(where: { $0.id == q.id }),
              index < request.questions.count - 1 else { return }
        let token = UUID()
        pendingAdvanceToken = token
        let delay = closing ? 0.32 : Self.advanceDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.pendingAdvanceToken == token,
                  self.page == index, self.selections[q.id] == value else { return }
            self.go(index + 1)
        }
    }

    private func revealInputIfNeeded() {
        guard let field = inputFieldView else { return }
        let rect = NSRect(x: 0, y: field.frame.minY,
                          width: questionDocView.bounds.width,
                          height: Self.fieldHeight + Self.fadeHeight)
        questionDocView.scrollToVisible(rect)
    }

    private func submit() {
        guard allAnswered else { return }
        var answers: [String: [String]] = [:]
        for q in request.questions {
            if let sel = selections[q.id], sel != Self.customOption {
                answers[q.id] = [sel]
            } else {
                let t = trimmedText(q.id)
                if !t.isEmpty { answers[q.id] = [t] }
            }
        }
        onSubmit(answers)
    }

    // MARK: - 量高与布局

    private func measureQuestionContentHeight(innerWidth: CGFloat) -> CGFloat {
        guard let q = current else { return 0 }
        let hasInput = inputFieldView != nil
        if abs(innerWidth - cachedQWidth) <= 0.5, cachedQPage == page, cachedQHasInput == hasInput {
            return cachedQTotalH
        }
        var y: CGFloat = 0
        let headH = max(14, DetailTextFactory.measure(qHeaderLabel, width: max(1, innerWidth - 10)))
        cachedQHeaderH = headH
        y += headH
        if !q.header.isEmpty {
            y += 5
            let bodyH = DetailTextFactory.measure(qBodyLabel, width: innerWidth)
            cachedQBodyH = bodyH
            y += bodyH
        } else {
            cachedQBodyH = 0
        }
        y += 5
        if q.options.isEmpty || q.isSecret {
            y += Self.fieldHeight
        } else {
            for (idx, row) in optionRows.enumerated() {
                if idx > 0 { y += 4 }
                y += row.measureHeight(width: innerWidth)
            }
            if hasInput {
                y += 4 + Self.fieldHeight
            }
        }
        cachedQWidth = innerWidth
        cachedQPage = page
        cachedQHasInput = hasInput
        cachedQTotalH = ceil(y)
        return cachedQTotalH
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        let w = max(120, width)
        let innerW = max(60, w - 24)
        let naturalQ = measureQuestionContentHeight(innerWidth: innerW)
        let visibleQ = min(naturalQ, maxQuestionsHeight)
        let footerH = max(nextButton.intrinsicContentSize.height, submitButton.intrinsicContentSize.height)
        var bubbleH: CGFloat = 12 // top padding
        if paged {
            bubbleH += 11 + 2 + 8 // progress(11) + bottom(2) + vstack spacing(8)
        }
        bubbleH += visibleQ + 8 + 1 + 8 + footerH + 12
        return ceil(Self.headerHeight + 9 + bubbleH)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 1 else { return }

        // 1. 顶部精灵 + 标题 + 页码
        spriteView.frame = NSRect(x: 2, y: 0, width: 20, height: 20)
        let pageW: CGFloat = paged ? pageLabel.fittedWidth : 0
        let titleX: CGFloat = 2 + 20 + 8
        let titleMaxW = max(1, w - titleX - (paged ? pageW + 8 : 2))
        let titleH = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: titleX, y: floor((Self.headerHeight - titleH) / 2),
                                  width: titleMaxW, height: titleH)
        if paged {
            let ph = pageLabel.fittedHeight
            pageLabel.frame = NSRect(x: w - 2 - pageW, y: floor((Self.headerHeight - ph) / 2),
                                     width: pageW, height: ph)
        }

        // 2. 气泡主体
        let bubbleY = Self.headerHeight + 9
        let innerW = max(60, w - 24)
        let naturalQ = measureQuestionContentHeight(innerWidth: innerW)
        let overflows = naturalQ > maxQuestionsHeight + 0.5
        let visibleQ = min(naturalQ, maxQuestionsHeight)
        let footerH = max(nextButton.intrinsicContentSize.height, submitButton.intrinsicContentSize.height)

        var by: CGFloat = 12
        if paged && !segmentViews.isEmpty {
            let count = segmentViews.count
            let gap: CGFloat = 3
            let segW = max(4, (innerW - gap * CGFloat(count - 1)) / CGFloat(count))
            for (i, seg) in segmentViews.enumerated() {
                seg.frame = NSRect(x: 12 + CGFloat(i) * (segW + gap), y: by, width: segW, height: 11)
            }
            by += 11 + 2 + 8
        }

        // 题目滚动容器
        scrollContainer.frame = NSRect(x: 12, y: by, width: innerW, height: visibleQ)
        scrollView.frame = scrollContainer.bounds
        scrollView.hasVerticalScroller = overflows
        layoutQuestionDoc(innerWidth: innerW, naturalHeight: naturalQ, extraBottom: overflows ? Self.fadeHeight : 0)

        if overflows {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let fadeRatio = min(0.45, Self.fadeHeight / max(visibleQ, 1))
            scrollClipMask.frame = scrollContainer.bounds
            scrollClipMask.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
            scrollClipMask.locations = [0, NSNumber(value: Double(1 - fadeRatio)), 1]
            scrollClipMask.startPoint = CGPoint(x: 0.5, y: 0)
            scrollClipMask.endPoint = CGPoint(x: 0.5, y: 1)
            scrollContainer.layer?.mask = scrollClipMask
            CATransaction.commit()
        } else {
            scrollContainer.layer?.mask = nil
        }

        by += visibleQ + 8
        dashLine.frame = NSRect(x: 12, y: by, width: innerW, height: 1)
        by += 1 + 8

        // 页脚
        var leftX: CGFloat = 12
        if !prevButton.isHidden {
            let ps = prevButton.intrinsicContentSize
            prevButton.frame = NSRect(x: leftX, y: by + floor((footerH - ps.height) / 2),
                                      width: ps.width, height: ps.height)
            leftX += ps.width + 8
        }
        if !kbdHintLabel.isHidden {
            let kw = kbdHintLabel.fittedWidth
            let kh = kbdHintLabel.fittedHeight
            kbdHintLabel.frame = NSRect(x: leftX, y: by + floor((footerH - kh) / 2),
                                        width: kw, height: kh)
        }
        let primaryBtn = nextButton.isHidden ? submitButton : nextButton
        let pSize = primaryBtn.intrinsicContentSize
        primaryBtn.frame = NSRect(x: w - 12 - pSize.width, y: by + floor((footerH - pSize.height) / 2),
                                  width: pSize.width, height: pSize.height)

        let bubbleH = by + footerH + 12
        bubbleView.frame = NSRect(x: 0, y: bubbleY, width: w, height: bubbleH)
    }

    private func layoutQuestionDoc(innerWidth: CGFloat, naturalHeight: CGFloat, extraBottom: CGFloat) {
        guard let q = current else { return }
        _ = measureQuestionContentHeight(innerWidth: innerWidth)
        var y: CGFloat = 0
        let headH = cachedQHeaderH
        dotView.frame = NSRect(x: 0, y: y + floor((min(headH, 14) - 4) / 2), width: 4, height: 4)
        qHeaderLabel.frame = NSRect(x: 10, y: y, width: max(1, innerWidth - 10), height: headH)
        y += headH
        if !q.header.isEmpty {
            y += 5
            let bodyH = cachedQBodyH
            qBodyLabel.frame = NSRect(x: 0, y: y, width: innerWidth, height: bodyH)
            y += bodyH
        }
        y += 5
        if q.options.isEmpty || q.isSecret {
            inputFieldView?.frame = NSRect(x: 0, y: y, width: innerWidth, height: Self.fieldHeight)
            y += Self.fieldHeight
        } else {
            for (idx, row) in optionRows.enumerated() {
                if idx > 0 { y += 4 }
                let rh = row.measureHeight(width: innerWidth)
                row.frame = NSRect(x: 0, y: y, width: innerWidth, height: rh)
                y += rh
            }
            if let field = inputFieldView {
                y += 4
                field.frame = NSRect(x: 0, y: y, width: innerWidth, height: Self.fieldHeight)
                y += Self.fieldHeight
            }
        }
        questionDocView.frame = NSRect(x: 0, y: 0, width: innerWidth, height: max(naturalHeight, y) + extraBottom)
    }
}

// MARK: - 进度条段与选项行

@MainActor
private final class AskPageSegmentNSView: FlippedNSView {
    enum Mark { case current, done, pending }

    var mark: Mark = .pending { didSet { if mark != oldValue { needsDisplay = true } } }
    private let onTap: () -> Void
    private var tracking: NSTrackingArea?
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private var cachedWidth: CGFloat = -1
    private var cachedLabelHeight: CGFloat = 0
    private var cachedDescHeight: CGFloat = 0
    private var cachedRowHeight: CGFloat = 0

    init(onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let color: NSColor = switch mark {
        case .current: NSColor.white.withAlphaComponent(0.8)
        case .done: WaiNSInk.standby
        case .pending: NSColor.white.withAlphaComponent(hovering ? 0.18 : 0.10)
        }
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 4, width: bounds.width, height: 3))
    }
}

@MainActor
final class AskOptionRowNSView: FlippedNSView {
    var picked: Bool {
        didSet {
            guard picked != oldValue else { return }
            radioView.isOn = picked
            radioView.tint = picked ? WaiNSInk.standby : WaiNSInk.mute
            needsDisplay = true
        }
    }

    private let onTap: () -> Void
    private let radioView: PixelRadioNSView
    private let labelField: NSTextField
    private let descField: NSTextField?
    private var tracking: NSTrackingArea?
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private var cachedWidth: CGFloat = -1
    private var cachedLabelHeight: CGFloat = 0
    private var cachedDescHeight: CGFloat = 0
    private var cachedRowHeight: CGFloat = 0

    init(label: String, description: String, picked: Bool, onTap: @escaping () -> Void) {
        self.picked = picked
        self.onTap = onTap
        self.radioView = PixelRadioNSView(on: picked, tint: picked ? WaiNSInk.standby : WaiNSInk.mute, size: 14)
        self.labelField = DetailTextFactory.label(label, font: .systemFont(ofSize: 12, weight: .medium),
                                                  color: NSColor.white.withAlphaComponent(0.9))
        self.descField = description.isEmpty ? nil : DetailTextFactory.label(
            description, font: .systemFont(ofSize: 10),
            color: NSColor.white.withAlphaComponent(0.5), maxLines: 2
        )
        super.init(frame: .zero)
        clipsToBounds = true
        addSubview(radioView)
        addSubview(labelField)
        if let descField { addSubview(descField) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    private func ensureMeasured(width: CGFloat) {
        guard abs(width - cachedWidth) > 0.5 || cachedRowHeight == 0 else { return }
        let textW = max(20, width - 9 - 14 - 8 - 9)
        let lh = DetailTextFactory.measure(labelField, width: textW)
        let dh = descField.map { DetailTextFactory.measure($0, width: textW) } ?? 0
        cachedWidth = width
        cachedLabelHeight = lh
        cachedDescHeight = dh
        let textH = descField != nil ? lh + 1 + dh : lh
        cachedRowHeight = ceil(max(15, textH) + 14)
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        ensureMeasured(width: width)
        return cachedRowHeight
    }

    override func layout() {
        super.layout()
        ensureMeasured(width: bounds.width)
        let textX: CGFloat = 9 + 14 + 8
        let textW = max(20, bounds.width - textX - 9)
        radioView.frame = NSRect(x: 9, y: 8, width: 14, height: 14)
        var y: CGFloat = 7
        labelField.frame = NSRect(x: textX, y: y, width: textW, height: cachedLabelHeight)
        y += cachedLabelHeight
        if let descField {
            y += 1
            descField.frame = NSRect(x: textX, y: y, width: textW, height: cachedDescHeight)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 1, bounds.height > 1 else { return }
        let path = CGPath.pixelWindow(in: bounds.insetBy(dx: 0.5, dy: 0.5), step: 3, stairs: 1)
        let fill: NSColor = picked
            ? WaiNSInk.standby.withAlphaComponent(0.10)
            : NSColor.white.withAlphaComponent(hovering ? 0.07 : 0.04)
        ctx.addPath(path)
        ctx.setFillColor(fill.cgColor)
        ctx.fillPath()
        if picked {
            ctx.addPath(path)
            ctx.setStrokeColor(WaiNSInk.standby.withAlphaComponent(0.4).cgColor)
            ctx.setLineWidth(1)
            ctx.strokePath()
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

    override func mouseEntered(with event: NSEvent) { NSCursor.arrow.set(); hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }
}
