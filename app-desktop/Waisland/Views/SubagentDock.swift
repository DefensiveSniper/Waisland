import AppKit
import Combine
import QuartzCore
import SwiftUI

/// 输入框顶部的后台工作任务卡(定稿见 docs/mockups/background-work.html)。
/// 默认折叠成一行,有子智能体在跑就带扫光;点开每个子智能体一行,可定位到会话里派出它的
/// 那一步,也可单独停止。全部结束后留一行结果,没有失败的几秒后自动收起。
struct SubagentDock: View {
    @ObservedObject var vm: SurfaceState
    @ObservedObject var chat: ChatSession
    @ObservedObject private var cluster: BotCluster
    @State private var expanded = false

    init(vm: SurfaceState, chat: ChatSession) {
        self.vm = vm
        self.chat = chat
        _cluster = ObservedObject(wrappedValue: vm.center.botCluster)
    }

    /// 主会话的卡上再列工单(id 以 `ticket:` 开头)。
    private var records: [SubagentRecord] {
        let tickets = chat.role == .main ? vm.center.ticketDockRecords() : []
        return chat.dockedSubagents.compactMap { chat.subagent($0) } + tickets
    }

    var body: some View {
        let records = records
        if !records.isEmpty {
            let active = records.contains { $0.state.isActive }
            // 底边贴着会话区分隔线:只圆上角、不描底边,展开时各行在标题行上方往上长。
            VStack(spacing: 0) {
                if expanded {
                    ForEach(records) { record in
                        row(record)
                        Rectangle().fill(.white.opacity(0.06)).frame(height: 1)
                    }
                }
                header(records, active: active)
            }
            .background(.white.opacity(0.035), in: Self.shape)
            .overlay {
                if active { SubagentSheen().clipShape(Self.shape) }
            }
            .overlay(TopOpenOutline(radius: 10).stroke(.white.opacity(0.08), lineWidth: 1))
            .animation(.easeOut(duration: 0.18), value: expanded)
        }
    }

    private static let shape = UnevenRoundedRectangle(topLeadingRadius: 10, bottomLeadingRadius: 0,
                                                      bottomTrailingRadius: 0, topTrailingRadius: 10,
                                                      style: .continuous)

    private func header(_ records: [SubagentRecord], active: Bool) -> some View {
        HStack(spacing: 8) {
            PixelLogo(state: Self.headerState(records), size: 14)
            Text(Self.headline(records))
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
            Spacer(minLength: 4)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(Self.totalClock(records, now: context.date, active: active))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.4))
            }
            if !active {
                Button { vm.center.dismissSubagentDock(chat) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .buttonStyle(.plain)
            }
            Image(systemName: expanded ? "chevron.down" : "chevron.up")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.4))
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
    }

    private func row(_ record: SubagentRecord) -> some View {
        HStack(spacing: 9) {
            Circle()
                .fill(Self.tint(record.state))
                .frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.name)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
                Text(record.statusLine)
                    .font(.system(size: 11))
                    .foregroundStyle(Self.statusColor(record.state))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            if record.state.isActive {
                Text("第 \(max(record.externalStepCount ?? record.steps.count, 1)) 步")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.36))
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(SubagentRecord.clock(record.elapsed(now: context.date)))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.36))
            }
            if record.messageID != nil {
                textButton("定位", color: .white.opacity(0.5)) { vm.center.revealSubagent(chat, record.id) }
            }
            if record.state.isActive {
                textButton("停止", color: Color(red: 1, green: 0.54, blue: 0.54)) {
                    if let ticket = record.ticketID {
                        vm.center.abortTicketTurn(ticket)
                    } else {
                        vm.center.stopSubagent(chat, record.id)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture {
            if let ticket = record.ticketID {
                vm.showTicket(ticket)
            } else {
                SubagentViewerWindowController.shared.show(thread: record.id)
            }
        }
    }

    private func textButton(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11)).foregroundStyle(color)
        }
        .buttonStyle(.plain)
    }

    static func headline(_ records: [SubagentRecord]) -> String {
        let running = records.filter { $0.state.isActive }.count
        let waiting = records.filter { $0.state == .waiting }.count
        if running > 0 {
            var text = "后台有 \(running) 项工作在进行"
            if waiting > 0 { text += "，其中 \(waiting) 项等你确认" }
            return text
        }
        let done = records.filter { $0.state == .done }.count
        let failed = records.filter { $0.state == .failed }.count
        let stopped = records.filter { $0.state == .stopped }.count
        var parts: [String] = []
        if done > 0 { parts.append("\(done) 项完成") }
        if failed > 0 { parts.append("\(failed) 项失败") }
        if stopped > 0 { parts.append("\(stopped) 项已停止") }
        return "后台工作已结束" + (parts.isEmpty ? "" : "，" + parts.joined(separator: "，"))
    }

    static func totalClock(_ records: [SubagentRecord], now: Date, active: Bool) -> String {
        guard let start = records.map(\.startedAt).min() else { return "" }
        let end = active ? now : (records.compactMap(\.endedAt).max() ?? now)
        let clock = SubagentRecord.clock(end.timeIntervalSince(start))
        return active ? clock : "共 " + clock
    }

    static func headerState(_ records: [SubagentRecord]) -> SessionDotState {
        if records.contains(where: { $0.state == .waiting }) { return .waiting }
        if records.contains(where: { $0.state == .running }) { return .running }
        if records.contains(where: { $0.state == .failed }) { return .waiting }
        return .unreadDone
    }

    static func tint(_ state: SubagentRecord.State) -> Color {
        switch state {
        case .running: return WaiInk.running
        case .waiting: return WaiInk.waiting
        case .done:    return WaiInk.done
        case .failed:  return Color(red: 1, green: 0.36, blue: 0.36)
        case .stopped: return WaiInk.mute
        }
    }

    static func statusColor(_ state: SubagentRecord.State) -> Color {
        switch state {
        case .running: return .white.opacity(0.45)
        case .waiting: return WaiInk.waiting.opacity(0.9)
        case .done:    return WaiInk.done.opacity(0.85)
        case .failed:  return Color(red: 1, green: 0.45, blue: 0.45)
        case .stopped: return .white.opacity(0.4)
        }
    }
}

/// 任务卡描边:左、上、右三边,底边留给分隔线。
struct TopOpenOutline: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.width / 2, rect.height)
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r,
                 startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r,
                 startAngle: .degrees(270), endAngle: .degrees(360), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return p
    }
}

/// 扫光:顶边一道蓝色亮线加一层很淡的斜向光,循环扫过(2.2s 一趟,按时刻算,每秒 30 帧)。
/// 只在有子智能体运行时挂上。
struct SubagentSheen: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var themeStore = ThemeStore.shared

    init() {}

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            sheen(phase: -0.4 + 1.45 * context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2)
        }
        .allowsHitTesting(false)
    }

    private func sheen(phase: CGFloat) -> some View {
        let themedSpec = themeStore.active.slot(.chatDockSheen)
            .flatMap { themeStore.isOrnamentActive(for: $0.requiredLevel) ? $0 : nil }
        let bandColor: Color = themedSpec != nil
            ? themeStore.active.tokens.dockSheen.swiftUIColor.opacity(0.09)
            : WaiInk.running.opacity(0.08)
        let lineColors: [Color] = {
            if let spec = themedSpec {
                let parsed = (spec.colors ?? []).compactMap { ThemeColor(hex: $0)?.swiftUIColor }
                if parsed.count >= 2 { return parsed }
                return [.clear, themeStore.active.tokens.dockSheen.swiftUIColor, .clear]
            }
            return [.clear, WaiInk.running, .clear]
        }()

        return GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [.clear, bandColor, .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: w * 0.45)
                    .offset(x: phase * w)
                LinearGradient(colors: lineColors,
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: w * 0.35, height: 1.5)
                    .offset(x: phase * w)
            }
            .frame(width: w, height: geo.size.height, alignment: .topLeading)
        }
    }
}

// MARK: - 纯 AppKit 后台工作任务卡(GPU 扫光 + 原生时钟)

@MainActor
final class SubagentDockNSView: FlippedNSView {
    private weak var vm: SurfaceState?
    private weak var chat: ChatSession?
    private var cancellables: Set<AnyCancellable> = []
    private var refreshScheduled = false
    private nonisolated(unsafe) var clockTimer: Timer?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?

    private let borderLayer = CAShapeLayer()
    private let sheenHostLayer = CALayer()
    private let sheenBandLayer = CAGradientLayer()
    private let sheenLineLayer = CAGradientLayer()

    private let headerView = FlippedNSView()
    private let logoView = PixelLogoNSView(state: .idle, size: 14)
    private let headlineLabel = NSTextField(labelWithString: "")
    private let totalClockLabel = NSTextField(labelWithString: "")
    private let dismissButton = NSImageView()
    private let chevronIcon = NSImageView()

    private var rowViews: [SubagentDockRowNSView] = []
    private var rowDividers: [FlippedNSView] = []
    private var records: [SubagentRecord] = []
    private var expanded = false
    private var lastBuiltExpanded = false
    private var sheenRunning = false
    private var lastSheenSize: CGSize = .zero

    var onHeightChanged: (() -> Void)?

    private static let headerHeight: CGFloat = 30
    private static let rowHeight: CGFloat = 46

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]

        sheenHostLayer.masksToBounds = true
        let blue = WaiNSInk.running
        sheenBandLayer.colors = [NSColor.clear.cgColor, blue.withAlphaComponent(0.08).cgColor, NSColor.clear.cgColor]
        sheenBandLayer.startPoint = CGPoint(x: 0, y: 0.5)
        sheenBandLayer.endPoint = CGPoint(x: 1, y: 0.5)
        sheenLineLayer.colors = [NSColor.clear.cgColor, blue.cgColor, NSColor.clear.cgColor]
        sheenLineLayer.startPoint = CGPoint(x: 0, y: 0.5)
        sheenLineLayer.endPoint = CGPoint(x: 1, y: 0.5)
        sheenHostLayer.addSublayer(sheenBandLayer)
        sheenHostLayer.addSublayer(sheenLineLayer)
        layer?.addSublayer(sheenHostLayer)

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.08).cgColor
        borderLayer.lineWidth = 1
        layer?.addSublayer(borderLayer)

        headlineLabel.font = .systemFont(ofSize: 12)
        headlineLabel.textColor = NSColor.white.withAlphaComponent(0.8)
        headlineLabel.configureSingleLine(truncation: .byTruncatingTail)

        totalClockLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        totalClockLabel.textColor = NSColor.white.withAlphaComponent(0.4)
        totalClockLabel.configureSingleLine(truncation: .byClipping)

        dismissButton.image = waiSymbolImage("xmark", pointSize: 9, weight: .bold)
        dismissButton.contentTintColor = NSColor.white.withAlphaComponent(0.45)
        dismissButton.imageScaling = .scaleNone
        dismissButton.imageAlignment = .alignCenter

        chevronIcon.imageScaling = .scaleNone
        chevronIcon.imageAlignment = .alignCenter
        chevronIcon.contentTintColor = NSColor.white.withAlphaComponent(0.4)

        headerView.addSubview(logoView)
        headerView.addSubview(headlineLabel)
        headerView.addSubview(totalClockLabel)
        headerView.addSubview(dismissButton)
        headerView.addSubview(chevronIcon)
        addSubview(headerView)

        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        clockTimer?.invalidate()
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    private func applyTheme() {
        let store = ThemeStore.shared
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let spec = store.active.slot(.chatDockSheen),
           store.isOrnamentActive(for: spec.requiredLevel) {
            let sheen = store.active.tokens.dockSheen
            let lineColors = (spec.colors ?? []).compactMap { ThemeColor(hex: $0)?.cgColor }
            sheenBandLayer.colors = [
                NSColor.clear.cgColor,
                sheen.withAlpha(0.09).cgColor,
                NSColor.clear.cgColor,
            ]
            sheenLineLayer.colors = lineColors.count >= 2
                ? lineColors
                : [NSColor.clear.cgColor, sheen.cgColor, NSColor.clear.cgColor]
            borderLayer.strokeColor = sheen.withAlpha(0.24).cgColor
        } else {
            let blue = WaiNSInk.running
            sheenBandLayer.colors = [
                NSColor.clear.cgColor,
                blue.withAlphaComponent(0.08).cgColor,
                NSColor.clear.cgColor,
            ]
            sheenLineLayer.colors = [
                NSColor.clear.cgColor,
                blue.cgColor,
                NSColor.clear.cgColor,
            ]
            borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.08).cgColor
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopClockTimer()
            updateSheen(active: false)
            logoView.state = .idle
        } else if !records.isEmpty {
            let active = records.contains { $0.state.isActive }
            logoView.state = SubagentDock.headerState(records)
            updateClocks()
            if active { startClockTimer() } else { stopClockTimer() }
            updateSheen(active: active)
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var preferredHeight: CGFloat {
        guard !records.isEmpty else { return 0 }
        let rowsH: CGFloat = expanded ? CGFloat(records.count) * (Self.rowHeight + 1) : 0
        return rowsH + Self.headerHeight
    }

    func configure(vm: SurfaceState, chat: ChatSession) {
        let changed = self.vm !== vm || self.chat !== chat
        self.vm = vm
        self.chat = chat
        if changed {
            expanded = false
            cancellables.removeAll()
            chat.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &cancellables)
            vm.center.botCluster.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &cancellables)
        }
        refreshNow()
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refreshNow()
        }
    }

    private func refreshNow() {
        guard let vm, let chat else { return }
        let tickets = chat.role == .main ? vm.center.ticketDockRecords() : []
        let next = chat.dockedSubagents.compactMap { chat.subagent($0) } + tickets
        if next.isEmpty && records.isEmpty && isHidden {
            return
        }
        if !next.isEmpty && next == records && expanded == lastBuiltExpanded {
            return
        }
        let oldHeight = preferredHeight
        records = next
        lastBuiltExpanded = expanded
        isHidden = records.isEmpty

        guard !records.isEmpty else {
            logoView.state = .idle
            stopClockTimer()
            updateSheen(active: false)
            rebuildRowsIfNeeded()
            if abs(oldHeight - preferredHeight) > 0.5 { onHeightChanged?() }
            return
        }

        let active = records.contains { $0.state.isActive }
        logoView.state = window != nil ? SubagentDock.headerState(records) : .idle
        headlineLabel.stringValue = SubagentDock.headline(records)
        dismissButton.isHidden = active
        chevronIcon.image = waiSymbolImage(expanded ? "chevron.down" : "chevron.up", pointSize: 9, weight: .semibold)
        updateClocks()
        if active && window != nil { startClockTimer() } else { stopClockTimer() }
        updateSheen(active: active)

        rebuildRowsIfNeeded()
        needsLayout = true
        if abs(oldHeight - preferredHeight) > 0.5 { onHeightChanged?() }
    }

    private func rebuildRowsIfNeeded() {
        guard expanded, let vm, let chat, !records.isEmpty else {
            rowViews.forEach { $0.removeFromSuperview() }
            rowDividers.forEach { $0.removeFromSuperview() }
            rowViews.removeAll(keepingCapacity: true)
            rowDividers.removeAll(keepingCapacity: true)
            return
        }
        // Diff rows by record ID instead of tearing down and recreating on every update.
        let now = Date()
        var existingByID: [String: SubagentDockRowNSView] = [:]
        existingByID.reserveCapacity(rowViews.count)
        for rv in rowViews { existingByID[rv.recordID] = rv }

        var nextRows: [SubagentDockRowNSView] = []
        nextRows.reserveCapacity(records.count)
        for record in records {
            if let reused = existingByID.removeValue(forKey: record.id) {
                reused.configure(record: record, now: now, vm: vm, chat: chat)
                nextRows.append(reused)
            } else {
                let rv = SubagentDockRowNSView(record: record, now: now, vm: vm, chat: chat)
                addSubview(rv)
                nextRows.append(rv)
            }
        }
        for stale in existingByID.values { stale.removeFromSuperview() }
        rowViews = nextRows

        if rowDividers.count > records.count {
            for i in records.count..<rowDividers.count { rowDividers[i].removeFromSuperview() }
            rowDividers.removeSubrange(records.count..<rowDividers.count)
        }
        while rowDividers.count < records.count {
            let div = FlippedNSView()
            div.wantsLayer = true
            div.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            addSubview(div)
            rowDividers.append(div)
        }
    }

    private func updateClocks() {
        guard !records.isEmpty else { return }
        let now = Date()
        let active = records.contains { $0.state.isActive }
        totalClockLabel.stringValue = SubagentDock.totalClock(records, now: now, active: active)
        for rv in rowViews { rv.updateClock(now: now) }
    }

    private func startClockTimer() {
        guard clockTimer == nil, window != nil else { return }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateClocks()
                self?.needsLayout = true
            }
        }
        RunLoop.main.add(t, forMode: .common)
        clockTimer = t
    }

    private func stopClockTimer() {
        clockTimer?.invalidate()
        clockTimer = nil
    }

    private func updateSheen(active: Bool) {
        let shouldRun = active && window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        sheenHostLayer.isHidden = !shouldRun
        if shouldRun && !sheenRunning {
            sheenRunning = true
            lastSheenSize = .zero
            restartSheenAnimations()
        } else if !shouldRun && sheenRunning {
            sheenRunning = false
            lastSheenSize = .zero
            sheenBandLayer.removeAnimation(forKey: "sheen")
            sheenLineLayer.removeAnimation(forKey: "sheen")
        }
    }

    private func restartSheenAnimations() {
        guard sheenRunning, bounds.width > 1 else { return }
        lastSheenSize = bounds.size
        let w = bounds.width
        sheenBandLayer.removeAnimation(forKey: "sheen")
        sheenLineLayer.removeAnimation(forKey: "sheen")

        let bandW = w * 0.45
        let lineW = w * 0.35
        sheenBandLayer.frame = CGRect(x: 0, y: 0, width: bandW, height: bounds.height)
        sheenLineLayer.frame = CGRect(x: 0, y: 0, width: lineW, height: 1.5)

        let bandAnim = CABasicAnimation(keyPath: "position.x")
        bandAnim.fromValue = -0.4 * w + bandW * 0.5
        bandAnim.toValue = 1.05 * w + bandW * 0.5
        bandAnim.duration = 2.2
        bandAnim.repeatCount = .infinity
        sheenBandLayer.add(bandAnim, forKey: "sheen")

        let lineAnim = CABasicAnimation(keyPath: "position.x")
        lineAnim.fromValue = -0.4 * w + lineW * 0.5
        lineAnim.toValue = 1.05 * w + lineW * 0.5
        lineAnim.duration = 2.2
        lineAnim.repeatCount = .infinity
        sheenLineLayer.add(lineAnim, forKey: "sheen")
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheenHostLayer.frame = bounds
        borderLayer.frame = bounds
        borderLayer.path = Self.topOpenPath(in: bounds, radius: 10)
        CATransaction.commit()
        // Restart sheen only on geometry change, not on 1s clock relayout ticks.
        if sheenRunning, abs(lastSheenSize.width - w) > 0.5 || abs(lastSheenSize.height - h) > 0.5 {
            restartSheenAnimations()
        }

        var y: CGFloat = 0
        if expanded {
            for i in rowViews.indices {
                rowViews[i].frame = NSRect(x: 0, y: y, width: w, height: Self.rowHeight)
                y += Self.rowHeight
                rowDividers[i].frame = NSRect(x: 0, y: y, width: w, height: 1)
                y += 1
            }
        }

        headerView.frame = NSRect(x: 0, y: y, width: w, height: Self.headerHeight)
        let hh = Self.headerHeight
        logoView.frame = NSRect(x: 10, y: floor((hh - 14) / 2), width: 14, height: 14)

        var rightX = w - 10
        let chevW: CGFloat = 10
        rightX -= chevW
        chevronIcon.frame = NSRect(x: rightX, y: floor((hh - 12) / 2), width: chevW, height: 12)
        rightX -= 8

        if !dismissButton.isHidden {
            let dw: CGFloat = 14
            rightX -= dw
            dismissButton.frame = NSRect(x: rightX, y: floor((hh - 14) / 2), width: dw, height: 14)
            rightX -= 8
        }

        let cw = totalClockLabel.fittedWidth
        let ch = totalClockLabel.fittedHeight
        rightX -= cw
        totalClockLabel.frame = NSRect(x: rightX, y: floor((hh - ch) / 2), width: cw, height: ch)
        rightX -= 6

        let headX: CGFloat = 10 + 14 + 8
        let headH = headlineLabel.fittedHeight
        headlineLabel.frame = NSRect(x: headX, y: floor((hh - headH) / 2), width: max(1, rightX - headX), height: headH)
        _ = h
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard headerView.frame.contains(p) else { return }
        let hp = headerView.convert(p, from: self)
        if !dismissButton.isHidden, dismissButton.frame.insetBy(dx: -4, dy: -4).contains(hp),
           let vm, let chat {
            vm.center.dismissSubagentDock(chat)
            return
        }
        expanded.toggle()
        refreshNow()
        // refreshNow 量旧高度时 expanded 已翻转，量不出差值，这里主动让外层重排
        onHeightChanged?()
    }

    private static func topOpenPath(in rect: CGRect, radius: CGFloat) -> CGPath {
        let r = min(radius, rect.width / 2, rect.height)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: rect.minX + 0.5, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + 0.5, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r - 0.5,
                 startAngle: .pi, endAngle: .pi * 1.5, clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY + 0.5))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r - 0.5,
                 startAngle: .pi * 1.5, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX - 0.5, y: rect.maxY))
        return p
    }
}

@MainActor
private final class SubagentDockRowNSView: FlippedNSView {
    private var record: SubagentRecord
    private weak var vm: SurfaceState?
    private weak var chat: ChatSession?
    var recordID: String { record.id }

    private let dot = FlippedNSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let stepLabel = NSTextField(labelWithString: "")
    private let clockLabel = NSTextField(labelWithString: "")
    private let revealButton = NSTextField(labelWithString: "定位")
    private let stopButton = NSTextField(labelWithString: "停止")

    init(record: SubagentRecord, now: Date, vm: SurfaceState, chat: ChatSession) {
        self.record = record
        self.vm = vm
        self.chat = chat
        super.init(frame: .zero)
        clipsToBounds = true

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3

        nameLabel.font = .systemFont(ofSize: 12.5)
        nameLabel.textColor = NSColor.white.withAlphaComponent(0.88)
        nameLabel.configureSingleLine(truncation: .byTruncatingTail)

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.configureSingleLine(truncation: .byTruncatingMiddle)

        stepLabel.font = .systemFont(ofSize: 11)
        stepLabel.textColor = NSColor.white.withAlphaComponent(0.36)
        stepLabel.configureSingleLine(truncation: .byClipping)

        clockLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        clockLabel.textColor = NSColor.white.withAlphaComponent(0.36)
        clockLabel.configureSingleLine(truncation: .byClipping)

        revealButton.font = .systemFont(ofSize: 11)
        revealButton.textColor = NSColor.white.withAlphaComponent(0.5)
        revealButton.configureSingleLine(truncation: .byClipping)

        stopButton.font = .systemFont(ofSize: 11)
        stopButton.textColor = NSColor(srgbRed: 1, green: 0.54, blue: 0.54, alpha: 1)
        stopButton.configureSingleLine(truncation: .byClipping)

        addSubview(dot)
        addSubview(nameLabel)
        addSubview(statusLabel)
        addSubview(stepLabel)
        addSubview(clockLabel)
        addSubview(revealButton)
        addSubview(stopButton)
        applyRecord(record, now: now)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(record: SubagentRecord, now: Date, vm: SurfaceState, chat: ChatSession) {
        self.vm = vm
        self.chat = chat
        if self.record == record {
            updateClock(now: now)
            return
        }
        self.record = record
        applyRecord(record, now: now)
        needsLayout = true
    }

    private func applyRecord(_ record: SubagentRecord, now: Date) {
        dot.layer?.backgroundColor = Self.nsTint(record.state).cgColor
        nameLabel.stringValue = record.name
        statusLabel.textColor = Self.nsStatusColor(record.state)
        statusLabel.stringValue = record.statusLine
        stepLabel.stringValue = "第 \(max(record.externalStepCount ?? record.steps.count, 1)) 步"
        stepLabel.isHidden = !record.state.isActive
        clockLabel.stringValue = SubagentRecord.clock(record.elapsed(now: now))
        revealButton.isHidden = record.messageID == nil
        stopButton.isHidden = !record.state.isActive
    }

    func updateClock(now: Date) {
        clockLabel.stringValue = SubagentRecord.clock(record.elapsed(now: now))
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        dot.frame = NSRect(x: 10, y: floor((h - 6) / 2), width: 6, height: 6)

        var rightX = w - 10
        if !stopButton.isHidden {
            let sw = stopButton.fittedWidth
            let sh = stopButton.fittedHeight
            rightX -= sw
            stopButton.frame = NSRect(x: rightX, y: floor((h - sh) / 2), width: sw, height: sh)
            rightX -= 9
        }
        if !revealButton.isHidden {
            let rw = revealButton.fittedWidth
            let rh = revealButton.fittedHeight
            rightX -= rw
            revealButton.frame = NSRect(x: rightX, y: floor((h - rh) / 2), width: rw, height: rh)
            rightX -= 9
        }
        let cw = clockLabel.fittedWidth
        let ch = clockLabel.fittedHeight
        rightX -= cw
        clockLabel.frame = NSRect(x: rightX, y: floor((h - ch) / 2), width: cw, height: ch)
        rightX -= 9

        if !stepLabel.isHidden {
            let stw = stepLabel.fittedWidth
            let sth = stepLabel.fittedHeight
            rightX -= stw
            stepLabel.frame = NSRect(x: rightX, y: floor((h - sth) / 2), width: stw, height: sth)
            rightX -= 9
        }

        let textX: CGFloat = 10 + 6 + 9
        let textW = max(1, rightX - textX)
        let nh = nameLabel.fittedHeight
        let sh = statusLabel.fittedHeight
        let topY = floor((h - (nh + 2 + sh)) / 2)
        nameLabel.frame = NSRect(x: textX, y: topY, width: textW, height: nh)
        statusLabel.frame = NSRect(x: textX, y: topY + nh + 2, width: textW, height: sh)
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p), let vm, let chat else { return }
        if !stopButton.isHidden, stopButton.frame.insetBy(dx: -4, dy: -4).contains(p) {
            if let ticket = record.ticketID {
                vm.center.abortTicketTurn(ticket)
            } else {
                vm.center.stopSubagent(chat, record.id)
            }
            return
        }
        if !revealButton.isHidden, revealButton.frame.insetBy(dx: -4, dy: -4).contains(p) {
            vm.center.revealSubagent(chat, record.id)
            return
        }
        if let ticket = record.ticketID {
            vm.showTicket(ticket)
        } else {
            SubagentViewerWindowController.shared.show(thread: record.id)
        }
    }

    private static func nsTint(_ state: SubagentRecord.State) -> NSColor {
        switch state {
        case .running: return WaiNSInk.running
        case .waiting: return WaiNSInk.waiting
        case .done:    return WaiNSInk.done
        case .failed:  return NSColor(srgbRed: 1, green: 0.36, blue: 0.36, alpha: 1)
        case .stopped: return WaiNSInk.mute
        }
    }

    private static func nsStatusColor(_ state: SubagentRecord.State) -> NSColor {
        switch state {
        case .running: return NSColor.white.withAlphaComponent(0.45)
        case .waiting: return WaiNSInk.waiting.withAlphaComponent(0.9)
        case .done:    return WaiNSInk.done.withAlphaComponent(0.85)
        case .failed:  return NSColor(srgbRed: 1, green: 0.45, blue: 0.45, alpha: 1)
        case .stopped: return NSColor.white.withAlphaComponent(0.4)
        }
    }
}
