import Foundation

/// Claude Code:在用户 settings 的 hooks 里增删 WAI 的条目,其它键与别家 hook 原样保留。
/// 输出为空、退出码 0 即「不做决定」,PermissionRequest 照常走原本的授权框。
struct ClaudeHookInstaller: HookInstaller {
    static let specs: [HookSpec] = [
        HookSpec("SessionStart"),
        HookSpec("SessionEnd"),
        HookSpec("UserPromptSubmit"),
        HookSpec("PreToolUse", matcher: "*"),
        HookSpec("PostToolUse", matcher: "*"),
        HookSpec("PostToolUseFailure", matcher: "*"),
        HookSpec("PermissionRequest", matcher: "*"),
        HookSpec("Notification", matcher: "*"),
        HookSpec("Stop"),
        HookSpec("StopFailure"),
        HookSpec("SubagentStart"),
        HookSpec("SubagentStop"),
        HookSpec("PreCompact"),
        HookSpec("PostCompact"),
    ]

    static var defaultSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    let settingsURL: URL
    let helperPath: String
    var source: HookSource { .claude }
    var command: String { HookHelper.command(helper: helperPath, source: .claude) }

    init(settingsURL: URL = ClaudeHookInstaller.defaultSettingsURL, helperPath: String) {
        self.settingsURL = settingsURL
        self.helperPath = helperPath
    }

    func status() -> HookInstallStatus {
        do {
            let file = try HookJSONFile(url: settingsURL)
            return HookConfigMerge.status(current: try file.hooks(), specs: Self.specs,
                                          command: command, preserveIndices: false)
        } catch {
            return .unreadable("\(error)")
        }
    }

    func plan() throws -> HookInstallPlan {
        try makePlan(specs: Self.specs)
    }

    func uninstallPlan() throws -> HookInstallPlan {
        try makePlan(specs: [])
    }

    private func makePlan(specs: [HookSpec]) throws -> HookInstallPlan {
        let file = try HookJSONFile(url: settingsURL)
        let hooks = HookConfigMerge.reconcile(try file.hooks(), specs: specs, command: command,
                                              preserveIndices: false)
        return HookInstallPlan(files: [file.change(hooks: hooks, deleteWhenEmpty: false)])
    }
}
