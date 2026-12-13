import AppKit
import Combine

/// 右侧面板里的知识库投稿：总览列表与单份详情，数据只读事件流（`wk_run.py events`）。
enum WikiSubmissions {
    struct Item: Identifiable, Equatable {
        var id: String { latest.id }
        var latest: WikiEvent
        var history: [WikiEvent]
        let date: Date?
        let name: String
        let subtitle: String
        let timeText: String

        init(latest: WikiEvent, history: [WikiEvent]) {
            self.latest = latest
            self.history = history
            date = latest.at
            name = WikiEventText.shortName(latest)
            subtitle = WikiSubmissions.subtitle(latest)
            timeText = WikiEventText.time(date)
        }
    }

    static let window: TimeInterval = 7 * 24 * 3600

    static func load() async -> [Item] {
        guard let batch = await WikiBridge.decode(WikiEventFeed.Batch.self,
                                                  ["events", "--after", "0", "--limit", "100000"])
        else { return [] }
        return items(from: batch.events)
    }

    static func items(from events: [WikiEvent], now: Date = Date()) -> [Item] {
        var history: [String: [WikiEvent]] = [:]
        var order: [String] = []
        for e in events where !e.id.isEmpty {
            if history[e.id] == nil { order.append(e.id) }
            history[e.id, default: []].append(e)
        }
        let items = order.compactMap { id -> Item? in
            guard let list = history[id], let latest = list.last else { return nil }
            let visible = list.contains { $0.source == "inbox" || $0.kind == "held" }
            guard visible else { return nil }
            let recent = latest.at.map { now.timeIntervalSince($0) < window } ?? false
            guard recent || !latest.isTerminal else { return nil }
            return Item(latest: latest, history: list)
        }
        return items.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    static func subtitle(_ e: WikiEvent) -> String {
        switch e.kind {
        case "enqueued": return e.op == "ingest" ? "收件箱资料，排队等处理" : "\(WikiEventText.who(e.agent))的投稿，排队等处理"
        case "approved": return "你已批准，正在合并"
        case "failed": return "这次没成功，稍后再试"
        case "held": return WikiEventText.heldReason(e)
        case "merged":
            let n = e.pages.count
            return n > 0 ? "改动了 \(n) 页" : "已收进"
        case "rejected", "user_rejected": return WikiEventText.declineSummary(e)
        case "reverted": return "已撤回"
        default: return WikiEventText.who(e.agent)
        }
    }

    static func nsColor(_ e: WikiEvent) -> NSColor {
        switch e.kind {
        case "merged": return WaiNSInk.done
        case "held": return WaiNSInk.waiting
        case "approved": return WaiNSInk.running
        case "failed": return PixelCardNSInk.diffRemoved
        case "enqueued": return NSColor.white.withAlphaComponent(0.45)
        default: return NSColor.white.withAlphaComponent(0.28)
        }
    }
}

/// 投稿数据的共享缓存：总览与详情标签共用一份，收到 `.wikiEventsDidArrive` 时重读。
@MainActor
final class WikiSubmissionStore: ObservableObject {
    static let shared = WikiSubmissionStore()

    @Published private(set) var items: [WikiSubmissions.Item] = []
    @Published private(set) var loaded = false
    @Published private(set) var older: [String: WikiSubmissions.Item] = [:]

    private var loading = false
    private var again = false
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: .wikiEventsDidArrive, object: nil, queue: .main) { _ in
            Task { @MainActor in WikiSubmissionStore.shared.refresh() }
        }
    }

    func item(_ id: String) -> WikiSubmissions.Item? {
        items.first { $0.id == id } ?? older[id]
    }

    func ensureLoaded() {
        if !loaded { refresh() }
    }

    func refresh() {
        guard !loading else { again = true; return }
        loading = true
        Task {
            let fresh = await WikiSubmissions.load()
            if items != fresh { items = fresh }
            if !loaded { loaded = true }
            loading = false
            if again { again = false; refresh() }
        }
    }

    func loadOlder(_ id: String) async {
        guard item(id) == nil,
              let batch = await WikiBridge.decode(WikiEventFeed.Batch.self,
                                                  ["events", "--after", "0", "--limit", "100000"]) else { return }
        let list = batch.events.filter { $0.id == id }
        if let latest = list.last { older[id] = WikiSubmissions.Item(latest: latest, history: list) }
    }
}

// MARK: - 总览（纯 AppKit）

@MainActor
final class WikiSubmissionsNSView: DetailScrollHostNSView, RightPanelTabContentLifecycle {
    private enum Filter: CaseIterable, Equatable {
        case all, processing, held, merged, declined
        var label: String {
            switch self {
            case .all: return "全部"
            case .processing: return "处理中"
            case .held: return "等你确认"
            case .merged: return "已收进"
            case .declined: return "没有纳入"
            }
        }
        func matches(_ e: WikiEvent) -> Bool {
            switch self {
            case .all: return true
            case .processing: return e.isProcessing
            case .held: return e.kind == "held"
            case .merged: return e.kind == "merged"
            case .declined: return e.isDeclined || e.kind == "reverted"
            }
        }
    }

    private static let sections: [(title: String, kinds: Set<String>)] = [
        ("等你确认", ["held"]),
        ("正在合并", ["approved"]),
        ("这次没成功，稍后再试", ["failed"]),
        ("排队等处理", ["enqueued"]),
        ("已收进", ["merged"]),
        ("没有纳入", ["rejected", "user_rejected"]),
        ("已撤回", ["reverted"]),
    ]
    private static let foldAfter = 8

    private struct RenderSnapshot: Equatable {
        let loaded: Bool
        let items: [WikiSubmissions.Item]
        let filter: Filter
        let expanded: Set<String>
    }

    private let open: (RightPanelTab.Kind) -> Void
    private let store = WikiSubmissionStore.shared
    private var filter: Filter = .all
    private var expanded: Set<String> = []
    private var lastSnapshot: RenderSnapshot?
    private var syncScheduled = false
    private var isTabHidden = false
    private var cancellable: AnyCancellable?

    private let titleLabel = NSTextField(labelWithString: "知识库投稿")
    private let subLabel = NSTextField(labelWithString: "最近一周的投稿，和还没处理完的")
    private var filterPills: [WikiFilterPillNSView] = []
    private var skeletonView: WaiSkeletonRowsView?
    private var emptyLabel: NSTextField?
    private var sectionBlocks: [(header: NSTextField, rows: [WikiSubmissionRowNSView], toggle: WikiFoldButtonNSView?)] = []

    init(open: @escaping (RightPanelTab.Kind) -> Void) {
        self.open = open
        super.init(frame: .zero)

        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = RightPanelNSInk.text
        titleLabel.configureSingleLine()

        subLabel.font = .systemFont(ofSize: 12)
        subLabel.textColor = RightPanelNSInk.tertiaryText
        subLabel.configureSingleLine()

        documentView.addSubview(titleLabel)
        documentView.addSubview(subLabel)

        cancellable = store.objectWillChange.sink { [weak self] _ in
            self?.scheduleSync()
        }
        store.ensureLoaded()
        syncIfNeeded()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func panelTabWillHide() {
        isTabHidden = true
        // 隐藏时移出骨架视图，使 WaiSkeletonRowsView 停掉扫光动画
        skeletonView?.removeFromSuperview()
    }

    func panelTabWillShow() {
        isTabHidden = false
        if let sk = skeletonView, sk.superview == nil {
            documentView.addSubview(sk)
            relayoutDocument()
        }
        syncIfNeeded()
    }

    func panelTabWillUnmount() {
        isTabHidden = true
        cancellable?.cancel()
        cancellable = nil
        skeletonView?.removeFromSuperview()
    }

    override func viewDidHide() {
        super.viewDidHide()
        skeletonView?.removeFromSuperview()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        if !isTabHidden, let sk = skeletonView, sk.superview == nil {
            documentView.addSubview(sk)
            relayoutDocument()
        }
    }

    private func scheduleSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncScheduled = false
            self.syncIfNeeded()
        }
    }

    private func syncIfNeeded() {
        let snapshot = RenderSnapshot(loaded: store.loaded, items: store.items, filter: filter, expanded: expanded)
        guard snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot
        rebuild()
    }

    private func rebuild() {
        filterPills.forEach { $0.removeFromSuperview() }
        filterPills.removeAll()
        skeletonView?.removeFromSuperview()
        skeletonView = nil
        emptyLabel?.removeFromSuperview()
        emptyLabel = nil
        for blk in sectionBlocks {
            blk.header.removeFromSuperview()
            blk.rows.forEach { $0.removeFromSuperview() }
            blk.toggle?.removeFromSuperview()
        }
        sectionBlocks.removeAll()

        let items = store.items
        if store.loaded {
            for f in Filter.allCases {
                let n = items.filter { f.matches($0.latest) }.count
                if f == .all || n > 0 {
                    let pill = WikiFilterPillNSView(title: "\(f.label) \(n)", selected: filter == f) { [weak self] in
                        self?.filter = f
                        self?.syncIfNeeded()
                    }
                    documentView.addSubview(pill)
                    filterPills.append(pill)
                }
            }
        }

        if !store.loaded {
            let sk = WaiSkeletonRowsView(count: 6, rowHeight: 52, horizontalPadding: 20)
            if !isTabHidden, !isHiddenOrHasHiddenAncestor {
                documentView.addSubview(sk)
            }
            skeletonView = sk
        } else {
            let visible = items.filter { filter.matches($0.latest) }
            if visible.isEmpty {
                let lbl = NSTextField(labelWithString: filter == .all ? "最近没有投稿" : "这一类里没有投稿")
                lbl.font = .systemFont(ofSize: 13)
                lbl.textColor = RightPanelNSInk.tertiaryText
                lbl.alignment = .center
                lbl.configureSingleLine()
                documentView.addSubview(lbl)
                emptyLabel = lbl
            } else {
                for sec in Self.sections {
                    let rows = visible.filter { sec.kinds.contains($0.latest.kind) }
                    guard !rows.isEmpty else { continue }
                    let isOpen = expanded.contains(sec.title)
                    let shown = isOpen ? rows : Array(rows.prefix(Self.foldAfter))
                    let hdr = NSTextField(labelWithString: rows.count > 1 ? "\(sec.title) \(rows.count) 份" : sec.title)
                    hdr.font = .systemFont(ofSize: 11.5, weight: .medium)
                    hdr.textColor = RightPanelNSInk.tertiaryText
                    hdr.configureSingleLine()
                    documentView.addSubview(hdr)

                    let rowViews = shown.map { item -> WikiSubmissionRowNSView in
                        let v = WikiSubmissionRowNSView(item: item) { [weak self] in
                            self?.open(.detail(.wikiSubmission(WikiSubmissionRef(event: item.latest))))
                        }
                        documentView.addSubview(v)
                        return v
                    }

                    var toggleBtn: WikiFoldButtonNSView?
                    if rows.count > Self.foldAfter {
                        let btn = WikiFoldButtonNSView(title: isOpen ? "收起" : "往下还有 \(rows.count - Self.foldAfter) 份") { [weak self] in
                            guard let self else { return }
                            if isOpen { self.expanded.remove(sec.title) } else { self.expanded.insert(sec.title) }
                            self.syncIfNeeded()
                        }
                        documentView.addSubview(btn)
                        toggleBtn = btn
                    }
                    sectionBlocks.append((hdr, rowViews, toggleBtn))
                }
            }
        }

        relayoutDocument()
    }

    override func layoutDocument(width: CGFloat) -> CGFloat {
        let innerW = max(40, width - 40)
        var y: CGFloat = 20

        let th = titleLabel.fittedHeight
        titleLabel.frame = NSRect(x: 20, y: y, width: innerW, height: th)
        y += th + 4
        let sh = subLabel.fittedHeight
        subLabel.frame = NSRect(x: 20, y: y, width: innerW, height: sh)
        y += sh

        if !filterPills.isEmpty {
            y += 16
            var cx: CGFloat = 20
            var lineH: CGFloat = 0
            for pill in filterPills {
                let s = pill.intrinsicContentSize
                if cx > 20 && cx + s.width > width - 20 {
                    cx = 20
                    y += lineH + 6
                    lineH = 0
                }
                pill.frame = NSRect(x: cx, y: y, width: s.width, height: s.height)
                cx += s.width + 6
                lineH = max(lineH, s.height)
            }
            y += lineH + 6
        }

        if let sk = skeletonView {
            y += 12
            let h = sk.preferredHeight
            sk.frame = NSRect(x: 0, y: y, width: width, height: h)
            y += h
        } else if let empty = emptyLabel {
            y += 40
            let eh = empty.fittedHeight
            empty.frame = NSRect(x: 20, y: y, width: innerW, height: eh)
            y += eh
        } else {
            for blk in sectionBlocks {
                y += 18
                let hh = blk.header.fittedHeight
                blk.header.frame = NSRect(x: 20, y: y, width: innerW, height: hh)
                y += hh + 6
                for row in blk.rows {
                    let rh = row.preferredHeight
                    row.frame = NSRect(x: 0, y: y, width: width, height: rh)
                    y += rh
                }
                if let toggle = blk.toggle {
                    let s = toggle.intrinsicContentSize
                    toggle.frame = NSRect(x: 0, y: y, width: min(width, s.width), height: s.height)
                    y += s.height
                }
            }
        }
        return y + 24
    }
}

@MainActor
private final class WikiFilterPillNSView: FlippedNSView {
    private let onTap: () -> Void
    private let label = NSTextField(labelWithString: "")

    init(title: String, selected: Bool, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = (selected ? NSColor.white.withAlphaComponent(0.88) : RightPanelNSInk.hoverFill).cgColor

        label.stringValue = title
        label.font = .systemFont(ofSize: 12, weight: selected ? .semibold : .regular)
        label.textColor = selected ? NSColor.black.withAlphaComponent(0.85) : RightPanelNSInk.secondaryText
        label.alignment = .center
        label.configureSingleLine()
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.fittedWidth + 20, height: label.fittedHeight + 10)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let lh = label.fittedHeight
        label.frame = NSRect(x: 10, y: floor((bounds.height - lh) / 2), width: max(0, bounds.width - 20), height: lh)
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }
}

@MainActor
private final class WikiSubmissionRowNSView: FlippedNSView {
    private let onTap: () -> Void
    private let dot = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let subLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var hovering = false {
        didSet {
            layer?.backgroundColor = hovering ? RightPanelNSInk.hoverFill.cgColor : NSColor.clear.cgColor
        }
    }

    var preferredHeight: CGFloat { ceil(nameLabel.fittedHeight + 3 + subLabel.fittedHeight + 20) }

    init(item: WikiSubmissions.Item, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true

        dot.wantsLayer = true
        dot.layer?.backgroundColor = WikiSubmissions.nsColor(item.latest).cgColor
        dot.layer?.cornerRadius = 4.5
        addSubview(dot)

        nameLabel.stringValue = item.name
        nameLabel.font = .systemFont(ofSize: 13.5)
        nameLabel.textColor = RightPanelNSInk.text
        nameLabel.configureSingleLine(truncation: .byTruncatingMiddle)
        addSubview(nameLabel)

        subLabel.stringValue = item.subtitle
        subLabel.font = .systemFont(ofSize: 12)
        subLabel.textColor = RightPanelNSInk.tertiaryText
        subLabel.configureSingleLine(truncation: .byTruncatingTail)
        addSubview(subLabel)

        timeLabel.stringValue = item.timeText
        timeLabel.font = .systemFont(ofSize: 11.5)
        timeLabel.textColor = RightPanelNSInk.tertiaryText
        timeLabel.alignment = .right
        timeLabel.configureSingleLine()
        addSubview(timeLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func layout() {
        super.layout()
        let h = bounds.height
        dot.frame = NSRect(x: 20, y: floor((h - 9) / 2), width: 9, height: 9)
        let tw = timeLabel.fittedWidth
        let tH = timeLabel.fittedHeight
        timeLabel.frame = NSRect(x: bounds.width - 20 - tw, y: floor((h - tH) / 2), width: tw, height: tH)

        let textX: CGFloat = 20 + 9 + 12
        let textW = max(20, timeLabel.frame.minX - 8 - textX)
        let nh = nameLabel.fittedHeight
        let sh = subLabel.fittedHeight
        let topY = floor((h - (nh + 3 + sh)) / 2)
        nameLabel.frame = NSRect(x: textX, y: topY, width: textW, height: nh)
        subLabel.frame = NSRect(x: textX, y: topY + nh + 3, width: textW, height: sh)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }
}

@MainActor
private final class WikiFoldButtonNSView: FlippedNSView {
    private let onTap: () -> Void
    private let label = NSTextField(labelWithString: "")

    init(title: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        label.stringValue = title
        label.font = .systemFont(ofSize: 12)
        label.textColor = WaiNSInk.running
        label.configureSingleLine()
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.fittedWidth + 40, height: label.fittedHeight + 16)
    }

    override func layout() {
        super.layout()
        let lh = label.fittedHeight
        label.frame = NSRect(x: 20, y: 8, width: max(0, bounds.width - 40), height: lh)
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }
}

// MARK: - 单份详情（纯 AppKit）

@MainActor
final class WikiSubmissionDetailNSView: DetailScrollHostNSView, RightPanelTabContentLifecycle {
    private struct RenderSnapshot: Equatable {
        let item: WikiSubmissions.Item?
        let loading: Bool
        let busy: Bool
    }

    private let ref: WikiSubmissionRef
    private let open: (RightPanelTab.Kind) -> Void
    private let store = WikiSubmissionStore.shared

    private var lookedUp = false
    private var busy = false
    private var lastSnapshot: RenderSnapshot?
    private var syncScheduled = false
    private var cancellable: AnyCancellable?
    private var lookupTask: Task<Void, Never>?

    private var placeholderView: DetailPlaceholderNSView?
    private var titleLabel: NSTextField?
    private var statusPill: WikiStatusPillNSView?
    private var originLabel: NSTextField?
    private var historySectionLabel: NSTextField?
    private var historyRows: [WikiHistoryRowNSView] = []
    private var pagesSectionLabel: NSTextField?
    private var pageRows: [WikiPageRowNSView] = []
    private var actionButtons: [WaiOutlineButton] = []

    init(ref: WikiSubmissionRef, open: @escaping (RightPanelTab.Kind) -> Void) {
        self.ref = ref
        self.open = open
        super.init(frame: .zero)

        cancellable = store.objectWillChange.sink { [weak self] _ in
            self?.scheduleSync()
        }
        syncIfNeeded()

        lookupTask = Task { [weak self] in
            guard let self else { return }
            self.store.ensureLoaded()
            if self.store.item(ref.id) == nil {
                await self.store.loadOlder(ref.id)
            }
            guard !Task.isCancelled else { return }
            self.lookedUp = true
            self.syncIfNeeded()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { lookupTask?.cancel() }

    func panelTabWillShow() {
        syncIfNeeded()
    }

    func panelTabWillUnmount() {
        cancellable?.cancel()
        cancellable = nil
        lookupTask?.cancel()
        lookupTask = nil
    }

    private func scheduleSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncScheduled = false
            self.syncIfNeeded()
        }
    }

    private func syncIfNeeded() {
        let item = store.item(ref.id)
        let snapshot = RenderSnapshot(item: item, loading: !(store.loaded && lookedUp), busy: busy)
        guard snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot
        rebuild(item: item)
    }

    private func rebuild(item: WikiSubmissions.Item?) {
        documentView.subviews.forEach { $0.removeFromSuperview() }
        placeholderView = nil
        titleLabel = nil
        statusPill = nil
        originLabel = nil
        historySectionLabel = nil
        historyRows.removeAll()
        pagesSectionLabel = nil
        pageRows.removeAll()
        actionButtons.removeAll()

        guard let item else {
            let ph = DetailPlaceholderNSView(
                text: "事件流里找不到这份投稿",
                loading: !(store.loaded && lookedUp)
            )
            documentView.addSubview(ph)
            placeholderView = ph
            relayoutDocument()
            return
        }

        let e = item.latest
        let t = DetailTextFactory.label(WikiEventText.shortName(e), font: .systemFont(ofSize: 16, weight: .semibold),
                                        color: RightPanelNSInk.text)
        documentView.addSubview(t)
        titleLabel = t

        let pill = WikiStatusPillNSView(title: Self.statusLabel(e), color: WikiSubmissions.nsColor(e))
        documentView.addSubview(pill)
        statusPill = pill

        let orig = DetailTextFactory.label(Self.origin(item), font: .systemFont(ofSize: 12),
                                           color: RightPanelNSInk.tertiaryText)
        documentView.addSubview(orig)
        originLabel = orig

        let hSec = makeSectionLabel("经过")
        documentView.addSubview(hSec)
        historySectionLabel = hSec

        for (idx, step) in item.history.enumerated() {
            let row = WikiHistoryRowNSView(
                color: WikiSubmissions.nsColor(step),
                text: Self.stepText(step),
                note: Self.stepNote(step),
                time: WikiEventText.time(step.at),
                isLast: idx == item.history.count - 1
            )
            documentView.addSubview(row)
            historyRows.append(row)
        }

        let pages = Self.pagesOf(item)
        if !pages.isEmpty {
            let pSec = makeSectionLabel(e.kind == "merged" ? "改动的页面" : "会改动的页面")
            documentView.addSubview(pSec)
            pagesSectionLabel = pSec
            for page in pages {
                let row = WikiPageRowNSView(page: page) { [weak self] url in
                    self?.open(.file(url))
                }
                documentView.addSubview(row)
                pageRows.append(row)
            }
        }

        switch e.kind {
        case "held":
            let approveBtn = WaiOutlineButton(title: "批准") { [weak self] in self?.decide(e.id, approve: true) }
            approveBtn.isEnabled = !busy
            let rejectBtn = WaiOutlineButton(title: "拒绝") { [weak self] in self?.decide(e.id, approve: false) }
            rejectBtn.isEnabled = !busy
            let rawBtn = WaiOutlineButton(title: "看原稿") { [weak self] in self?.showHeldFile(e.id) }
            actionButtons = [approveBtn, rejectBtn, rawBtn]
        case "merged":
            if let at = e.at {
                let diffBtn = WaiOutlineButton(title: "看改动") { [weak self] in
                    self?.open(.detail(.wikiChange(WikiChangeRef(event: e, at: at))))
                }
                actionButtons = [diffBtn]
            }
        default:
            break
        }
        actionButtons.forEach { documentView.addSubview($0) }

        relayoutDocument()
    }

    override func layoutDocument(width: CGFloat) -> CGFloat {
        let pad: CGFloat = 20
        let innerW = max(40, width - pad * 2)

        if let ph = placeholderView {
            let phH = ph.measureHeight(width: width)
            ph.frame = NSRect(x: 0, y: 20, width: width, height: phH)
            return phH + 40
        }

        var y: CGFloat = pad
        if let t = titleLabel {
            let th = DetailTextFactory.measure(t, width: innerW)
            t.frame = NSRect(x: pad, y: y, width: innerW, height: th)
            y += th
        }

        if let pill = statusPill, let orig = originLabel {
            y += 10
            let ps = pill.intrinsicContentSize
            let origW = max(20, innerW - ps.width - 8)
            let oh = DetailTextFactory.measure(orig, width: origW)
            let rowH = max(ps.height, oh)
            pill.frame = NSRect(x: pad, y: y + floor((rowH - ps.height) / 2), width: ps.width, height: ps.height)
            orig.frame = NSRect(x: pad + ps.width + 8, y: y + floor((rowH - oh) / 2), width: origW, height: oh)
            y += rowH
        }

        if let hSec = historySectionLabel {
            y += 24
            let hh = hSec.fittedHeight
            hSec.frame = NSRect(x: pad, y: y, width: innerW, height: hh)
            y += hh + 10
            for row in historyRows {
                let rh = row.measureHeight(width: max(20, innerW - 4))
                row.frame = NSRect(x: pad + 4, y: y, width: max(20, innerW - 4), height: rh)
                y += rh
            }
        }

        if let pSec = pagesSectionLabel {
            y += 24
            let ph = pSec.fittedHeight
            pSec.frame = NSRect(x: pad, y: y, width: innerW, height: ph)
            y += ph + 10
            for (i, row) in pageRows.enumerated() {
                if i > 0 { y += 6 }
                let rh = row.preferredHeight
                row.frame = NSRect(x: pad, y: y, width: innerW, height: rh)
                y += rh
            }
        }

        if !actionButtons.isEmpty {
            y += 24
            var bx = pad
            var maxH: CGFloat = 0
            for btn in actionButtons {
                let s = btn.intrinsicContentSize
                btn.frame = NSRect(x: bx, y: y, width: s.width, height: s.height)
                bx += s.width + 8
                maxH = max(maxH, s.height)
            }
            y += maxH
        }

        return y + pad
    }

    private func makeSectionLabel(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = .systemFont(ofSize: 11.5, weight: .medium)
        lbl.textColor = RightPanelNSInk.tertiaryText
        lbl.configureSingleLine()
        return lbl
    }

    private func decide(_ id: String, approve: Bool) {
        busy = true
        actionButtons.forEach { if $0.title == "批准" || $0.title == "拒绝" { $0.isEnabled = false } }
        Task { [weak self] in
            let ok = await WikiBridge.run([approve ? "approve" : "reject", id]) != nil
            WikiEventFeed.shared.poll()
            if ok, approve { WikiTickScheduler.shared.kick(after: 5) }
            guard let self else { return }
            self.busy = false
            self.syncIfNeeded()
        }
    }

    private func showHeldFile(_ id: String) {
        Task { [weak self] in
            if let detail = await WikiBridge.heldDetail(id), !detail.path.isEmpty {
                self?.open(.file(URL(fileURLWithPath: detail.path)))
            }
        }
    }

    private static func statusLabel(_ e: WikiEvent) -> String {
        switch e.kind {
        case "enqueued": return "排队等处理"
        case "approved": return "正在合并"
        case "failed": return "稍后再试"
        case "held": return "等你确认"
        case "merged": return "已收进"
        case "rejected": return "没有纳入"
        case "user_rejected": return "你没有批准"
        case "reverted": return "已撤回"
        default: return e.kind
        }
    }

    private static func origin(_ item: WikiSubmissions.Item) -> String {
        let first = item.history.first
        let from = item.latest.op == "ingest" ? "来自收件箱" : "来自\(WikiEventText.who(item.latest.agent))"
        guard let at = first?.at else { return from }
        return "\(from)，\(WikiEventText.time(at)) 收到"
    }

    private static func stepText(_ e: WikiEvent) -> String {
        switch e.kind {
        case "enqueued": return e.op == "ingest" ? "收到资料" : "收到投稿"
        case "failed": return e.attempt > 0 ? "第 \(e.attempt) 次处理没成功" : "这次处理没成功"
        case "held": return "等你确认：\(WikiEventText.heldReason(e))"
        case "approved": return "你批准了，开始合并"
        case "user_rejected": return "你没有批准"
        case "merged": return "已收进知识库"
        case "rejected": return "没有纳入"
        case "reverted": return "已撤回"
        default: return e.kind
        }
    }

    private static func stepNote(_ e: WikiEvent) -> String {
        switch e.kind {
        case "merged": return e.summary.isEmpty ? e.reason : e.summary
        case "failed", "rejected", "held": return e.reason
        default: return ""
        }
    }

    private static func pagesOf(_ item: WikiSubmissions.Item) -> [String] {
        if let e = item.history.last(where: { !$0.pages.isEmpty }) { return e.pages }
        return item.latest.target.isEmpty ? [] : [item.latest.target]
    }
}

@MainActor
private final class WikiStatusPillNSView: FlippedNSView {
    private let label = NSTextField(labelWithString: "")

    init(title: String, color: NSColor) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = color.withAlphaComponent(0.15).cgColor
        label.stringValue = title
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = color
        label.alignment = .center
        label.configureSingleLine()
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.fittedWidth + 20, height: label.fittedHeight + 8)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let lh = label.fittedHeight
        label.frame = NSRect(x: 10, y: floor((bounds.height - lh) / 2), width: max(0, bounds.width - 20), height: lh)
    }
}

@MainActor
private final class WikiHistoryRowNSView: FlippedNSView {
    private let isLast: Bool
    private let dot = NSView()
    private var line: NSView?
    private let textLabel: NSTextField
    private var noteLabel: NSTextField?
    private let timeLabel: NSTextField

    init(color: NSColor, text: String, note: String, time: String, isLast: Bool) {
        self.isLast = isLast
        self.textLabel = DetailTextFactory.label(text, font: .systemFont(ofSize: 13.5), color: RightPanelNSInk.text)
        self.timeLabel = DetailTextFactory.label(time, font: .systemFont(ofSize: 11.5),
                                                 color: RightPanelNSInk.tertiaryText)
        super.init(frame: .zero)

        dot.wantsLayer = true
        dot.layer?.backgroundColor = color.cgColor
        dot.layer?.cornerRadius = 5
        addSubview(dot)

        if !isLast {
            let l = NSView()
            l.wantsLayer = true
            l.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            addSubview(l)
            line = l
        }

        addSubview(textLabel)
        if !note.isEmpty {
            let n = DetailTextFactory.label(note, font: .systemFont(ofSize: 12),
                                            color: RightPanelNSInk.secondaryText,
                                            selectable: true, lineSpacing: 2)
            addSubview(n)
            noteLabel = n
        }
        addSubview(timeLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func measureHeight(width: CGFloat) -> CGFloat {
        let textW = max(20, width - 24)
        var y = DetailTextFactory.measure(textLabel, width: textW)
        if let n = noteLabel { y += 3 + DetailTextFactory.measure(n, width: textW) }
        y += 3 + DetailTextFactory.measure(timeLabel, width: textW)
        return ceil(y + (isLast ? 0 : 16))
    }

    override func layout() {
        super.layout()
        let textW = max(20, bounds.width - 24)
        dot.frame = NSRect(x: 0, y: 4, width: 10, height: 10)
        line?.frame = NSRect(x: 4, y: 17, width: 2, height: max(0, bounds.height - 17))

        var y: CGFloat = 0
        let th = DetailTextFactory.measure(textLabel, width: textW)
        textLabel.frame = NSRect(x: 24, y: y, width: textW, height: th)
        y += th
        if let n = noteLabel {
            y += 3
            let nh = DetailTextFactory.measure(n, width: textW)
            n.frame = NSRect(x: 24, y: y, width: textW, height: nh)
            y += nh
        }
        y += 3
        let timeH = DetailTextFactory.measure(timeLabel, width: textW)
        timeLabel.frame = NSRect(x: 24, y: y, width: textW, height: timeH)
    }
}

@MainActor
private final class WikiPageRowNSView: FlippedNSView {
    private let fileURL: URL
    private let exists: Bool
    private let onOpen: (URL) -> Void
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var arrow: NSImageView?

    var preferredHeight: CGFloat { ceil(label.fittedHeight + 18) }

    init(page: String, onOpen: @escaping (URL) -> Void) {
        let url = URL(fileURLWithPath: WikiBridge.root).appendingPathComponent(page)
        self.fileURL = url
        self.exists = FileManager.default.fileExists(atPath: url.path)
        self.onOpen = onOpen
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = RightPanelNSInk.hoverFill.cgColor

        var name = page.hasPrefix("wiki/") ? String(page.dropFirst(5)) : page
        if name.hasSuffix(".md") { name = String(name.dropLast(3)) }

        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        icon.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        icon.contentTintColor = RightPanelNSInk.icon
        addSubview(icon)

        label.stringValue = name
        label.font = .systemFont(ofSize: 13)
        label.textColor = exists ? RightPanelNSInk.text : RightPanelNSInk.tertiaryText
        label.configureSingleLine(truncation: .byTruncatingMiddle)
        addSubview(label)

        if exists {
            let a = NSImageView()
            let acfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .regular)
            a.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: nil)?.withSymbolConfiguration(acfg)
            a.contentTintColor = RightPanelNSInk.tertiaryText
            addSubview(a)
            arrow = a
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    override func layout() {
        super.layout()
        let h = bounds.height
        icon.frame = NSRect(x: 12, y: floor((h - 14) / 2), width: 14, height: 14)
        let rightSpace: CGFloat = arrow != nil ? 28 : 12
        let lh = label.fittedHeight
        label.frame = NSRect(x: 34, y: floor((h - lh) / 2), width: max(0, bounds.width - 34 - rightSpace), height: lh)
        arrow?.frame = NSRect(x: bounds.width - 24, y: floor((h - 12) / 2), width: 12, height: 12)
    }

    override func mouseUp(with event: NSEvent) {
        guard exists, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onOpen(fileURL)
    }
}
