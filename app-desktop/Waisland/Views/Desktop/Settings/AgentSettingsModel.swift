import AppKit
import SwiftUI

/// 设置 ▸ 智能体读写的外部状态:三家的 hook 配置文件与上报程序的位置。
/// 线上用 `live()`;测试与离屏截图一律经 `rooted(at:)` 把每个文件都指到临时目录。
struct AgentSettingsContext {
    /// 路径显示成 `~/…` 时的家目录
    var home: String
    /// nil 表示没找到 wai-hook:装不了,卸载照常(卸载按命令名认条目,与 helper 路径无关)
    var helperPath: String?
    var claude: ClaudeHookInstaller
    var codex: CodexHookInstaller
    var deepseek: DeepSeekHookInstaller

    /// 找不到 helper 时给安装器的占位命令路径,只用于算状态与卸载
    static let missingHelper = "/Applications/WAI.app/Contents/Helpers/\(HookHelper.binaryName)"

    static func live() -> AgentSettingsContext {
        let helper = HookHelper.resolve()?.path
        let command = helper ?? missingHelper
        return AgentSettingsContext(
            home: NSHomeDirectory(), helperPath: helper,
            claude: ClaudeHookInstaller(helperPath: command),
            codex: CodexHookInstaller(helperPath: command),
            deepseek: DeepSeekHookInstaller())
    }

    /// 以 `home` 为家目录摆出与真实布局相同的路径;所有安装器的文件都显式给出,不落到默认参数上。
    static func rooted(at home: URL, helperPath: String?) -> AgentSettingsContext {
        let command = helperPath ?? missingHelper
        let codexHome = home.appendingPathComponent(".codex")
        return AgentSettingsContext(
            home: home.path, helperPath: helperPath,
            claude: ClaudeHookInstaller(settingsURL: home.appendingPathComponent(".claude/settings.json"),
                                        helperPath: command),
            codex: CodexHookInstaller(hooksURL: codexHome.appendingPathComponent("hooks.json"),
                                      configURL: codexHome.appendingPathComponent("config.toml"),
                                      helperPath: command),
            deepseek: DeepSeekHookInstaller(
                profilesRoot: home.appendingPathComponent(".dsh/profiles"),
                pluginDirectory: home.appendingPathComponent(".wai/dsh-plugin"),
                legacyHooksConfig: home.appendingPathComponent(".wai/hooks/dsh-hooks.json")))
    }

    func installer(_ source: HookSource) -> any HookInstaller {
        switch source {
        case .claude: return claude
        case .codex: return codex
        case .deepseek: return deepseek
        }
    }

    /// 状态行里说「hook 装在哪」时指的文件
    func configFile(_ source: HookSource) -> URL {
        switch source {
        case .claude: return claude.settingsURL
        case .codex: return codex.hooksURL
        case .deepseek: return deepseek.patchURL
        }
    }

    func display(_ path: String) -> String {
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}

private struct AgentSettingsContextKey: EnvironmentKey {
    static let defaultValue: AgentSettingsContext? = nil
}

extension EnvironmentValues {
    /// nil 时设置页用 `AgentSettingsContext.live()`
    var agentSettingsContext: AgentSettingsContext? {
        get { self[AgentSettingsContextKey.self] }
        set { self[AgentSettingsContextKey.self] = newValue }
    }
}

// MARK: - 状态行

/// 「实时上报」那一行:文字、色调、可做的动作。
struct HookStatusLine: Equatable {
    enum Tone: Equatable { case ok, pending, off, problem }
    enum Action: Equatable { case install, update }

    var text: String
    var tone: Tone
    var action: Action?
    var canUninstall: Bool
    /// 悬停看到的细节(如解析失败的原因)
    var detail: String?

    static func make(source: HookSource, status: HookInstallStatus, file: String,
                     helperFound: Bool) -> HookStatusLine {
        var line: HookStatusLine
        switch status {
        case .installed:
            line = .init(text: "实时上报：hook 已装在 \(file)", tone: .ok, action: nil, canUninstall: true)
        case .needsTrust:
            line = .init(text: "实时上报：hook 已写入，下次打开 Codex 时确认信任", tone: .pending,
                         action: nil, canUninstall: true)
        case .outdated:
            line = .init(text: "实时上报：hook 需要更新", tone: .pending, action: .update, canUninstall: true)
        case .notInstalled:
            line = .init(text: "实时上报：未安装", tone: .off, action: .install, canUninstall: false)
        case .bridgeMissing:
            line = .init(text: "实时上报：没找到 DeepSeek Harness 的配置目录（~/.dsh/profiles）", tone: .off,
                         action: nil, canUninstall: false)
        case .unreadable(let reason):
            line = .init(text: "实时上报：\(file) 无法解析，不会改写它", tone: .problem, action: nil,
                         canUninstall: false, detail: reason)
        }
        // DeepSeek 的插件直接写 socket,不需要 wai-hook
        if !helperFound, line.action != nil, source != .deepseek {
            line.action = nil
            line.text += " · 找不到 wai-hook 上报程序，暂时装不了"
        }
        return line
    }

    static func actionTitle(_ action: Action, source: HookSource) -> String {
        switch (action, source) {
        case (.install, .deepseek): return "装上报插件"
        case (.install, _): return "安装 hook"
        case (.update, _): return "更新"
        }
    }
}

// MARK: - 待确认的改动

struct HookChange: Identifiable {
    enum Kind: Equatable { case install, uninstall }

    let id = UUID()
    let source: HookSource
    let kind: Kind
    let plan: HookInstallPlan

    var agentName: String {
        switch source {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .deepseek: return "DeepSeek Harness"
        }
    }

    var title: String {
        kind == .install ? "为 \(agentName) 安装实时上报" : "卸载 \(agentName) 的实时上报"
    }

    var explanation: String {
        switch (kind, source) {
        case (.install, .claude):
            return "往 Claude Code 的用户设置里追加 WAI 的 hook 条目，其它设置与别家的 hook 原样保留。"
        case (.install, .codex):
            return "往 Codex 的 hooks.json 末尾追加 WAI 的条目，别家的条目和信任记录不动。"
        case (.install, .deepseek):
            return "在 DeepSeek Harness 每个 profile 的末尾追加一段带首尾标记的 WAI 受管块，挂上 WAI 自带的上报插件（~/.wai/dsh-plugin）。插件只把会话进度报给 WAI，不改变 Harness 的任何决定；卸载时删掉整块和插件。"
        case (.uninstall, .deepseek):
            return "删掉各 profile 里的 WAI 受管块和 WAI 的上报插件，其余内容原样保留。"
        case (.uninstall, _):
            return "只删命令指向 wai-hook 的条目，其余内容原样保留。"
        }
    }
}

// MARK: - 模型

@MainActor
final class AgentSettingsModel: ObservableObject {
    @Published private(set) var hookStatus: [HookSource: HookInstallStatus] = [:]
    /// 安装/卸载后的结果或失败原因,显示在状态行下面
    @Published private(set) var hookMessages: [HookSource: String] = [:]
    @Published var pendingChange: HookChange?

    let context: AgentSettingsContext

    init(context: AgentSettingsContext) {
        self.context = context
        refreshHooks()
    }

    var helperFound: Bool { context.helperPath != nil }

    // MARK: hook

    func refreshHooks() {
        for source in HookSource.allCases {
            hookStatus[source] = context.installer(source).status()
        }
    }

    func statusLine(_ source: HookSource) -> HookStatusLine {
        HookStatusLine.make(source: source, status: hookStatus[source] ?? .notInstalled,
                            file: context.display(context.configFile(source).path),
                            helperFound: helperFound)
    }

    /// 算出要写的改动交给确认 sheet;没有改动时只给一句提示。
    func prepare(_ kind: HookChange.Kind, for source: HookSource) {
        hookMessages[source] = nil
        guard kind == .uninstall || helperFound || source == .deepseek else {
            hookMessages[source] = "找不到 wai-hook 上报程序，暂时装不了"
            return
        }
        do {
            let plan = try plan(kind, for: source)
            if plan.isNoop {
                hookMessages[source] = kind == .install ? "已经是最新，不需要改动" : "没有 WAI 的条目，不需要改动"
                refreshHooks()
                return
            }
            pendingChange = HookChange(source: source, kind: kind, plan: plan)
        } catch {
            hookMessages[source] = "\(error)"
        }
    }

    /// 只写用户看过的那份改动:确认前文件又变了就不写,请用户重新查看。
    func confirm(_ change: HookChange) {
        pendingChange = nil
        defer { refreshHooks() }
        do {
            let fresh = try plan(change.kind, for: change.source)
            guard fresh == change.plan else {
                hookMessages[change.source] = "配置文件在确认期间被改过，这次没有写入；请重新查看改动"
                return
            }
            let backups = try fresh.write(backup: true)
            let written = fresh.files.filter { !$0.isNoop }.map { context.display($0.url.path) }
            var message = "已写入 " + written.joined(separator: "、")
            if !backups.isEmpty {
                message += "；原文件备份为 " + backups.map { $0.lastPathComponent }.joined(separator: "、")
            }
            hookMessages[change.source] = message
        } catch {
            hookMessages[change.source] = "写入失败：\(error)"
        }
    }

    private func plan(_ kind: HookChange.Kind, for source: HookSource) throws -> HookInstallPlan {
        let installer = context.installer(source)
        return kind == .install ? try installer.plan() : try installer.uninstallPlan()
    }
}
