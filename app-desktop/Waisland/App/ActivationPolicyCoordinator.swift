import AppKit

/// 激活策略的唯一主人:主窗口开着时是普通 app(有 Dock 图标),关了回到纯岛(`.accessory`)。
/// 「关闭主窗口后回到纯岛模式」关掉时一直保持普通 app。岛的唤起不经过这里,也不激活 app。
@MainActor
final class ActivationPolicyCoordinator {
    enum Window: Hashable {
        case main
    }

    /// 「关闭主窗口后回到纯岛模式」,默认开。
    static let returnToIslandKey = "desktop.returnToIslandOnClose"

    static let shared = ActivationPolicyCoordinator()

    private(set) var openWindows: Set<Window> = []
    private(set) var policy: NSApplication.ActivationPolicy
    private let defaults: UserDefaults
    private let apply: @MainActor (NSApplication.ActivationPolicy) -> Void

    /// `initial` 与 main.swift 启动时设的一致;`apply` 可注入,测试不碰 NSApp。
    init(defaults: UserDefaults = .standard,
         initial: NSApplication.ActivationPolicy = .accessory,
         apply: @escaping @MainActor (NSApplication.ActivationPolicy) -> Void = { _ = NSApp.setActivationPolicy($0) }) {
        self.defaults = defaults
        self.policy = initial
        self.apply = apply
    }

    var returnsToIslandOnClose: Bool {
        defaults.object(forKey: Self.returnToIslandKey) as? Bool ?? true
    }

    var desiredPolicy: NSApplication.ActivationPolicy {
        (!openWindows.isEmpty || !returnsToIslandOnClose) ? .regular : .accessory
    }

    func windowDidOpen(_ window: Window) {
        openWindows.insert(window)
        update()
    }

    func windowDidClose(_ window: Window) {
        openWindows.remove(window)
        update()
    }

    /// 窗口开关或设置项变化后重算;策略没变不重复设置。
    func update() {
        let next = desiredPolicy
        guard next != policy else { return }
        policy = next
        apply(next)
    }
}
