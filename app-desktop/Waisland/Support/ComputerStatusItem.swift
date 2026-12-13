import AppKit

/// CU 期间的菜单栏状态项 —— 抄上游 codex 的 `CUAServiceStatusItemController`。
///
/// 为什么需要它：岛嵌在刘海里，操作期间用户的视线大概率不在那；雾幕（壁纸色 vignette）
/// 实测在深色壁纸下几乎看不出。菜单栏位置固定、永远可见、不吃壁纸对比度、不遮任何内容，
/// 才是「告知」这件事的正解 —— 雾就此降级为氛围补充。
///
/// 只在 CU 活动期间存在；点开有唯一一个动作：**停止**（直接中断持有 CU 闸的那个会话的
/// 当前 turn）。
@MainActor
final class ComputerStatusItem {
    static let shared = ComputerStatusItem()

    private var item: NSStatusItem?
    /// 点「停止」时执行的收场。必须是岛的整套 `cancel(_:)`：只发 `turn/interrupt`
    /// 会留下亮着的共享指示器与卡住的 turn（见 docs 逆向文档 §29）。
    private var stop: (@MainActor () -> Void)?

    private init() {}

    /// 显示/更新状态项。`app` 为空时退回通用文案。
    func show(app: String?, stop: (@MainActor () -> Void)?) {
        self.stop = stop
        let title = app.map { " 操作 \($0)" } ?? " 操作屏幕"
        let it = item ?? {
            let created = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            created.button?.image = NSImage(systemSymbolName: "cursorarrow.rays",
                                            accessibilityDescription: "WAI 正在操作屏幕")
            created.button?.imagePosition = .imageLeading
            created.menu = buildMenu()
            item = created
            return created
        }()
        if it.button?.title != title { it.button?.title = title }
    }

    func hide() {
        guard let item else { return }
        NSStatusBar.system.removeStatusItem(item)
        self.item = nil
        stop = nil
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        let stop = NSMenuItem(title: "停止操作", action: #selector(stopTapped), keyEquivalent: "")
        stop.target = self
        menu.addItem(stop)
        menu.addItem(.separator())
        let hint = NSMenuItem(title: "WAI 正在用无障碍接口操作应用", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        return menu
    }

    @objc private func stopTapped() {
        stop?()
        hide()   // 兜底：会话已销毁导致 stop 走不通时，至少把状态项收掉
    }
}
