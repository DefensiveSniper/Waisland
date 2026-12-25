import AppKit
import Combine

/// 蒙版属于桌面窗口，只有底部控制条接收点击。网页的首次输入在 CEF 分发前处理。
@MainActor
final class BrowserControlOverlay: WaiAnimatedNSView {
    private weak var session: BrowserSession?
    private let bar = FlippedNSView()
    private let label = NSTextField(labelWithString: "")
    private let button = NSButton()
    private let logo = PixelLogoNSView(state: .running, size: 16)
    private let separator = CALayer()
    private var binding: AnyCancellable?
    private var motionBinding: AnyCancellable?
    private var ticker: AnyCancellable?
    private var acting = false

    init(session: BrowserSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        bar.wantsLayer = true
        bar.clipsToBounds = false
        bar.layer?.backgroundColor = DeskNSInk.sidebar.withAlphaComponent(0.98).cgColor
        bar.layer?.cornerRadius = 18
        bar.layer?.cornerCurve = .continuous
        bar.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        bar.layer?.borderWidth = 0.5
        bar.layer?.shadowColor = NSColor.black.cgColor
        bar.layer?.shadowOpacity = 0.28
        bar.layer?.shadowOffset = CGSize(width: 0, height: -3)
        bar.layer?.shadowRadius = 10
        separator.backgroundColor = NSColor.white.withAlphaComponent(0.17).cgColor
        bar.layer?.addSublayer(separator)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = RightPanelNSInk.text
        label.configureSingleLine(truncation: .byTruncatingTail)
        button.isBordered = false
        button.setButtonType(.momentaryChange)
        button.target = self
        button.action = #selector(changeControl)
        addSubview(bar)
        bar.addSubview(logo)
        bar.addSubview(label)
        bar.addSubview(button)
        binding = session.control.$state.sink { [weak self] state in self?.show(state) }
        motionBinding = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncMotion() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func show(_ state: BrowserControl.State) {
        acting = state.acting
        isHidden = state == .idle || state == .reading
        syncMotion()
        logo.state = state == .waiting ? .waiting : .running
        logo.isHidden = state == .held
        label.stringValue = state == .held ? "" : (state.label ?? "").replacingOccurrences(of: "WAI ", with: "")
        let title = state == .held ? "交还 WAI" : (state == .waiting ? "停止等待" : "接管")
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: WaiNSInk.running.blended(withFraction: 0.44, of: .white) ?? RightPanelNSInk.text
        ])
        button.setAccessibilityLabel(acting ? "接管此页" : title)
        needsDisplay = true
        needsLayout = true
    }

    @objc private func changeControl() {
        guard let session else { return }
        switch session.control.state {
        case .acting, .controlled: session.userInput()
        case .held: session.control.handBack()
        case .waiting: session.control.onStopWaiting?()
        default: break
        }
    }

    override func layout() {
        super.layout()
        let available = max(0, bounds.width - 12)
        let actionWidth = min(available, ceil(button.attributedTitle.size().width) + 28)
        let compact = logo.isHidden || available < actionWidth + 90
        let width = compact ? actionWidth : min(available, actionWidth + 50 + label.fittedWidth)
        bar.frame = NSRect(x: floor((bounds.width - width) / 2), y: max(0, bounds.height - 58), width: width, height: 36)
        logo.frame = compact ? .zero : NSRect(x: 13, y: 10, width: 16, height: 16)
        label.frame = NSRect(x: 37, y: 10, width: max(0, width - actionWidth - 50), height: 17)
        let divider = width - actionWidth
        separator.isHidden = compact
        separator.frame = NSRect(x: divider, y: 11, width: 0.5, height: 14)
        button.frame = NSRect(x: divider, y: 0, width: actionWidth, height: 36)
    }

    override func visibilityDidChange() { syncMotion() }

    private func syncMotion() {
        guard acting, isEffectivelyVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            ticker = nil
            return
        }
        guard ticker == nil else { return }
        ticker = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                for edge in [CGRectEdge.minXEdge, .maxXEdge, .minYEdge, .maxYEdge] {
                    self.setNeedsDisplay(self.bounds.divided(atDistance: BrowserControlGlow.depth, from: edge).slice)
                }
            }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard acting, let context = NSGraphicsContext.current?.cgContext else { return }
        BrowserControlGlow.draw(in: context, size: bounds.size, time: ticker == nil ? 0 : CACurrentMediaTime())
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, bar.frame.contains(convert(point, from: superview)) else { return nil }
        return super.hitTest(point)
    }
}

/// 运行蓝（Pantone 279 C）沿页缘形成宽窄不一的光晕，四边同步呼吸。
@MainActor
enum BrowserControlGlow {
    nonisolated static let depth: CGFloat = 84
    static let period: TimeInterval = 6
    private static let rim = gradient([0.78, 0.53, 0.33, 0.16, 0.064, 0.015, 0],
                                      at: [0, 0.05, 0.14, 0.29, 0.48, 0.72, 1])
    private static let halo = gradient([0.46, 0.41, 0.28, 0.116, 0.021, 0],
                                       at: [0, 0.18, 0.38, 0.58, 0.8, 1])

    private static func gradient(_ opacities: [CGFloat], at stops: [CGFloat]) -> CGGradient {
        let colors = opacities.map { WaiNSInk.running.withAlphaComponent($0).cgColor }
        return CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: stops)!
    }

    static func draw(in context: CGContext, size: CGSize, time: TimeInterval) {
        let limit = min(depth, min(size.width, size.height) / 2)
        guard limit > 0 else { return }
        let phase = 2 * .pi * time.truncatingRemainder(dividingBy: period) / period
        let breath = 0.5 + 0.5 * cos(phase)
        let reach = limit * (0.58 + 0.42 * breath)
        context.saveGState()
        defer { context.restoreGState() }

        // 依次旋转坐标系，让每条边的横轴沿边、纵轴指向页内。
        for (edge, length) in [size.width, size.height, size.width, size.height].enumerated() {
            let offset = CGFloat(edge) * 1.73
            context.setAlpha(0.53 + 0.37 * breath)
            context.drawLinearGradient(rim, start: .zero, end: CGPoint(x: 0, y: reach * 0.55), options: [])

            // 固定间距并延伸到两端之外，缩放窗口时光晕平滑进出视口。
            let spacing: CGFloat = 170
            for i in -1...(Int(length / spacing) + 1) {
                let seed = offset + CGFloat(i) * 2.4
                let center = spacing * (CGFloat(i) + 0.5 + 0.21 * sin(seed))
                let radius = spacing * (0.99 + 0.28 * cos(seed))
                let contour = 0.85 + 0.15 * cos(seed)
                context.saveGState()
                context.translateBy(x: center, y: 0)
                context.scaleBy(x: radius, y: reach * contour)
                context.setAlpha((0.36 + 0.59 * breath) * contour)
                context.drawRadialGradient(halo, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
                context.restoreGState()
            }
            context.translateBy(x: length, y: 0)
            context.rotate(by: .pi / 2)
        }
    }
}
