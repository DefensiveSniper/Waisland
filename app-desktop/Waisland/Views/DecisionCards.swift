import AppKit
import QuartzCore
import SwiftUI

// MARK: - 审批 / 问答 / 收起条纯 AppKit 实现（灵动岛与主窗口复用）

/// 审批的拒绝/允许一对原生像素钮（展开卡与收起条共用）。
@MainActor
final class CardDecisionButtonsNSView: FlippedNSView {
    let compact: Bool
    var onDeny: () -> Void
    var onAllow: () -> Void

    private let denyButton: PixelCardButtonNSView
    private let allowButton: PixelCardButtonNSView

    init(compact: Bool = true, onDeny: @escaping () -> Void, onAllow: @escaping () -> Void) {
        self.compact = compact
        self.onDeny = onDeny
        self.onAllow = onAllow
        self.denyButton = PixelCardButtonNSView(
            title: "拒绝",
            style: .plain(restAlpha: 0.08, hoverAlpha: 0.14),
            font: .systemFont(ofSize: compact ? 11 : 12, weight: .medium),
            horizontalPadding: compact ? 10 : 14,
            verticalPadding: compact ? 3 : 5
        )
        self.allowButton = PixelCardButtonNSView(
            title: "允许",
            style: .solid(color: WaiNSInk.waiting, textColor: NSColor.black.withAlphaComponent(0.85)),
            font: .systemFont(ofSize: compact ? 11 : 12, weight: .semibold),
            horizontalPadding: compact ? 12 : 16,
            verticalPadding: compact ? 3 : 5
        )
        super.init(frame: .zero)
        denyButton.action = { [weak self] in self?.onDeny() }
        allowButton.action = { [weak self] in self?.onAllow() }
        addSubview(denyButton)
        addSubview(allowButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let d = denyButton.intrinsicContentSize
        let a = allowButton.intrinsicContentSize
        return NSSize(width: d.width + 6 + a.width, height: max(d.height, a.height))
    }

    override func layout() {
        super.layout()
        let d = denyButton.intrinsicContentSize
        let a = allowButton.intrinsicContentSize
        let h = bounds.height
        denyButton.frame = NSRect(x: 0, y: floor((h - d.height) / 2), width: d.width, height: d.height)
        allowButton.frame = NSRect(x: d.width + 6, y: floor((h - a.height) / 2), width: a.width, height: a.height)
    }
}

/// 岛上收起态贴底细条：精灵 + 标题 + 单行摘要 + 可选裁决按钮 + 展开箭头。
@MainActor
final class MinimizedCardBarNSView: FlippedNSView {
    var onExpand: () -> Void

    private let spriteView: PixelSpriteStaticNSView
    private let titleLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private var decisionButtons: CardDecisionButtonsNSView?
    private let toggleButton: PixelCardToggleButtonNSView

    init(tint: NSColor, title: String, summary: String,
         onExpand: @escaping () -> Void,
         decisionActions: (onDeny: () -> Void, onAllow: () -> Void)? = nil) {
        self.onExpand = onExpand
        self.spriteView = PixelSpriteStaticNSView(tint: tint, size: 12)
        self.toggleButton = PixelCardToggleButtonNSView(up: true, help: "展开卡片")
        super.init(frame: .zero)
        clipsToBounds = false

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        titleLabel.configureSingleLine()

        summaryLabel.stringValue = summary.replacingOccurrences(of: "\n", with: " ")
        summaryLabel.font = .systemFont(ofSize: 11)
        summaryLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        summaryLabel.configureSingleLine(truncation: .byTruncatingTail)

        addSubview(spriteView)
        addSubview(titleLabel)
        addSubview(summaryLabel)
        if let decisionActions {
            let btns = CardDecisionButtonsNSView(compact: true,
                                                 onDeny: decisionActions.onDeny,
                                                 onAllow: decisionActions.onAllow)
            addSubview(btns)
            decisionButtons = btns
        }
        toggleButton.action = { [weak self] in self?.onExpand() }
        addSubview(toggleButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    func measureHeight(width: CGFloat) -> CGFloat {
        let btnH = decisionButtons?.intrinsicContentSize.height ?? 18
        return ceil(max(18, btnH) + 12)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        spriteView.frame = NSRect(x: 10, y: floor((h - 12) / 2), width: 12, height: 12)

        let titleW = titleLabel.fittedWidth
        let titleH = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: 10 + 12 + 7, y: floor((h - titleH) / 2), width: titleW, height: titleH)

        var rightX = w - 10 - 18
        toggleButton.frame = NSRect(x: rightX, y: floor((h - 18) / 2), width: 18, height: 18)

        if let btns = decisionButtons {
            let bs = btns.intrinsicContentSize
            rightX -= 7 + bs.width
            btns.frame = NSRect(x: rightX, y: floor((h - bs.height) / 2), width: bs.width, height: bs.height)
        }

        let sumX = titleLabel.frame.maxX + 7
        let sumW = max(0, rightX - 6 - sumX)
        let sumH = summaryLabel.fittedHeight
        summaryLabel.frame = NSRect(x: sumX, y: floor((h - sumH) / 2), width: sumW, height: sumH)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 1, bounds.height > 1 else { return }
        let path = CGPath.pixelWindow(in: bounds.insetBy(dx: 0.5, dy: 0.5), step: 3, stairs: 1)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 10,
                      color: NSColor.black.withAlphaComponent(0.6).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(PixelCardNSInk.windowBG.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.addPath(path)
        ctx.setStrokeColor(PixelCardNSInk.border.cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        if let btns = decisionButtons, btns.frame.contains(p) { return }
        onExpand()
    }
}

/// 岛上悬浮审批卡纯 AppKit 实现：黑底像素面板 + 精灵报讯气泡 + 琥珀虚线轨命令块 + 页脚按钮。
@MainActor
final class ApprovalBannerNSView: FlippedNSView {
    let request: ApprovalRequest
    var onMinimize: () -> Void
    var onDeny: () -> Void
    var onAllow: () -> Void

    private static let headerHeight: CGFloat = 20

    private let spriteView = PixelSpriteStaticNSView(tint: WaiNSInk.waiting, size: 20)
    private let titleLabel = NSTextField(labelWithString: "")
    private let toggleButton: PixelCardToggleButtonNSView
    private let bubbleView = PixelSpeechBubbleNSView()
    private let cmdBox = ApprovalCommandBoxNSView()
    private let cmdTextView: ApprovalCommandTextNSView
    private var detailLabel: NSTextField?
    private let dashLine = PixelDashLineNSView()
    private let kbdLabel = NSTextField(labelWithString: "⌘⏎ 允许，⌘. 拒绝")
    private let decisionButtons: CardDecisionButtonsNSView

    private var detailLine: String? {
        if let reason = request.reason { return reason }
        guard let cwd = request.cwd, !cwd.isEmpty else { return nil }
        let home = NSHomeDirectory()
        return "工作目录 " + (cwd.hasPrefix(home) ? "~" + cwd.dropFirst(home.count) : cwd)
    }

    init(request: ApprovalRequest,
         onMinimize: @escaping () -> Void,
         onDeny: @escaping () -> Void,
         onAllow: @escaping () -> Void) {
        self.request = request
        self.onMinimize = onMinimize
        self.onDeny = onDeny
        self.onAllow = onAllow
        self.toggleButton = PixelCardToggleButtonNSView(up: false, help: "收起卡片，看上下文", action: onMinimize)
        self.cmdTextView = ApprovalCommandTextNSView(request: request, size: 11.5,
                                                     color: NSColor.white.withAlphaComponent(0.85), lines: 5)
        self.decisionButtons = CardDecisionButtonsNSView(compact: false, onDeny: onDeny, onAllow: onAllow)
        super.init(frame: .zero)
        clipsToBounds = false

        titleLabel.stringValue = ApprovalBanner.title(for: request)
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        addSubview(spriteView)
        addSubview(titleLabel)
        addSubview(toggleButton)
        addSubview(bubbleView)

        cmdBox.addSubview(cmdTextView)
        bubbleView.addSubview(cmdBox)

        if let detail = detailLine {
            let lbl = DetailTextFactory.label(detail, font: .systemFont(ofSize: 11),
                                              color: NSColor.white.withAlphaComponent(0.55), maxLines: 2)
            bubbleView.addSubview(lbl)
            detailLabel = lbl
        }

        bubbleView.addSubview(dashLine)
        kbdLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        kbdLabel.textColor = NSColor.white.withAlphaComponent(0.35)
        kbdLabel.configureSingleLine()
        bubbleView.addSubview(kbdLabel)
        bubbleView.addSubview(decisionButtons)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    func measureHeight(width: CGFloat) -> CGFloat {
        let w = max(160, width)
        let cardW = w - 20 // 10pt outer padding
        let innerW = max(60, cardW - 24)
        let cmdInnerW = max(40, innerW - 9 - 22) // right 9, left 9 + 13
        let cmdH = cmdTextView.measureHeight(width: cmdInnerW) + 18
        var bubbleH: CGFloat = 12 + cmdH
        if let d = detailLabel {
            bubbleH += 8 + DetailTextFactory.measure(d, width: innerW)
        }
        let footerH = decisionButtons.intrinsicContentSize.height
        bubbleH += 8 + 1 + 8 + footerH + 12
        return ceil(10 + Self.headerHeight + 9 + bubbleH + 10)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 20 else { return }
        let pad: CGFloat = 10
        let cardW = w - pad * 2
        let innerW = max(60, cardW - 24)

        spriteView.frame = NSRect(x: pad + 2, y: pad, width: 20, height: 20)
        toggleButton.frame = NSRect(x: w - pad - 2 - 18, y: pad + 1, width: 18, height: 18)
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: pad + 30, y: pad + floor((Self.headerHeight - th) / 2),
                                  width: max(1, toggleButton.frame.minX - 6 - (pad + 30)), height: th)

        let bubbleY = pad + Self.headerHeight + 9
        var by: CGFloat = 12
        let cmdInnerW = max(40, innerW - 9 - 22)
        let cmdTextH = cmdTextView.measureHeight(width: cmdInnerW)
        let cmdBoxH = cmdTextH + 18
        cmdBox.frame = NSRect(x: 12, y: by, width: innerW, height: cmdBoxH)
        cmdTextView.frame = NSRect(x: 22, y: 9, width: cmdInnerW, height: cmdTextH)
        by += cmdBoxH

        if let d = detailLabel {
            by += 8
            let dh = DetailTextFactory.measure(d, width: innerW)
            d.frame = NSRect(x: 12, y: by, width: innerW, height: dh)
            by += dh
        }

        by += 8
        dashLine.frame = NSRect(x: 12, y: by, width: innerW, height: 1)
        by += 1 + 8

        let bs = decisionButtons.intrinsicContentSize
        decisionButtons.frame = NSRect(x: cardW - 12 - bs.width, y: by, width: bs.width, height: bs.height)
        let kh = kbdLabel.fittedHeight
        kbdLabel.frame = NSRect(x: 12, y: by + floor((bs.height - kh) / 2),
                                width: max(0, decisionButtons.frame.minX - 8 - 12), height: kh)
        by += bs.height + 12
        bubbleView.frame = NSRect(x: pad, y: bubbleY, width: cardW, height: by)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 1, bounds.height > 1 else { return }
        let path = CGPath.pixelWindow(in: bounds.insetBy(dx: 0.5, dy: 0.5), step: 4, stairs: 2)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 12,
                      color: NSColor.black.withAlphaComponent(0.6).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.addPath(path)
        ctx.setStrokeColor(PixelCardNSInk.panelEdge.cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
    }
}

private final class ApprovalCommandBoxNSView: FlippedNSView {
    private let rail = PixelDashRailNSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        addSubview(rail)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        rail.frame = NSRect(x: 9, y: 9, width: 3, height: max(0, bounds.height - 18))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 1, bounds.height > 1 else { return }
        let path = CGPath.pixelWindow(in: bounds.insetBy(dx: 0.5, dy: 0.5), step: 3, stairs: 1)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.04).cgColor)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(PixelCardNSInk.border.cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
    }
}

/// 每张问答卡独立保留草稿，切换预设选项时保留自定义文本。
struct UserInputDraft {
    static let customOption = "\u{E010}custom"
    var selections: [String: String] = [:]
    var texts: [String: String] = [:]

    func isCustom(_ question: UserInputQuestion) -> Bool {
        selections[question.id] == Self.customOption
    }

    private func answer(_ question: UserInputQuestion) -> String? {
        if let selected = selections[question.id], selected != Self.customOption { return selected }
        let text = (texts[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    func answered(_ question: UserInputQuestion) -> Bool {
        answer(question) != nil
    }

    func answers(for questions: [UserInputQuestion]) -> [String: [String]]? {
        var result: [String: [String]] = [:]
        for question in questions {
            guard let value = answer(question) else { return nil }
            result[question.id] = [value]
        }
        return result
    }
}

/// 岛上问答卡纯 AppKit 实现：全部题目纵向滚动（上限 160pt），末位固定「其他」自定义输入。
@MainActor
final class UserInputBannerNSView: FlippedNSView {
    let request: UserInputRequest
    let title: String
    var onMinimize: (() -> Void)?
    var onSubmit: ([String: [String]]) -> Void
    var onHeightInvalidated: (() -> Void)?

    private static let headerHeight: CGFloat = 20
    private static let maxScrollHeight: CGFloat = 160

    private var draft = UserInputDraft()

    private let spriteView = PixelSpriteStaticNSView(tint: WaiNSInk.standby, size: 20)
    private let titleLabel = NSTextField(labelWithString: "")
    private var toggleButton: PixelCardToggleButtonNSView?
    private let bubbleView = PixelSpeechBubbleNSView()
    private let scrollView = NSScrollView()
    private let docView = FlippedNSView()
    private let dashLine = PixelDashLineNSView()
    private let kbdLabel = NSTextField(labelWithString: "⌘⏎ 提交")
    private let submitButton = PixelCardButtonNSView(
        title: "提交",
        style: .solid(color: WaiNSInk.standby, textColor: NSColor.black.withAlphaComponent(0.85)),
        font: .systemFont(ofSize: 12, weight: .semibold),
        horizontalPadding: 16, verticalPadding: 5
    )

    private struct QuestionViews {
        let question: UserInputQuestion
        let dot: NSView
        let header: NSTextField
        let body: NSTextField?
        var options: [AskOptionRowNSView]
        var input: PixelInputNSView?
    }
    private var qViews: [QuestionViews] = []

    init(request: UserInputRequest,
         title: String = "WAI 想了解一些信息",
         onMinimize: (() -> Void)? = nil,
         onSubmit: @escaping ([String: [String]]) -> Void) {
        self.request = request
        self.title = title
        self.onMinimize = onMinimize
        self.onSubmit = onSubmit
        super.init(frame: .zero)
        clipsToBounds = false

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        addSubview(spriteView)
        addSubview(titleLabel)
        if let onMinimize {
            let toggle = PixelCardToggleButtonNSView(up: false, help: "收起卡片，看上下文", action: onMinimize)
            addSubview(toggle)
            toggleButton = toggle
        }
        addSubview(bubbleView)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.documentView = docView
        bubbleView.addSubview(scrollView)

        bubbleView.addSubview(dashLine)
        kbdLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        kbdLabel.textColor = NSColor.white.withAlphaComponent(0.35)
        kbdLabel.configureSingleLine()
        bubbleView.addSubview(kbdLabel)

        submitButton.action = { [weak self] in self?.submit() }
        bubbleView.addSubview(submitButton)

        rebuildQuestions()
        syncSubmitEnabled()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor else { return super.performKeyEquivalent(with: event) }
        if let tv = window?.firstResponder as? NSTextView, tv.hasMarkedText() {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command, (event.keyCode == 36 || event.keyCode == 76), allAnswered {
            submit()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private var allAnswered: Bool { request.questions.allSatisfy(draft.answered) }

    private func rebuildQuestions() {
        docView.subviews.forEach { $0.removeFromSuperview() }
        qViews.removeAll()

        for q in request.questions {
            let dot = FlippedNSView()
            dot.wantsLayer = true
            dot.layer?.backgroundColor = WaiNSInk.standby.cgColor
            docView.addSubview(dot)

            let header = DetailTextFactory.label(
                q.header.isEmpty ? q.question : q.header,
                font: .systemFont(ofSize: 11, weight: .semibold),
                color: PixelCardNSInk.label
            )
            docView.addSubview(header)

            let body: NSTextField? = q.header.isEmpty ? nil : DetailTextFactory.label(
                q.question, font: .systemFont(ofSize: 12), color: NSColor.white.withAlphaComponent(0.85)
            )
            if let body { docView.addSubview(body) }

            var opts: [AskOptionRowNSView] = []
            var input: PixelInputNSView?

            if q.options.isEmpty || q.isSecret {
                let f = makeInput(for: q, placeholder: "输入…")
                docView.addSubview(f)
                input = f
            } else {
                for opt in q.options {
                    let row = AskOptionRowNSView(label: opt.label, description: opt.description,
                                                 picked: draft.selections[q.id] == opt.label) { [weak self] in
                        self?.pick(q, opt.label)
                    }
                    docView.addSubview(row)
                    opts.append(row)
                }
                let custom = AskOptionRowNSView(label: "其他（自定义回答）",
                                                description: "预设都不合适时，自己写一句",
                                                picked: draft.isCustom(q)) { [weak self] in
                    self?.pick(q, UserInputDraft.customOption)
                }
                docView.addSubview(custom)
                opts.append(custom)
                if draft.isCustom(q) {
                    let f = makeInput(for: q, placeholder: "写下你的回答…")
                    docView.addSubview(f)
                    input = f
                }
            }

            qViews.append(QuestionViews(question: q, dot: dot, header: header, body: body,
                                        options: opts, input: input))
        }
        needsLayout = true
    }

    private func makeInput(for q: UserInputQuestion, placeholder: String) -> PixelInputNSView {
        let f = PixelInputNSView(placeholder: placeholder, secret: q.isSecret, initialText: draft.texts[q.id] ?? "")
        f.onChange = { [weak self] val in
            self?.draft.texts[q.id] = val
            self?.syncSubmitEnabled()
        }
        f.onCommandReturn = { [weak self] in self?.submit() }
        return f
    }

    private func pick(_ q: UserInputQuestion, _ value: String) {
        let wasCustom = draft.isCustom(q)
        draft.selections[q.id] = value
        let nowCustom = draft.isCustom(q)
        if wasCustom != nowCustom {
            rebuildQuestions()
            onHeightInvalidated?()
        } else if let idx = qViews.firstIndex(where: { $0.question.id == q.id }) {
            for (oi, row) in qViews[idx].options.enumerated() {
                if oi < q.options.count {
                    row.picked = (value == q.options[oi].label)
                } else {
                    row.picked = nowCustom
                }
            }
        }
        syncSubmitEnabled()
    }

    private func syncSubmitEnabled() {
        submitButton.isEnabled = allAnswered
    }

    private func submit() {
        guard let answers = draft.answers(for: request.questions) else { return }
        onSubmit(answers)
    }

    private func layoutOrMeasureQuestions(width: CGFloat, apply: Bool) -> CGFloat {
        let w = max(40, width)
        var y: CGFloat = 2
        for (qi, qv) in qViews.enumerated() {
            if qi > 0 { y += 12 }
            let hh = max(14, DetailTextFactory.measure(qv.header, width: max(1, w - 10)))
            if apply {
                qv.dot.frame = NSRect(x: 0, y: y + floor((min(hh, 14) - 4) / 2), width: 4, height: 4)
                qv.header.frame = NSRect(x: 10, y: y, width: max(1, w - 10), height: hh)
            }
            y += hh
            if let body = qv.body {
                y += 5
                let bh = DetailTextFactory.measure(body, width: w)
                if apply { body.frame = NSRect(x: 0, y: y, width: w, height: bh) }
                y += bh
            }
            y += 5
            if !qv.options.isEmpty {
                for (oi, row) in qv.options.enumerated() {
                    if oi > 0 { y += 4 }
                    let rh = row.measureHeight(width: w)
                    if apply { row.frame = NSRect(x: 0, y: y, width: w, height: rh) }
                    y += rh
                }
                if let input = qv.input {
                    y += 4
                    if apply { input.frame = NSRect(x: 0, y: y, width: w, height: 32) }
                    y += 32
                }
            } else if let input = qv.input {
                if apply { input.frame = NSRect(x: 0, y: y, width: w, height: 32) }
                y += 32
            }
        }
        return ceil(y + 2)
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        let w = max(160, width)
        let innerW = max(60, w - 24)
        let qH = min(layoutOrMeasureQuestions(width: innerW, apply: false), Self.maxScrollHeight)
        let footerH = submitButton.intrinsicContentSize.height
        return ceil(Self.headerHeight + 9 + 12 + qH + 8 + 1 + 8 + footerH + 12)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 1 else { return }

        spriteView.frame = NSRect(x: 2, y: 0, width: 20, height: 20)
        let rightSpace: CGFloat = toggleButton != nil ? 26 : 2
        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: 30, y: floor((Self.headerHeight - th) / 2),
                                  width: max(1, w - 30 - rightSpace), height: th)
        toggleButton?.frame = NSRect(x: w - 20, y: 1, width: 18, height: 18)

        let bubbleY = Self.headerHeight + 9
        let innerW = max(60, w - 24)
        let totalQH = layoutOrMeasureQuestions(width: innerW, apply: true)
        let visibleQH = min(totalQH, Self.maxScrollHeight)

        var by: CGFloat = 12
        scrollView.frame = NSRect(x: 12, y: by, width: innerW, height: visibleQH)
        docView.frame = NSRect(x: 0, y: 0, width: innerW, height: totalQH)
        by += visibleQH + 8

        dashLine.frame = NSRect(x: 12, y: by, width: innerW, height: 1)
        by += 1 + 8

        let ss = submitButton.intrinsicContentSize
        submitButton.frame = NSRect(x: w - 12 - ss.width, y: by, width: ss.width, height: ss.height)
        let kh = kbdLabel.fittedHeight
        kbdLabel.frame = NSRect(x: 12, y: by + floor((ss.height - kh) / 2),
                                width: max(0, submitButton.frame.minX - 8 - 12), height: kh)
        by += ss.height + 12
        bubbleView.frame = NSRect(x: 0, y: bubbleY, width: w, height: by)
    }
}

// MARK: - 灵动岛薄包装（保持调用签名不变，底层复用纯 AppKit 视图）

struct CardDecisionButtons: View {
    var compact = true
    let onDeny: () -> Void
    let onAllow: () -> Void

    var body: some View {
        CardDecisionButtonsRepresentable(compact: compact, onDeny: onDeny, onAllow: onAllow)
    }
}

private struct CardDecisionButtonsRepresentable: NSViewRepresentable {
    let compact: Bool
    let onDeny: () -> Void
    let onAllow: () -> Void

    func makeNSView(context: Context) -> CardDecisionButtonsNSView {
        CardDecisionButtonsNSView(compact: compact, onDeny: onDeny, onAllow: onAllow)
    }

    func updateNSView(_ nsView: CardDecisionButtonsNSView, context: Context) {
        nsView.onDeny = onDeny
        nsView.onAllow = onAllow
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CardDecisionButtonsNSView, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

struct MinimizedCardBar<Actions: View>: View {
    let tint: Color
    let title: String
    let summary: String
    let onExpand: () -> Void
    private let actionsBuilder: () -> Actions

    init(tint: Color, title: String, summary: String,
         onExpand: @escaping () -> Void,
         @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }) {
        self.tint = tint
        self.title = title
        self.summary = summary
        self.onExpand = onExpand
        self.actionsBuilder = actions
    }

    var body: some View {
        let decision: (onDeny: () -> Void, onAllow: () -> Void)? = {
            if let btns = actionsBuilder() as? CardDecisionButtons {
                return (btns.onDeny, btns.onAllow)
            }
            return nil
        }()
        MinimizedCardBarRepresentable(tint: NSColor(tint), title: title, summary: summary,
                                      onExpand: onExpand, decisionActions: decision)
    }
}

private struct MinimizedCardBarRepresentable: NSViewRepresentable {
    let tint: NSColor
    let title: String
    let summary: String
    let onExpand: () -> Void
    let decisionActions: (onDeny: () -> Void, onAllow: () -> Void)?

    func makeNSView(context: Context) -> MinimizedCardBarNSView {
        MinimizedCardBarNSView(tint: tint, title: title, summary: summary,
                               onExpand: onExpand, decisionActions: decisionActions)
    }

    func updateNSView(_ nsView: MinimizedCardBarNSView, context: Context) {
        nsView.onExpand = onExpand
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MinimizedCardBarNSView, context: Context) -> CGSize? {
        let w = proposal.width ?? 420
        return CGSize(width: w, height: nsView.measureHeight(width: w))
    }
}

struct ApprovalBanner: View {
    let request: ApprovalRequest
    @ObservedObject var vm: SurfaceState

    static func title(for request: ApprovalRequest) -> String {
        if case .email(let mail)? = request.preview {
            return mail.isDraft ? "WAI 想存一份邮件草稿" : "WAI 想发一封邮件"
        }
        return switch request.kind {
        case .command:     "WAI 想执行"
        case .fileChange:  "WAI 想改文件"
        case .permissions: "WAI 想要额外权限"
        case .mcp where request.subject == "browser_click": "WAI 想打开文件选择器"
        case .mcp where request.subject == "browser_upload": "WAI 想向网页提供文件"
        case .mcp:         request.subject.map { "WAI 想调用 \($0)" } ?? "WAI 想调用工具"
        }
    }

    var body: some View {
        ApprovalBannerRepresentable(
            request: request,
            onMinimize: { vm.approvalMinimized = true },
            onDeny: { vm.resolveApproval(approve: false) },
            onAllow: { vm.resolveApproval(approve: true) }
        )
    }
}

private struct ApprovalBannerRepresentable: NSViewRepresentable {
    let request: ApprovalRequest
    let onMinimize: () -> Void
    let onDeny: () -> Void
    let onAllow: () -> Void

    func makeNSView(context: Context) -> ApprovalBannerNSView {
        ApprovalBannerNSView(request: request, onMinimize: onMinimize, onDeny: onDeny, onAllow: onAllow)
    }

    func updateNSView(_ nsView: ApprovalBannerNSView, context: Context) {
        nsView.onMinimize = onMinimize
        nsView.onDeny = onDeny
        nsView.onAllow = onAllow
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ApprovalBannerNSView, context: Context) -> CGSize? {
        let w = proposal.width ?? 420
        return CGSize(width: w, height: nsView.measureHeight(width: w))
    }
}

struct UserInputBanner: View {
    let request: UserInputRequest
    var title: String = "WAI 想了解一些信息"
    var onMinimize: (() -> Void)? = nil
    let onSubmit: ([String: [String]]) -> Void

    var body: some View {
        UserInputBannerRepresentable(request: request, title: title, onMinimize: onMinimize, onSubmit: onSubmit)
    }
}

private struct UserInputBannerRepresentable: NSViewRepresentable {
    let request: UserInputRequest
    let title: String
    let onMinimize: (() -> Void)?
    let onSubmit: ([String: [String]]) -> Void

    func makeNSView(context: Context) -> UserInputBannerNSView {
        let v = UserInputBannerNSView(request: request, title: title, onMinimize: onMinimize, onSubmit: onSubmit)
        v.onHeightInvalidated = { [weak v] in v?.invalidateIntrinsicContentSize() }
        return v
    }

    func updateNSView(_ nsView: UserInputBannerNSView, context: Context) {
        nsView.onMinimize = onMinimize
        nsView.onSubmit = onSubmit
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: UserInputBannerNSView, context: Context) -> CGSize? {
        let w = proposal.width ?? 420
        return CGSize(width: w, height: nsView.measureHeight(width: w))
    }
}
