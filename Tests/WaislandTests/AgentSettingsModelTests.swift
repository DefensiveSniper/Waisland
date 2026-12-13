import XCTest
@testable import Waisland

/// 设置 ▸ 智能体:hook 状态行、确认后才写盘。所有文件都在临时家目录里。
@MainActor
final class AgentSettingsModelTests: XCTestCase {
    private var home: URL!
    private let helper = "/Applications/WAI Desktop.app/Contents/Helpers/wai-hook"

    override func setUpWithError() throws {
        try super.setUpWithError()
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-agent-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
        try super.tearDownWithError()
    }

    private func makeContext(helperPath: String? = nil, bridge: Bool = true) throws -> AgentSettingsContext {
        let fm = FileManager.default
        if bridge {
            let profile = home.appendingPathComponent(".dsh/profiles/desktop")
            try fm.createDirectory(at: profile, withIntermediateDirectories: true)
            try Data("[]\n".utf8).write(to: profile.appendingPathComponent("cordis.yml"))
        }
        let context = AgentSettingsContext.rooted(at: home, helperPath: helperPath)
        for url in [context.claude.settingsURL, context.codex.hooksURL, context.codex.configURL,
                    context.deepseek.patchURL, context.deepseek.pluginURL, context.deepseek.legacyHooksConfig] {
            XCTAssertTrue(url.path.hasPrefix(home.path), "不能指到真实配置:\(url.path)")
        }
        return context
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func backups(of url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? [])
            .filter { $0.hasPrefix(url.lastPathComponent + ".wai-backup-") }
    }

    // MARK: - 状态行

    // MARK: - 安装与卸载

    func testInstallWritesOnlyAfterConfirmAndBacksUp() throws {
        let context = try makeContext(helperPath: helper)
        let settings = context.claude.settingsURL
        try write("{\n  \"env\": {\n    \"API_TIMEOUT_MS\": \"600000\"\n  }\n}\n", to: settings)
        let original = try Data(contentsOf: settings)
        let model = AgentSettingsModel(context: context)
        XCTAssertEqual(model.hookStatus[.claude], .notInstalled)
        XCTAssertEqual(model.statusLine(.claude).action, .install)

        model.prepare(.install, for: .claude)
        let change = try XCTUnwrap(model.pendingChange)
        XCTAssertEqual(change.plan.files.map(\.url), [settings])
        XCTAssertTrue(change.plan.diff.contains("wai-hook"))
        XCTAssertEqual(try Data(contentsOf: settings), original, "确认前不写盘")

        model.confirm(change)
        XCTAssertNil(model.pendingChange)
        XCTAssertEqual(model.hookStatus[.claude], .installed)
        let written = try String(contentsOf: settings, encoding: .utf8)
        XCTAssertTrue(written.contains("API_TIMEOUT_MS"), "别的设置原样保留")
        XCTAssertTrue(written.contains("wai-hook"))
        let made = backups(of: settings)
        XCTAssertEqual(made.count, 1)
        let backup = settings.deletingLastPathComponent().appendingPathComponent(made[0])
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertTrue(model.hookMessages[.claude]?.contains("已写入") == true)
        XCTAssertEqual(model.statusLine(.claude).text, "实时上报：hook 已装在 ~/.claude/settings.json")

        model.prepare(.install, for: .claude)
        XCTAssertNil(model.pendingChange, "已装好时不弹确认")
        XCTAssertEqual(model.hookMessages[.claude], "已经是最新，不需要改动")

        model.prepare(.uninstall, for: .claude)
        model.confirm(try XCTUnwrap(model.pendingChange))
        XCTAssertEqual(model.hookStatus[.claude], .notInstalled)
        XCTAssertFalse(try String(contentsOf: settings, encoding: .utf8).contains("wai-hook"))
    }

    func testConfirmRefusesWhenFileChangedAfterPreview() throws {
        let context = try makeContext(helperPath: helper)
        let settings = context.claude.settingsURL
        try write("{}\n", to: settings)
        let model = AgentSettingsModel(context: context)
        model.prepare(.install, for: .claude)
        let change = try XCTUnwrap(model.pendingChange)

        let edited = "{\n  \"model\": \"opus\"\n}\n"
        try write(edited, to: settings)
        model.confirm(change)

        XCTAssertEqual(try String(contentsOf: settings, encoding: .utf8), edited, "看过的改动已过期,不能覆盖")
        XCTAssertEqual(model.hookStatus[.claude], .notInstalled)
        XCTAssertTrue(model.hookMessages[.claude]?.contains("没有写入") == true)
        XCTAssertTrue(backups(of: settings).isEmpty)
    }

    func testCodexAwaitsTrustAndDeepSeekAppendsManagedBlock() throws {
        let context = try makeContext(helperPath: helper)
        let patch = context.deepseek.patchURL
        let userPatch = "# 用户自己的改动\n- insert:\n    - id: other\n"
        try write(userPatch, to: patch)
        let model = AgentSettingsModel(context: context)

        model.prepare(.install, for: .codex)
        let codex = try XCTUnwrap(model.pendingChange)
        XCTAssertTrue(codex.plan.notes.contains { $0.contains("确认信任") })
        model.confirm(codex)
        guard case .needsTrust? = model.hookStatus[.codex] else {
            return XCTFail("Codex 写入后应等用户确认信任,实际 \(String(describing: model.hookStatus[.codex]))")
        }

        XCTAssertEqual(model.hookStatus[.deepseek], .notInstalled)
        model.prepare(.install, for: .deepseek)
        let deepseek = try XCTUnwrap(model.pendingChange)
        XCTAssertTrue(deepseek.explanation.contains("受管块"))
        XCTAssertEqual(Set(deepseek.plan.files.map(\.url)),
                       [context.deepseek.pluginURL, context.deepseek.packageURL, patch])
        model.confirm(deepseek)
        let text = try String(contentsOf: patch, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix(userPatch), "原有内容不动,受管块追加在末尾")
        XCTAssertTrue(text.contains(DeepSeekHookInstaller.beginMarker))
        XCTAssertEqual(model.hookStatus[.deepseek], .installed)
    }

    func testMissingHelperBlocksInstallButNotUninstall() throws {
        let installed = try makeContext(helperPath: helper)
        try installed.claude.apply(backup: false)   // 临时家目录里先装好

        let model = AgentSettingsModel(context: try makeContext(helperPath: nil))
        XCTAssertFalse(model.helperFound)
        model.prepare(.install, for: .claude)
        XCTAssertNil(model.pendingChange)
        XCTAssertTrue(model.hookMessages[.claude]?.contains("找不到 wai-hook") == true)

        model.prepare(.uninstall, for: .claude)
        XCTAssertNotNil(model.pendingChange, "卸载按命令名认条目,不需要 helper")
    }

    func testBridgeMissingStatus() throws {
        let model = AgentSettingsModel(context: try makeContext(helperPath: helper, bridge: false))
        XCTAssertEqual(model.hookStatus[.deepseek], .bridgeMissing)
        XCTAssertNil(model.statusLine(.deepseek).action)
    }
}
