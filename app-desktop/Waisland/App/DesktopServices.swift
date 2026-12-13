import Combine
import Foundation

/// 主窗口用到的全局服务:外部智能体的实时会话与 hook 接收端、知识库待收录、侧边栏里已关闭的侧聊。
/// 视图经 `environmentObject` 拿到它;离屏截图与测试另建实例,不调 `start()`。
@MainActor
final class DesktopServices: ObservableObject {
    static let shared = DesktopServices()

    let liveAgents: LiveAgentRegistry
    let wikiHeld: WikiHeldQueue
    let sideChats: SideChatHistory
    private(set) var hookServer: HookServer?

    /// 默认参数在主 actor 之外求值,建不了这些对象;传 nil 由这里在主 actor 上建默认实例。
    init(liveAgents: LiveAgentRegistry? = nil,
         wikiHeld: WikiHeldQueue? = nil,
         sideChats: SideChatHistory? = nil) {
        self.sideChats = sideChats ?? .live
        self.liveAgents = liveAgents ?? LiveAgentRegistry()
        self.wikiHeld = wikiHeld ?? WikiHeldQueue()
    }

    /// app 启动时调一次。hook 接收端起不来(比如另一个实例占着 socket)只记日志,其余照常。
    func start() {
        Self.dropRetiredSettings()
        let registry = liveAgents
        let server = HookServer { event in registry.apply(event) }
        do {
            try server.start()
            hookServer = server
        } catch {
            NSLog("WAI hook server not started: \(error)")
        }
        liveAgents.startSweeping()
        wikiHeld.start()
    }

    /// app 退出时调:关掉 hook 接收端。
    func shutdown() {
        hookServer?.stop()
        hookServer = nil
    }

    /// 清掉不再读取的设置键,免得旧值一直留在偏好里。
    private static func dropRetiredSettings(_ defaults: UserDefaults = .standard) {
        var keys = ["desktop.terminal.fontFamily", "desktop.terminal.fontSize",
                    // 侧边栏「项目」与派活栏的目录选择已删
                    "desktop.projects", "desktop.projects.collapsed", "desktop.projects.hidden",
                    "desktop.projects.pinned", SettingsKeys.dispatchProjectPath]
        for agent in ["claude", "codex", "deepseek"] {
            keys += ["path", "pathIsManual", "enabled"].map { "desktop.agent.\(agent).\($0)" }
        }
        for key in keys where defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
    }
}
