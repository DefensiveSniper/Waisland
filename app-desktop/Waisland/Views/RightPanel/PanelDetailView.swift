import AppKit

/// 右侧面板详情页的纯 AppKit 入口工厂。
@MainActor
enum PanelDetailNSView {
    static func make(detail: PanelDetail, open: @escaping (RightPanelTab.Kind) -> Void) -> NSView {
        let openFile: (URL) -> Void = { open(.file($0)) }
        switch detail {
        case .wikiChange(let ref): return WikiChangeNSView(ref: ref, openFile: openFile)
        case .profileChanges(let day): return ProfileChangesNSView(day: day)
        case .job(let id, let title): return JobDetailNSView(id: id, title: title)
        case .notice(let notice): return NoticeDetailNSView(notice: notice, openFile: openFile)
        case .wikiSubmissions: return WikiSubmissionsNSView(open: open)
        case .wikiSubmission(let ref): return WikiSubmissionDetailNSView(ref: ref, open: open)
        case .run(let key, let title): return RunDetailNSView(key: key, title: title)
        }
    }
}

// MARK: - 共用格式与基础视图

enum PanelDetailFormat {
    private static let todayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "今天 HH:mm"
        return f
    }()
    private static let otherDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M 月 d 日 HH:mm"
        return f
    }()

    static func time(_ date: Date) -> String {
        let f = Calendar.current.isDateInToday(date) ? todayFormatter : otherDayFormatter
        return f.string(from: date)
    }
}

/// 详情页通用纵向滚动容器：宽度变化时触发回调重排 documentView。
@MainActor
class DetailScrollHostNSView: FlippedNSView {
    let scrollView = NSScrollView()
    let documentView = FlippedNSView()
    private var lastWidth: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = documentView
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 子类覆写：根据可用宽度排布 `documentView` 内的子视图并返回内容总高。
    func layoutDocument(width: CGFloat) -> CGFloat { 0 }

    func relayoutDocument() {
        let w = max(1, scrollView.contentSize.width)
        let h = max(scrollView.contentSize.height, ceil(layoutDocument(width: w)))
        documentView.frame = NSRect(x: 0, y: 0, width: w, height: h)
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        let w = max(1, scrollView.contentSize.width)
        if abs(w - lastWidth) > 0.5 || documentView.frame.height < 1 {
            lastWidth = w
            relayoutDocument()
        } else {
            let curH = max(scrollView.contentSize.height, documentView.frame.height)
            if abs(documentView.frame.height - curH) > 0.5 {
                documentView.frame = NSRect(x: 0, y: 0, width: w, height: curH)
            }
        }
    }
}

/// 详情页顶部：标题 + 一行副标题，右侧可挂按钮列。
@MainActor
final class DetailHeaderNSView: FlippedNSView {
    private let titleField: NSTextField
    private let subtitleField: NSTextField
    private var trailingViews: [NSView] = []

    init(title: String, subtitle: String, trailing: [NSView] = []) {
        self.titleField = DetailTextFactory.label(title, font: .systemFont(ofSize: 15, weight: .semibold),
                                                  color: RightPanelNSInk.text)
        self.subtitleField = DetailTextFactory.label(subtitle, font: .systemFont(ofSize: 12),
                                                     color: RightPanelNSInk.tertiaryText)
        self.trailingViews = trailing
        super.init(frame: .zero)
        addSubview(titleField)
        addSubview(subtitleField)
        subtitleField.isHidden = subtitle.isEmpty
        trailing.forEach { addSubview($0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(title: String, subtitle: String, trailing: [NSView]? = nil) {
        DetailTextFactory.applyAttributed(to: titleField, text: title,
                                          font: .systemFont(ofSize: 15, weight: .semibold),
                                          color: RightPanelNSInk.text)
        DetailTextFactory.applyAttributed(to: subtitleField, text: subtitle,
                                          font: .systemFont(ofSize: 12),
                                          color: RightPanelNSInk.tertiaryText)
        subtitleField.isHidden = subtitle.isEmpty
        if let trailing {
            trailingViews.forEach { $0.removeFromSuperview() }
            trailingViews = trailing
            trailing.forEach { addSubview($0) }
        }
    }

    func updateSubtitle(_ subtitle: String) {
        DetailTextFactory.applyAttributed(to: subtitleField, text: subtitle,
                                          font: .systemFont(ofSize: 12),
                                          color: RightPanelNSInk.tertiaryText)
        subtitleField.isHidden = subtitle.isEmpty
        needsLayout = true
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        layoutAndMeasure(width: width, apply: false)
    }

    @discardableResult
    func layoutAndMeasure(width: CGFloat, apply: Bool) -> CGFloat {
        let w = max(60, width)
        var rightTotalW: CGFloat = 0
        var rightMaxH: CGFloat = 0
        for (i, v) in trailingViews.enumerated() {
            let s = v.intrinsicContentSize
            if i > 0 { rightTotalW += 6 }
            rightTotalW += s.width
            rightMaxH = max(rightMaxH, s.height)
        }
        let leftW = max(40, w - (rightTotalW > 0 ? rightTotalW + 12 : 0))
        let th = DetailTextFactory.measure(titleField, width: leftW)
        var leftH = th
        var sh: CGFloat = 0
        if !subtitleField.isHidden {
            sh = DetailTextFactory.measure(subtitleField, width: leftW)
            leftH += 4 + sh
        }
        if apply {
            titleField.frame = NSRect(x: 0, y: 0, width: leftW, height: th)
            if !subtitleField.isHidden {
                subtitleField.frame = NSRect(x: 0, y: th + 4, width: leftW, height: sh)
            }
            var rx = w
            for v in trailingViews.reversed() {
                let s = v.intrinsicContentSize
                rx -= s.width
                v.frame = NSRect(x: rx, y: 0, width: s.width, height: s.height)
                rx -= 6
            }
        }
        return ceil(max(leftH, rightMaxH))
    }

    override func layout() {
        super.layout()
        _ = layoutAndMeasure(width: bounds.width, apply: true)
    }
}

/// 带小标题的一段文字（对应 DetailSection）。
@MainActor
final class DetailSectionNSView: FlippedNSView {
    private let labelField: NSTextField
    private let bodyField: NSTextField

    init(label: String, text: String) {
        self.labelField = DetailTextFactory.label(label, font: .systemFont(ofSize: 11.5, weight: .medium),
                                                  color: RightPanelNSInk.tertiaryText)
        self.bodyField = DetailTextFactory.label(text, font: .systemFont(ofSize: 13),
                                                 color: RightPanelNSInk.text, selectable: true, lineSpacing: 3)
        super.init(frame: .zero)
        addSubview(labelField)
        addSubview(bodyField)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func measureHeight(width: CGFloat) -> CGFloat {
        let w = max(40, width)
        return ceil(DetailTextFactory.measure(labelField, width: w) + 6 + DetailTextFactory.measure(bodyField, width: w))
    }

    override func layout() {
        super.layout()
        let w = max(40, bounds.width)
        let lh = DetailTextFactory.measure(labelField, width: w)
        let bh = DetailTextFactory.measure(bodyField, width: w)
        labelField.frame = NSRect(x: 0, y: 0, width: w, height: lh)
        bodyField.frame = NSRect(x: 0, y: lh + 6, width: w, height: bh)
    }
}

/// 详情占位：loading 为骨架段落，非 loading 为居中提示文字。
@MainActor
final class DetailPlaceholderNSView: FlippedNSView {
    private let loading: Bool
    private var skeleton: WaiSkeletonParagraphView?
    private var messageLabel: NSTextField?

    init(text: String, loading: Bool = false) {
        self.loading = loading
        super.init(frame: .zero)
        if loading {
            let sk = WaiSkeletonParagraphView(lines: 7, title: true, inset: 20)
            addSubview(sk)
            skeleton = sk
        } else {
            let lbl = NSTextField(labelWithString: text)
            lbl.font = .systemFont(ofSize: 12.5)
            lbl.textColor = RightPanelNSInk.secondaryText
            lbl.alignment = .center
            lbl.configureSingleLine(truncation: .byTruncatingTail)
            addSubview(lbl)
            messageLabel = lbl
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func measureHeight(width: CGFloat) -> CGFloat {
        if loading { return 210 }
        return ceil((messageLabel?.fittedHeight ?? 18) + 80)
    }

    override func layout() {
        super.layout()
        if let skeleton {
            skeleton.frame = bounds
        } else if let lbl = messageLabel {
            let lh = lbl.fittedHeight
            lbl.frame = NSRect(x: 16, y: 40, width: max(1, bounds.width - 32), height: lh)
        }
    }
}

// MARK: - 知识库改动：全文标出增删

@MainActor
private final class WikiChangeNSView: FlippedNSView, NSTableViewDataSource, NSTableViewDelegate {
    private enum Row {
        case topSummary
        case placeholder(loading: Bool, text: String)
        case fileHeader(WikiHistory.FileDiff)
        case diffLine(WikiHistory.Line)
        case bottomSpacer
    }

    private let ref: WikiChangeRef
    private let openFile: (URL) -> Void

    private var change: WikiHistory.Change?
    private var loaded = false
    private var loadTask: Task<Void, Never>?

    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let topSummaryView: WikiChangeTopSummaryNSView

    private var rows: [Row] = []
    private var firstChangedRowIndex: Int?
    private var pendingScrollToFirstChange = false
    private var cachedWidth: CGFloat = 0
    private var rowHeightCache: [Int: CGFloat] = [:]

    private let measureField: NSTextField
    private let singleLineRowHeight: CGFloat

    private var sortedFiles: [WikiHistory.FileDiff] {
        (change?.files ?? []).sorted { a, b in (a.path == ref.target ? 0 : 1, a.path) < (b.path == ref.target ? 0 : 1, b.path) }
    }

    init(ref: WikiChangeRef, openFile: @escaping (URL) -> Void) {
        self.ref = ref
        self.openFile = openFile
        let url = !ref.target.isEmpty
            ? URL(fileURLWithPath: WikiBridge.root).appendingPathComponent(ref.target)
            : nil
        let trailing: [NSView] = (url != nil && FileManager.default.fileExists(atPath: url!.path))
            ? [WaiOutlineButton(title: "打开页面") { openFile(url!) }]
            : []
        let headerView = DetailHeaderNSView(title: ref.title, subtitle: Self.makeSubtitle(ref: ref, commit: nil),
                                            trailing: trailing)
        let summarySec = ref.summary.isEmpty ? nil : DetailSectionNSView(label: "改了什么", text: ref.summary)
        let reasonSec = (!ref.reason.isEmpty && ref.reason != ref.summary)
            ? DetailSectionNSView(label: "为什么", text: ref.reason) : nil
        self.topSummaryView = WikiChangeTopSummaryNSView(header: headerView, summary: summarySec, reason: reasonSec)
        let mf = DetailTextFactory.label("A", font: .systemFont(ofSize: 12.5),
                                         color: RightPanelNSInk.text, lineSpacing: 2)
        self.measureField = mf
        self.singleLineRowHeight = ceil(DetailTextFactory.measure(mf, width: 10_000) + 4)
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diff"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.intercellSpacing = .zero
        tableView.selectionHighlightStyle = .none
        tableView.backgroundColor = .clear
        tableView.style = .plain
        tableView.usesAutomaticRowHeights = false
        tableView.dataSource = self
        tableView.delegate = self

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = tableView
        addSubview(scrollView)

        rebuildRows()

        loadTask = Task { [weak self] in
            let loadedChange = await WikiHistory.change(proposalID: ref.proposalID)
            guard let self, !Task.isCancelled else { return }
            self.change = loadedChange
            self.loaded = true
            self.topSummaryView.headerView.update(
                title: ref.title,
                subtitle: Self.makeSubtitle(ref: ref, commit: loadedChange?.commit)
            )
            self.rebuildRows()
            self.pendingScrollToFirstChange = self.firstChangedRowIndex != nil
            self.scrollToFirstChangeIfReady()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        loadTask?.cancel()
    }

    private func rebuildRows() {
        rows.removeAll(keepingCapacity: true)
        firstChangedRowIndex = nil
        rowHeightCache.removeAll(keepingCapacity: true)

        rows.append(.topSummary)
        if !loaded {
            rows.append(.placeholder(loading: true, text: "正在读取改动…"))
        } else {
            let files = sortedFiles
            if files.isEmpty {
                rows.append(.placeholder(loading: false, text: "没找到这次改动的提交记录"))
            } else {
                for file in files {
                    rows.append(.fileHeader(file))
                    for line in file.lines {
                        if firstChangedRowIndex == nil, line.kind != .same {
                            firstChangedRowIndex = rows.count
                        }
                        rows.append(.diffLine(line))
                    }
                }
            }
        }
        rows.append(.bottomSpacer)
        tableView.reloadData()
    }

    private func scrollToFirstChangeIfReady() {
        guard pendingScrollToFirstChange, let idx = firstChangedRowIndex,
              bounds.width > 1, scrollView.contentSize.height > 1 else { return }
        pendingScrollToFirstChange = false
        let rowRect = tableView.rect(ofRow: idx)
        let targetY = max(0, rowRect.minY - scrollView.contentSize.height * 0.25)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        let w = max(1, scrollView.contentSize.width)
        if abs(w - cachedWidth) > 0.5 {
            cachedWidth = w
            if let col = tableView.tableColumns.first { col.width = w }
            rowHeightCache.removeAll(keepingCapacity: true)
            if !rows.isEmpty {
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
            }
        }
        scrollToFirstChangeIfReady()
    }

    // MARK: NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if let cached = rowHeightCache[row] { return cached }
        let w = max(1, cachedWidth > 1 ? cachedWidth : scrollView.contentSize.width)
        let h: CGFloat
        switch rows[row] {
        case .topSummary:
            h = topSummaryView.measureHeight(width: w)
        case .placeholder(let loading, _):
            h = loading ? 210 : 98
        case .fileHeader:
            h = 30
        case .bottomSpacer:
            h = 24
        case .diffLine(let line):
            let textW = max(20, w - 22 - 20)
            // 短单行按 16pt/字符保守上界跳过 CoreText 测算
            if line.text.isEmpty || (line.text.utf16.count * 16 < Int(textW) && !line.text.contains("\n")) {
                h = singleLineRowHeight
            } else {
                measureField.attributedStringValue = NSAttributedString(
                    string: line.text, attributes: DiffLineRowNSView.sameTextAttributes
                )
                h = ceil(DetailTextFactory.measure(measureField, width: textW) + 4)
            }
        }
        rowHeightCache[row] = h
        return h
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .topSummary:
            return topSummaryView
        case .placeholder(let loading, let text):
            return DetailPlaceholderNSView(text: text, loading: loading)
        case .fileHeader(let file):
            let id = NSUserInterfaceItemIdentifier("diff-file-header")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? DiffFileHeaderNSView)
                ?? DiffFileHeaderNSView(identifier: id)
            cell.configure(file: file)
            return cell
        case .diffLine(let line):
            let id = NSUserInterfaceItemIdentifier("diff-line-row")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? DiffLineRowNSView)
                ?? DiffLineRowNSView(identifier: id)
            cell.configure(line: line)
            return cell
        case .bottomSpacer:
            return FlippedNSView()
        }
    }

    private static func makeSubtitle(ref: WikiChangeRef, commit: String?) -> String {
        var parts = [PanelDetailFormat.time(ref.at), "\(WikiEventText.who(ref.agent))\(verb(ref.op))"]
        if let commit { parts.append("提交 \(commit)") }
        return parts.joined(separator: "，")
    }

    private static func verb(_ op: String) -> String {
        switch op {
        case "ingest": return "收录了资料"
        case "create": return "新建了这页"
        case "revise", "update", "edit": return "修订了这页"
        case "delete": return "删除了这页"
        default: return op.isEmpty ? "改动了这页" : op
        }
    }
}

@MainActor
private final class WikiChangeTopSummaryNSView: FlippedNSView {
    let headerView: DetailHeaderNSView
    private let summarySection: DetailSectionNSView?
    private let reasonSection: DetailSectionNSView?

    init(header: DetailHeaderNSView, summary: DetailSectionNSView?, reason: DetailSectionNSView?) {
        self.headerView = header
        self.summarySection = summary
        self.reasonSection = reason
        super.init(frame: .zero)
        addSubview(header)
        if let summary { addSubview(summary) }
        if let reason { addSubview(reason) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func measureHeight(width: CGFloat) -> CGFloat {
        let innerW = max(40, width - 40)
        var y: CGFloat = 18 + headerView.measureHeight(width: innerW)
        if let sec = summarySection { y += 14 + sec.measureHeight(width: innerW) }
        if let sec = reasonSection { y += 14 + sec.measureHeight(width: innerW) }
        return ceil(y + 16)
    }

    override func layout() {
        super.layout()
        let padX: CGFloat = 20
        let innerW = max(40, bounds.width - padX * 2)
        var y: CGFloat = 18
        let hh = headerView.measureHeight(width: innerW)
        headerView.frame = NSRect(x: padX, y: y, width: innerW, height: hh)
        y += hh
        if let sec = summarySection {
            y += 14
            let sh = sec.measureHeight(width: innerW)
            sec.frame = NSRect(x: padX, y: y, width: innerW, height: sh)
            y += sh
        }
        if let sec = reasonSection {
            y += 14
            let sh = sec.measureHeight(width: innerW)
            sec.frame = NSRect(x: padX, y: y, width: innerW, height: sh)
        }
    }
}

@MainActor
private final class DiffFileHeaderNSView: FlippedNSView {
    private let pathLabel = NSTextField(labelWithString: "")
    private let addedLabel = NSTextField(labelWithString: "")
    private let removedLabel = NSTextField(labelWithString: "")
    private let topLine = NSView()
    private let bottomLine = NSView()

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor

        let mono = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        pathLabel.font = mono
        pathLabel.textColor = RightPanelNSInk.pathText
        pathLabel.configureSingleLine(truncation: .byTruncatingMiddle)

        addedLabel.font = mono
        addedLabel.textColor = PixelCardNSInk.diffAdded
        addedLabel.configureSingleLine()

        removedLabel.font = mono
        removedLabel.textColor = PixelCardNSInk.diffRemoved
        removedLabel.configureSingleLine()

        topLine.wantsLayer = true
        topLine.layer?.backgroundColor = RightPanelNSInk.softHairline.cgColor
        bottomLine.wantsLayer = true
        bottomLine.layer?.backgroundColor = RightPanelNSInk.softHairline.cgColor

        addSubview(topLine)
        addSubview(bottomLine)
        addSubview(pathLabel)
        addSubview(addedLabel)
        addSubview(removedLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(file: WikiHistory.FileDiff) {
        pathLabel.stringValue = file.path
        addedLabel.stringValue = "+\(file.added)"
        removedLabel.stringValue = "−\(file.removed)"
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        topLine.frame = NSRect(x: 0, y: 0, width: w, height: 1)
        bottomLine.frame = NSRect(x: 0, y: h - 1, width: w, height: 1)

        let remW = removedLabel.fittedWidth
        let remH = removedLabel.fittedHeight
        let addW = addedLabel.fittedWidth
        let addH = addedLabel.fittedHeight
        removedLabel.frame = NSRect(x: w - 20 - remW, y: floor((h - remH) / 2), width: remW, height: remH)
        addedLabel.frame = NSRect(x: removedLabel.frame.minX - 8 - addW, y: floor((h - addH) / 2),
                                  width: addW, height: addH)
        let ph = pathLabel.fittedHeight
        pathLabel.frame = NSRect(x: 20, y: floor((h - ph) / 2),
                                 width: max(0, addedLabel.frame.minX - 8 - 20), height: ph)
    }
}

@MainActor
private final class DiffLineRowNSView: FlippedNSView {
    private static let paragraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        style.lineSpacing = 2
        return style
    }()

    static let sameTextAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12.5),
        .foregroundColor: RightPanelNSInk.text,
        .paragraphStyle: paragraphStyle,
    ]

    private static let removedTextAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12.5),
        .foregroundColor: RightPanelNSInk.secondaryText,
        .paragraphStyle: paragraphStyle,
        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
        .strikethroughColor: PixelCardNSInk.diffRemoved.withAlphaComponent(0.6),
    ]

    private let markerLabel = NSTextField(labelWithString: " ")
    private let textLabel: NSTextField
    private let barView = NSView()
    private var markerHeight: CGFloat = 0

    init(identifier: NSUserInterfaceItemIdentifier) {
        self.textLabel = DetailTextFactory.label(
            " ",
            font: .systemFont(ofSize: 12.5),
            color: RightPanelNSInk.text,
            selectable: true,
            lineSpacing: 2
        )
        super.init(frame: .zero)
        self.identifier = identifier
        wantsLayer = true

        markerLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        markerLabel.alignment = .center
        markerLabel.configureSingleLine()
        markerHeight = markerLabel.fittedHeight

        barView.wantsLayer = true
        barView.isHidden = true
        addSubview(barView)
        addSubview(markerLabel)
        addSubview(textLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(line: WikiHistory.Line) {
        let tint: NSColor? = switch line.kind {
        case .added: PixelCardNSInk.diffAdded
        case .removed: PixelCardNSInk.diffRemoved
        case .same: nil
        }
        if let tint {
            layer?.backgroundColor = tint.withAlphaComponent(0.12).cgColor
            barView.isHidden = false
            barView.layer?.backgroundColor = tint.cgColor
            barView.frame = NSRect(x: 0, y: 0, width: 2, height: bounds.height)
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            barView.isHidden = true
        }

        markerLabel.stringValue = switch line.kind {
        case .added: "+"
        case .removed: "−"
        case .same: " "
        }
        markerLabel.textColor = tint ?? .clear

        let attrs = line.kind == .removed ? Self.removedTextAttributes : Self.sameTextAttributes
        textLabel.attributedStringValue = NSAttributedString(
            string: line.text.isEmpty ? " " : line.text,
            attributes: attrs
        )
    }

    override func layout() {
        super.layout()
        if !barView.isHidden {
            barView.frame = NSRect(x: 0, y: 0, width: 2, height: bounds.height)
        }
        markerLabel.frame = NSRect(x: 0, y: 2, width: 22, height: markerHeight)
        let textW = max(20, bounds.width - 22 - 20)
        // 行高已由表格按同宽度缓存并赋给 bounds，避免在 layout 重复测算文本
        textLabel.frame = NSRect(x: 22, y: 2, width: textW, height: max(0, bounds.height - 4))
    }
}

// MARK: - 关于你的变化

@MainActor
private final class ProfileChangesNSView: DetailScrollHostNSView {
    private let day: String
    private var changes: [ProfileChanges.Change]?
    private var loadTask: Task<Void, Never>?

    private let headerView: DetailHeaderNSView
    private var placeholderView: DetailPlaceholderNSView?
    private var groups: [(label: NSTextField, cards: [ProfileChangeCardNSView])] = []

    init(day: String) {
        self.day = day
        self.headerView = DetailHeaderNSView(title: Self.makeTitle(day),
                                             subtitle: "自进化从你的会话里总结出来的事")
        super.init(frame: .zero)
        documentView.addSubview(headerView)
        rebuildBody()

        loadTask = Task { [weak self] in
            let loaded = await ProfileChanges.load(day: day)
            guard let self, !Task.isCancelled else { return }
            self.changes = loaded
            let sub = loaded.isEmpty
                ? "自进化从你的会话里总结出来的事"
                : "共 \(loaded.count) 处变化，可在设置「学到的关于我」里删改"
            self.headerView.update(title: Self.makeTitle(day), subtitle: sub)
            self.rebuildBody()
            self.relayoutDocument()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { loadTask?.cancel() }

    private static func makeTitle(_ day: String) -> String {
        let parts = day.split(separator: "-")
        guard parts.count == 3, let m = Int(parts[1]), let d = Int(parts[2]) else { return "关于你的变化" }
        return "\(m) 月 \(d) 日关于你的变化"
    }

    private func rebuildBody() {
        placeholderView?.removeFromSuperview()
        placeholderView = nil
        for g in groups {
            g.label.removeFromSuperview()
            g.cards.forEach { $0.removeFromSuperview() }
        }
        groups.removeAll()

        guard let changes else {
            let ph = DetailPlaceholderNSView(text: "正在读取…", loading: true)
            documentView.addSubview(ph)
            placeholderView = ph
            return
        }
        if changes.isEmpty {
            let ph = DetailPlaceholderNSView(text: "这一天没有新记住或改动什么", loading: false)
            documentView.addSubview(ph)
            placeholderView = ph
            return
        }
        addGroup("新记住", changes.filter { $0.op == .added })
        addGroup("有了新的认识", changes.filter { $0.op == .updated })
        addGroup("不再记得", changes.filter { $0.op == .removed })
    }

    private func addGroup(_ title: String, _ items: [ProfileChanges.Change]) {
        guard !items.isEmpty else { return }
        let lbl = NSTextField(labelWithString: "\(title) \(items.count)")
        lbl.font = .systemFont(ofSize: 11.5, weight: .medium)
        lbl.textColor = RightPanelNSInk.tertiaryText
        lbl.configureSingleLine()
        documentView.addSubview(lbl)
        let cards = items.map { item -> ProfileChangeCardNSView in
            let card = ProfileChangeCardNSView(change: item)
            documentView.addSubview(card)
            return card
        }
        groups.append((lbl, cards))
    }

    override func layoutDocument(width: CGFloat) -> CGFloat {
        let pad: CGFloat = 20
        let innerW = max(40, width - pad * 2)
        var y: CGFloat = pad

        let hh = headerView.measureHeight(width: innerW)
        headerView.frame = NSRect(x: pad, y: y, width: innerW, height: hh)
        y += hh

        if let ph = placeholderView {
            y += 18
            let phH = ph.measureHeight(width: innerW)
            ph.frame = NSRect(x: pad, y: y, width: innerW, height: phH)
            y += phH
        } else {
            for g in groups {
                y += 18
                let lh = g.label.fittedHeight
                g.label.frame = NSRect(x: pad, y: y, width: innerW, height: lh)
                y += lh
                for card in g.cards {
                    y += 8
                    let ch = card.measureHeight(width: innerW)
                    card.frame = NSRect(x: pad, y: y, width: innerW, height: ch)
                    y += ch
                }
            }
        }
        return y + pad
    }
}

@MainActor
private final class ProfileChangeCardNSView: FlippedNSView {
    private let keyLabel = NSTextField(labelWithString: "")
    private let catPill = FlippedNSView()
    private let catLabel = NSTextField(labelWithString: "")
    private var timeLabel: NSTextField?
    private var prevLabel: NSTextField?
    private let valueLabel: NSTextField
    private let sourceLabel: NSTextField

    init(change: ProfileChanges.Change) {
        self.valueLabel = DetailTextFactory.label(
            change.value,
            font: .systemFont(ofSize: 12.5),
            color: change.op == .removed ? RightPanelNSInk.secondaryText : RightPanelNSInk.text,
            selectable: true,
            lineSpacing: 2,
            strikethrough: change.op == .removed ? PixelCardNSInk.diffRemoved.withAlphaComponent(0.6) : nil
        )
        self.sourceLabel = DetailTextFactory.label(
            Self.sourceText(change),
            font: .systemFont(ofSize: 11),
            color: RightPanelNSInk.tertiaryText
        )
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
        layer?.borderColor = RightPanelNSInk.softHairline.cgColor
        layer?.borderWidth = 1

        keyLabel.stringValue = change.key
        keyLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        keyLabel.textColor = RightPanelNSInk.text
        keyLabel.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(keyLabel)

        catPill.wantsLayer = true
        catPill.layer?.cornerCurve = .continuous
        catPill.layer?.borderColor = RightPanelNSInk.fieldBorder.cgColor
        catPill.layer?.borderWidth = 1
        catLabel.stringValue = Self.category(change.category)
        catLabel.font = .systemFont(ofSize: 10.5)
        catLabel.textColor = RightPanelNSInk.secondaryText
        catLabel.configureSingleLine()
        catPill.addSubview(catLabel)
        addSubview(catPill)

        if let at = change.at {
            let t = NSTextField(labelWithString: PanelDetailFormat.time(at))
            t.font = .systemFont(ofSize: 11)
            t.textColor = RightPanelNSInk.tertiaryText
            t.alignment = .right
            t.configureSingleLine()
            addSubview(t)
            timeLabel = t
        }

        if change.op == .updated, let previous = change.previous, !previous.isEmpty, previous != change.value {
            let prev = DetailTextFactory.label(
                previous,
                font: .systemFont(ofSize: 12.5),
                color: RightPanelNSInk.secondaryText,
                strikethrough: PixelCardNSInk.diffRemoved.withAlphaComponent(0.6)
            )
            addSubview(prev)
            prevLabel = prev
        }
        addSubview(valueLabel)
        addSubview(sourceLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func measureHeight(width: CGFloat) -> CGFloat {
        let innerW = max(40, width - 24)
        var y: CGFloat = 12 + max(keyLabel.fittedHeight, catLabel.fittedHeight + 2)
        if let prev = prevLabel { y += 6 + DetailTextFactory.measure(prev, width: innerW) }
        y += 6 + DetailTextFactory.measure(valueLabel, width: innerW)
        y += 6 + DetailTextFactory.measure(sourceLabel, width: innerW)
        return ceil(y + 12)
    }

    override func layout() {
        super.layout()
        let innerW = max(40, bounds.width - 24)
        var y: CGFloat = 12

        let timeW: CGFloat = timeLabel.map { $0.fittedWidth + 8 } ?? 0
        let catW = catLabel.fittedWidth + 12
        let catH = catLabel.fittedHeight + 2
        let keyH = keyLabel.fittedHeight
        let topH = max(keyH, catH)
        let keyW = min(keyLabel.fittedWidth, max(20, innerW - catW - 8 - timeW))
        keyLabel.frame = NSRect(x: 12, y: y + floor((topH - keyH) / 2), width: keyW, height: keyH)
        catPill.frame = NSRect(x: keyLabel.frame.maxX + 8, y: y + floor((topH - catH) / 2), width: catW, height: catH)
        catPill.layer?.cornerRadius = catH / 2
        catLabel.frame = NSRect(x: 6, y: 1, width: max(0, catW - 12), height: catLabel.fittedHeight)
        if let t = timeLabel {
            let tw = t.fittedWidth
            let th = t.fittedHeight
            t.frame = NSRect(x: bounds.width - 12 - tw, y: y + floor((topH - th) / 2), width: tw, height: th)
        }
        y += topH

        if let prev = prevLabel {
            y += 6
            let ph = DetailTextFactory.measure(prev, width: innerW)
            prev.frame = NSRect(x: 12, y: y, width: innerW, height: ph)
            y += ph
        }
        y += 6
        let vh = DetailTextFactory.measure(valueLabel, width: innerW)
        valueLabel.frame = NSRect(x: 12, y: y, width: innerW, height: vh)
        y += vh + 6
        let sh = DetailTextFactory.measure(sourceLabel, width: innerW)
        sourceLabel.frame = NSRect(x: 12, y: y, width: innerW, height: sh)
    }

    private static func sourceText(_ change: ProfileChanges.Change) -> String {
        let how: String
        switch change.source {
        case "distill": how = "从你的使用中总结"
        case "remember": how = "会话里让我记下"
        case "user", "manual": how = "你手动添加"
        default: how = change.source.isEmpty ? "来源未知" : change.source
        }
        guard let thread = change.thread, !thread.isEmpty else { return how }
        return "\(how)，在「\(thread)」里"
    }

    private static func category(_ raw: String) -> String {
        switch raw {
        case "tool": return "工具"
        case "context": return "在做的事"
        case "preference": return "偏好"
        case "decision": return "决定"
        case "communication": return "沟通方式"
        case "identity": return "身份"
        case "skill": return "技能"
        case "habit": return "习惯"
        default: return raw.isEmpty ? "其它" : raw
        }
    }
}

// MARK: - 定时任务详情

@MainActor
private final class JobDetailNSView: DetailScrollHostNSView {
    private let id: String
    private let fallbackTitle: String
    private let headerView: DetailHeaderNSView
    private var sections: [DetailSectionNSView] = []
    private var placeholderView: DetailPlaceholderNSView?

    init(id: String, title: String) {
        self.id = id
        self.fallbackTitle = title
        let job = JobStore.load().first { $0.id == id }
        self.headerView = DetailHeaderNSView(title: job?.title ?? title, subtitle: Self.makeSubtitle(job))
        super.init(frame: .zero)
        documentView.addSubview(headerView)

        if let job {
            if job.lastRunAt != nil {
                let result = job.lastResult ?? ""
                let sec = DetailSectionNSView(
                    label: "上次结果",
                    text: result.isEmpty || result == "静默" ? "没有需要告诉你的事，安静结束了" : result
                )
                documentView.addSubview(sec)
                sections.append(sec)
            }
            if !job.scratch.isEmpty {
                let sec = DetailSectionNSView(label: "记事本（每次运行带着，下一次接着用）", text: job.scratch)
                documentView.addSubview(sec)
                sections.append(sec)
            }
            let promptSec = DetailSectionNSView(label: "每次运行时交代的事", text: job.prompt)
            documentView.addSubview(promptSec)
            sections.append(promptSec)
        } else {
            let ph = DetailPlaceholderNSView(text: "这个定时任务已经不在了", loading: false)
            documentView.addSubview(ph)
            placeholderView = ph
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func makeSubtitle(_ job: ScheduledJob?) -> String {
        guard let job else { return "" }
        var parts = [job.scheduleLabel]
        if let spent = job.spentLabel {
            parts.append(spent)
        } else if !job.enabled {
            parts.append("已停用")
        }
        if let ran = job.lastRunAt { parts.append("上次运行 \(PanelDetailFormat.time(ran))") }
        return parts.joined(separator: "，")
    }

    override func layoutDocument(width: CGFloat) -> CGFloat {
        let pad: CGFloat = 20
        let innerW = max(40, width - pad * 2)
        var y: CGFloat = pad
        let hh = headerView.measureHeight(width: innerW)
        headerView.frame = NSRect(x: pad, y: y, width: innerW, height: hh)
        y += hh

        if let ph = placeholderView {
            y += 18
            let phH = ph.measureHeight(width: innerW)
            ph.frame = NSRect(x: pad, y: y, width: innerW, height: phH)
            y += phH
        } else {
            for sec in sections {
                y += 18
                let sh = sec.measureHeight(width: innerW)
                sec.frame = NSRect(x: pad, y: y, width: innerW, height: sh)
                y += sh
            }
        }
        return y + pad
    }
}

// MARK: - 文字详情

@MainActor
private final class NoticeDetailNSView: DetailScrollHostNSView {
    private let headerView: DetailHeaderNSView
    private var sections: [DetailSectionNSView] = []

    init(notice: PanelNotice, openFile: @escaping (URL) -> Void) {
        let trailing: [NSView]
        if let file = notice.file, FileManager.default.fileExists(atPath: file.path) {
            trailing = [WaiOutlineButton(title: "打开页面") { openFile(file) }]
        } else {
            trailing = []
        }
        self.headerView = DetailHeaderNSView(title: notice.title, subtitle: notice.subtitle, trailing: trailing)
        super.init(frame: .zero)
        documentView.addSubview(headerView)
        for s in notice.sections {
            let sec = DetailSectionNSView(label: s.label, text: s.text)
            documentView.addSubview(sec)
            sections.append(sec)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutDocument(width: CGFloat) -> CGFloat {
        let pad: CGFloat = 20
        let innerW = max(40, width - pad * 2)
        var y: CGFloat = pad
        let hh = headerView.measureHeight(width: innerW)
        headerView.frame = NSRect(x: pad, y: y, width: innerW, height: hh)
        y += hh
        for sec in sections {
            y += 18
            let sh = sec.measureHeight(width: innerW)
            sec.frame = NSRect(x: pad, y: y, width: innerW, height: sh)
            y += sh
        }
        return y + pad
    }
}
