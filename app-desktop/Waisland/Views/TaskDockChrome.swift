import AppKit

/// 后台命令与子智能体卡片共用边框和扫光，每张卡片独立控制动画时机。
@MainActor
final class TaskDockChrome {
    private nonisolated(unsafe) var themeObserver: NSObjectProtocol?
    private let borderLayer = CAShapeLayer()
    private let sheenHostLayer = CALayer()
    private let sheenBandLayer = CAGradientLayer()
    private let sheenLineLayer = CAGradientLayer()

    var isSheenHidden: Bool {
        get { sheenHostLayer.isHidden }
        set { sheenHostLayer.isHidden = newValue }
    }

    var isSheenAnimating: Bool { sheenBandLayer.animation(forKey: "sheen") != nil }

    func install(on layer: CALayer?) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]

        sheenHostLayer.masksToBounds = true
        for gradient in [sheenBandLayer, sheenLineLayer] {
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            sheenHostLayer.addSublayer(gradient)
        }
        layer?.addSublayer(sheenHostLayer)

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.lineWidth = 1
        layer?.addSublayer(borderLayer)

        themeObserver = NotificationCenter.default.addObserver(
            forName: .waiThemeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        applyTheme()
    }

    deinit {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    func layout(in bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheenHostLayer.frame = bounds
        borderLayer.frame = bounds
        borderLayer.path = Self.topOpenPath(in: bounds, radius: 10)
        CATransaction.commit()
    }

    func stopSheen() {
        sheenBandLayer.removeAnimation(forKey: "sheen")
        sheenLineLayer.removeAnimation(forKey: "sheen")
    }

    func restartSheen(in bounds: CGRect) {
        let w = bounds.width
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

    private func applyTheme() {
        let store = ThemeStore.shared
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let spec = store.active.slot(.chatDockSheen) {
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
