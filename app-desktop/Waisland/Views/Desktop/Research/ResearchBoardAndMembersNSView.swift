import AppKit
import QuartzCore

/// 主区 Board 标签：线性 @mention 多智能体协作时间流。
@MainActor
final class ResearchBoardFeedNSView: FlippedNSView {
    var onSelectMember: ((String) -> Void)?
    var onOpenArtifact: ((String) -> Void)?

    private var postViews: [ResearchFeedPostNSView] = []
    private let emptyLabel = NSTextField(labelWithString: "暂无协作事件，科研主控启动后将在此实时记录。")
    private var lastEvents: [ResearchEvent] = []
    private var roleByActor: [String: String] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        emptyLabel.font = .systemFont(ofSize: 13.5)
        emptyLabel.textColor = ResearchInk.textMuted
        emptyLabel.configureSingleLine()
        addSubview(emptyLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    func update(events: [ResearchEvent], members: [ResearchMemberDetail]) {
        var nextRoles: [String: String] = ["user": "用户", "you": "用户", "system": "系统"]
        for m in members { nextRoles[m.id] = m.role }
        guard events != lastEvents || nextRoles != roleByActor else { return }
        lastEvents = events
        roleByActor = nextRoles

        postViews.forEach { $0.removeFromSuperview() }
        postViews.removeAll(keepingCapacity: true)

        for (idx, event) in events.enumerated() {
            let role = nextRoles[event.actor] ?? Self.fallbackRole(for: event)
            let post = ResearchFeedPostNSView(
                event: event,
                role: role,
                isFirst: idx == 0,
                showDivider: idx < events.count - 1,
                onSelectMember: { [weak self] id in self?.onSelectMember?(id) },
                onOpenArtifact: { [weak self] path in self?.onOpenArtifact?(path) }
            )
            addSubview(post)
            postViews.append(post)
        }
        emptyLabel.isHidden = !events.isEmpty
        needsLayout = true
    }

    func preferredHeight(width: CGFloat) -> CGFloat {
        let w = max(120, width)
        if postViews.isEmpty { return 84 }
        return ceil(postViews.reduce(0) { $0 + $1.measureHeight(width: w) })
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 40 else { return }
        if postViews.isEmpty {
            let lh = emptyLabel.fittedHeight
            emptyLabel.frame = NSRect(x: 4, y: 18, width: max(1, w - 8), height: lh)
            return
        }
        var y: CGFloat = 0
        for post in postViews {
            let h = post.measureHeight(width: w)
            post.frame = NSRect(x: 0, y: y, width: w, height: h)
            y += h
        }
    }

    private static func fallbackRole(for event: ResearchEvent) -> String {
        if event.actor.contains("watch") { return "后台进程" }
        if event.actor == ResearchMemberDetail.coordinatorID { return "主控" }
        switch event.stage {
        case ResearchStageID.stage0.rawValue: return "Stage 0"
        case ResearchStageID.stage1.rawValue: return "Stage 1"
        case ResearchStageID.stage2.rawValue: return "Stage 2"
        default: return "协作"
        }
    }
}

@MainActor
private final class ResearchFeedPostNSView: FlippedNSView, NSTextViewDelegate {
    private let isFirst: Bool
    private let showDivider: Bool
    private let onSelectMember: (String) -> Void
    private let onOpenArtifact: (String) -> Void

    private let dotView = ResearchStatusDotNSView(size: 7)
    private let authorButton: ResearchLinkButtonNSView
    private let roleLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let bodyTextView = NSTextView()
    private var refButtons: [ResearchLinkButtonNSView] = []
    private let divider = WaiHairlineView(color: ResearchInk.hairline)

    private var cachedWidth: CGFloat = -1
    private var cachedBodyHeight: CGFloat = 0

    init(event: ResearchEvent, role: String, isFirst: Bool, showDivider: Bool,
         onSelectMember: @escaping (String) -> Void, onOpenArtifact: @escaping (String) -> Void) {
        self.isFirst = isFirst
        self.showDivider = showDivider
        self.onSelectMember = onSelectMember
        self.onOpenArtifact = onOpenArtifact

        let isUser = event.actor == "user" || event.actor == "you"
        let isBg = event.actor.contains("watch") || event.kind.hasPrefix("ablesci_")
        let authorColor: NSColor = isUser ? ResearchInk.teal318 : (isBg ? ResearchInk.waitingText : ResearchInk.textPrimary)
        self.authorButton = ResearchLinkButtonNSView(
            title: event.actor,
            color: authorColor,
            fontSize: 13.5,
            weight: .semibold
        )
        super.init(frame: .zero)

        let dotColor = Self.dotColor(for: event, isUser: isUser, isBg: isBg)
        dotView.configure(color: dotColor, size: 7, breathing: false, glowing: isBg)

        authorButton.action = { [weak self] in
            guard let self, !isUser, event.actor != "system" else { return }
            self.onSelectMember(event.actor)
        }

        roleLabel.stringValue = role
        roleLabel.font = .systemFont(ofSize: 12)
        roleLabel.textColor = ResearchInk.textMuted
        roleLabel.configureSingleLine()

        timeLabel.stringValue = ResearchTimestamp.shortTime(event.ts)
        timeLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        timeLabel.textColor = ResearchInk.textMuted
        timeLabel.alignment = .right
        timeLabel.configureSingleLine()

        _ = bodyTextView.layoutManager
        bodyTextView.isEditable = false
        bodyTextView.isSelectable = true
        bodyTextView.drawsBackground = false
        bodyTextView.textContainerInset = .zero
        bodyTextView.textContainer?.lineFragmentPadding = 0
        bodyTextView.textContainer?.widthTracksTextView = false
        bodyTextView.isHorizontallyResizable = false
        bodyTextView.isVerticallyResizable = false
        bodyTextView.delegate = self
        bodyTextView.linkTextAttributes = [
            .foregroundColor: ResearchInk.teal318,
            .cursor: NSCursor.pointingHand,
        ]
        bodyTextView.textStorage?.setAttributedString(Self.formatBody(event: event))

        addSubview(dotView)
        addSubview(authorButton)
        addSubview(roleLabel)
        addSubview(timeLabel)
        addSubview(bodyTextView)

        for artifact in event.artifacts where !artifact.isEmpty {
            let btn = ResearchLinkButtonNSView(title: "↗ \(artifact)", color: ResearchInk.teal318, fontSize: 12.5) {
                onOpenArtifact(artifact)
            }
            addSubview(btn)
            refButtons.append(btn)
        }

        divider.isHidden = !showDivider
        addSubview(divider)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let raw = (link as? URL)?.absoluteString ?? (link as? String) ?? ""
        if raw.hasPrefix("wai-mention://") {
            let member = String(raw.dropFirst("wai-mention://".count))
            if !member.isEmpty {
                onSelectMember(member)
                return true
            }
        }
        return false
    }

    private func measureBody(width: CGFloat) -> CGFloat {
        let w = max(40, width)
        if abs(w - cachedWidth) > 0.5 || cachedBodyHeight <= 0 {
            cachedWidth = w
            if let tc = bodyTextView.textContainer, let lm = bodyTextView.layoutManager {
                tc.containerSize = NSSize(width: w, height: .greatestFiniteMagnitude)
                lm.ensureLayout(for: tc)
                cachedBodyHeight = ceil(max(18, lm.usedRect(for: tc).height))
            } else {
                cachedBodyHeight = 20
            }
        }
        return cachedBodyHeight
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        let topPad: CGFloat = isFirst ? 4 : 18
        let bodyW = max(40, width - 24)
        var y = topPad + 22 + 8 + measureBody(width: bodyW)
        if !refButtons.isEmpty {
            y += 10 + refBlockHeight(width: bodyW)
        }
        return ceil(y + 18)
    }

    private func refBlockHeight(width: CGFloat) -> CGFloat {
        var x: CGFloat = 0
        var rows: CGFloat = 1
        for btn in refButtons {
            let bw = min(width, btn.intrinsicContentSize.width)
            if x > 0, x + bw > width {
                rows += 1
                x = 0
            }
            x += bw + 14
        }
        return rows * 24
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let topPad: CGFloat = isFirst ? 4 : 18
        let metaH: CGFloat = 22

        dotView.frame = NSRect(x: 4, y: topPad + floor((metaH - 7) / 2), width: 7, height: 7)
        let authorS = authorButton.intrinsicContentSize
        authorButton.frame = NSRect(x: 19, y: topPad + floor((metaH - authorS.height) / 2),
                                    width: min(authorS.width, max(60, w * 0.45)), height: authorS.height)

        let tw = timeLabel.fittedWidth
        let th = timeLabel.fittedHeight
        timeLabel.frame = NSRect(x: w - 4 - tw, y: topPad + floor((metaH - th) / 2), width: tw, height: th)

        let roleX = authorButton.frame.maxX + 10
        let roleH = roleLabel.fittedHeight
        roleLabel.frame = NSRect(x: roleX, y: topPad + floor((metaH - roleH) / 2),
                                 width: max(0, timeLabel.frame.minX - 10 - roleX), height: roleH)

        let bodyX: CGFloat = 19
        let bodyW = max(40, w - bodyX - 4)
        let bodyH = measureBody(width: bodyW)
        var y = topPad + metaH + 8
        bodyTextView.frame = NSRect(x: bodyX, y: y, width: bodyW, height: bodyH)
        y += bodyH

        if !refButtons.isEmpty {
            y += 10
            var rx = bodyX
            for btn in refButtons {
                let bw = min(bodyW, btn.intrinsicContentSize.width)
                if rx > bodyX, rx + bw > bodyX + bodyW {
                    rx = bodyX
                    y += 24
                }
                btn.frame = NSRect(x: rx, y: y, width: bw, height: 22)
                rx += bw + 14
            }
        }

        divider.frame = NSRect(x: 4, y: bounds.height - 1, width: max(0, w - 8), height: 1)
    }

    private static func dotColor(for event: ResearchEvent, isUser: Bool, isBg: Bool) -> NSColor {
        if isUser { return ResearchInk.teal318 }
        if isBg { return event.kind == "ablesci_accepted" ? WaiNSInk.done : WaiNSInk.waiting }
        let v = event.verdict.lowercased()
        if v == "accept" || v == "good" || v == "go" || v == "pass" || event.kind == "run_completed" {
            return WaiNSInk.done
        }
        if v == "engineer" { return WaiNSInk.waiting }
        if v == "bad" || v == "fail" || event.kind.contains("failed") { return ResearchInk.danger }
        if event.actor == ResearchMemberDetail.coordinatorID { return ResearchInk.teal318 }
        return WaiNSInk.running
    }

    private static func formatBody(event: ResearchEvent) -> NSAttributedString {
        let content: String
        if event.detail.isEmpty {
            content = event.title
        } else if event.title.isEmpty || event.detail.hasPrefix(event.title) {
            content = event.detail
        } else {
            content = "\(event.title)：\(event.detail)"
        }
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 5
        para.lineBreakMode = .byWordWrapping
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor.white.withAlphaComponent(0.86),
            .paragraphStyle: para,
        ]
        let result = NSMutableAttributedString(string: content, attributes: baseAttrs)
        let full = content as NSString

        // 行内 `code` 染成 Pantone 7534 C 论文纸暖灰
        if let codeRegex = try? NSRegularExpression(pattern: "`([^`]+)`") {
            let matches = codeRegex.matches(in: content, range: NSRange(location: 0, length: full.length))
            for m in matches.reversed() {
                let inner = full.substring(with: m.range(at: 1))
                let styled = NSAttributedString(string: inner, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular),
                    .foregroundColor: ResearchInk.paper7534,
                    .backgroundColor: NSColor.white.withAlphaComponent(0.05),
                    .paragraphStyle: para,
                ])
                result.replaceCharacters(in: m.range, with: styled)
            }
        }

        // @mention 高亮为松石青并绑定可点击链接
        let updated = result.string as NSString
        if let mentionRegex = try? NSRegularExpression(pattern: "@([A-Za-z0-9_-]+)") {
            for m in mentionRegex.matches(in: result.string, range: NSRange(location: 0, length: updated.length)) {
                let target = updated.substring(with: m.range(at: 1))
                result.addAttributes([
                    .font: NSFont.monospacedSystemFont(ofSize: 13.5, weight: .medium),
                    .foregroundColor: ResearchInk.teal318,
                    .link: "wai-mention://\(target)",
                ], range: m.range)
            }
        }
        return result
    }
}

/// 主区 Members 标签：全宽成员名册表（成员 | 职责 | 当前进展 | 状态）。
@MainActor
final class ResearchMembersTableNSView: FlippedNSView {
    var onSelectMember: ((String) -> Void)?

    private let hintLabel = NSTextField(labelWithString: "点击任意成员行，在右侧面板查看其完整输出与步骤轨迹")
    private let dirLabel = NSTextField(labelWithString: "")

    private let headerRow = FlippedNSView()
    private let colMember = NSTextField(labelWithString: "成员")
    private let colRole = NSTextField(labelWithString: "职责")
    private let colTask = NSTextField(labelWithString: "当前进展")
    private let colState = NSTextField(labelWithString: "状态")
    private let headerDivider = WaiHairlineView(color: ResearchInk.hairline)

    private var rowViews: [ResearchMemberRowNSView] = []
    private var lastMembers: [ResearchMemberDetail] = []
    private var selectedMemberID: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        hintLabel.font = .systemFont(ofSize: 12.5)
        hintLabel.textColor = ResearchInk.textSecondary
        hintLabel.configureSingleLine(truncation: .byTruncatingTail)

        dirLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        dirLabel.textColor = ResearchInk.textMuted
        dirLabel.alignment = .right
        dirLabel.configureSingleLine(truncation: .byTruncatingMiddle)

        for lbl in [colMember, colRole, colTask, colState] {
            lbl.font = .systemFont(ofSize: 12, weight: .medium)
            lbl.textColor = ResearchInk.textMuted
            lbl.configureSingleLine()
            headerRow.addSubview(lbl)
        }
        colState.alignment = .right
        headerRow.addSubview(headerDivider)

        addSubview(hintLabel)
        addSubview(dirLabel)
        addSubview(headerRow)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    func update(runID: String, members: [ResearchMemberDetail], selectedMemberID: String?) {
        let dirText = "目录 ~/.wai/research/\(runID)/"
        if dirLabel.stringValue != dirText { dirLabel.stringValue = dirText }

        if members == lastMembers, self.selectedMemberID == selectedMemberID { return }
        lastMembers = members
        self.selectedMemberID = selectedMemberID

        rowViews.forEach { $0.removeFromSuperview() }
        rowViews.removeAll(keepingCapacity: true)

        for member in members {
            let row = ResearchMemberRowNSView()
            row.configure(member: member, selected: member.id == selectedMemberID)
            row.onSelect = { [weak self] id in self?.onSelectMember?(id) }
            addSubview(row)
            rowViews.append(row)
        }
        needsLayout = true
    }

    func preferredHeight(width: CGFloat) -> CGFloat {
        return ceil(34 + 34 + 6 + CGFloat(rowViews.count) * 50 + 12)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 80 else { return }

        let hintAvail = min(hintLabel.fittedWidth, max(120, w * 0.56))
        let dirW = min(dirLabel.fittedWidth, max(120, w - hintAvail - 16))
        let dirH = dirLabel.fittedHeight
        let hintH = hintLabel.fittedHeight
        dirLabel.frame = NSRect(x: w - dirW, y: 2, width: dirW, height: dirH)
        hintLabel.frame = NSRect(x: 0, y: 2, width: max(1, dirLabel.frame.minX - 12), height: hintH)

        let headY: CGFloat = 34
        let headH: CGFloat = 34
        headerRow.frame = NSRect(x: 0, y: headY, width: w, height: headH)
        let cols = Self.columnLayout(width: w)
        let ch = colMember.fittedHeight
        let cy = floor((headH - ch) / 2) - 2
        colMember.frame = NSRect(x: cols.memberX, y: cy, width: cols.memberW, height: ch)
        colRole.frame = NSRect(x: cols.roleX, y: cy, width: cols.roleW, height: ch)
        colTask.frame = NSRect(x: cols.taskX, y: cy, width: cols.taskW, height: ch)
        colState.frame = NSRect(x: cols.stateX, y: cy, width: cols.stateW, height: ch)
        headerDivider.frame = NSRect(x: 0, y: headH - 1, width: w, height: 1)

        var y = headY + headH + 6
        for row in rowViews {
            row.frame = NSRect(x: 0, y: y, width: w, height: 50)
            y += 50
        }
    }

    struct Columns {
        let memberX: CGFloat
        let memberW: CGFloat
        let roleX: CGFloat
        let roleW: CGFloat
        let taskX: CGFloat
        let taskW: CGFloat
        let stateX: CGFloat
        let stateW: CGFloat
    }

    static func columnLayout(width: CGFloat) -> Columns {
        let pad: CGFloat = 12
        let gap: CGFloat = 16
        let stateW: CGFloat = 96
        let memberW: CGFloat = min(192, max(140, floor(width * 0.25)))
        let roleW: CGFloat = min(140, max(96, floor(width * 0.18)))
        let memberX = pad
        let roleX = memberX + memberW + gap
        let taskX = roleX + roleW + gap
        let stateX = width - pad - stateW
        let taskW = max(40, stateX - gap - taskX)
        return Columns(memberX: memberX, memberW: memberW, roleX: roleX, roleW: roleW,
                       taskX: taskX, taskW: taskW, stateX: stateX, stateW: stateW)
    }
}

@MainActor
private final class ResearchMemberRowNSView: FlippedNSView {
    var onSelect: ((String) -> Void)?

    private let dotView = ResearchStatusDotNSView(size: 7)
    private let nameLabel = NSTextField(labelWithString: "")
    private let roleLabel = NSTextField(labelWithString: "")
    private let taskLabel = NSTextField(labelWithString: "")
    private let stateLabel = NSTextField(labelWithString: "")
    private let divider = WaiHairlineView(color: NSColor.white.withAlphaComponent(0.04))

    private var memberID = ""
    private var selectedRow = false
    private var hovering = false
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        nameLabel.font = .monospacedSystemFont(ofSize: 13.5, weight: .semibold)
        nameLabel.textColor = ResearchInk.textPrimary
        nameLabel.configureSingleLine(truncation: .byTruncatingTail)

        roleLabel.font = .systemFont(ofSize: 13)
        roleLabel.textColor = ResearchInk.textSecondary
        roleLabel.configureSingleLine(truncation: .byTruncatingTail)

        taskLabel.font = .systemFont(ofSize: 13)
        taskLabel.textColor = ResearchInk.textSecondary
        taskLabel.configureSingleLine(truncation: .byTruncatingTail)

        stateLabel.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        stateLabel.alignment = .right
        stateLabel.configureSingleLine()

        addSubview(dotView)
        addSubview(nameLabel)
        addSubview(roleLabel)
        addSubview(taskLabel)
        addSubview(stateLabel)
        addSubview(divider)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    func configure(member: ResearchMemberDetail, selected: Bool) {
        memberID = member.id
        selectedRow = selected
        dotView.configure(workerState: member.state, size: 7)
        nameLabel.stringValue = member.name
        roleLabel.stringValue = member.role
        taskLabel.stringValue = member.assignment.isEmpty ? member.latestOutput : member.assignment
        stateLabel.stringValue = ResearchInk.label(for: member.state)
        stateLabel.textColor = ResearchInk.textColor(for: member.state)
        setAccessibilityLabel(member.name)
        updateFill()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let cols = ResearchMembersTableNSView.columnLayout(width: w)

        dotView.frame = NSRect(x: cols.memberX, y: floor((h - 7) / 2), width: 7, height: 7)
        let nh = nameLabel.fittedHeight
        nameLabel.frame = NSRect(x: cols.memberX + 16, y: floor((h - nh) / 2),
                                 width: max(20, cols.memberW - 16), height: nh)

        let rh = roleLabel.fittedHeight
        roleLabel.frame = NSRect(x: cols.roleX, y: floor((h - rh) / 2), width: cols.roleW, height: rh)

        let th = taskLabel.fittedHeight
        taskLabel.frame = NSRect(x: cols.taskX, y: floor((h - th) / 2), width: cols.taskW, height: th)

        let sh = stateLabel.fittedHeight
        stateLabel.frame = NSRect(x: cols.stateX, y: floor((h - sh) / 2), width: cols.stateW, height: sh)

        divider.frame = NSRect(x: 12, y: h - 1, width: max(0, w - 24), height: 1)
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
        hovering = true
        updateFill()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateFill()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onSelect?(memberID)
        }
    }

    private func updateFill() {
        let bg: NSColor = selectedRow ? ResearchInk.tint : (hovering ? DeskNSInk.hover : .clear)
        layer?.backgroundColor = bg.cgColor
    }
}
