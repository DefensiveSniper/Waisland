import AppKit
import Combine
import SwiftUI

/// 输入框上方的后台命令卡:和子智能体任务卡同一种样子。默认折叠成一行「N 条命令在后台运行」,
/// 点开每条一行:说明或命令、日志最后一行、已跑多久、停止。全部结束后自己消失。
struct BackgroundCommandDock: View {
    @ObservedObject var vm: SurfaceState
    @ObservedObject var chat: ChatSession
    @State private var expanded = false

    /// 一条后台命令在卡上要显示的东西
    struct Item: Identifiable {
        let id: String
        let title: String
        let command: String?
        let processID: String?
        let startedAt: Date?
    }

    private var items: [Item] { Self.items(of: chat) }

    /// 会话里还在后台跑的命令,按出现顺序
    static func items(of chat: ChatSession) -> [Item] {
        guard !chat.backgroundCommands.isEmpty else { return [] }
        return chat.messages.flatMap(\.steps)
            .filter { $0.state == .background && chat.backgroundCommands.contains($0.id) }
            .map { Item(id: $0.id, title: $0.title, command: $0.detail, processID: $0.processID, startedAt: $0.startedAt) }
    }

    var body: some View {
        let items = items
        if !items.isEmpty {
            VStack(spacing: 0) {
                if expanded {
                    ForEach(items) { item in
                        row(item)
                        Rectangle().fill(.white.opacity(0.06)).frame(height: 1)
                    }
                }
                header(items)
            }
            .background(.white.opacity(0.035), in: Self.shape)
            .overlay { SubagentSheen().clipShape(Self.shape) }
            .overlay(TopOpenOutline(radius: 10).stroke(.white.opacity(0.08), lineWidth: 1))
            .animation(.easeOut(duration: 0.18), value: expanded)
        }
    }

    private static let shape = UnevenRoundedRectangle(topLeadingRadius: 10, bottomLeadingRadius: 0,
                                                      bottomTrailingRadius: 0, topTrailingRadius: 10,
                                                      style: .continuous)

    private func header(_ items: [Item]) -> some View {
        HStack(spacing: 8) {
            PixelLogo(state: .running, size: 14)
            Text(items.count == 1 ? "1 条命令在后台运行" : "\(items.count) 条命令在后台运行")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
            Spacer(minLength: 4)
            if let start = items.compactMap(\.startedAt).min() {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(SubagentRecord.clock(context.date.timeIntervalSince(start)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.4))
                }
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

    private func row(_ item: Item) -> some View {
        HStack(spacing: 9) {
            Circle()
                .fill(.white.opacity(0.55))
                .frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
                // 日志最后一行,两秒读一次;读不到时写命令原文
                TimelineView(.periodic(from: .now, by: 2)) { _ in
                    Text(Self.lastLogLine(threadID: chat.threadID, processID: item.processID) ?? item.command ?? "")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 6)
            if let start = item.startedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(SubagentRecord.clock(context.date.timeIntervalSince(start)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.36))
                }
            }
            Button {
                vm.center.stopBackgroundCommand(chat, stepID: item.id)
            } label: {
                Text("停止").font(.system(size: 11)).foregroundStyle(Color(red: 1, green: 0.54, blue: 0.54))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    /// 日志的最后一行非空内容:只读文件尾部 4KB。
    static func lastLogLine(threadID: String?, processID: String?) -> String? {
        BackgroundTaskLog.tail(of: BackgroundTaskLog.url(threadID: threadID, processID: processID)?.path,
                               lines: 1, bytes: 4096)
            .map { String($0.prefix(200)) }
    }
}

/// 主窗口会话页(纯 AppKit)用的后台命令卡,样子与行为同上面的 SwiftUI 版和 `SubagentDockNSView`:
/// 折叠成一行「N 条命令在后台运行」,点开每条一行:说明或命令、日志最后一行、已跑多久、停止。
@MainActor
final class BackgroundCommandDockNSView: FlippedNSView {
    private weak var vm: SurfaceState?
    private weak var chat: ChatSession?
    private var cancellables: Set<AnyCancellable> = []
    private var refreshScheduled = false
    private nonisolated(unsafe) var clockTimer: Timer?
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private var tick = 0

    private let borderLayer = CAShapeLayer()
    private let sheenHostLayer = CALayer()
    private let sheenBandLayer = CAGradientLayer()
    private let sheenLineLayer = CAGradientLayer()
    private var lastSheenSize: CGSize = .zero

    private let headerView = FlippedNSView()
    private let logoView = PixelLogoNSView(state: .idle, size: 14)
    private let headlineLabel = NSTextField(labelWithString: "")
    private let totalClockLabel = NSTextField(labelWithString: "")
    private let chevronIcon = NSImageView()

    private var items: [BackgroundCommandDock.Item] = []
    private var rowViews: [Row] = []
    private var rowDividers: [FlippedNSView] = []
    private var expanded = false

    var onHeightChanged: (() -> Void)?
    /// 点了某一条:在右侧「后台任务」里展开它
    var onOpen: ((String) -> Void)?
    /// 离屏快照用:一出来就展开(生产路径恒为 false)
    static var forceExpandForSnapshot = false

    private static let headerHeight: CGFloat = 30
    private static let rowHeight: CGFloat = 46

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        isHidden = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]

        sheenHostLayer.masksToBounds = true
        let blue = WaiNSInk.running
        sheenBandLayer.colors = [NSColor.clear.cgColor, blue.withAlphaComponent(0.08).cgColor, NSColor.clear.cgColor]
        sheenLineLayer.colors = [NSColor.clear.cgColor, blue.cgColor, NSColor.clear.cgColor]
        for gradient in [sheenBandLayer, sheenLineLayer] {
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            sheenHostLayer.addSublayer(gradient)
        }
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

        chevronIcon.imageScaling = .scaleNone
        chevronIcon.imageAlignment = .alignCenter
        chevronIcon.contentTintColor = NSColor.white.withAlphaComponent(0.4)

        headerView.addSubview(logoView)
        headerView.addSubview(headlineLabel)
        headerView.addSubview(totalClockLabel)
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

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var preferredHeight: CGFloat {
        guard !items.isEmpty else { return 0 }
        return (expanded ? CGFloat(items.count) * (Self.rowHeight + 1) : 0) + Self.headerHeight
    }

    func configure(vm: SurfaceState, chat: ChatSession) {
        let changed = self.vm !== vm || self.chat !== chat
        self.vm = vm
        self.chat = chat
        if changed {
            expanded = false
            cancellables.removeAll()
            chat.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &cancellables)
        }
        refreshNow()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRunning()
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
        guard let chat else { return }
        let next = BackgroundCommandDock.items(of: chat)
        let oldHeight = preferredHeight
        let sameIDs = next.map(\.id) == items.map(\.id)
        items = next
        isHidden = items.isEmpty
        if items.isEmpty { expanded = false } else if Self.forceExpandForSnapshot { expanded = true }
        headlineLabel.stringValue = items.count == 1 ? "1 条命令在后台运行" : "\(items.count) 条命令在后台运行"
        chevronIcon.image = waiSymbolImage(expanded ? "chevron.down" : "chevron.up", pointSize: 9, weight: .semibold)
        if !sameIDs || rowViews.count != (expanded ? items.count : 0) { rebuildRows() }
        updateClocks(readLogs: true)
        updateRunning()
        needsLayout = true
        if abs(oldHeight - preferredHeight) > 0.5 { onHeightChanged?() }
    }

    private func rebuildRows() {
        rowViews.forEach { $0.removeFromSuperview() }
        rowDividers.forEach { $0.removeFromSuperview() }
        rowViews.removeAll()
        rowDividers.removeAll()
        guard expanded else { return }
        for item in items {
            let row = Row(item: item)
            row.onStop = { [weak self] id in
                guard let self, let vm = self.vm, let chat = self.chat else { return }
                vm.center.stopBackgroundCommand(chat, stepID: id)
            }
            row.onOpen = { [weak self] id in self?.onOpen?(id) }
            addSubview(row)
            rowViews.append(row)
            let divider = FlippedNSView()
            divider.wantsLayer = true
            divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            addSubview(divider)
            rowDividers.append(divider)
        }
    }

    /// 每秒刷新时长;日志末行两秒读一次(只读文件尾部 4KB)。
    private func updateClocks(readLogs: Bool) {
        guard !items.isEmpty else { return }
        let now = Date()
        if let start = items.compactMap(\.startedAt).min() {
            totalClockLabel.stringValue = SubagentRecord.clock(now.timeIntervalSince(start))
        } else {
            totalClockLabel.stringValue = ""
        }
        for row in rowViews { row.update(now: now, threadID: readLogs ? chat?.threadID : nil, readLog: readLogs) }
    }

    private func updateRunning() {
        let running = !items.isEmpty && window != nil
        logoView.state = running ? .running : .idle
        if running, clockTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.tick &+= 1
                    self.updateClocks(readLogs: self.tick % 2 == 0)
                    self.needsLayout = true
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            clockTimer = timer
        } else if !running {
            clockTimer?.invalidate()
            clockTimer = nil
        }
        let sheen = running && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        sheenHostLayer.isHidden = !sheen
        if !sheen {
            sheenBandLayer.removeAnimation(forKey: "sheen")
            sheenLineLayer.removeAnimation(forKey: "sheen")
            lastSheenSize = .zero
        } else if sheenBandLayer.animation(forKey: "sheen") == nil {
            lastSheenSize = .zero
            needsLayout = true
        }
    }

    private func restartSheen() {
        let w = bounds.width
        guard w > 1 else { return }
        lastSheenSize = bounds.size
        for (gradient, width, height) in [(sheenBandLayer, w * 0.45, bounds.height), (sheenLineLayer, w * 0.35, 1.5)] {
            gradient.removeAnimation(forKey: "sheen")
            gradient.frame = CGRect(x: 0, y: 0, width: width, height: height)
            let anim = CABasicAnimation(keyPath: "position.x")
            anim.fromValue = -0.4 * w + width * 0.5
            anim.toValue = 1.05 * w + width * 0.5
            anim.duration = 2.2
            anim.repeatCount = .infinity
            gradient.add(anim, forKey: "sheen")
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheenHostLayer.frame = bounds
        borderLayer.frame = bounds
        borderLayer.path = Self.topOpenPath(in: bounds, radius: 10)
        CATransaction.commit()
        if !sheenHostLayer.isHidden, lastSheenSize != bounds.size { restartSheen() }

        var y: CGFloat = 0
        for i in rowViews.indices {
            rowViews[i].frame = NSRect(x: 0, y: y, width: w, height: Self.rowHeight)
            y += Self.rowHeight
            rowDividers[i].frame = NSRect(x: 0, y: y, width: w, height: 1)
            y += 1
        }

        let hh = Self.headerHeight
        headerView.frame = NSRect(x: 0, y: y, width: w, height: hh)
        logoView.frame = NSRect(x: 10, y: floor((hh - 14) / 2), width: 14, height: 14)
        var rightX = w - 10 - 10
        chevronIcon.frame = NSRect(x: rightX, y: floor((hh - 12) / 2), width: 10, height: 12)
        rightX -= 8
        let cw = totalClockLabel.fittedWidth, ch = totalClockLabel.fittedHeight
        rightX -= cw
        totalClockLabel.frame = NSRect(x: rightX, y: floor((hh - ch) / 2), width: cw, height: ch)
        rightX -= 6
        let headX: CGFloat = 10 + 14 + 8
        let headH = headlineLabel.fittedHeight
        headlineLabel.frame = NSRect(x: headX, y: floor((hh - headH) / 2), width: max(1, rightX - headX), height: headH)
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard headerView.frame.contains(p) else { return }
        expanded.toggle()
        rebuildRows()
        refreshNow()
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

    /// 一条后台命令:圆点、说明、日志末行、已跑时长、停止。
    private final class Row: FlippedNSView {
        let item: BackgroundCommandDock.Item
        var onStop: ((String) -> Void)?
        var onOpen: ((String) -> Void)?
        private var tracking: NSTrackingArea?

        private let dot = FlippedNSView()
        private let titleLabel = NSTextField(labelWithString: "")
        private let logLabel = NSTextField(labelWithString: "")
        private let clockLabel = NSTextField(labelWithString: "")
        private let stopButton = NSTextField(labelWithString: "停止")

        init(item: BackgroundCommandDock.Item) {
            self.item = item
            super.init(frame: .zero)
            wantsLayer = true
            clipsToBounds = true
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(item.title)
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3
            dot.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.55).cgColor

            titleLabel.font = .systemFont(ofSize: 12.5)
            titleLabel.textColor = NSColor.white.withAlphaComponent(0.88)
            titleLabel.configureSingleLine(truncation: .byTruncatingTail)
            titleLabel.stringValue = item.title

            logLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            logLabel.textColor = NSColor.white.withAlphaComponent(0.45)
            logLabel.configureSingleLine(truncation: .byTruncatingMiddle)
            logLabel.stringValue = item.command ?? ""

            clockLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            clockLabel.textColor = NSColor.white.withAlphaComponent(0.36)
            clockLabel.configureSingleLine(truncation: .byClipping)

            stopButton.font = .systemFont(ofSize: 11)
            stopButton.textColor = NSColor(srgbRed: 1, green: 0.54, blue: 0.54, alpha: 1)
            stopButton.configureSingleLine(truncation: .byClipping)

            [dot, titleLabel, logLabel, clockLabel, stopButton].forEach(addSubview)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func update(now: Date, threadID: String?, readLog: Bool) {
            if let start = item.startedAt {
                clockLabel.stringValue = SubagentRecord.clock(now.timeIntervalSince(start))
            }
            if readLog {
                // 读不到日志时写命令原文
                logLabel.stringValue = BackgroundCommandDock.lastLogLine(threadID: threadID, processID: item.processID)
                    ?? item.command ?? ""
            }
        }

        override func layout() {
            super.layout()
            let w = bounds.width, h = bounds.height
            dot.frame = NSRect(x: 10, y: floor((h - 6) / 2), width: 6, height: 6)
            var rightX = w - 10
            let sw = stopButton.fittedWidth, sh = stopButton.fittedHeight
            rightX -= sw
            stopButton.frame = NSRect(x: rightX, y: floor((h - sh) / 2), width: sw, height: sh)
            rightX -= 9
            let cw = clockLabel.fittedWidth, ch = clockLabel.fittedHeight
            rightX -= cw
            clockLabel.frame = NSRect(x: rightX, y: floor((h - ch) / 2), width: cw, height: ch)
            rightX -= 9
            let textX: CGFloat = 10 + 6 + 9
            let textW = max(1, rightX - textX)
            let th = titleLabel.fittedHeight, lh = logLabel.fittedHeight
            let topY = floor((h - (th + 2 + lh)) / 2)
            titleLabel.frame = NSRect(x: textX, y: topY, width: textW, height: th)
            logLabel.frame = NSRect(x: textX, y: topY + th + 2, width: textW, height: lh)
        }

        override func mouseUp(with event: NSEvent) {
            let p = convert(event.locationInWindow, from: nil)
            if stopButton.frame.insetBy(dx: -4, dy: -4).contains(p) {
                onStop?(item.id)
            } else if bounds.contains(p) {
                onOpen?(item.id)
            }
        }

        override func mouseDown(with event: NSEvent) {}
        override func accessibilityPerformPress() -> Bool { onOpen?(item.id); return true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard tracking == nil else { return }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) {
            guard !WaiHoverGate.isSuppressed else { return }
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        }
        override func mouseExited(with event: NSEvent) { layer?.backgroundColor = nil }
    }
}
