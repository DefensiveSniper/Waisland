import AppKit
import SwiftUI

// 自绘的弹出月历:选一天、拖选一段、选每月几号。外观同 `DeskMenu`,
// 弹在 `FloatingMenu` 那种不抢焦点的悬浮小窗口里,指针由 AppKit 接,SwiftUI 只按状态画。

// MARK: - 状态

/// 月历的状态:翻到哪个月、指针在哪一格、拖选到哪里。日期一律写成 `YYYY-MM-DD`。
@MainActor
final class CalendarModel: ObservableObject {
    enum Mode: Equatable {
        /// 选一天;`clearTitle` 不为空时月份右边多一个清除按钮
        case day(selected: String?, clearTitle: String?)
        /// 点一天或拖一段;`marked` 是已经选过的日期与区间,画成划掉的样子
        case range(marked: [String])
        /// 每月几号:1–31 与最后一天,点选取消、拖选一段,选完不收起
        case monthDays(days: Set<Int>, last: Bool)
    }

    enum Result: Equatable {
        case day(String)
        case cleared
        case range(String)
        case monthDays(Set<Int>, last: Bool)
    }

    enum Target: Equatable {
        case previous, next, clear
        case date(String)
        case number(Int)
        case lastDay
    }

    @Published private(set) var mode: Mode
    @Published private(set) var year: Int
    @Published private(set) var month: Int
    @Published var hovered: Target?
    /// 拖选的起止;没在拖为 nil
    @Published private(set) var drag: (from: Target, to: Target)?

    let today: String
    /// 选定一次就回报;返回后由弹窗决定收不收
    var onResult: (Result) -> Void = { _ in }
    private let calendar = Calendar.jobs

    init(mode: Mode, now: Date = Date()) {
        self.mode = mode
        today = JobSchedule.formatYMD(now)
        var opening = today
        if case .day(let selected?, _) = mode { opening = selected }
        let (y, m, _) = JobSchedule.parseYMD(opening) ?? (2026, 1, 1)
        year = y
        month = m
    }

    var isMonthDays: Bool {
        if case .monthDays = mode { return true }
        return false
    }

    var clearTitle: String? {
        if case .day(_, let title) = mode { return title }
        return nil
    }

    var title: String { isMonthDays ? "每月几号" : "\(year) 年 \(month) 月" }

    /// 当前这一页的 6×7 格;每月几号是连着排的 1–31
    var cells: [Target?] {
        if isMonthDays { return (1...31).map { .number($0) } }
        guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)) else { return [] }
        let lead = JobSchedule.isoWeekday(first, calendar: calendar) - 1
        let count = JobSchedule.lastDay(of: first, calendar: calendar)
        return Array(repeating: nil, count: lead)
            + (1...count).map { .date(String(format: "%04d-%02d-%02d", year, month, $0)) }
    }

    func isEnabled(_ target: Target) -> Bool {
        if case .date(let day) = target { return day >= today }
        return true
    }

    func isSelected(_ target: Target) -> Bool {
        switch (mode, target) {
        case (.day(let selected, _), .date(let day)):
            return day == selected
        case (.range, .date(let day)):
            guard let span = dragDates else { return false }
            return day >= span.from && day <= span.to
        case (.monthDays(let days, _), .number(let n)):
            if let span = dragNumbers, span.contains(n) { return !startedOnSelected(days) }
            return days.contains(n)
        case (.monthDays(_, let last), .lastDay):
            return last
        default:
            return false
        }
    }

    func isMarked(_ target: Target) -> Bool {
        guard case .range(let marked) = mode, case .date(let day) = target else { return false }
        return JobConstraints(excludeDates: marked).excludes(day)
    }

    // MARK: 操作

    func turn(_ delta: Int) {
        guard !isMonthDays else { return }
        let index = year * 12 + month - 1 + delta
        guard (1970...2100).contains(index / 12) else { return }
        year = index / 12
        month = index % 12 + 1
    }

    /// 按下。翻月、清除、最后一天当场生效;日期先记下起点,松手才算。
    func press(_ target: Target?) {
        guard let target, isEnabled(target) else { return }
        switch target {
        case .previous: turn(-1)
        case .next: turn(1)
        case .clear: onResult(.cleared)
        case .lastDay:
            guard case .monthDays(let days, let last) = mode else { return }
            apply(days, last: !last)
        case .date, .number:
            drag = (target, target)
        }
    }

    /// 拖动。只认日期格;滑到格子外面就停在最后那一格。
    func move(_ target: Target?) {
        guard let from = drag?.from, let target, isEnabled(target) else { return }
        switch (mode, from, target) {
        case (.day, .date, .date): drag = (target, target)
        case (.range, .date, .date), (.monthDays, .number, .number): drag = (from, target)
        default: break
        }
    }

    func release() {
        guard let drag else { return }
        defer { self.drag = nil }
        switch mode {
        case .day:
            if case .date(let day) = drag.to { onResult(.day(day)) }
        case .range:
            guard let span = dragDates else { return }
            onResult(.range(span.from == span.to ? span.from : "\(span.from)..\(span.to)"))
        case .monthDays(let days, let last):
            guard let span = dragNumbers else { return }
            apply(startedOnSelected(days) ? days.subtracting(span) : days.union(span), last: last)
        }
    }

    private func apply(_ days: Set<Int>, last: Bool) {
        mode = .monthDays(days: days, last: last)
        onResult(.monthDays(days, last: last))
    }

    private var dragDates: (from: String, to: String)? {
        guard case .date(let a)? = drag?.from, case .date(let b)? = drag?.to else { return nil }
        return a <= b ? (a, b) : (b, a)
    }

    private var dragNumbers: ClosedRange<Int>? {
        guard case .number(let a)? = drag?.from, case .number(let b)? = drag?.to else { return nil }
        return min(a, b)...max(a, b)
    }

    /// 从已选的那天开始拖是取消一段
    private func startedOnSelected(_ days: Set<Int>) -> Bool {
        if case .number(let n)? = drag?.from { return days.contains(n) }
        return false
    }
}

// MARK: - 几何

/// 各格子的位置,从左上角量起。画的时候和接指针的时候用同一份。
enum CalendarLayout {
    static let cell = CGSize(width: 28, height: 24)
    static let gap: CGFloat = 2
    static let inset: CGFloat = 9
    static let headerTop: CGFloat = 7
    static let headerHeight: CGFloat = 22
    static let gridTop: CGFloat = 35
    static let clearWidth: CGFloat = 36

    static var width: CGFloat { inset * 2 + cell.width * 7 + gap * 6 }

    static func size(monthDays: Bool) -> CGSize {
        let rows = monthDays ? 5 : 7
        return CGSize(width: width, height: gridTop + CGFloat(rows) * (cell.height + gap) - gap + inset)
    }

    /// `row` 从网格第一行数;日历的第一行是星期
    static func cellFrame(row: Int, column: Int, span: Int = 1) -> CGRect {
        CGRect(x: inset + CGFloat(column) * (cell.width + gap), y: gridTop + CGFloat(row) * (cell.height + gap),
               width: CGFloat(span) * cell.width + CGFloat(span - 1) * gap, height: cell.height)
    }

    static func headerFrame(_ target: CalendarModel.Target) -> CGRect? {
        let right = width - inset
        switch target {
        case .next: return CGRect(x: right - 24, y: headerTop, width: 24, height: headerHeight)
        case .previous: return CGRect(x: right - 50, y: headerTop, width: 24, height: headerHeight)
        case .clear: return CGRect(x: right - 52 - clearWidth, y: headerTop, width: clearWidth, height: headerHeight)
        default: return nil
        }
    }

    /// 每月几号里,「最后一天」接在 31 后面占满那一行
    static let lastDayFrame = cellFrame(row: 4, column: 3, span: 4)

    /// 这一页上所有能点的格子
    @MainActor
    static func targets(_ model: CalendarModel) -> [(target: CalendarModel.Target, frame: CGRect)] {
        var out: [(CalendarModel.Target, CGRect)] = []
        if !model.isMonthDays {
            for target in [CalendarModel.Target.previous, .next] + (model.clearTitle == nil ? [] : [.clear]) {
                if let frame = headerFrame(target) { out.append((target, frame)) }
            }
        }
        let firstRow = model.isMonthDays ? 0 : 1
        for (i, target) in model.cells.enumerated() {
            if let target { out.append((target, cellFrame(row: firstRow + i / 7, column: i % 7))) }
        }
        if model.isMonthDays { out.append((.lastDay, lastDayFrame)) }
        return out
    }

    @MainActor
    static func hit(_ point: CGPoint, in model: CalendarModel) -> CalendarModel.Target? {
        // 格子之间的缝归旁边的格子,拖动时不断
        targets(model).first { $0.frame.insetBy(dx: -gap / 2, dy: -gap / 2).contains(point) }?.target
    }
}

// MARK: - 外观

struct CalendarFace: View {
    @ObservedObject var model: CalendarModel
    var castsShadow = false

    var body: some View {
        let size = CalendarLayout.size(monthDays: model.isMonthDays)
        ZStack(alignment: .topLeading) {
            Text(model.title)
                .font(.system(size: 13, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.9))
                .frame(height: CalendarLayout.headerHeight)
                .offset(x: CalendarLayout.inset + 4, y: CalendarLayout.headerTop)
            if !model.isMonthDays {
                ForEach(1...7, id: \.self) { day in
                    Text(JobSchedule.shortWeekdayName(day))
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .placed(CalendarLayout.cellFrame(row: 0, column: day - 1))
                }
            }
            ForEach(Array(CalendarLayout.targets(model).enumerated()), id: \.offset) { _, item in
                face(item.target).placed(item.frame)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DeskMenuInk.background))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(castsShadow ? 0.45 : 0), radius: 16, y: 8)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func face(_ target: CalendarModel.Target) -> some View {
        let hovering = model.hovered == target && model.isEnabled(target)
        switch target {
        case .previous: headerIcon("chevron.left", hovering)
        case .next: headerIcon("chevron.right", hovering)
        case .clear:
            Text(model.clearTitle ?? "")
                .font(.system(size: 11.5))
                .modifier(HeaderFace(hovering: hovering))
        case .date(let day):
            dayCell(String(Int(day.suffix(2)) ?? 0), target, hovering, isToday: day == model.today)
        case .number(let n):
            dayCell(String(n), target, hovering)
        case .lastDay:
            dayCell("最后一天", target, hovering)
        }
    }

    private func headerIcon(_ name: String, _ hovering: Bool) -> some View {
        Image(systemName: name)
            .font(.system(size: 11, weight: .medium))
            .modifier(HeaderFace(hovering: hovering))
    }

    private func dayCell(_ text: String, _ target: CalendarModel.Target, _ hovering: Bool,
                         isToday: Bool = false) -> some View {
        let enabled = model.isEnabled(target), selected = model.isSelected(target), marked = model.isMarked(target)
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Text(text)
            .font(.system(size: 12))
            .monospacedDigit()
            .strikethrough(marked && !selected)
            .foregroundStyle(.white.opacity(selected ? 1 : !enabled ? 0.28 : marked ? 0.55 : 0.9))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(shape.fill(selected ? DeskMenuInk.highlight
                : .white.opacity(hovering ? 0.1 : marked ? 0.06 : 0)))
            .overlay { if isToday { shape.strokeBorder(.white.opacity(0.26), lineWidth: 1) } }
    }
}

private struct HeaderFace: ViewModifier {
    let hovering: Bool

    func body(content: Content) -> some View {
        content
            .foregroundStyle(.white.opacity(hovering ? 0.9 : 0.6))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.white.opacity(hovering ? 0.07 : 0)))
    }
}

private extension View {
    func placed(_ frame: CGRect) -> some View {
        self.frame(width: frame.width, height: frame.height).offset(x: frame.minX, y: frame.minY)
    }
}

// MARK: - 弹窗

@MainActor
final class CalendarPopover {
    private static var current: CalendarPopover?
    private static let duration: TimeInterval = 0.12
    private static let slide: CGFloat = 5
    private static let scrollToClose: CGFloat = 8

    private let model: CalendarModel
    private let panel: CalendarPanel
    private weak var anchor: NSView?
    private let onClose: () -> Void
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var outsideScroll: CGFloat = 0

    /// 弹出月历,同时收起上一个。`onResult` 每选定一次调一次;只有「每月几号」选完不收起。
    static func present(from anchor: NSView, mode: CalendarModel.Mode,
                        onClose: @escaping () -> Void = {}, onResult: @escaping (CalendarModel.Result) -> Void) {
        current?.close()
        guard let host = anchor.window else { return onClose() }
        let model = CalendarModel(mode: mode)
        let popover = CalendarPopover(model: model, anchor: anchor, host: host, onClose: onClose)
        model.onResult = { [weak popover] result in
            onResult(result)
            if case .monthDays = result { return }
            popover?.close()
        }
        current = popover
        popover.show(host)
    }

    static func dismiss() { current?.close() }

    private init(model: CalendarModel, anchor: NSView, host: NSWindow, onClose: @escaping () -> Void) {
        self.model = model
        self.anchor = anchor
        self.onClose = onClose
        panel = CalendarPanel(contentRect: NSRect(origin: .zero, size: CalendarLayout.size(monthDays: model.isMonthDays)),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = NSWindow.Level(rawValue: max(host.level.rawValue + 1, NSWindow.Level.popUpMenu.rawValue))

        let bounds = NSRect(origin: .zero, size: panel.frame.size)
        let container = NSView(frame: bounds)
        let face = NSHostingView(rootView: CalendarFace(model: model))
        face.sizingOptions = []
        face.frame = bounds
        container.addSubview(face)
        container.addSubview(CalendarInput(frame: bounds, model: model))
        panel.contentView = container
    }

    /// 弹在锚点下方左对齐,放不下换到上方;出屏往里收。月历不能滚,尺寸不变。
    static func frame(size: CGSize, anchor: NSRect, visible: NSRect) -> (frame: NSRect, side: DropdownMenu.Edge) {
        let margin: CGFloat = 8
        let side = DropdownMenu.side(prefer: .below, needed: size.height + DropdownMenu.gap + margin,
                                     above: visible.maxY - anchor.maxY, below: anchor.minY - visible.minY)
        let x = min(max(anchor.minX, visible.minX + margin), visible.maxX - margin - size.width)
        let wanted = side == .below ? anchor.minY - DropdownMenu.gap - size.height : anchor.maxY + DropdownMenu.gap
        let y = min(max(wanted, visible.minY + margin), visible.maxY - margin - size.height)
        return (NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height), side)
    }

    private func show(_ host: NSWindow) {
        guard let anchor else { return }
        let rect = host.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let visible = (host.screen ?? NSScreen.main)?.visibleFrame ?? rect.insetBy(dx: -2_000, dy: -2_000)
        let placed = Self.frame(size: panel.frame.size, anchor: rect, visible: visible)
        panel.setFrame(placed.frame.offsetBy(dx: 0, dy: placed.side == .above ? -Self.slide : Self.slide), display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        observe(host)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(placed.frame, display: true)
        }
        DispatchQueue.main.async { [weak panel] in panel?.invalidateShadow() }
    }

    private func observe(_ host: NSWindow) {
        let downs: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let local = NSEvent.addLocalMonitorForEvents(matching: downs, handler: { [weak self] event in
            let window = event.windowNumber, location = event.locationInWindow
            return MainActor.assumeIsolated { self?.pressedOutside(window: window, at: location) ?? false } ? nil : event
        }) { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: downs, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }) { monitors.append(global) }
        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            let code = event.keyCode
            return MainActor.assumeIsolated { self?.handleKey(code) ?? false } ? nil : event
        }) { monitors.append(keys) }
        if let scroll = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            let window = event.windowNumber, scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 8
            let distance = (abs(event.scrollingDeltaX) + abs(event.scrollingDeltaY)) * scale
            MainActor.assumeIsolated { self?.scrolledOutside(window: window, distance: distance) }
            return event
        }) { monitors.append(scroll) }

        let center = NotificationCenter.default
        let closeSelf: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                            queue: .main, using: closeSelf))
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.willCloseNotification] {
            observers.append(center.addObserver(forName: name, object: host, queue: .main, using: closeSelf))
        }
    }

    /// 点在外面就收起,这一下照常生效(去掉一个标签只要点一次);点的正是弹它的按钮时吞掉,免得又弹出来。
    private func pressedOutside(window: Int, at location: NSPoint) -> Bool {
        guard window != panel.windowNumber else { return false }
        let onAnchor: Bool = {
            guard let anchor, let host = anchor.window, host.windowNumber == window else { return false }
            return anchor.bounds.contains(anchor.convert(location, from: nil))
        }()
        close()
        return onAnchor
    }

    private func scrolledOutside(window: Int, distance: CGFloat) {
        guard window != panel.windowNumber else { return }
        outsideScroll += distance
        if outsideScroll > Self.scrollToClose { close() }
    }

    private func handleKey(_ code: UInt16) -> Bool {
        switch code {
        case 53, 36, 76: close(); return true
        case 123 where !model.isMonthDays: model.turn(-1); return true
        case 124 where !model.isMonthDays: model.turn(1); return true
        default: return false
        }
    }

    private func close() {
        guard Self.current === self else { return }
        Self.current = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        panel.orderOut(nil)
        onClose()
    }
}

private final class CalendarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 盖在月历上的透明层:把指针位置换成格子交给 `CalendarModel`
final class CalendarInput: NSView {
    private let model: CalendarModel

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame: NSRect, model: CalendarModel) {
        self.model = model
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate,
                                                              .activeAlways, .inVisibleRect], owner: self))
    }

    private func target(_ event: NSEvent) -> CalendarModel.Target? {
        CalendarLayout.hit(convert(event.locationInWindow, from: nil), in: model)
    }

    private func hover(_ event: NSEvent) {
        NSCursor.arrow.set()
        let now = target(event)
        if model.hovered != now { model.hovered = now }
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
    override func mouseEntered(with event: NSEvent) { hover(event) }
    override func mouseMoved(with event: NSEvent) { hover(event) }
    override func mouseExited(with event: NSEvent) { model.hovered = nil }
    override func mouseDown(with event: NSEvent) { model.press(target(event)) }
    override func mouseDragged(with event: NSEvent) {
        hover(event)
        model.move(target(event))
    }
    override func mouseUp(with event: NSEvent) { model.release() }
}

// MARK: - 日期框

/// 日期框:和 `BoxField` 同一层框,点开弹月历。`emptyTitle` 不为空时可以不填,月历里多一个清除。
struct DateField: View {
    @Binding var date: String?
    var emptyTitle: String?

    @State private var anchor = PillAnchorBox()
    @State private var open = false

    /// 不是今年的带上年份
    static func text(_ date: String, now: Date = Date()) -> String {
        guard let (y, m, d) = JobSchedule.parseYMD(date),
              let day = JobSchedule.parseLocalDateTime("\(date)T00:00") else { return date }
        let year = y == Calendar.jobs.component(.year, from: now) ? "" : "\(y) 年 "
        return "\(year)\(m) 月 \(d) 日 周\(JobSchedule.shortWeekdayName(JobSchedule.isoWeekday(day)))"
    }

    var body: some View {
        Button(action: present) {
            HStack(spacing: 8) {
                Text(date.map { Self.text($0) } ?? emptyTitle ?? "")
                    .font(FieldInk.font)
                    .monospacedDigit()
                    .foregroundStyle(date == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                Image(systemName: "calendar")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(PillAnchorView(box: anchor))
            .contentShape(Rectangle())
        }
        .buttonStyle(PhaseButtonStyle { [open] label, phase in
            label.modifier(FieldChrome(kind: .box, focused: open, hovered: phase.hovering))
        })
        .fixedSize()
    }

    private func present() {
        guard let view = anchor.view else { return }
        open = true
        let binding = $date
        CalendarPopover.present(from: view, mode: .day(selected: date, clearTitle: date == nil ? nil : emptyTitle),
                                onClose: { open = false }) { result in
            switch result {
            case .day(let day): binding.wrappedValue = day
            case .cleared: binding.wrappedValue = nil
            default: break
            }
        }
    }
}
