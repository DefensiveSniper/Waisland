import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 主窗口里的设置弹窗的离屏图,产物名以 `desktop-settings` 开头
    @MainActor
    static func snapshotDesktopSettings(dir: URL) {
        let pages: [(SettingsSection, String)] = [
            (.agents, "desktop-settings-agents"),
        ]
        for (section, name) in pages where wanted(name) {
            let fixture = SettingsSnapshotFixture()
            defer { fixture.remove() }
            let center = SessionCenter(botCluster: BotCluster(directory: fixture.home.appendingPathComponent("workers")))
            center.mainChat.messages = [
                ChatMessage(role: .user, text: "把工单的冒烟脚本整理一下，顺便看看科研通今天签到了没"),
                ChatMessage(role: .assistant, text: "两件事都交出去了：「整理冒烟脚本」在跑，「科研通签到」已经完成。有结果我再告诉你。"),
            ]
            let navigation = DesktopNavigation()
            navigation.settings = section
            let surface = SurfaceState(center: center)
            // 真窗口里弹窗在子窗口上;离屏图叠在同一张里
            let root = ZStack {
                DesktopRootView(surface: surface, navigation: navigation) { _ in }
                DesktopModalLayer(surface: surface, navigation: navigation)
            }
            .settingsFixture(fixture)
            captureDesktopWindow(root, name: name, dir: dir)
        }

        // 关于页展开主题下拉的离屏图；配合 WAI_SNAPSHOT_ONLY=settings-about 一并产出。
        if wanted("settings-about-droplist") {
            let fixture = SettingsSnapshotFixture()
            defer { fixture.remove() }
            let card = SettingsView(surface: IslandViewModel(), selection: .constant(.about))
                .settingsFixture(fixture)
                .environment(\.snapshotThemeDroplistOpen, true)
                .environment(\.colorScheme, .dark)
            captureSettingsCard(card, size: SettingsView.size, name: "settings-about-droplist", dir: dir)
        }
    }

    /// 设置窗口输入框样式一览(`settings-fields`):各种输入框的静止、聚焦、出错与展开态。
    /// 离屏窗口拿不到焦点,聚焦态用 `fieldForceFocus` 画出来。
    @MainActor
    static func snapshotSettingsFields(dir: URL) {
        guard wanted("settings-fields") else { return }
        captureSettingsCard(SettingsFieldsGallery(), size: CGSize(width: 620, height: 1640), name: "settings-fields", dir: dir)
    }

    /// 设置卡片单独出图(`settings-<分区>`):无边框离屏面板,圆角外透明。
    @MainActor
    static func captureSettingsCard<V: View>(_ view: V, size: CGSize, name: String, dir: URL) {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let panel = NSPanel(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = hosting
        hideFromScreen(panel)
        panel.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        // 页面里要扫盘的(比如任务页的后台会话)等久一点:WAI_SNAPSHOT_SETTLE=秒
        let settle = ProcessInfo.processInfo.environment["WAI_SNAPSHOT_SETTLE"].flatMap(Double.init) ?? 0.7
        RunLoop.current.run(until: Date().addingTimeInterval(settle))
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
    }

    /// 用真实主窗口类出整窗图;先全透明再上屏,不会出现在屏幕上。
    @MainActor
    private static func captureDesktopWindow<V: View>(_ view: V, name: String, dir: URL) {
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        let window = MainWindow.make(contentViewController: hosting)
        window.setContentSize(MainWindow.defaultContentSize)
        hideFromScreen(window)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.9))
        window.repositionTrafficLights()
        guard let frameView = window.contentView?.superview else { return }
        frameView.layoutSubtreeIfNeeded()
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
    }
}

extension View {
    /// 设置页在离屏图里读的 hook 配置换成临时目录里的那份
    @MainActor
    func settingsFixture(_ fixture: SettingsSnapshotFixture) -> some View {
        environmentObject(fixture.services)
            .environment(\.agentSettingsContext, fixture.agents)
    }
}

/// 设置页离屏图的临时家目录:命令、三家 hook 配置都摆在里面。用完即删。
@MainActor
final class SettingsSnapshotFixture {
    let home: URL
    let services: DesktopServices
    let agents: AgentSettingsContext

    init() {
        let fm = FileManager.default
        home = fm.temporaryDirectory.appendingPathComponent("wai-settings-snapshot-\(UUID().uuidString)")

        // Claude 已装、Codex 已写入待信任、DeepSeek 有 profile 但未装
        let profile = home.appendingPathComponent(".dsh/profiles/desktop")
        try? fm.createDirectory(at: profile, withIntermediateDirectories: true)
        fm.createFile(atPath: profile.appendingPathComponent("cordis.yml").path, contents: Data("[]\n".utf8))
        let helper = home.appendingPathComponent("WAI.app/Contents/Helpers/\(HookHelper.binaryName)").path
        agents = .rooted(at: home, helperPath: helper)
        _ = try? agents.claude.apply(backup: false)
        _ = try? agents.codex.apply(backup: false)

        services = DesktopServices(liveAgents: LiveAgentRegistry())
    }

    func remove() {
        try? FileManager.default.removeItem(at: home)
    }
}

private struct SettingsFieldsGallery: View {
    var body: some View {
        Form {
            Section("分段滑块") {
                SettingRow {
                    SlidingSegments(items: [(true, "Brave"), (false, "豆包")], selection: .constant(true))
                } label: {
                    SettingLabel(title: "优先使用", caption: "Brave 擅长英文和技术内容，豆包擅长中文和新近的事。")
                }
                SettingRow {
                    SlidingSegments(items: [("local", "本机"), ("remote", "远程服务")], selection: .constant("remote"))
                } label: {
                    Text("来源")
                }
                SettingRow {
                    SlidingSegments(items: [(0, "本机"), (1, "远程服务"), (2, "关闭")], selection: .constant(2))
                } label: {
                    Text("三选一")
                }
            }
            .listRowBackground(Color.settingsCard)
            Section("行内值") {
                InlineField("名称", text: .constant("localhost:8317"))
                InlineField("Base URL", text: .constant("api.deepseek.com/v1"),
                            error: FieldCheck.url("api.deepseek.com/v1"))
                InlineField("代理地址", text: .constant("http://127.0.0.1:7890"))
                    .environment(\.fieldForceFocus, true)
                InlineField("模型", text: .constant("Qwen/Qwen3-Embedding-0.6B"),
                            suggestions: [FieldSuggestions(title: "向量模型", items: ["Qwen/Qwen3-Embedding-0.6B"])]) {
                    Button("重新获取") {}.controlSize(.small)
                }
            }
            .listRowBackground(Color.settingsCard)
            Section("密钥") {
                SecretField("API Key", text: .constant("sk-9f2c71e0b4d86a1c"), editing: .constant(false))
                SecretField("豆包搜索 API Key", text: .constant(""), editing: .constant(false))
                SecretField("API Key", text: .constant("sk-9f2c71e0"), editing: .constant(true))
                    .environment(\.fieldForceFocus, true)
            }
            .listRowBackground(Color.settingsCard)
            Section("框式") {
                BoxField(text: .constant("DeepSeek"))
                BoxField(text: .constant(""), prompt: "https://api.example.com/v1")
                    .environment(\.fieldForceFocus, true)
                BoxField(text: .constant("api.deepseek"), invalid: true)
                BoxSecretField(text: .constant("sk-9f2c71e0b4d86a1c"))
            }
            .listRowBackground(Color.settingsCard)
            Section("标签、时间、搜索") {
                TokenField(text: .constant("微信, Telegram, 钉钉, 1Password Helper"))
                HStack(spacing: 8) {
                    Text("静默时段")
                    Spacer()
                    Text("从").foregroundStyle(.secondary)
                    ClockField(text: .constant("23:00"))
                    Text("到").foregroundStyle(.secondary)
                    ClockField(text: .constant("08:05")).environment(\.fieldForceFocus, true)
                }
                HStack(spacing: 8) {
                    Text("每隔")
                    NumberField(text: .constant("60")).frame(width: 56)
                    Text("分钟").foregroundStyle(.secondary)
                    Spacer()
                }
                SearchField(text: .constant("claude"), prompt: "搜索模型", count: 2)
                SearchField(text: .constant(""), prompt: "搜索模型")
            }
            .listRowBackground(Color.settingsCard)
            Section("多行") {
                MultilineField(text: .constant("每天 9 点看一眼日历和未读邮件。\n只有当天会议撞车，或者有人点名找我，才开口。"),
                               prompt: "写给到点时的它看")
                MultilineField(text: .constant(""), prompt: "上次运行留给下次的笔记", minLines: 2, monospaced: true)
            }
            .listRowBackground(Color.settingsCard)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Color(red: 0.12, green: 0.12, blue: 0.13))
    }
}
