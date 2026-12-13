import AppKit
import QuartzCore

/// 阶段卡内单条产物/文献/实验行的展示数据。
struct ResearchStageRowItem: Equatable {
    let id: String
    let title: String
    let meta: String
    let trailing: String
    let state: ResearchWorkerState
    let trailingHighlight: Highlight
    let docPath: String?

    enum Highlight: Equatable {
        case muted
        case done
        case waiting
    }
}

/// 垂直左侧色条折叠阶段卡组：默认仅展开当前活跃阶段，点击卡头可手动折叠或展开。
@MainActor
final class ResearchStageCardsNSView: FlippedNSView {
    var onOpenArtifact: ((String) -> Void)?
    var onLayoutInvalidated: (() -> Void)?

    private var cards: [ResearchStageID: ResearchStageCardNSView] = [:]
    private var expandedStages: Set<ResearchStageID> = [.stage0]
    private var lastAutoStage: ResearchStageID?
    private var lastRunID: String?
    private var lastRunStatus: ResearchRunStatus?
    private var lastStageStates: [ResearchStageID: ResearchStageState] = [:]
    private var lastStageRows: [ResearchStageID: [ResearchStageRowItem]] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for stage in ResearchStageID.allCases {
            let card = ResearchStageCardNSView(stage: stage)
            card.onToggle = { [weak self] id in self?.toggleStage(id) }
            card.onOpenArtifact = { [weak self] path in self?.onOpenArtifact?(path) }
            addSubview(card)
            cards[stage] = card
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setExpandedStagesForTesting(_ stages: Set<ResearchStageID>) {
        expandedStages = stages
        for (stage, card) in cards {
            card.setExpanded(expandedStages.contains(stage))
        }
        needsLayout = true
        onLayoutInvalidated?()
    }

    var stageStatesForTesting: [ResearchStageID: ResearchStageState] { lastStageStates }
    var stageRowsForTesting: [ResearchStageID: [ResearchStageRowItem]] { lastStageRows }
    var expandedStagesForTesting: Set<ResearchStageID> { expandedStages }

    func update(store: ResearchRunStore, isSessionActive: Bool = true) {
        let runID = store.runID
        let activeStage = store.activeStageID
        let runStatus = store.board.status
        let becameCompleted = lastRunStatus != .completed && runStatus == .completed
        if lastRunID != runID || lastAutoStage != activeStage || becameCompleted {
            lastRunID = runID
            lastAutoStage = activeStage
            lastRunStatus = runStatus
            expandedStages = [activeStage]
        } else {
            lastRunStatus = runStatus
        }

        let isGo = store.board.validationSummary?.isGo == true
        let effectiveActive = isSessionActive && runStatus == .running
        let litItems = Self.literatureRows(from: store, isSessionActive: effectiveActive)
        let s1Items = Self.stage1Rows(from: store, isSessionActive: effectiveActive)
        let s2Items = Self.stage2Rows(from: store, isSessionActive: effectiveActive)

        for stage in ResearchStageID.allCases {
            guard let card = cards[stage] else { continue }
            let rawSummary = store.board.stageSummary(stage)
            let effectiveState = Self.effectiveState(
                stage: stage,
                raw: rawSummary.state,
                current: store.board.currentStage,
                runStatus: runStatus,
                isGo: isGo
            )
            let summaryText = Self.summaryText(stage: stage, raw: rawSummary.summary, state: effectiveState, store: store)
            let rows: [ResearchStageRowItem]
            switch stage {
            case .stage0: rows = litItems
            case .stage1: rows = s1Items
            case .stage2: rows = s2Items
            }
            lastStageStates[stage] = effectiveState
            lastStageRows[stage] = rows
            card.configure(
                state: effectiveState,
                summary: summaryText,
                rows: rows,
                expanded: expandedStages.contains(stage),
                isSessionActive: effectiveActive
            )
        }
        needsLayout = true
    }

    func preferredHeight(width: CGFloat) -> CGFloat {
        let w = max(120, width)
        var total: CGFloat = 0
        for (idx, stage) in ResearchStageID.allCases.enumerated() {
            if idx > 0 { total += 14 }
            total += cards[stage]?.preferredHeight(width: w) ?? 68
        }
        return ceil(total)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 40 else { return }
        var y: CGFloat = 0
        for (idx, stage) in ResearchStageID.allCases.enumerated() {
            if idx > 0 { y += 14 }
            guard let card = cards[stage] else { continue }
            let h = card.preferredHeight(width: w)
            card.frame = NSRect(x: 0, y: y, width: w, height: h)
            y += h
        }
    }

    private func toggleStage(_ stage: ResearchStageID) {
        if expandedStages.contains(stage) {
            expandedStages.remove(stage)
        } else {
            expandedStages.insert(stage)
        }
        cards[stage]?.setExpanded(expandedStages.contains(stage))
        needsLayout = true
        onLayoutInvalidated?()
    }

    private static func effectiveState(stage: ResearchStageID, raw: ResearchStageState,
                                       current: ResearchCurrentStage,
                                       runStatus: ResearchRunStatus,
                                       isGo: Bool) -> ResearchStageState {
        if runStatus == .completed || current == .completed {
            return raw == .failed ? .failed : .done
        }
        if stage == .stage2, isGo { return .done }
        if raw != .pending { return raw }
        if runStatus == .running, current.activeStageID == stage { return .running }
        return raw
    }

    private static func summaryText(stage: ResearchStageID, raw: String, state: ResearchStageState,
                                    store: ResearchRunStore) -> String {
        if !raw.isEmpty { return raw }
        switch stage {
        case .stage0:
            let items = store.literatureItems
            let ready = items.filter(\.isIndexedOrReady).count
            let bg = items.filter(\.isWaitingAbleSci).count
            if items.isEmpty { return "准备文献检索与分层获取" }
            return "\(ready)/\(items.count) 篇已入 Wiki" + (bg > 0 ? " · 科研通 \(bg) 篇后台等待" : "")
        case .stage1:
            if state == .pending { return "待 Stage 0 锁定开源基线后启动" }
            let limCount = store.limitations.count
            if let top = store.rankedIdeas.first {
                let score = top.noveltyScore.map { String(format: " %.1f 分", $0) } ?? ""
                return "\(limCount) 条三段式局限 · \(top.title)\(score)"
            }
            return "\(limCount) 条方法论局限审核中"
        case .stage2:
            if state == .pending { return "待 Stage 1 查新排榜完成后启动" }
            if let val = store.board.validationSummary {
                if !val.summary.isEmpty { return val.summary }
                return "\(val.displayDecisionBadge) · \(val.deltaSummary)"
            }
            return "正在基线复现与子集验证"
        }
    }

    private static func literatureRows(from store: ResearchRunStore, isSessionActive: Bool) -> [ResearchStageRowItem] {
        store.literatureItems.map { item in
            let state: ResearchWorkerState
            let trailing: String
            let highlight: ResearchStageRowItem.Highlight
            let normalized = item.state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if item.isIndexedOrReady {
                state = .done
                trailing = "已入 Wiki"
                highlight = .muted
            } else if item.isWaitingAbleSci {
                state = isSessionActive ? .background : .waiting
                trailing = "后台等待"
                highlight = .waiting
            } else if normalized == "failed" || normalized == "verify_failed" {
                state = .failed
                trailing = normalized == "verify_failed" ? "校验失败" : "失败"
                highlight = .waiting
            } else if normalized == "reading" || normalized == "downloading" || normalized == "running" {
                state = isSessionActive ? .working : .waiting
                trailing = item.state
                highlight = .muted
            } else {
                state = .waiting
                trailing = item.state
                highlight = .muted
            }
            var parts: [String] = []
            if !item.venue.isEmpty { parts.append(item.venue) }
            if let y = item.year { parts.append("\(y)") }
            parts.append(item.channel.label)
            if let aid = item.assistID, !aid.isEmpty { parts.append(aid) }
            if !item.note.isEmpty { parts.append(item.note) }
            return ResearchStageRowItem(
                id: "lit:\(item.paperID)",
                title: item.title,
                meta: parts.joined(separator: " · "),
                trailing: trailing,
                state: state,
                trailingHighlight: highlight,
                docPath: item.preferredDocPath
            )
        }
    }

    private static func stage1Rows(from store: ResearchRunStore, isSessionActive: Bool) -> [ResearchStageRowItem] {
        var rows: [ResearchStageRowItem] = []
        let limDocPath = FileManager.default.fileExists(atPath: store.paths.limitationsFile.path)
            ? "01_ideation/limitations.json" : nil
        for lim in store.limitations {
            let v = lim.verdict.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let st: ResearchWorkerState
            if v == "accept" || v == "accepted" || v == "pass" {
                st = .done
            } else if v == "reject" || v == "rejected" || v == "fail" || v == "failed" {
                st = .failed
            } else if v == "revise" || v == "reviewing" {
                st = isSessionActive ? .working : .waiting
            } else {
                st = .waiting
            }
            let roundText = lim.roundAccepted.map { "Verifier 第 \($0) 轮通过" } ?? lim.verdict
            let meta = [lim.flaw.isEmpty ? "Flaw / Why / Opportunity" : lim.flaw, roundText]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            rows.append(ResearchStageRowItem(
                id: "lim:\(lim.id)",
                title: "\(lim.id) · \(lim.title)",
                meta: meta,
                trailing: lim.verdict.isEmpty ? "draft" : lim.verdict,
                state: st,
                trailingHighlight: st == .done ? .done : .muted,
                docPath: store.rankedIdeas.first?.docPath ?? limDocPath
            ))
        }
        for (idx, idea) in store.rankedIdeas.enumerated() {
            let rank = idea.rank ?? (idx + 1)
            let scoreText = idea.noveltyScore.map { String(format: "%.1f / 10", $0) } ?? idea.status
            var metaParts: [String] = []
            if !idea.summary.isEmpty { metaParts.append(idea.summary) }
            if !idea.addresses.isEmpty { metaParts.append("覆盖 " + idea.addresses.joined(separator: "/")) }
            let st = idea.stage1RowState
            rows.append(ResearchStageRowItem(
                id: "idea:\(idea.id)",
                title: "#\(rank) \(idea.title)",
                meta: metaParts.joined(separator: " · "),
                trailing: scoreText,
                state: st,
                trailingHighlight: st == .done ? .done : (st == .background ? .waiting : .muted),
                docPath: idea.docPath ?? "01_ideation/ideas/\(idea.id).md"
            ))
        }
        return rows
    }

    private static func stage2Rows(from store: ResearchRunStore, isSessionActive: Bool) -> [ResearchStageRowItem] {
        var rows: [ResearchStageRowItem] = []
        let defaultReport = store.board.validationSummary?.reportPath ?? "02_subset_validation/go_nogo_report.md"
        if let base = store.effectiveBaseline {
            let metricStr = ResearchMetricsFormatter.formatSummary(base.metrics)
            let meta = [base.branch.map { "branch: \($0)" }, base.reproCmd.map { _ in "单命令可复现" }]
                .compactMap { $0 }.joined(separator: " · ")
            let st = base.rowState(isSessionActive: isSessionActive)
            rows.append(ResearchStageRowItem(
                id: "base:\(base.paperID)",
                title: "复现基线 \(base.title)",
                meta: meta.isEmpty ? base.status : meta,
                trailing: metricStr.isEmpty ? base.status : metricStr,
                state: st,
                trailingHighlight: st == .done ? .done : .muted,
                docPath: FileManager.default.fileExists(atPath: store.paths.baselineReportFile.path)
                    ? "02_subset_validation/baseline_report.json" : defaultReport
            ))
        }
        for idea in store.rankedIdeas where idea.hasSubsetValidation {
            let st = idea.stage2RowState(isSessionActive: isSessionActive)
            let metricStr = ResearchMetricsFormatter.formatSummary(idea.metrics, limit: 2)
            let rawRight = idea.verdict.isEmpty ? idea.status : idea.verdict
            let right = metricStr.isEmpty ? rawRight : metricStr
            rows.append(ResearchStageRowItem(
                id: "trial:\(idea.id)",
                title: "\(idea.title) · \(idea.branch ?? idea.id)",
                meta: idea.summary.isEmpty ? "子集验证对比" : idea.summary,
                trailing: right,
                state: st,
                trailingHighlight: st == .done ? .done : (st == .background ? .waiting : .muted),
                docPath: defaultReport
            ))
        }
        if let val = store.board.validationSummary {
            let st = val.rowState(isSessionActive: isSessionActive)
            rows.append(ResearchStageRowItem(
                id: "val:report",
                title: "SpecAuditor 防作弊审计 + Go/No-Go 验收报告",
                meta: val.deltaSummary.isEmpty ? val.summary : val.deltaSummary,
                trailing: val.displayDecisionBadge,
                state: st,
                trailingHighlight: val.isGo ? .done : (st == .background ? .waiting : .muted),
                docPath: val.reportPath ?? defaultReport
            ))
        }
        return rows
    }
}

/// 单个可折叠阶段卡：左侧 3pt 色条、序号徽标、标题与摘要、折叠箭头与展开内容列表。
@MainActor
private final class ResearchStageCardNSView: FlippedNSView {
    let stage: ResearchStageID
    var onToggle: ((ResearchStageID) -> Void)?
    var onOpenArtifact: ((String) -> Void)?

    private let railLayer = CALayer()
    private let headerView = StageCardHeaderNSView()
    private let bodyDivider = WaiHairlineView(color: ResearchInk.hairline)
    private let bodyContainer = FlippedNSView()
    private let emptyLabel: NSTextField
    private var rowViews: [StageItemRowNSView] = []

    private var stageState: ResearchStageState = .pending
    private var rows: [ResearchStageRowItem] = []
    private var expanded = false

    init(stage: ResearchStageID) {
        self.stage = stage
        let emptyCopy = stage == .stage0
            ? "在下方输入框聊聊研究方向，或拖入本地 PDF（L3）即可启动文献获取与精读。"
            : "尚未进入本阶段，前序阶段完成后自动启动。"
        self.emptyLabel = NSTextField(labelWithString: emptyCopy)
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.addSublayer(railLayer)

        headerView.onClick = { [weak self] in
            guard let self else { return }
            self.onToggle?(self.stage)
        }
        addSubview(headerView)
        addSubview(bodyDivider)
        addSubview(bodyContainer)

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = ResearchInk.textMuted
        emptyLabel.configureSingleLine(truncation: .byTruncatingTail)
        bodyContainer.addSubview(emptyLabel)

        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(state: ResearchStageState, summary: String, rows: [ResearchStageRowItem],
                   expanded: Bool, isSessionActive: Bool = true) {
        self.stageState = state
        self.expanded = expanded
        headerView.configure(
            indexBadge: stage.indexBadge,
            title: stage.title,
            summary: summary,
            state: state,
            expanded: expanded,
            isSessionActive: isSessionActive
        )

        if self.rows != rows {
            self.rows = rows
            rowViews.forEach { $0.removeFromSuperview() }
            rowViews.removeAll(keepingCapacity: true)
            for (idx, item) in rows.enumerated() {
                let row = StageItemRowNSView()
                row.configure(item: item, showDivider: idx < rows.count - 1)
                row.onSelect = { [weak self] path in self?.onOpenArtifact?(path) }
                bodyContainer.addSubview(row)
                rowViews.append(row)
            }
        }
        emptyLabel.isHidden = !rows.isEmpty
        bodyDivider.isHidden = !expanded
        bodyContainer.isHidden = !expanded
        applyAppearance()
        needsLayout = true
    }

    func setExpanded(_ expanded: Bool) {
        guard self.expanded != expanded else { return }
        self.expanded = expanded
        headerView.setExpanded(expanded)
        bodyDivider.isHidden = !expanded
        bodyContainer.isHidden = !expanded
        needsLayout = true
    }

    func preferredHeight(width: CGFloat) -> CGFloat {
        let headerH: CGFloat = 68
        guard expanded else { return headerH }
        if rows.isEmpty { return headerH + 1 + 48 }
        return headerH + 1 + 8 + CGFloat(rows.count) * 56 + 10
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        railLayer.frame = NSRect(x: 0, y: 0, width: 3, height: h)
        CATransaction.commit()

        let headerH: CGFloat = 68
        headerView.frame = NSRect(x: 3, y: 0, width: max(0, w - 3), height: headerH)
        guard expanded else { return }

        bodyDivider.frame = NSRect(x: 3, y: headerH, width: max(0, w - 3), height: 1)
        let bodyY = headerH + 1
        let bodyH = max(0, h - bodyY)
        bodyContainer.frame = NSRect(x: 3, y: bodyY, width: max(0, w - 3), height: bodyH)

        if rows.isEmpty {
            let eh = emptyLabel.fittedHeight
            emptyLabel.frame = NSRect(x: 16, y: floor((bodyH - eh) / 2), width: max(1, bodyContainer.bounds.width - 32), height: eh)
        } else {
            var y: CGFloat = 8
            let rowW = max(1, bodyContainer.bounds.width - 24)
            for row in rowViews {
                row.frame = NSRect(x: 12, y: y, width: rowW, height: 56)
                y += 56
            }
        }
    }

    private func applyAppearance() {
        let isActive = stageState == .running
        let railColor: NSColor
        switch stageState {
        case .running: railColor = ResearchInk.teal318
        case .done: railColor = WaiNSInk.done
        case .failed: railColor = ResearchInk.danger
        case .pending: railColor = NSColor.white.withAlphaComponent(0.12)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = (isActive ? ResearchInk.stageCardActive : ResearchInk.stageCard).cgColor
        layer?.borderColor = (isActive ? ResearchInk.line : ResearchInk.stageCardBorder).cgColor
        railLayer.backgroundColor = railColor.cgColor
        CATransaction.commit()
    }
}

@MainActor
private final class StageCardHeaderNSView: FlippedNSView {
    var onClick: (() -> Void)?

    private let badgeBox = FlippedNSView()
    private let badgeLabel = NSTextField(labelWithString: "01")
    private let titleLabel = NSTextField(labelWithString: "")
    private let dotView = ResearchStatusDotNSView(size: 7)
    private let summaryLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var expanded = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        badgeBox.wantsLayer = true
        badgeBox.layer?.cornerRadius = 7
        badgeBox.layer?.cornerCurve = .continuous
        badgeBox.layer?.borderWidth = 1

        badgeLabel.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        badgeLabel.alignment = .center
        badgeLabel.configureSingleLine()
        badgeBox.addSubview(badgeLabel)

        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = ResearchInk.textPrimary
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        summaryLabel.font = .systemFont(ofSize: 12.5)
        summaryLabel.textColor = ResearchInk.textSecondary
        summaryLabel.configureSingleLine(truncation: .byTruncatingTail)

        chevronView.imageScaling = .scaleNone
        chevronView.imageAlignment = .alignCenter

        addSubview(badgeBox)
        addSubview(titleLabel)
        addSubview(dotView)
        addSubview(summaryLabel)
        addSubview(chevronView)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    func configure(indexBadge: String, title: String, summary: String, state: ResearchStageState,
                   expanded: Bool, isSessionActive: Bool = true) {
        badgeLabel.stringValue = indexBadge
        titleLabel.stringValue = title
        summaryLabel.stringValue = summary
        self.expanded = expanded

        switch state {
        case .running:
            badgeBox.layer?.backgroundColor = ResearchInk.tint.cgColor
            badgeBox.layer?.borderColor = ResearchInk.line.cgColor
            badgeLabel.textColor = ResearchInk.teal318
            dotView.isHidden = false
            dotView.configure(workerState: isSessionActive ? .working : .waiting, size: 7)
        case .done:
            badgeBox.layer?.backgroundColor = WaiNSInk.done.withAlphaComponent(0.12).cgColor
            badgeBox.layer?.borderColor = WaiNSInk.done.withAlphaComponent(0.28).cgColor
            badgeLabel.textColor = ResearchInk.doneText
            dotView.isHidden = false
            dotView.configure(workerState: .done, size: 7)
        case .failed:
            badgeBox.layer?.backgroundColor = ResearchInk.danger.withAlphaComponent(0.12).cgColor
            badgeBox.layer?.borderColor = ResearchInk.danger.withAlphaComponent(0.32).cgColor
            badgeLabel.textColor = ResearchInk.danger
            dotView.isHidden = false
            dotView.configure(workerState: .failed, size: 7)
        case .pending:
            badgeBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
            badgeBox.layer?.borderColor = ResearchInk.hairline.cgColor
            badgeLabel.textColor = ResearchInk.textSecondary
            dotView.isHidden = true
        }
        setAccessibilityLabel("\(indexBadge) \(title)")
        updateChevron()
        needsLayout = true
    }

    func setExpanded(_ expanded: Bool) {
        self.expanded = expanded
        updateChevron()
    }

    private func updateChevron() {
        // 用符号切换替代图层旋转，规避离屏渲染与布局期 transform 重置。
        chevronView.image = waiSymbolImage(expanded ? "chevron.down" : "chevron.right", pointSize: 11.5, weight: .semibold)
        chevronView.contentTintColor = expanded ? ResearchInk.teal318 : ResearchInk.textMuted
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height

        badgeBox.frame = NSRect(x: 16, y: floor((h - 28) / 2), width: 28, height: 28)
        let bh = badgeLabel.fittedHeight
        badgeLabel.frame = NSRect(x: 0, y: floor((28 - bh) / 2), width: 28, height: bh)

        chevronView.frame = NSRect(x: w - 32, y: floor((h - 18) / 2), width: 18, height: 18)

        let textX: CGFloat = 16 + 28 + 12
        let rightLimit = chevronView.frame.minX - 10
        let th = titleLabel.fittedHeight
        let sh = summaryLabel.fittedHeight
        let lineGap: CGFloat = 4
        let topY = floor((h - (th + lineGap + sh)) / 2)

        let maxTitleW = max(40, rightLimit - textX - (dotView.isHidden ? 0 : 16))
        let tw = min(titleLabel.fittedWidth, maxTitleW)
        titleLabel.frame = NSRect(x: textX, y: topY, width: tw, height: th)
        if !dotView.isHidden {
            dotView.frame = NSRect(x: titleLabel.frame.maxX + 8, y: topY + floor((th - 7) / 2), width: 7, height: 7)
        }
        summaryLabel.frame = NSRect(x: textX, y: topY + th + lineGap, width: max(1, rightLimit - textX), height: sh)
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
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.03).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }
}

@MainActor
private final class StageItemRowNSView: FlippedNSView {
    var onSelect: ((String) -> Void)?

    private let dotView = ResearchStatusDotNSView(size: 7)
    private let titleLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let trailingLabel = NSTextField(labelWithString: "")
    private let divider = WaiHairlineView(color: NSColor.white.withAlphaComponent(0.045))
    private var docPath: String?
    private var tracking: NSTrackingArea?
    private var hovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous

        titleLabel.font = .systemFont(ofSize: 13.5, weight: .medium)
        titleLabel.textColor = ResearchInk.textPrimary
        titleLabel.configureSingleLine(truncation: .byTruncatingTail)

        metaLabel.font = .systemFont(ofSize: 12)
        metaLabel.textColor = ResearchInk.textSecondary
        metaLabel.configureSingleLine(truncation: .byTruncatingTail)

        trailingLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        trailingLabel.alignment = .right
        trailingLabel.configureSingleLine(truncation: .byTruncatingTail)

        addSubview(dotView)
        addSubview(titleLabel)
        addSubview(metaLabel)
        addSubview(trailingLabel)
        addSubview(divider)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { docPath != nil }
    override func resetCursorRects() {
        if docPath != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }

    func configure(item: ResearchStageRowItem, showDivider: Bool) {
        docPath = item.docPath
        dotView.configure(workerState: item.state, size: 7)
        titleLabel.stringValue = item.title
        metaLabel.stringValue = item.meta
        trailingLabel.stringValue = item.trailing
        switch item.trailingHighlight {
        case .done: trailingLabel.textColor = WaiNSInk.done
        case .waiting: trailingLabel.textColor = ResearchInk.waitingText
        case .muted: trailingLabel.textColor = ResearchInk.textMuted
        }
        divider.isHidden = !showDivider
        window?.invalidateCursorRects(for: self)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height

        dotView.frame = NSRect(x: 8, y: floor((h - 7) / 2), width: 7, height: 7)

        let rw = min(trailingLabel.fittedWidth, max(72, w * 0.42))
        let rh = trailingLabel.fittedHeight
        trailingLabel.frame = NSRect(x: w - 10 - rw, y: floor((h - rh) / 2), width: rw, height: rh)

        let textX: CGFloat = 26
        let textW = max(20, trailingLabel.frame.minX - 12 - textX)
        let th = titleLabel.fittedHeight
        let mh = metaLabel.fittedHeight
        let lineGap: CGFloat = 4
        let topY = floor((h - (th + lineGap + mh)) / 2)
        titleLabel.frame = NSRect(x: textX, y: topY, width: textW, height: th)
        metaLabel.frame = NSRect(x: textX, y: topY + th + lineGap, width: textW, height: mh)

        divider.frame = NSRect(x: 8, y: h - 1, width: max(0, w - 16), height: 1)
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
        guard docPath != nil, !WaiHoverGate.isSuppressed else { return }
        hovering = true
        layer?.backgroundColor = DeskNSInk.hover.cgColor
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard let docPath, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onSelect?(docPath)
    }
}
