import AppKit
import SwiftUI

/// 步骤行悬停时的完整信息小窗。与引用角标气泡同一体裁(borderless + nonactivating
/// panel):转录区是滚动视图,超出行边界的子视图会被裁掉,气泡只能走独立 panel。
@MainActor
final class StepHoverTip {
    static let shared = StepHoverTip()
    private var panel: StepHoverTipPanel?
    /// 当前挂着小窗的步骤 id。离开事件常晚于下一行的进入,按 id 关才不会误关新的那扇。
    private var current: String?

    func show(step: AgentStep, anchor: NSRect, parent: NSWindow) {
        guard step.full?.isEmpty == false || step.failureNote?.isEmpty == false else { return }
        let panel = self.panel ?? StepHoverTipPanel()
        self.panel = panel
        current = step.id
        panel.update(text: step.full, note: step.failureNote)
        panel.present(below: anchor, attachedTo: parent)
    }

    func hide(for id: String?) {
        if let id, current != id { return }
        current = nil
        // 只收起不销毁:鼠标在步骤树里逐行划过时,每行一扇新 NSPanel(+毛玻璃视图)
        // 的创建成本会叠在悬停路径上。
        if let panel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil) }
    }
}

/// 悬停行 → 屏幕坐标。SwiftUI 侧拿不到真实屏幕矩形(岛是非激活 panel,`NSApp.keyWindow`
/// 不可靠),所以借一个空 NSView 自己问 window。
struct StepHoverTipAnchor: NSViewRepresentable {
    let step: AgentStep
    let active: Bool

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) {
        let step = self.step
        guard active else { StepHoverTip.shared.hide(for: step.id); return }
        // 本轮布局还没落定,下一拍再问坐标,否则拿到的是上一帧的位置。
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            let inWindow = view.convert(view.bounds, to: nil)
            StepHoverTip.shared.show(step: step,
                                     anchor: window.convertToScreen(inWindow),
                                     parent: window)
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        StepHoverTip.shared.hide(for: nil)
    }
}

/// 小窗本体。宽度定死,内容靠换行/截断适应 —— 自适应宽度会被长路径撑到离谱。
private final class StepHoverTipPanel: NSPanel {
    private let bodyLabel = NSTextField(labelWithString: "")
    private let noteLabel = NSTextField(labelWithString: "")
    /// 装的是脚本原文,窄了每行都要折;宽度定死则长路径走截断而非把卡片撑爆。
    private static let width: CGFloat = 460

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 48),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        ignoresMouseEvents = true   // 鼠标穿透:小窗盖住下一行时不掐掉那行的 hover

        let container = NSVisualEffectView()
        container.material = .popover
        container.blendingMode = .behindWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 8
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        container.layer?.masksToBounds = true

        bodyLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        bodyLabel.textColor = .labelColor
        bodyLabel.lineBreakMode = .byWordWrapping
        bodyLabel.maximumNumberOfLines = 32
        bodyLabel.preferredMaxLayoutWidth = Self.width - 22

        noteLabel.font = .systemFont(ofSize: 10.5)
        noteLabel.textColor = NSColor(srgbRed: 1.0, green: 0.639, blue: 0.0, alpha: 1)  // WaiInk.waiting
        noteLabel.lineBreakMode = .byWordWrapping
        noteLabel.maximumNumberOfLines = 3
        noteLabel.preferredMaxLayoutWidth = Self.width - 22

        let stack = NSStackView(views: [bodyLabel, noteLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 11, bottom: 8, right: 11)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        container.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            container.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        contentView = container
    }

    func update(text: String?, note: String?) {
        bodyLabel.stringValue = text ?? ""
        bodyLabel.isHidden = (text?.isEmpty ?? true)
        noteLabel.stringValue = note ?? ""
        noteLabel.isHidden = (note?.isEmpty ?? true)
    }

    /// 默认挂在行下沿;屏幕底部放不下就翻到行上方。
    func present(below anchor: NSRect, attachedTo parent: NSWindow) {
        contentView?.layoutSubtreeIfNeeded()
        let height = max(contentView?.fittingSize.height ?? 0, 28)
        var origin = NSPoint(x: anchor.minX, y: anchor.minY - height - 6)
        if let screen = parent.screen {
            let visible = screen.visibleFrame
            origin.x = min(origin.x, visible.maxX - Self.width - 8)
            origin.x = max(origin.x, visible.minX + 8)
            if origin.y < visible.minY { origin.y = anchor.maxY + 6 }
        }
        setFrame(NSRect(origin: origin, size: NSSize(width: Self.width, height: height)),
                 display: true)
        if parent.childWindows?.contains(self) != true {
            parent.addChildWindow(self, ordered: .above)
        }
        orderFront(nil)
    }
}
