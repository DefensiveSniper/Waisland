import XCTest
@testable import Waisland

/// 安装器只在临时目录里的夹具上读写;夹具按本机真实配置的结构仿写,含别家工具的 hook。
final class HookInstallerTests: XCTestCase {
    private var dir: URL!
    private let helper = "/Applications/WAI Desktop.app/Contents/Helpers/wai-hook"

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wai-hooks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    private func write(_ text: String, _ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    private func json(_ url: URL) throws -> HookJSON { try HookJSON.parse(Data(contentsOf: url)) }

    private func backups(of url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? [])
            .filter { $0.hasPrefix(url.lastPathComponent + ".wai-backup-") }
    }

    // MARK: - Fixtures

    /// JSON.stringify(_, null, 2) 风格,与 Claude Code 自己写出的 settings.json 相同。
    private let claudeSettings = #"""
    {
      "env": {
        "API_TIMEOUT_MS": "600000"
      },
      "permissions": {
        "allow": [
          "Bash(ls:*)"
        ],
        "defaultMode": "acceptEdits"
      },
      "hooks": {
        "Notification": [
          {
            "matcher": "*",
            "hooks": [
              {
                "type": "command",
                "command": "python3 \"/opt/office/hook.py\" --provider claude"
              }
            ]
          },
          {
            "matcher": "*",
            "hooks": [
              {
                "type": "command",
                "command": "/bin/sh -c '[ -x \"$HOME/.island/bin/bridge\" ] && \"$HOME/.island/bin/bridge\" --source claude; exit 0'"
              }
            ]
          }
        ],
        "PermissionRequest": [
          {
            "matcher": "*",
            "hooks": [
              {
                "type": "command",
                "command": "python3 \"/opt/office/hook.py\" --provider claude",
                "timeout": 86400
              }
            ]
          }
        ],
        "SessionStart": [
          {
            "hooks": [
              {
                "type": "command",
                "command": "python3 \"/opt/office/hook.py\" --provider claude"
              }
            ]
          },
          {
            "matcher": "startup|resume|clear",
            "hooks": [
              {
                "type": "command",
                "command": "/bin/sh -c '[ -x \"$HOME/.island/bin/bridge\" ] && \"$HOME/.island/bin/bridge\" --source claude; exit 0'"
              }
            ]
          }
        ],
        "TeammateIdle": [
          {
            "hooks": [
              {
                "type": "command",
                "command": "echo \"中文 / tab\t\" >> /tmp/x"
              }
            ]
          }
        ]
      },
      "statusLine": {
        "type": "command",
        "command": "bash ~/.claude/statusline.sh",
        "padding": 0
      },
      "advisorModel": "opus",
      "ratio": 1.50,
      "big": 12345678901234567890,
      "skipAutoPermissionPrompt": true,
      "nothing": null
    }

    """#

    /// Apple JSONSerialization 风格(`" : "`),与本机 Codex 的 hooks.json 相同;含 Codex 不认识的 Notification。
    private let codexHooks = #"""
    {
      "hooks" : {
        "Notification" : [
          {
            "hooks" : [
              {
                "command" : "python3 \"/opt/office/hook.py\" --provider codex",
                "type" : "command"
              }
            ],
            "matcher" : "*"
          }
        ],
        "PermissionRequest" : [
          {
            "hooks" : [
              {
                "command" : "python3 \"/opt/office/hook.py\" --provider codex",
                "timeout" : 86400,
                "type" : "command"
              }
            ],
            "matcher" : "*"
          },
          {
            "hooks" : [
              {
                "command" : "'/opt/island/bridge' --source codex",
                "timeout" : 7200,
                "type" : "command"
              }
            ]
          }
        ],
        "Stop" : [
          {
            "hooks" : [
              {
                "command" : "python3 \"/opt/office/hook.py\" --provider codex",
                "type" : "command"
              }
            ]
          }
        ]
      }
    }

    """#

    // MARK: - JSON

    func testOrderedJSONRoundTripsBytes() throws {
        for fixture in [claudeSettings, codexHooks] {
            let value = try HookJSON.parse(Data(fixture.utf8))
            XCTAssertEqual(value.pretty(.detect(fixture)), fixture)
        }
        let escaped = try HookJSON.parse(Data(#"{"a":"\/xé😀\n","b":[],"c":{},"d":-1.5e3}"#.utf8))
        XCTAssertEqual(escaped["a"]?.stringValue, "/xé😀\n")
        XCTAssertEqual(escaped.compact(sortKeys: false), #"{"a":"/xé😀\n","b":[],"c":{},"d":-1.5e3}"#)
        for bad in ["{", "{\"a\":}", "[1,]", "{\"a\":1} x", "\"\u{1}\""] {
            XCTAssertThrowsError(try HookJSON.parse(Data(bad.utf8)), bad)
        }
    }

    // MARK: - 命令

    func testCommandRunsHelperAndToleratesMissingHelper() throws {
        let fakeHelperDir = dir.appendingPathComponent("it's \"odd\" $dir")
        try FileManager.default.createDirectory(at: fakeHelperDir, withIntermediateDirectories: true)
        let fakeHelper = fakeHelperDir.appendingPathComponent("wai-hook")
        let marker = dir.appendingPathComponent("args.txt")
        try "#!/bin/sh\necho \"$@\" > '\(marker.path)'\n".write(to: fakeHelper, atomically: true, encoding: .utf8)
        chmod(fakeHelper.path, 0o755)

        let command = HookHelper.command(helper: fakeHelper.path, source: .codex)
        XCTAssertTrue(HookHelper.isWaiHookCommand(command))
        XCTAssertEqual(try runShell(command), 0)
        XCTAssertEqual(text(marker)?.trimmingCharacters(in: .newlines), "--source codex")

        let missing = HookHelper.command(helper: "/nonexistent/Helpers/wai-hook", source: .claude)
        XCTAssertEqual(try runShell(missing), 0, "App 被删后 hook 不报错")

        XCTAssertFalse(HookHelper.isWaiHookCommand("python3 \"/opt/office/hook.py\" --provider claude"))
        XCTAssertFalse(HookHelper.isWaiHookCommand("/opt/wai-hook-tools/run --source claude"))
        XCTAssertTrue(HookHelper.isWaiHookCommand("'/Users/u/dev/.build/debug/wai-hook' --source codex"))
    }

    /// 宿主用 shell 执行 command 字符串,这里同样交给 /bin/sh。
    private func runShell(_ command: String) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    func testHelperResolvesFromOverrideOrBundle() throws {
        let fake = dir.appendingPathComponent("bin/wai-hook")
        try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: fake, atomically: true, encoding: .utf8)
        chmod(fake.path, 0o755)
        XCTAssertEqual(HookHelper.resolve(environment: ["WAI_HOOK_BINARY": fake.path])?.path, fake.path)
        let app = dir.appendingPathComponent("WAI.app")
        let bundled = app.appendingPathComponent("Contents/Helpers/wai-hook")
        try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fake, to: bundled)
        let bundle = try XCTUnwrap(Bundle(url: app))
        XCTAssertEqual(HookHelper.resolve(bundle: bundle, environment: [:])?.path, bundled.path)
    }

    // MARK: - Claude

    func testClaudeInstallApplyUninstallRoundTrip() throws {
        let url = try write(claudeSettings, "claude/settings.json")
        chmod(url.path, 0o600)
        let installer = ClaudeHookInstaller(settingsURL: url, helperPath: helper)
        XCTAssertEqual(installer.status(), .notInstalled)

        let plan = try installer.plan()
        XCTAssertFalse(plan.isNoop)
        XCTAssertTrue(plan.diff.contains("+"))
        XCTAssertTrue(plan.diff.contains(#"Helpers/wai-hook\" --source claude; exit 0"#))
        let removed = plan.diff.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertTrue(removed.allSatisfy { $0.dropFirst(2).trimmingCharacters(in: .whitespaces) == "}" },
                      "安装只增不删,被改的只有补上逗号的闭合括号:\n\(plan.diff)")

        let made = try installer.apply(backup: true)
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(text(made[0]), claudeSettings)
        var st = stat()
        stat(made[0].path, &st)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "备份沿用原文件权限")
        stat(url.path, &st)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(installer.status(), .installed)

        let installed = try json(url)
        let hooks = try XCTUnwrap(installed["hooks"])
        for spec in ClaudeHookInstaller.specs {
            let mine = HookConfigMerge.waiHandlers(in: hooks).filter { $0.event == spec.event }
            XCTAssertEqual(mine.count, 1, spec.event)
        }
        // 别家条目原位不动,WAI 的分组排在每个事件末尾
        XCTAssertEqual(hooks["SessionStart"]?.arrayValue?.count, 3)
        XCTAssertEqual(hooks["SessionStart"]?.arrayValue?[1]["matcher"]?.stringValue, "startup|resume|clear")
        XCTAssertEqual(HookConfigMerge.waiHandlers(in: hooks).first { $0.event == "SessionStart" }?.groupIndex, 2)
        XCTAssertEqual(installed["ratio"], .number("1.50"))
        XCTAssertEqual(installed["big"], .number("12345678901234567890"))

        // 幂等:再装一次不写盘、不备份
        XCTAssertTrue(try installer.plan().isNoop)
        let before = text(url)
        XCTAssertTrue(try installer.apply(backup: true).isEmpty)
        XCTAssertEqual(text(url), before)
        XCTAssertEqual(backups(of: url).count, 1)

        try installer.uninstall(backup: false)
        XCTAssertEqual(text(url), claudeSettings, "卸载后与安装前逐字节一致")
        XCTAssertEqual(installer.status(), .notInstalled)
        XCTAssertTrue(try installer.uninstallPlan().isNoop)
    }

    func testClaudeHelperMoveUpdatesEntriesInPlace() throws {
        let url = try write(claudeSettings, "settings.json")
        try ClaudeHookInstaller(settingsURL: url, helperPath: "/old/Helpers/wai-hook").apply(backup: false)
        let moved = ClaudeHookInstaller(settingsURL: url, helperPath: helper)
        XCTAssertEqual(moved.status(), .outdated)
        let plan = try moved.plan()
        XCTAssertTrue(plan.diff.contains("/old/Helpers/wai-hook"))
        try moved.apply(backup: false)
        let hooks = try XCTUnwrap(try json(url)["hooks"])
        let mine = HookConfigMerge.waiHandlers(in: hooks)
        XCTAssertEqual(mine.count, ClaudeHookInstaller.specs.count)
        XCTAssertTrue(mine.allSatisfy { $0.handler["command"]?.stringValue == moved.command })
        XCTAssertEqual(mine.first { $0.event == "Notification" }?.groupIndex, 2)
        XCTAssertEqual(moved.status(), .installed)
    }

    func testClaudeMissingAndUnreadableFiles() throws {
        let missing = dir.appendingPathComponent("fresh/.claude/settings.json")
        let installer = ClaudeHookInstaller(settingsURL: missing, helperPath: helper)
        XCTAssertEqual(installer.status(), .notInstalled)
        XCTAssertTrue(try installer.apply(backup: true).isEmpty, "原本没有文件就没有备份")
        XCTAssertEqual(installer.status(), .installed)
        try installer.uninstall(backup: false)
        XCTAssertEqual(text(missing), "{}\n")

        let broken = try write("{ \"hooks\": { oops", "broken.json")
        let bad = ClaudeHookInstaller(settingsURL: broken, helperPath: helper)
        if case .unreadable = bad.status() {} else { XCTFail("\(bad.status())") }
        XCTAssertThrowsError(try bad.plan())
        XCTAssertEqual(text(broken), "{ \"hooks\": { oops")

        let wrongShape = try write(#"{"hooks": []}"#, "shape.json")
        XCTAssertThrowsError(try ClaudeHookInstaller(settingsURL: wrongShape, helperPath: helper).plan())
    }

    func testSymlinkedSettingsAreWrittenThrough() throws {
        let real = try write(claudeSettings, "dotfiles/settings.json")
        let link = dir.appendingPathComponent("claude/settings.json")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try ClaudeHookInstaller(settingsURL: link, helperPath: helper).apply(backup: false)
        let attrs = try FileManager.default.attributesOfItem(atPath: link.path)
        XCTAssertEqual(attrs[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertTrue(text(real)?.contains("wai-hook") == true)
    }

    // MARK: - Codex

    func testCodexTrustHashMatchesCodexScheme() throws {
        // 期望值按 Codex 的规范化规则独立算出
        let sessionEnd = try HookJSON.parse(Data(#"{"hooks":[{"type":"command","command":"python3 \"/opt/other/hook.py\" --provider codex"}]}"#.utf8))
        XCTAssertEqual(CodexHookTrust.hash(event: "SessionEnd", group: sessionEnd,
                                           handler: sessionEnd["hooks"]!.arrayValue![0]),
                       "sha256:2e4f3906b4be1043f20b61eb31ab0f9743a7431dbfaba9491101e9509fa413b8")
        let post = try HookJSON.parse(Data(#"{"matcher":"","hooks":[{"type":"command","command":"'/opt/other/bridge' --source codex","timeout":5}]}"#.utf8))
        XCTAssertEqual(CodexHookTrust.hash(event: "PostToolUse", group: post, handler: post["hooks"]!.arrayValue![0]),
                       "sha256:05040758da7c168f19bc3e4a9715b9c5eb3c0885e91579bdb6de8ced9536d931")
        let stop = try HookJSON.parse(Data(#"{"matcher":"ignored","hooks":[{"type":"command","command":"echo 中文 / \"q\"","timeout":9000}]}"#.utf8))
        XCTAssertEqual(CodexHookTrust.hash(event: "Stop", group: stop, handler: stop["hooks"]!.arrayValue![0]),
                       "sha256:41fe0f9fb016242da65cde119744787b6e4fa8b7fa80051e7bc3db4159235101")
        XCTAssertNil(CodexHookTrust.hash(event: "Notification", group: stop, handler: stop["hooks"]!.arrayValue![0]))
    }

    func testCodexTrustStateParsing() {
        let toml = #"""
        model = "gpt"
        [hooks.state]

        [hooks.state."/h/hooks.json:stop:0:0"]
        trusted_hash = "sha256:aaa"

        [hooks.state."/h/hooks.json:stop:1:0"]
        trusted_hash = "sha256:bbb"
        enabled = false

        [hooks.state]
        "/h/hooks.json:pre_tool_use:0:0" = { trusted_hash = "sha256:ccc", enabled = true }

        [features]
        trusted_hash = "not-a-hook"
        """#
        let states = CodexHookTrust.states(configText: toml)
        XCTAssertEqual(states["/h/hooks.json:stop:0:0"], .init(trustedHash: "sha256:aaa", enabled: nil))
        XCTAssertEqual(states["/h/hooks.json:stop:1:0"], .init(trustedHash: "sha256:bbb", enabled: false))
        XCTAssertEqual(states["/h/hooks.json:pre_tool_use:0:0"], .init(trustedHash: "sha256:ccc", enabled: true))
        XCTAssertEqual(states.count, 3)
    }

    private func otherToolTrust(_ hooksURL: URL) throws -> [String: String] {
        let hooks = try XCTUnwrap(try json(hooksURL)["hooks"])
        var out: [String: String] = [:]
        for member in hooks.members ?? [] {
            for (gi, group) in (member.value.arrayValue ?? []).enumerated() {
                for (hi, handler) in (group["hooks"]?.arrayValue ?? []).enumerated() where !HookConfigMerge.isWai(handler) {
                    if let key = CodexHookTrust.key(source: hooksURL.path, event: member.key, groupIndex: gi, handlerIndex: hi),
                       let hash = CodexHookTrust.hash(event: member.key, group: group, handler: handler) {
                        out[key] = hash
                    }
                }
            }
        }
        return out
    }

    func testCodexInstallNeedsTrustAndKeepsOtherToolsTrusted() throws {
        let hooksURL = try write(codexHooks, "codex/hooks.json")
        let configURL = dir.appendingPathComponent("codex/config.toml")
        let otherTrust = try otherToolTrust(hooksURL)
        XCTAssertEqual(otherTrust["\(hooksURL.path):stop:0:0"],
                       "sha256:1efb6779cc526efc79ada360c657ae377870a67697b744fc016bbcb0ed0e958e")
        XCTAssertEqual(otherTrust["\(hooksURL.path):permission_request:1:0"],
                       "sha256:d2846bc6394638c3a675c3b59d2e9fd16f075d0292604511f8ab243691f0d5e9")
        var toml = "model = \"gpt\"\n\n[hooks.state]\n"
        for (key, hash) in otherTrust.sorted(by: { $0.key < $1.key }) {
            toml += "\n[hooks.state.\"\(key)\"]\ntrusted_hash = \"\(hash)\"\n"
        }
        try toml.write(to: configURL, atomically: true, encoding: .utf8)
        let configBefore = text(configURL)

        let installer = CodexHookInstaller(hooksURL: hooksURL, configURL: configURL, helperPath: helper)
        XCTAssertEqual(installer.status(), .notInstalled)
        let plan = try installer.plan()
        XCTAssertFalse(plan.notes.isEmpty, "要提示用户去 Codex 里确认信任")
        try installer.apply(backup: true)
        XCTAssertEqual(text(configURL), configBefore, "不代写信任记录")
        XCTAssertEqual(installer.status(), .needsTrust(pending: CodexHookInstaller.specs.count))
        XCTAssertEqual(try otherToolTrust(hooksURL), otherTrust, "追加不挪动别家条目的下标与哈希")
        XCTAssertNil(try json(hooksURL)["hooks"]?["Notification"]?.arrayValue?.first { group in
            group["hooks"]?.arrayValue?.contains(where: HookConfigMerge.isWai) == true
        }, "Codex 没有 Notification 事件,不往里写")

        // 用户在 Codex 里逐条确认后(这里模拟 Codex 写入信任记录)状态变为已安装
        let hooks = try XCTUnwrap(try json(hooksURL)["hooks"])
        var trusted = toml
        for located in HookConfigMerge.waiHandlers(in: hooks) {
            let key = CodexHookTrust.key(source: hooksURL.path, event: located.event,
                                         groupIndex: located.groupIndex, handlerIndex: located.handlerIndex)!
            let hash = CodexHookTrust.hash(event: located.event, group: located.group, handler: located.handler)!
            let value = located.event == "Stop" ? "sha256:stale" : hash
            trusted += "\n[hooks.state.\"\(key)\"]\ntrusted_hash = \"\(value)\"\n"
        }
        try trusted.write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(installer.status(), .needsTrust(pending: 1))
        try trusted.replacingOccurrences(of: "sha256:stale", with: CodexHookTrust.hash(
            event: "Stop",
            group: HookConfigMerge.waiHandlers(in: hooks).first { $0.event == "Stop" }!.group,
            handler: HookConfigMerge.waiHandlers(in: hooks).first { $0.event == "Stop" }!.handler)!)
            .write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(installer.status(), .installed)
        XCTAssertTrue(try installer.plan().isNoop)

        try installer.uninstall(backup: false)
        XCTAssertEqual(text(hooksURL), codexHooks, "卸载后与安装前逐字节一致")
    }

    /// 别的工具在 WAI 之后又追加了分组:卸载时 WAI 的分组留空占位,对方的信任记录仍然对得上。
    func testCodexUninstallKeepsLaterGroupsAtTheirIndices() throws {
        let hooksURL = try write(codexHooks, "codex/hooks.json")
        let installer = CodexHookInstaller(hooksURL: hooksURL, configURL: dir.appendingPathComponent("none.toml"),
                                           helperPath: helper)
        try installer.apply(backup: false)
        var root = try json(hooksURL)
        var hooks = try XCTUnwrap(root["hooks"])
        var stop = try XCTUnwrap(hooks["Stop"]?.arrayValue)
        stop.append(HookSpec("Stop").group(command: "'/opt/late/tool' --source codex"))
        hooks.set("Stop", .array(stop))
        root.set("hooks", hooks)
        try Data(root.pretty(.detect(codexHooks)).utf8).write(to: hooksURL)
        let lateTrust = try otherToolTrust(hooksURL)
        XCTAssertNotNil(lateTrust["\(hooksURL.path):stop:2:0"])

        try installer.uninstall(backup: false)
        XCTAssertEqual(try otherToolTrust(hooksURL), lateTrust)
        let stopAfter = try XCTUnwrap(try json(hooksURL)["hooks"]?["Stop"]?.arrayValue)
        XCTAssertEqual(stopAfter.count, 3)
        XCTAssertEqual(stopAfter[1]["hooks"]?.arrayValue, [])
        XCTAssertTrue(HookConfigMerge.waiHandlers(in: try json(hooksURL)["hooks"]!).isEmpty)

        // 再装:占位分组原样保留,新条目追加在末尾,别家下标仍不变
        try installer.apply(backup: false)
        XCTAssertEqual(try json(hooksURL)["hooks"]?["Stop"]?.arrayValue?.count, 4)
        XCTAssertEqual(try otherToolTrust(hooksURL), lateTrust)
    }

    func testCodexFreshFileCreatedAndRemoved() throws {
        let hooksURL = dir.appendingPathComponent("codex-home/hooks.json")
        let installer = CodexHookInstaller(hooksURL: hooksURL, configURL: dir.appendingPathComponent("codex-home/config.toml"),
                                           helperPath: helper)
        try installer.apply(backup: true)
        let events = try XCTUnwrap(try json(hooksURL)["hooks"]?.members).map(\.key)
        XCTAssertEqual(events, CodexHookInstaller.specs.map(\.event))
        XCTAssertEqual(try json(hooksURL)["hooks"]?["SessionEnd"]?.arrayValue?[0]["hooks"]?.arrayValue?[0]["timeout"],
                       .number("2"))
        try installer.uninstall(backup: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hooksURL.path), "只剩 WAI 的文件卸载后删除")
    }

    // MARK: - DeepSeek Harness

    private let dshPatch = #"""
    # Your patch layer for this dsh profile, applied after every bundle layer:
    # a top-level YAML array of loader patch entries (id-targeted config
    # overrides, disables, and insert lists; `!!js` expressions allowed).
    - insert:
        - id: synapse
          name: dsh-synapse
          config:
            dataFile: !!js dshHomePath('synapse/workspaces.json')
            trustedHosts: []
    # >>> island managed block >>> do not edit; remove the whole block to uninstall
    - insert:
        - id: island
          name: /opt/island/dsh-plugin/index.js
    # <<< island managed block <<<

    - id: llm-deepseek
      name: "@deepseek-ai/dsh-llm-deepseek-api-key"
      config:
        models:
          - id: deepseek-flash

    """#

    /// 在临时目录里摆出 ~/.dsh/profiles:每个 profile 一份 cordis.yml,patch 为 nil 时不建 cordis.patch.yml
    private func dshInstaller(profiles: [String: String?]) throws -> DeepSeekHookInstaller {
        let root = dir.appendingPathComponent("dsh/profiles")
        for (name, patch) in profiles {
            let profile = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
            try "[]\n".write(to: profile.appendingPathComponent("cordis.yml"), atomically: true, encoding: .utf8)
            if let patch {
                try patch.write(to: profile.appendingPathComponent("cordis.patch.yml"), atomically: true, encoding: .utf8)
            }
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules/x"),
                                                withIntermediateDirectories: true)
        return DeepSeekHookInstaller(profilesRoot: root, pluginDirectory: dir.appendingPathComponent("wai/dsh-plugin"),
                                     legacyHooksConfig: dir.appendingPathComponent("wai/hooks/dsh-hooks.json"))
    }

    /// 插件写进 WAI 自己的目录,每个 profile 末尾各挂一段受管块;卸载后 patch 逐字节复原、插件删干净
    func testDeepSeekPluginInstallAcrossProfilesAndUninstall() throws {
        let installer = try dshInstaller(profiles: ["desktop": dshPatch, "web": nil])
        XCTAssertEqual(installer.profiles.map(\.lastPathComponent), ["desktop", "web"], "node_modules 不算 profile")
        XCTAssertEqual(installer.status(), .notInstalled)

        let plan = try installer.plan()
        XCTAssertTrue(plan.diff.contains("新建 "))
        XCTAssertTrue(plan.notes.contains { $0.contains("重启") })
        try installer.apply(backup: true)
        let desktop = installer.profiles[0].appendingPathComponent("cordis.patch.yml")
        let web = installer.profiles[1].appendingPathComponent("cordis.patch.yml")
        XCTAssertEqual(backups(of: desktop).count, 1)
        XCTAssertEqual(text(desktop), dshPatch + "\n" + installer.managedBlock(), "原有内容逐字节保留")
        XCTAssertEqual(text(web), installer.managedBlock())
        XCTAssertTrue(installer.managedBlock().contains("name: \"\(installer.pluginURL.standardizedFileURL.path)\""))
        XCTAssertEqual(text(installer.pluginURL), DeepSeekHookPlugin.source)
        XCTAssertEqual(text(installer.packageURL), DeepSeekHookPlugin.packageJSON)
        XCTAssertEqual(installer.status(), .installed)
        XCTAssertTrue(try installer.plan().isNoop)

        try installer.uninstall(backup: false)
        XCTAssertEqual(text(desktop), dshPatch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: web.path), "只剩受管块的 patch 整个删掉")
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.pluginURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.packageURL.path))
        XCTAssertEqual(installer.status(), .notInstalled)
    }

    /// 旧版挂的是 hooks-claude-code 桥接:识别为需要更新,更新后换成插件块,旧配置与旧版本插件一并删掉
    func testDeepSeekUpgradesLegacyBridgeInstall() throws {
        let legacyBlock = """
        # >>> wai managed block >>> do not edit; remove the whole block to uninstall
        - insert:
            - id: wai-hooks
              name: "@deepseek-ai/dsh-hooks-claude-code"
              config:
                configPath: "/tmp/dsh-hooks.json"
        # <<< wai managed block <<<

        """
        let installer = try dshInstaller(profiles: ["desktop": dshPatch + "\n" + legacyBlock])
        _ = try write("{}", "wai/hooks/dsh-hooks.json")
        _ = try write("// old", "wai/dsh-plugin/wai-hooks-000000000000.js")
        XCTAssertEqual(installer.status(), .outdated)

        try installer.apply(backup: false)
        let patched = try XCTUnwrap(text(installer.patchURL))
        XCTAssertEqual(patched, dshPatch + "\n" + installer.managedBlock())
        XCTAssertFalse(patched.contains("dsh-hooks-claude-code"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.legacyHooksConfig.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: installer.pluginDirectory.path).sorted(),
                       [installer.pluginURL.lastPathComponent, "package.json"].sorted())
        XCTAssertEqual(installer.status(), .installed)
    }

    func testDeepSeekWithoutProfilesAndCommentOnlyPatch() throws {
        let none = DeepSeekHookInstaller(profilesRoot: dir.appendingPathComponent("nothing"),
                                         pluginDirectory: dir.appendingPathComponent("p"),
                                         legacyHooksConfig: dir.appendingPathComponent("l.json"))
        XCTAssertEqual(none.status(), .bridgeMissing, "没装 DeepSeek Harness")

        let installer = try dshInstaller(profiles: ["desktop": "# comment only\n[]\n"])
        try installer.apply(backup: false)
        let patched = try XCTUnwrap(text(installer.patchURL))
        XCTAssertFalse(patched.contains("[]"), "空数组被替换成块序列")
        XCTAssertTrue(patched.hasPrefix("# comment only\n# >>> wai managed block"))
        try installer.uninstall(backup: false)
        XCTAssertEqual(text(installer.patchURL), "# comment only\n[]\n")

        XCTAssertThrowsError(try DeepSeekHookInstaller.insert(block: "x\n", into: "[ {id: a} ]\n", path: "p"))
    }

    /// 插件写出的行能被 hook 接收端按 `HookEvent` 解码
    func testPluginLineShapeDecodesAsHookEvent() throws {
        let line = #"{"v":1,"source":"deepseek","event":"PreToolUse","session_id":"s1","cwd":"/p","bundle_id":"com.deepseek.dsh","pid":42,"ts":1800000000000,"tool_name":"bash","tool_summary":"ls -la"}"#
        let event = try JSONDecoder().decode(HookEvent.self, from: Data(line.utf8))
        XCTAssertEqual(event.source, .deepseek)
        XCTAssertEqual(event.event, "PreToolUse")
        XCTAssertEqual(event.sessionId, "s1")
        XCTAssertEqual(event.toolSummary, "ls -la")
        XCTAssertEqual(event.bundleId, "com.deepseek.dsh")
        for name in ["agent/created", "agent/pre-step", "tools/pre-execute", "tools/post-execute", "agent/turn-stopping"] {
            XCTAssertTrue(DeepSeekHookPlugin.source.contains("ctx.on('\(name)'"), name)
        }
        XCTAssertFalse(DeepSeekHookPlugin.source.contains("from '@deepseek-ai"), "只用 Node 内置模块")
    }
}
