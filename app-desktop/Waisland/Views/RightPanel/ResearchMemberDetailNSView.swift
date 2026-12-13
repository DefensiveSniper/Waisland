import AppKit
import Combine

/// 右侧面板中的科研成员详情纯 AppKit 视图（状态、职责、最新输出、执行轨迹与可点击产物链接）。
@MainActor
final class ResearchMemberDetailNSView: DetailScrollHostNSView, RightPanelTabContentLifecycle {
    private let runID: String
    private let memberID: String
    private let store: ResearchRunStore
    private weak var surface: SurfaceState?
    private weak var chat: ChatSession?
    private let openFile: (URL) -> Void

    private var lastDetail: ResearchMemberDetail?
    private var lastLoaded = false
    private var cancellables: Set<AnyCancellable> = []
    private var chatObserved = false
    private var syncScheduled = false

    // 子视图引用
    private var skeletonView: WaiSkeletonParagraphView?
    private var headerRow: MemberDetailHeaderNSView?
    private var roleSection: MemberKickerSectionNSView?
    private var outputSection: MemberKickerSectionNSView?
    private var traceKicker: NSTextField?
    private var traceRows: [MemberTraceRowNSView] = []
    private var artifactKicker: NSTextField?
    private var artifactLinks: [ResearchLinkButtonNSView] = []
    private var emptyPlaceholder: DetailPlaceholderNSView?

    init(runID: String, memberID: String, surface: SurfaceState?, openFile: @escaping (URL) -> Void) {
        self.runID = runID
        self.memberID = memberID
        self.surface = surface
        self.chat = surface?.center.researchSession(forRunID: runID)
        self.store = surface?.center.researchStore(for: runID) ?? ResearchRunStore(runID: runID)
        self.openFile = openFile
        super.init(frame: .zero)

        store.objectWillChange
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &cancellables)
        observeChatIfAvailable()
        syncFromStore()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func panelTabWillShow() {
        observeChatIfAvailable()
        syncFromStore()
    }

    func panelTabWillUnmount() {
        cancellables.removeAll()
        chatObserved = false
    }

    private func observeChatIfAvailable() {
        if chat == nil {
            chat = surface?.center.researchSession(forRunID: runID)
        }
        guard !chatObserved, let chat else { return }
        chatObserved = true
        chat.$isBusy
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &cancellables)
        chat.$isDormant
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &cancellables)
        chat.$backgroundCommands
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &cancellables)
        chat.objectWillChange
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &cancellables)
    }

    private func scheduleSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncScheduled = false
            self.syncFromStore()
        }
    }

    private func syncFromStore() {
        observeChatIfAvailable()
        let loaded = store.lastLoadedAt != nil
        let detail: ResearchMemberDetail?
        if let chat {
            let hasBgExec = !chat.backgroundCommands.isEmpty || chat.subagents.contains { $0.state.isActive }
            detail = store.memberDetail(for: memberID, isBusy: chat.isBusy, isDormant: chat.isDormant,
                                        hasBackgroundExec: hasBgExec)
        } else {
            detail = store.memberDetail(for: memberID)
        }
        if loaded == lastLoaded, detail == lastDetail, !documentView.subviews.isEmpty {
            return
        }
        lastLoaded = loaded
        lastDetail = detail
        rebuild(loaded: loaded, detail: detail)
    }

    var memberStateForTesting: ResearchWorkerState? { lastDetail?.state }

    private func rebuild(loaded: Bool, detail: ResearchMemberDetail?) {
        documentView.subviews.forEach { $0.removeFromSuperview() }
        skeletonView = nil
        headerRow = nil
        roleSection = nil
        outputSection = nil
        traceKicker = nil
        traceRows.removeAll()
        artifactKicker = nil
        artifactLinks.removeAll()
        emptyPlaceholder = nil

        guard loaded else {
            let sk = WaiSkeletonParagraphView(lines: 7, title: true, inset: 16)
            documentView.addSubview(sk)
            skeletonView = sk
            relayoutDocument()
            return
        }

        guard let detail else {
            let ph = DetailPlaceholderNSView(text: "未找到成员「\(memberID)」的运行记录", loading: false)
            documentView.addSubview(ph)
            emptyPlaceholder = ph
            relayoutDocument()
            return
        }

        let hdr = MemberDetailHeaderNSView(name: detail.name, state: detail.state)
        documentView.addSubview(hdr)
        headerRow = hdr

        let roleText = [detail.role, detail.assignment].filter { !$0.isEmpty }.joined(separator: " · ")
        let roleSec = MemberKickerSectionNSView(kicker: "ROLE & ASSIGNMENT",
                                                body: roleText.isEmpty ? "待分配任务" : roleText,
                                                primaryBody: false)
        documentView.addSubview(roleSec)
        roleSection = roleSec

        let outputText = detail.latestOutput.isEmpty ? "尚无输出记录" : detail.latestOutput
        let outSec = MemberKickerSectionNSView(kicker: "LATEST OUTPUT", body: outputText, primaryBody: true)
        documentView.addSubview(outSec)
        outputSection = outSec

        if !detail.traceEvents.isEmpty {
            let tk = Self.makeKicker("EXECUTION TRACE")
            documentView.addSubview(tk)
            traceKicker = tk

            for (idx, event) in detail.traceEvents.enumerated() {
                let row = MemberTraceRowNSView(event: event, showDivider: idx < detail.traceEvents.count - 1)
                documentView.addSubview(row)
                traceRows.append(row)
            }
        }

        if !detail.artifactPaths.isEmpty {
            let ak = Self.makeKicker("OUTPUT ARTIFACTS")
            documentView.addSubview(ak)
            artifactKicker = ak

            for ref in detail.artifactPaths {
                let name = (ref as NSString).lastPathComponent
                let link = ResearchLinkButtonNSView(
                    title: "↗ 在右栏旁开产出文档 (\(name))",
                    color: ResearchInk.teal318,
                    fontSize: 12.5
                ) { [weak self] in
                    guard let self, let url = self.store.resolveArtifactURL(ref) else { return }
                    self.openFile(url)
                }
                documentView.addSubview(link)
                artifactLinks.append(link)
            }
        }

        relayoutDocument()
    }

    override func layoutDocument(width: CGFloat) -> CGFloat {
        let padX: CGFloat = 20
        let padY: CGFloat = 18
        let innerW = max(40, width - padX * 2)

        if let sk = skeletonView {
            sk.frame = NSRect(x: 0, y: 0, width: width, height: 220)
            return 220
        }
        if let ph = emptyPlaceholder {
            let h = ph.measureHeight(width: innerW)
            ph.frame = NSRect(x: padX, y: padY, width: innerW, height: h)
            return padY + h + padY
        }

        var y = padY
        if let hdr = headerRow {
            hdr.frame = NSRect(x: padX, y: y, width: innerW, height: 40)
            y += 40 + 18
        }
        if let sec = roleSection {
            let h = sec.measureHeight(width: innerW)
            sec.frame = NSRect(x: padX, y: y, width: innerW, height: h)
            y += h + 18
        }
        if let sec = outputSection {
            let h = sec.measureHeight(width: innerW)
            sec.frame = NSRect(x: padX, y: y, width: innerW, height: h)
            y += h + 18
        }
        if let tk = traceKicker {
            let kh = tk.fittedHeight
            tk.frame = NSRect(x: padX, y: y, width: innerW, height: kh)
            y += kh + 7
            for row in traceRows {
                let rh = row.measureHeight(width: innerW)
                row.frame = NSRect(x: padX, y: y, width: innerW, height: rh)
                y += rh
            }
            y += 18
        }
        if let ak = artifactKicker {
            let kh = ak.fittedHeight
            ak.frame = NSRect(x: padX, y: y, width: innerW, height: kh)
            y += kh + 8
            for link in artifactLinks {
                let lh = max(24, link.intrinsicContentSize.height)
                link.frame = NSRect(x: padX, y: y, width: min(innerW, link.intrinsicContentSize.width), height: lh)
                y += lh + 6
            }
        }
        return y + padY
    }

    private static func makeKicker(_ title: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 11.5, weight: .semibold)
        lbl.textColor = ResearchInk.textMuted
        lbl.configureSingleLine()
        return lbl
    }
}

@MainActor
private final class MemberDetailHeaderNSView: FlippedNSView {
    private let dotView: ResearchStatusDotNSView
    private let nameLabel = NSTextField(labelWithString: "")
    private let stateLabel = NSTextField(labelWithString: "")
    private let divider = WaiHairlineView(color: ResearchInk.hairline)

    init(name: String, state: ResearchWorkerState) {
        self.dotView = ResearchStatusDotNSView(workerState: state, size: 7)
        super.init(frame: .zero)

        nameLabel.stringValue = name
        nameLabel.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        nameLabel.textColor = ResearchInk.textPrimary
        nameLabel.configureSingleLine(truncation: .byTruncatingTail)

        stateLabel.stringValue = ResearchInk.label(for: state)
        stateLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        stateLabel.textColor = ResearchInk.textColor(for: state)
        stateLabel.alignment = .right
        stateLabel.configureSingleLine()

        addSubview(dotView)
        addSubview(nameLabel)
        addSubview(stateLabel)
        addSubview(divider)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let w = bounds.width
        let topH: CGFloat = 28
        dotView.frame = NSRect(x: 0, y: floor((topH - 7) / 2), width: 7, height: 7)

        let sw = stateLabel.fittedWidth
        let sh = stateLabel.fittedHeight
        stateLabel.frame = NSRect(x: w - sw, y: floor((topH - sh) / 2), width: sw, height: sh)

        let nh = nameLabel.fittedHeight
        nameLabel.frame = NSRect(x: 16, y: floor((topH - nh) / 2), width: max(20, stateLabel.frame.minX - 10 - 16), height: nh)
        divider.frame = NSRect(x: 0, y: bounds.height - 1, width: w, height: 1)
    }
}

@MainActor
private final class MemberKickerSectionNSView: FlippedNSView {
    private let kickerLabel = NSTextField(labelWithString: "")
    private let bodyLabel: NSTextField

    init(kicker: String, body: String, primaryBody: Bool) {
        self.bodyLabel = DetailTextFactory.label(
            body,
            font: .systemFont(ofSize: 13),
            color: primaryBody ? ResearchInk.textPrimary : ResearchInk.textSecondary,
            selectable: true,
            lineSpacing: 4.5
        )
        super.init(frame: .zero)
        kickerLabel.stringValue = kicker
        kickerLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        kickerLabel.textColor = ResearchInk.textMuted
        kickerLabel.configureSingleLine()
        addSubview(kickerLabel)
        addSubview(bodyLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func measureHeight(width: CGFloat) -> CGFloat {
        let w = max(40, width)
        return ceil(kickerLabel.fittedHeight + 7 + DetailTextFactory.measure(bodyLabel, width: w))
    }

    override func layout() {
        super.layout()
        let w = max(40, bounds.width)
        let kh = kickerLabel.fittedHeight
        let bh = DetailTextFactory.measure(bodyLabel, width: w)
        kickerLabel.frame = NSRect(x: 0, y: 0, width: w, height: kh)
        bodyLabel.frame = NSRect(x: 0, y: kh + 7, width: w, height: bh)
    }
}

@MainActor
private final class MemberTraceRowNSView: FlippedNSView {
    private let timeLabel = NSTextField(labelWithString: "")
    private let dotView = ResearchStatusDotNSView(size: 7)
    private let textLabel: NSTextField
    private let divider = WaiHairlineView(color: NSColor.white.withAlphaComponent(0.05))

    init(event: ResearchEvent, showDivider: Bool) {
        let text = event.detail.isEmpty ? event.title : (event.title.isEmpty ? event.detail : "\(event.title) · \(event.detail)")
        self.textLabel = NSTextField(wrappingLabelWithString: "")
        super.init(frame: .zero)

        textLabel.isSelectable = true
        textLabel.allowsEditingTextAttributes = false
        textLabel.attributedStringValue = Self.formatTraceText(text)

        timeLabel.stringValue = ResearchTimestamp.shortTime(event.ts)
        timeLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        timeLabel.textColor = ResearchInk.textMuted
        timeLabel.configureSingleLine()

        dotView.configure(color: Self.dotColor(for: event), size: 7)
        divider.isHidden = !showDivider

        addSubview(timeLabel)
        addSubview(dotView)
        addSubview(textLabel)
        addSubview(divider)
    }

    private static func formatTraceText(_ raw: String) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 4
        para.lineBreakMode = .byWordWrapping
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: ResearchInk.textSecondary,
            .paragraphStyle: para,
        ]
        let out = NSMutableAttributedString(string: raw, attributes: base)
        let ns = raw as NSString
        if let codeRegex = try? NSRegularExpression(pattern: "`([^`]+)`") {
            for m in codeRegex.matches(in: raw, range: NSRange(location: 0, length: ns.length)).reversed() {
                let inner = ns.substring(with: m.range(at: 1))
                out.replaceCharacters(in: m.range, with: NSAttributedString(string: inner, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: ResearchInk.paper7534,
                    .paragraphStyle: para,
                ]))
            }
        }
        let updated = out.string as NSString
        if let mentionRegex = try? NSRegularExpression(pattern: "@([A-Za-z0-9_-]+)") {
            for m in mentionRegex.matches(in: out.string, range: NSRange(location: 0, length: updated.length)) {
                out.addAttributes([
                    .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .medium),
                    .foregroundColor: ResearchInk.teal318,
                ], range: m.range)
            }
        }
        return out
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func measureHeight(width: CGFloat) -> CGFloat {
        let textW = max(40, width - 68)
        let th = DetailTextFactory.measure(textLabel, width: textW)
        return ceil(max(20, th) + 18)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let tmH = timeLabel.fittedHeight
        timeLabel.frame = NSRect(x: 0, y: 10, width: 44, height: tmH)
        dotView.frame = NSRect(x: 52, y: 14, width: 7, height: 7)
        let textW = max(40, w - 68)
        let th = DetailTextFactory.measure(textLabel, width: textW)
        textLabel.frame = NSRect(x: 68, y: 9, width: textW, height: th)
        divider.frame = NSRect(x: 0, y: h - 1, width: w, height: 1)
    }

    private static func dotColor(for event: ResearchEvent) -> NSColor {
        if event.kind.hasPrefix("ablesci_") && event.kind != "ablesci_accepted" { return WaiNSInk.waiting }
        let v = event.verdict.lowercased()
        if v == "accept" || v == "good" || v == "go" || v == "pass" || event.kind == "worker_finished" || event.kind == "wiki_indexed" || event.kind == "run_completed" {
            return WaiNSInk.done
        }
        if v == "bad" || v == "fail" || event.kind.contains("failed") { return ResearchInk.danger }
        if event.kind == "worker_spawned" { return WaiNSInk.running }
        return WaiNSInk.done
    }
}
