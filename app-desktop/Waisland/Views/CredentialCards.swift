import AppKit
import SwiftUI

/// 凭证卡纯 AppKit 实现：取用卡与保存卡共用精灵报讯气泡，支持主窗口与灵动岛两种密度。
@MainActor
final class CredentialCardNSView: FlippedNSView, SessionPendingCardView {
    enum Style { case desktop, island }

    /// 离屏快照用：不读本机存储，候选直接取这里。
    static var previewCandidates: [Credential]?

    let prompt: CredentialPrompt
    let style: Style
    let customTitle: String?
    var onMinimize: (() -> Void)?
    var onAnswer: ([String: [String]]) -> Void
    var onHeightInvalidated: (() -> Void)?

    private static let headerHeight: CGFloat = 20
    private static let islandMiddleHeight: CGFloat = 112

    private var candidates: [Credential] = []
    private var selected: UUID?
    private var writingNew = false
    private var newDraft = CredentialDraft()
    private var storeNew = true
    private var picked: Set<CredentialField> = []
    private var edited = CredentialDraft()

    private var isRequest: Bool { prompt.kind == .request }
    private var tint: NSColor { isRequest ? WaiNSInk.waiting : WaiNSInk.standby }
    private var heading: String { customTitle ?? prompt.title }
    private var compact: Bool { style == .island }
    private var bodySize: CGFloat { compact ? 12 : 13 }

    // 顶栏
    private let spriteView: PixelSpriteStaticNSView
    private let titleLabel = NSTextField(labelWithString: "")
    private var toggleButton: PixelCardToggleButtonNSView?

    // 气泡与静态区
    private let bubbleView = PixelSpeechBubbleNSView()
    private let purposeLabel: NSTextField

    // 中段（岛内包在滚动容器内，桌面直铺）
    private var islandScrollView: NSScrollView?
    private let middleView = FlippedNSView()

    // 候选与表单动态子树
    private var candidateScrollView: NSScrollView?
    private var candidateDocView: FlippedNSView?
    private var candidateRows: [CredentialCandidateRowNSView] = []
    private var switchModeButton: CredentialLinkButtonNSView?
    private var sepLine: NSView?
    private var handoverLabel: NSTextField?
    private var lastHandoverText: String?
    private var fieldCheckboxes: [CredentialCheckboxNSView] = []
    private var emptyHintLabel: NSTextField?
    private var formRows: [(label: NSTextField, input: BoxInputNSView)] = []
    private var storeCheckbox: CredentialCheckboxNSView?

    // 页脚
    private let kbdLabel = NSTextField(labelWithString: "")
    private let declineButton: PixelCardButtonNSView
    private let submitButton: PixelCardButtonNSView

    init(prompt: CredentialPrompt,
         style: Style = .desktop,
         title: String? = nil,
         onMinimize: (() -> Void)? = nil,
         onAnswer: @escaping ([String: [String]]) -> Void) {
        self.prompt = prompt
        self.style = style
        self.customTitle = title
        self.onMinimize = onMinimize
        self.onAnswer = onAnswer

        let tintColor = prompt.kind == .request ? WaiNSInk.waiting : WaiNSInk.standby
        let isCompact = style == .island
        let fontSize: CGFloat = isCompact ? 12 : 13

        self.spriteView = PixelSpriteStaticNSView(tint: tintColor, size: 20)
        self.purposeLabel = DetailTextFactory.label(
            prompt.purpose,
            font: .systemFont(ofSize: fontSize),
            color: NSColor.white.withAlphaComponent(0.64)
        )
        self.declineButton = PixelCardButtonNSView(
            title: prompt.kind == .request ? "拒绝" : "不存",
            style: .plain(restAlpha: 0.10, hoverAlpha: 0.16),
            font: .systemFont(ofSize: fontSize, weight: .semibold),
            horizontalPadding: isCompact ? 14 : 16,
            fixedHeight: isCompact ? 24 : 28
        )
        self.submitButton = PixelCardButtonNSView(
            title: prompt.kind == .request ? "提供" : "保存",
            style: .solid(color: tintColor, textColor: NSColor.black.withAlphaComponent(0.85)),
            font: .systemFont(ofSize: fontSize, weight: .semibold),
            horizontalPadding: isCompact ? 14 : 16,
            fixedHeight: isCompact ? 24 : 28
        )
        super.init(frame: .zero)
        clipsToBounds = false

        titleLabel.stringValue = heading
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
        bubbleView.addSubview(purposeLabel)

        if compact {
            let sv = NSScrollView()
            sv.drawsBackground = false
            sv.borderType = .noBorder
            sv.hasHorizontalScroller = false
            sv.hasVerticalScroller = false
            sv.autohidesScrollers = true
            sv.scrollerStyle = .overlay
            sv.documentView = middleView
            bubbleView.addSubview(sv)
            islandScrollView = sv
        } else {
            bubbleView.addSubview(middleView)
        }

        kbdLabel.stringValue = isRequest ? "⌘↩ 提供，⌘. 拒绝" : "⌘↩ 保存，⌘. 不存"
        kbdLabel.font = .monospacedSystemFont(ofSize: compact ? 10 : 11, weight: .regular)
        kbdLabel.textColor = NSColor.white.withAlphaComponent(0.35)
        kbdLabel.configureSingleLine()
        bubbleView.addSubview(kbdLabel)

        declineButton.action = { [weak self] in
            self?.onAnswer(CredentialDecision.decline.answers)
        }
        submitButton.action = { [weak self] in self?.submit() }
        bubbleView.addSubview(declineButton)
        bubbleView.addSubview(submitButton)

        loadInitialState()
        rebuildMiddle()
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
        if mods == .command {
            if event.keyCode == 36 || event.keyCode == 76 {
                if canSubmit { submit(); return true }
            } else if event.charactersIgnoringModifiers == "." {
                onAnswer(CredentialDecision.decline.answers)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - 业务状态

    private var selectedCredential: Credential? { candidates.first { $0.id == selected } }

    private var newFormFields: [CredentialField] {
        prompt.fields.isEmpty ? CredentialField.allCases
            : CredentialField.allCases.filter { $0 == .url || prompt.fields.contains($0) }
    }

    private var saveFields: [CredentialField] {
        let filled = (prompt.draft ?? CredentialDraft()).filledFields
        let listed = CredentialField.allCases.filter { filled.contains($0) || prompt.fields.contains($0) }
        return listed.isEmpty ? CredentialField.allCases : listed
    }

    private var pickedFields: [CredentialField] {
        let available = selectedCredential?.filledFields ?? []
        return CredentialField.allCases.filter { picked.contains($0) && available.contains($0) }
    }

    private var newFields: [CredentialField] { newFormFields.filter(newDraft.filledFields.contains) }

    private var canSubmit: Bool {
        if !isRequest { return !edited.filledFields.isEmpty }
        if writingNew { return newFields.contains { prompt.fields.isEmpty || prompt.fields.contains($0) } }
        return selected != nil && !pickedFields.isEmpty
    }

    private func loadInitialState() {
        if let draft = prompt.draft { edited = draft }
        guard isRequest else { return }
        if let site = prompt.site?.trimmingCharacters(in: .whitespaces), CredentialStore.host(of: site) != nil {
            newDraft.url = site.contains("://") ? site : "https://\(site)"
        }
        let source = Self.previewCandidates ?? CredentialCard.previewCandidates ?? CredentialStore.load()
        candidates = CredentialStore.ranked(source, site: prompt.site)
        if let id = prompt.preselect, let c = candidates.first(where: { $0.id == id }) {
            select(c)
        } else if let first = candidates.first, CredentialStore.matchScore(first, site: prompt.site) >= 2 {
            select(first)
        }
        if candidates.isEmpty { writingNew = true }
    }

    private func select(_ c: Credential) {
        selected = c.id
        picked = Set(prompt.defaultFields(filled: c.filledFields))
    }

    private func submit() {
        guard canSubmit else { return }
        let decision: CredentialDecision
        if !isRequest {
            decision = .save(edited)
        } else if writingNew {
            decision = .provideNew(newDraft, fields: newFields, store: storeNew)
        } else if let id = selected {
            decision = .provide(id: id, fields: pickedFields)
        } else {
            return
        }
        onAnswer(decision.answers)
    }

    private func syncSubmitEnabled() {
        submitButton.isEnabled = canSubmit
    }

    // MARK: - 重建中段视图

    private func rebuildMiddle() {
        middleView.subviews.forEach { $0.removeFromSuperview() }
        candidateScrollView = nil
        candidateDocView = nil
        candidateRows.removeAll()
        switchModeButton = nil
        sepLine = nil
        handoverLabel = nil
        lastHandoverText = nil
        fieldCheckboxes.removeAll()
        emptyHintLabel = nil
        formRows.removeAll()
        storeCheckbox = nil

        if isRequest {
            if writingNew {
                buildNewForm()
            } else {
                buildCandidatePicker()
            }
        } else {
            buildSaveForm()
        }

        syncSubmitEnabled()
        needsLayout = true
        onHeightInvalidated?()
    }

    private func buildCandidatePicker() {
        let hostView: NSView
        if candidates.count > 4 && !compact {
            let sv = NSScrollView()
            sv.drawsBackground = false
            sv.borderType = .noBorder
            sv.hasHorizontalScroller = false
            sv.hasVerticalScroller = false
            sv.autohidesScrollers = true
            let doc = FlippedNSView()
            sv.documentView = doc
            middleView.addSubview(sv)
            candidateScrollView = sv
            candidateDocView = doc
            hostView = doc
        } else {
            hostView = middleView
        }

        for c in candidates {
            let row = CredentialCandidateRowNSView(
                credential: c,
                subtitle: Self.subtitle(c),
                matched: CredentialStore.matchScore(c, site: prompt.site) >= 2,
                selected: selected == c.id,
                tint: tint,
                compact: compact
            ) { [weak self] in
                guard let self, self.selected != c.id else { return }
                self.select(c)
                self.updateCandidateSelection()
            }
            hostView.addSubview(row)
            candidateRows.append(row)
        }

        let btn = CredentialLinkButtonNSView(title: "都不对，现在填一条", symbol: "plus",
                                             fontSize: bodySize - 0.5) { [weak self] in
            guard let self else { return }
            self.writingNew = true
            self.rebuildMiddle()
        }
        middleView.addSubview(btn)
        switchModeButton = btn

        let sep = NSView()
        sep.wantsLayer = true
        sep.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        middleView.addSubview(sep)
        sepLine = sep

        rebuildSelectedCredentialDetails()
    }

    private func updateCandidateSelection() {
        for row in candidateRows {
            row.isSelected = (row.credentialID == selected)
        }
        rebuildSelectedCredentialDetails()
        syncSubmitEnabled()
        needsLayout = true
        onHeightInvalidated?()
    }

    private func rebuildSelectedCredentialDetails() {
        fieldCheckboxes.forEach { $0.removeFromSuperview() }
        fieldCheckboxes.removeAll()

        guard let c = selectedCredential else {
            handoverLabel?.removeFromSuperview()
            handoverLabel = nil
            lastHandoverText = nil
            return
        }

        let noteText = CredentialCard.handoverNote(hosts: [c.host, CredentialStore.host(of: c.baseURL) ?? ""])
        if let note = handoverLabel {
            if lastHandoverText != noteText {
                lastHandoverText = noteText
                DetailTextFactory.applyAttributed(to: note, text: noteText,
                                                  font: .systemFont(ofSize: 11.5),
                                                  color: NSColor.white.withAlphaComponent(0.5))
            }
        } else {
            let note = DetailTextFactory.label(
                noteText,
                font: .systemFont(ofSize: 11.5),
                color: NSColor.white.withAlphaComponent(0.5)
            )
            middleView.addSubview(note)
            handoverLabel = note
            lastHandoverText = noteText
        }

        let filled = c.filledFields
        for field in prompt.offeredFields(filled: filled) {
            let avail = filled.contains(field)
            let cb = CredentialCheckboxNSView(
                title: avail ? field.label : "\(field.label)（没存）",
                checked: avail && picked.contains(field),
                enabled: avail,
                tint: tint,
                fontSize: bodySize - 0.5
            ) { [weak self] on in
                guard let self else { return }
                if on { self.picked.insert(field) } else { self.picked.remove(field) }
                self.syncSubmitEnabled()
            }
            middleView.addSubview(cb)
            fieldCheckboxes.append(cb)
        }
    }

    private func buildNewForm() {
        if candidates.isEmpty {
            let hint = DetailTextFactory.label(
                "凭证存储里还没有存，可以现在填一条。",
                font: .systemFont(ofSize: bodySize - 1),
                color: NSColor.white.withAlphaComponent(0.5)
            )
            middleView.addSubview(hint)
            emptyHintLabel = hint
        }

        addFormRow(label: "名称", value: newDraft.name, prompt: "例如 GitHub", secret: false, monospaced: false) {
            [weak self] val in
            self?.newDraft.name = val
            self?.syncSubmitEnabled()
        }
        for field in newFormFields {
            addFormRow(label: field.label, value: value(for: field, in: newDraft), prompt: "",
                       secret: field.isSecret, monospaced: field == .baseURL) { [weak self] val in
                guard let self else { return }
                self.setValue(val, for: field, in: &self.newDraft)
                if field == .url || field == .baseURL {
                    self.refreshNewHandoverNote()
                }
                self.syncSubmitEnabled()
            }
        }

        let cb = CredentialCheckboxNSView(title: "同时存进凭证存储", checked: storeNew, enabled: true,
                                          tint: tint, fontSize: bodySize - 0.5,
                                          textAlpha: 0.8) { [weak self] on in
            self?.storeNew = on
        }
        middleView.addSubview(cb)
        storeCheckbox = cb

        let initialNote = CredentialCard.handoverNote(hosts: [CredentialStore.host(of: newDraft.url) ?? "",
                                                              CredentialStore.host(of: newDraft.baseURL) ?? ""])
        let note = DetailTextFactory.label(
            initialNote,
            font: .systemFont(ofSize: 11.5),
            color: NSColor.white.withAlphaComponent(0.5)
        )
        middleView.addSubview(note)
        handoverLabel = note
        lastHandoverText = initialNote

        if !candidates.isEmpty {
            let btn = CredentialLinkButtonNSView(title: "从已存的里挑", symbol: "list.bullet",
                                                 fontSize: bodySize - 0.5) { [weak self] in
                guard let self else { return }
                self.writingNew = false
                self.rebuildMiddle()
            }
            middleView.addSubview(btn)
            switchModeButton = btn
        }
    }

    private func buildSaveForm() {
        addFormRow(label: "名称", value: edited.name, prompt: "例如 GitHub", secret: false, monospaced: false) {
            [weak self] val in
            self?.edited.name = val
            self?.syncSubmitEnabled()
        }
        for field in saveFields {
            addFormRow(label: field.label, value: value(for: field, in: edited),
                       prompt: "请填写\(field.label)", secret: field.isSecret,
                       monospaced: field == .baseURL) { [weak self] val in
                guard let self else { return }
                self.setValue(val, for: field, in: &self.edited)
                self.syncSubmitEnabled()
            }
        }
        addFormRow(label: "备注", value: edited.note, prompt: "这条凭证的用途", secret: false, monospaced: false) {
            [weak self] val in
            self?.edited.note = val
            self?.syncSubmitEnabled()
        }
    }

    private func addFormRow(label: String, value: String, prompt: String, secret: Bool, monospaced: Bool,
                            onChange: @escaping (String) -> Void) {
        let lbl = NSTextField(labelWithString: label)
        lbl.font = .systemFont(ofSize: bodySize - 0.5)
        lbl.textColor = NSColor.white.withAlphaComponent(0.6)
        lbl.configureSingleLine(truncation: .byTruncatingTail)
        let input = BoxInputNSView(text: value, prompt: prompt, secret: secret, monospaced: monospaced)
        input.onChange = onChange
        middleView.addSubview(lbl)
        middleView.addSubview(input)
        formRows.append((lbl, input))
    }

    private func refreshNewHandoverNote() {
        guard let note = handoverLabel else { return }
        let text = CredentialCard.handoverNote(hosts: [
            CredentialStore.host(of: newDraft.url) ?? "",
            CredentialStore.host(of: newDraft.baseURL) ?? "",
        ])
        guard text != lastHandoverText else { return }
        lastHandoverText = text
        DetailTextFactory.applyAttributed(to: note, text: text,
                                          font: .systemFont(ofSize: 11.5),
                                          color: NSColor.white.withAlphaComponent(0.5))
        needsLayout = true
        onHeightInvalidated?()
    }

    private func value(for field: CredentialField, in draft: CredentialDraft) -> String {
        switch field {
        case .url: return draft.url
        case .account: return draft.account
        case .password: return draft.password
        case .baseURL: return draft.baseURL
        case .key: return draft.key
        }
    }

    private func setValue(_ val: String, for field: CredentialField, in draft: inout CredentialDraft) {
        switch field {
        case .url: draft.url = val
        case .account: draft.account = val
        case .password: draft.password = val
        case .baseURL: draft.baseURL = val
        case .key: draft.key = val
        }
    }

    private static func subtitle(_ c: Credential) -> String {
        switch (c.host.isEmpty, c.account.isEmpty) {
        case (false, false): return "\(c.host)，账号 \(c.account)"
        case (false, true): return c.host
        case (true, false): return "账号 \(c.account)"
        case (true, true): return "没填网址"
        }
    }

    // MARK: - 量高与布局

    private func layoutOrMeasureMiddle(width: CGFloat, apply: Bool) -> CGFloat {
        let w = max(40, width)
        var y: CGFloat = compact ? 2 : 0

        if isRequest && !writingNew {
            let rowH: CGFloat = compact ? 42 : 48
            if let sv = candidateScrollView, let doc = candidateDocView {
                let listH: CGFloat = 4 * 50
                let totalDocH = CGFloat(candidateRows.count) * rowH + max(0, CGFloat(candidateRows.count - 1)) * 6
                if apply {
                    sv.frame = NSRect(x: 0, y: y, width: w, height: listH)
                    doc.frame = NSRect(x: 0, y: 0, width: w, height: totalDocH)
                    for (i, row) in candidateRows.enumerated() {
                        row.frame = NSRect(x: 0, y: CGFloat(i) * (rowH + 6), width: w, height: rowH)
                    }
                }
                y += listH
            } else {
                for (i, row) in candidateRows.enumerated() {
                    if i > 0 { y += 6 }
                    if apply { row.frame = NSRect(x: 0, y: y, width: w, height: rowH) }
                    y += rowH
                }
            }

            if let btn = switchModeButton {
                if !candidateRows.isEmpty { y += 10 }
                let s = btn.intrinsicContentSize
                if apply { btn.frame = NSRect(x: 0, y: y, width: min(w, s.width), height: s.height) }
                y += s.height
            }

            if let sep = sepLine {
                y += 10
                if apply { sep.frame = NSRect(x: 0, y: y, width: w, height: 1) }
                y += 1
            }

            if let note = handoverLabel {
                y += 10
                let nh = DetailTextFactory.measure(note, width: w)
                if apply { note.frame = NSRect(x: 0, y: y, width: w, height: nh) }
                y += nh

                if !fieldCheckboxes.isEmpty {
                    y += 7
                    var cx: CGFloat = 0
                    var lineH: CGFloat = 0
                    for cb in fieldCheckboxes {
                        let s = cb.intrinsicContentSize
                        if cx > 0 && cx + s.width > w {
                            cx = 0
                            y += lineH + 6
                            lineH = 0
                        }
                        if apply { cb.frame = NSRect(x: cx, y: y, width: min(w, s.width), height: s.height) }
                        cx += s.width + 14
                        lineH = max(lineH, s.height)
                    }
                    y += lineH
                }
            }
        } else {
            if let hint = emptyHintLabel {
                let hh = DetailTextFactory.measure(hint, width: w)
                if apply { hint.frame = NSRect(x: 0, y: y, width: w, height: hh) }
                y += hh + 10
            }

            for (idx, row) in formRows.enumerated() {
                if idx > 0 { y += 7 }
                let h = BoxInputNSView.defaultHeight
                if apply {
                    let lh = row.label.fittedHeight
                    row.label.frame = NSRect(x: 0, y: y + floor((h - lh) / 2), width: 62, height: lh)
                    row.input.frame = NSRect(x: 72, y: y, width: max(40, w - 72), height: h)
                }
                y += h
            }

            if let cb = storeCheckbox {
                y += 9
                let s = cb.intrinsicContentSize
                if apply { cb.frame = NSRect(x: 0, y: y, width: min(w, s.width), height: s.height) }
                y += s.height
            }

            if let note = handoverLabel {
                y += 7
                let nh = DetailTextFactory.measure(note, width: w)
                if apply { note.frame = NSRect(x: 0, y: y, width: w, height: nh) }
                y += nh
            }

            if let btn = switchModeButton {
                y += 10
                let s = btn.intrinsicContentSize
                if apply { btn.frame = NSRect(x: 0, y: y, width: min(w, s.width), height: s.height) }
                y += s.height
            }
        }

        if compact { y += 2 }
        return ceil(y)
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        let w = max(160, width)
        let innerW = max(60, w - 24)
        let purposeH = DetailTextFactory.measure(purposeLabel, width: innerW)
        let rawMiddleH = layoutOrMeasureMiddle(width: innerW, apply: false)
        let middleH = compact ? min(rawMiddleH, Self.islandMiddleHeight) : rawMiddleH
        let footerH: CGFloat = (compact ? 24 : 28) + 2
        let bubbleH = 12 + purposeH + 10 + middleH + 10 + footerH + 12
        return ceil(Self.headerHeight + 9 + bubbleH)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 1 else { return }

        // 1. 顶栏
        spriteView.frame = NSRect(x: 2, y: 0, width: 20, height: 20)
        let rightSpace: CGFloat = toggleButton != nil ? 26 : 2
        let titleH = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: 30, y: floor((Self.headerHeight - titleH) / 2),
                                  width: max(1, w - 30 - rightSpace), height: titleH)
        toggleButton?.frame = NSRect(x: w - 20, y: 1, width: 18, height: 18)

        // 2. 气泡主体
        let bubbleY = Self.headerHeight + 9
        let innerW = max(60, w - 24)
        var by: CGFloat = 12

        let purposeH = DetailTextFactory.measure(purposeLabel, width: innerW)
        purposeLabel.frame = NSRect(x: 12, y: by, width: innerW, height: purposeH)
        by += purposeH + 10

        let rawMiddleH = layoutOrMeasureMiddle(width: innerW, apply: true)
        if let sv = islandScrollView {
            let visibleH = min(rawMiddleH, Self.islandMiddleHeight)
            sv.frame = NSRect(x: 12, y: by, width: innerW, height: visibleH)
            middleView.frame = NSRect(x: 0, y: 0, width: innerW, height: rawMiddleH)
            by += visibleH + 10
        } else {
            middleView.frame = NSRect(x: 12, y: by, width: innerW, height: rawMiddleH)
            by += rawMiddleH + 10
        }

        // 3. 页脚
        by += 2
        let btnH: CGFloat = compact ? 24 : 28
        let submitS = submitButton.intrinsicContentSize
        let declineS = declineButton.intrinsicContentSize
        submitButton.frame = NSRect(x: w - 12 - submitS.width, y: by, width: submitS.width, height: btnH)
        declineButton.frame = NSRect(x: submitButton.frame.minX - 8 - declineS.width, y: by,
                                     width: declineS.width, height: btnH)
        let kh = kbdLabel.fittedHeight
        let kw = max(0, declineButton.frame.minX - 8 - 12)
        kbdLabel.frame = NSRect(x: 12, y: by + floor((btnH - kh) / 2), width: kw, height: kh)
        by += btnH + 12

        bubbleView.frame = NSRect(x: 0, y: bubbleY, width: w, height: by)
    }
}

// MARK: - 凭证卡子控件

@MainActor
private final class CredentialCandidateRowNSView: FlippedNSView {
    let credentialID: UUID
    var isSelected: Bool {
        didSet {
            guard isSelected != oldValue else { return }
            applySelectionStyle()
            needsDisplay = true
        }
    }
    private let tint: NSColor
    private let compact: Bool
    private let onTap: () -> Void

    private let radioIcon = NSImageView()
    private let avatarView = FlippedNSView()
    private let avatarLabel = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "")
    private let subLabel = NSTextField(labelWithString: "")
    private var matchLabel: NSTextField?

    init(credential: Credential, subtitle: String, matched: Bool, selected: Bool,
         tint: NSColor, compact: Bool, onTap: @escaping () -> Void) {
        self.credentialID = credential.id
        self.isSelected = selected
        self.tint = tint
        self.compact = compact
        self.onTap = onTap
        super.init(frame: .zero)
        clipsToBounds = true

        let bodySize: CGFloat = compact ? 12 : 13
        applySelectionStyle()
        addSubview(radioIcon)

        avatarView.wantsLayer = true
        avatarView.layer?.backgroundColor = PixelCardNSInk.avatar(for: credential.id).cgColor
        avatarView.layer?.cornerRadius = 6
        avatarView.layer?.cornerCurve = .continuous
        addSubview(avatarView)

        avatarLabel.stringValue = String(credential.displayName.prefix(1)).uppercased()
        avatarLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        avatarLabel.textColor = .white
        avatarLabel.alignment = .center
        avatarLabel.configureSingleLine()
        avatarView.addSubview(avatarLabel)

        nameLabel.stringValue = credential.displayName
        nameLabel.font = .systemFont(ofSize: bodySize, weight: .medium)
        nameLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        nameLabel.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(nameLabel)

        subLabel.stringValue = subtitle
        subLabel.font = .systemFont(ofSize: bodySize - 1.5)
        subLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        subLabel.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(subLabel)

        if matched {
            let m = NSTextField(labelWithString: "网址匹配")
            m.font = .systemFont(ofSize: 11)
            m.textColor = NSColor.white.withAlphaComponent(0.5)
            m.alignment = .right
            m.configureSingleLine()
            addSubview(m)
            matchLabel = m
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func applySelectionStyle() {
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        radioIcon.image = NSImage(systemSymbolName: isSelected ? "largecircle.fill.circle" : "circle",
                                  accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        radioIcon.contentTintColor = isSelected ? tint : NSColor.white.withAlphaComponent(0.4)
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        radioIcon.frame = NSRect(x: 10, y: floor((h - 14) / 2), width: 14, height: 14)
        avatarView.frame = NSRect(x: 10 + 14 + 9, y: floor((h - 22) / 2), width: 22, height: 22)
        let ah = avatarLabel.fittedHeight
        avatarLabel.frame = NSRect(x: 0, y: floor((22 - ah) / 2), width: 22, height: ah)

        let textX: CGFloat = avatarView.frame.maxX + 9
        let matchW: CGFloat = matchLabel.map { $0.fittedWidth + 6 } ?? 0
        let textW = max(20, bounds.width - textX - 10 - matchW)
        let nh = nameLabel.fittedHeight
        let sh = subLabel.fittedHeight
        let stackY = floor((h - (nh + 1 + sh)) / 2)
        nameLabel.frame = NSRect(x: textX, y: stackY, width: textW, height: nh)
        subLabel.frame = NSRect(x: textX, y: stackY + nh + 1, width: textW, height: sh)
        if let m = matchLabel {
            let mw = m.fittedWidth
            let mh = m.fittedHeight
            m.frame = NSRect(x: bounds.width - 10 - mw, y: floor((h - mh) / 2), width: mw, height: mh)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 1, bounds.height > 1 else { return }
        let path = CGPath.pixelWindow(in: bounds.insetBy(dx: 0.5, dy: 0.5), step: 3, stairs: 1)
        ctx.addPath(path)
        ctx.setFillColor((isSelected ? tint.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.04)).cgColor)
        ctx.fillPath()
        if isSelected {
            ctx.addPath(path)
            ctx.setStrokeColor(tint.withAlphaComponent(0.45).cgColor)
            ctx.setLineWidth(1)
            ctx.strokePath()
        }
    }
}

@MainActor
private final class CredentialCheckboxNSView: FlippedNSView {
    private var checked: Bool
    private let isEnabled: Bool
    private let tint: NSColor
    private let onToggle: (Bool) -> Void
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init(title: String, checked: Bool, enabled: Bool, tint: NSColor, fontSize: CGFloat,
         textAlpha: CGFloat = 0.88, onToggle: @escaping (Bool) -> Void) {
        self.checked = checked
        self.isEnabled = enabled
        self.tint = tint
        self.onToggle = onToggle
        super.init(frame: .zero)

        label.stringValue = title
        label.font = .systemFont(ofSize: fontSize)
        label.textColor = NSColor.white.withAlphaComponent(enabled ? textAlpha : 0.35)
        label.configureSingleLine()
        addSubview(icon)
        addSubview(label)
        updateIcon()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 14 + 5 + label.fittedWidth, height: max(16, label.fittedHeight))
    }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 0, y: floor((bounds.height - 14) / 2), width: 14, height: 14)
        let lh = label.fittedHeight
        label.frame = NSRect(x: 19, y: floor((bounds.height - lh) / 2),
                             width: max(0, bounds.width - 19), height: lh)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        checked.toggle()
        updateIcon()
        onToggle(checked)
    }

    private func updateIcon() {
        let on = isEnabled && checked
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        icon.image = NSImage(systemSymbolName: on ? "checkmark.square.fill" : "square",
                             accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        icon.contentTintColor = on ? tint : NSColor.white.withAlphaComponent(0.4)
    }
}

@MainActor
private final class CredentialLinkButtonNSView: FlippedNSView {
    private let onTap: () -> Void
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init(title: String, symbol: String, fontSize: CGFloat, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)

        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.62)
        addSubview(icon)

        label.stringValue = title
        label.font = .systemFont(ofSize: fontSize)
        label.textColor = NSColor.white.withAlphaComponent(0.62)
        label.configureSingleLine()
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 4 + 13 + 6 + label.fittedWidth + 4, height: max(18, label.fittedHeight + 2))
    }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 4, y: floor((bounds.height - 13) / 2), width: 13, height: 13)
        let lh = label.fittedHeight
        label.frame = NSRect(x: 23, y: floor((bounds.height - lh) / 2),
                             width: max(0, bounds.width - 27), height: lh)
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }
}

// MARK: - 灵动岛与快照薄包装（复用纯 AppKit CredentialCardNSView）

struct CredentialCard: View {
    typealias Style = CredentialCardNSView.Style

    static var previewCandidates: [Credential]? {
        get { CredentialCardNSView.previewCandidates }
        set { CredentialCardNSView.previewCandidates = newValue }
    }

    let prompt: CredentialPrompt
    var style: Style = .desktop
    var title: String?
    var onMinimize: (() -> Void)?
    let onAnswer: ([String: [String]]) -> Void

    static func handoverNote(hosts: [String]) -> String {
        let sites = hosts.filter { !$0.isEmpty }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        if sites.isEmpty {
            return "密码和 Key 只交给 WAI 占位符，用的时候在本机填进去。这条凭证没填网址，每次用到都会先问你。"
        }
        return "密码和 Key 只交给 WAI 占位符，用的时候在本机填进去，只能用在 \(sites.joined(separator: "、"))。"
    }

    var body: some View {
        CredentialCardRepresentable(prompt: prompt, style: style, title: title,
                                    onMinimize: onMinimize, onAnswer: onAnswer)
    }
}

private struct CredentialCardRepresentable: NSViewRepresentable {
    let prompt: CredentialPrompt
    let style: CredentialCardNSView.Style
    let title: String?
    let onMinimize: (() -> Void)?
    let onAnswer: ([String: [String]]) -> Void

    func makeNSView(context: Context) -> CredentialCardNSView {
        let v = CredentialCardNSView(prompt: prompt, style: style, title: title,
                                     onMinimize: onMinimize, onAnswer: onAnswer)
        v.onHeightInvalidated = { [weak v] in v?.invalidateIntrinsicContentSize() }
        return v
    }

    func updateNSView(_ nsView: CredentialCardNSView, context: Context) {
        nsView.onMinimize = onMinimize
        nsView.onAnswer = onAnswer
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CredentialCardNSView, context: Context) -> CGSize? {
        let w = proposal.width ?? (style == .island ? 420 : 660)
        return CGSize(width: w, height: nsView.measureHeight(width: w))
    }
}
