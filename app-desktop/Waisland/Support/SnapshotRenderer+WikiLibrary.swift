import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 知识库页:`wiki-library` 全部、最近更新;`wiki-library-topics` 选了主题、按标题;
    /// `wiki-library-menu` 排序菜单开着;`wiki-library-you` 只读的「关于你」;`wiki-library-empty` 搜不到。
    /// 页面写进临时目录,不读用户的知识库。
    @MainActor
    static func snapshotWikiLibrary(dir: URL) {
        let shots = ["wiki-library", "wiki-library-topics", "wiki-library-menu", "wiki-library-you",
                     "wiki-library-empty"].filter(wanted)
        guard !shots.isEmpty else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wai-wiki-library-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        writeWikiFixture(root: root, now: Date())
        for name in shots {
            let tickets = root.appendingPathComponent("tickets-\(name)")
            let center = SessionCenter(botCluster: BotCluster(directory: tickets))
            let navigation = DesktopNavigation()
            navigation.page = .wiki
            let model = navigation.wikiLibrary
            model.root = root
            model.refreshNow()
            switch name {
            case "wiki-library-topics":
                model.kind = .topic
                model.order = .title
            case "wiki-library-you":
                model.kind = .you
            case "wiki-library-empty":
                model.query = "找不到的东西"
            case "wiki-library-menu":
                let items = WikiLibrary.Order.allCases.map {
                    DeskMenuItem(title: $0.label, icon: $0 == .recent ? "checkmark" : "") {}
                }
                let right = DesktopSidebar.width + WikiLibraryView.listWidth - 12
                DeskMenuLayer.drawsInline = true
                navigation.rowMenu = DeskMenuRequest(id: "wiki-library-order",
                                                     anchor: CGRect(x: right - 92, y: 135, width: 92, height: 24),
                                                     items: items)
            default:
                break
            }
            let view = DesktopRootView(surface: SurfaceState(center: center), navigation: navigation) { _ in }
                .environmentObject(DesktopServices())
            captureMainWindow(view, size: MainWindow.defaultContentSize, dir: dir, name: name)
        }
    }

    static func writeWikiFixture(root: URL, now: Date) {
        let formatter = ISO8601DateFormatter()
        func page(_ path: String, _ title: String, hoursAgo: Double, summary: String, body: String,
                  questions: String = "") {
            let updated = formatter.string(from: now.addingTimeInterval(-hoursAgo * 3600))
            let text = """
                ---
                title: \(title)
                summary: \(summary)
                aliases: []
                keywords: []
                questions: [\(questions)]
                updated: \(updated)
                ---
                # \(title)

                \(body)
                """
            let url = root.appendingPathComponent("wiki/\(path).md")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        page("topics/langbot-ops", "LangBot 服务器运维记录", hoursAgo: 0.6,
             summary: "云服务器上 LangBot 与 QQ 机器人的部署目录、登录方式和日志位置，以及几次掉线的排查记录。",
             body: """
             ## 结论

             - 机器人掉线的根因是残留的 socket，加上同号第二份 QQ 互顶。
             - 实例内存只有 1.6G，是主要瓶颈，部署方式见 [[projects/bilisub]]。

             ## 排查

             先看服务状态，再看最近的日志：

             ```bash
             systemctl status langbot
             journalctl -u langbot -n 50
             ```
             """, questions: "机器人为什么掉线？, 日志在哪里看？, 重启之后, 怎么确认已经恢复？")
        page("topics/clash-tun", "Clash Verge TUN 模式让本机端口探测出现假阳性", hoursAgo: 1.2,
             summary: "TUN 模式下探测本机端口总是通，要改用进程监听表判断。", body: "## 结论\n\n- 用 `lsof -iTCP -sTCP:LISTEN` 看真实监听。")
        page("topics/doc-to-docx", "macOS 无头环境把 .doc 转成 .docx", hoursAgo: 14,
             summary: "textutil 会丢表格，转换要用 LibreOffice。", body: "## 结论\n\n- 用 LibreOffice 转换。")
        page("topics/word-checkbox", "用内容控件把 Word 里的方框换成复选框", hoursAgo: 19,
             summary: "把方框字符替换成可点击的内容控件。", body: "## 做法\n\n- 替换成 w14:checkbox。")
        page("sources/uiarc-password-field", "uiarc 源码 password-field", hoursAgo: 7,
             summary: "带显示和隐藏切换的密码输入。", body: "## 用法\n\n- 受控与非受控都支持。")
        page("sources/opencode-go", "web-1 OpenCode Go 接入 CPA", hoursAgo: 118,
             summary: "把 OpenCode Go 接到本机网关的记录。", body: "## 步骤\n\n- 部署后在网关里加前缀。")
        page("sources/uiarc-toast", "uiarc 源码 toast", hoursAgo: 170,
             summary: "提示条组件。", body: "## 用法\n\n- 支持堆叠和手势关闭。")
        page("projects/cpa", "CLIProxyAPI（本机，CPA）", hoursAgo: 22,
             summary: "本机网关的配置与运行方式。", body: "## 运行方式\n\n- 原生二进制加 LaunchAgent 常驻。")
        page("projects/bilisub", "biliSub（Bilibili 直播订阅）", hoursAgo: 41,
             summary: "macOS 桌面小组件加菜单栏应用，开播或下播时发系统通知。", body: "## 架构\n\n- 主 App 轮询写共享快照，Widget 只读。",
             questions: "App Group 改成什么了？")
        let youDir = root.appendingPathComponent("wiki/you")
        try? FileManager.default.createDirectory(at: youDir, withIntermediateDirectories: true)
        try? """
            # 关于你：常用工具

            > 只读视图，由画像（profile.jsonl）每轮重新渲染。

            - **编辑器**：常用 Xcode
            - **终端**：常用 zsh
            """.write(to: youDir.appendingPathComponent("tool.md"), atomically: true, encoding: .utf8)
    }
}
