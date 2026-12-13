import XCTest
@testable import Waisland

@MainActor
final class TerminalToolsTests: XCTestCase {
    func testSessionLabelsAreStableAndNeverRecycled() {
        let model = RightPanelModel()
        let id1 = model.openTerminal(cwd: URL(fileURLWithPath: "/tmp"), openedByWAI: true)
        let id2 = model.openTerminal(cwd: URL(fileURLWithPath: "/tmp"), openedByWAI: true)

        let lbl1 = TerminalTools.label(for: id1)
        let lbl2 = TerminalTools.label(for: id2)
        XCTAssertNotEqual(lbl1, lbl2)
        XCTAssertTrue(lbl1.hasPrefix("s"))
        XCTAssertEqual(TerminalTools.label(for: id1), lbl1)

        model.close(id1)
        let id3 = model.openTerminal(cwd: URL(fileURLWithPath: "/tmp"), openedByWAI: true)
        let lbl3 = TerminalTools.label(for: id3)
        XCTAssertNotEqual(lbl3, lbl1)
        XCTAssertNotEqual(lbl3, lbl2)
    }

    func testValidateInputRejectsMultilineAndControlChars() {
        XCTAssertNil(TerminalCommandGuard.validateInput("ls -la /tmp"))
        XCTAssertNotNil(TerminalCommandGuard.validateInput("echo a\necho b"))
        XCTAssertNotNil(TerminalCommandGuard.validateInput("echo a\recho b"))
        XCTAssertNotNil(TerminalCommandGuard.validateInput("abc\u{03}"))
        XCTAssertNotNil(TerminalCommandGuard.validateInput("abc\u{1B}[A"))
    }

    func testPrivilegeCommandDetection() {
        // 必须拦截
        for cmd in [
            "sudo ls",
            "/usr/bin/sudo -i",
            "FOO=1 sudo apt update",
            "echo ok && sudo rm -rf /tmp/x",
            "ls | sudo tee /etc/hosts",
            "false || su - root",
            "pwd; doas id",
            "echo ok & passwd",
            "(sudo ls)",
            "env -i PATH=/bin sudo ls",
            "command sudo ls",
            "nohup /usr/bin/sudo ls",
            "echo $(sudo cat /etc/shadow)",
            "echo `sudo id`",
        ] {
            XCTAssertNotNil(TerminalCommandGuard.containsPrivilegeCommand(cmd), "应拦截: \(cmd)")
        }

        // 不应误伤参数位置的普通命令
        for cmd in [
            "man sudo",
            "echo sudo",
            "grep sudo /var/log/system.log",
            "which passwd",
            "echo 'sudo ls'",
        ] {
            XCTAssertNil(TerminalCommandGuard.containsPrivilegeCommand(cmd), "不应误拦: \(cmd)")
        }
    }

    func testApprovalBodyShowsFullVerbatimCommandWithout60CharTruncation() {
        let longCmd = "python3 -c 'print(1234567890)' && ls -la /Users/someone/very/long/project/path/with/many/segments"
        XCTAssertGreaterThan(longCmd.count, 60)

        let body = AppServerBridge.terminalApprovalBody(meta: [
            "tool_name": "terminal_run",
            "tool_params": [
                "session": "s1",
                "text": longCmd,
                "submit": true,
            ],
        ])
        XCTAssertNotNil(body)
        XCTAssertTrue(body?.contains(longCmd) == true, "审批卡必须全文展示,不能 60 字截断: \(body ?? "")")

        let keyBody = AppServerBridge.terminalApprovalBody(meta: [
            "tool_name": "terminal_send_key",
            "tool_params": [
                "session": "s1",
                "key": "ctrl-c",
            ],
        ])
        XCTAssertEqual(keyBody, "终端：s1\n按键：ctrl-c")
    }

    func testTerminalMentionRoundTrip() {
        let line = TabReference.terminalText(session: "s2", title: "mac-helper 终端", cwd: "~/Project/mac-helper")
        XCTAssertEqual(line, "@终端 s2「mac-helper 终端」 ~/Project/mac-helper")
        let matches = TabReference.matches(in: "看下 \(line) 的输出")
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].title, "mac-helper 终端")
        XCTAssertEqual(matches[0].target, .terminal(session: "s2"))
    }

    func testSendKeyOutcomeForCtrlCAndCtrlD() {
        let ctrlCRecord = TerminalRecorder.CommandRecord(
            n: 3,
            command: "sleep 30",
            cwd: "/tmp",
            startedAt: Date(),
            endedAt: Date(),
            exitCode: 130,
            by: .wai,
            output: "^C",
            truncated: false
        )

        // 1. 前台命令在跑，发 ctrl-c 后收到 D(130) -> interrupted + 130
        let interruptedWithD = TerminalTools.resolveSendKeyOutcome(
            key: "ctrl-c",
            wasBusy: true,
            isExited: false,
            shellExitCode: nil,
            finishedRecord: ctrlCRecord,
            baseStatus: "done"
        )
        XCTAssertEqual(interruptedWithD.status, "interrupted")
        XCTAssertEqual(interruptedWithD.exitCode, 130)
        XCTAssertEqual(interruptedWithD.note, "（以下是当前屏幕）")

        // 2. 无 mark 模式 / 刚停下但未拿到 record -> interrupted + 兜底 130
        let interruptedFallback = TerminalTools.resolveSendKeyOutcome(
            key: "ctrl-c",
            wasBusy: true,
            isExited: false,
            shellExitCode: nil,
            finishedRecord: nil,
            baseStatus: "unknown"
        )
        XCTAssertEqual(interruptedFallback.status, "interrupted")
        XCTAssertEqual(interruptedFallback.exitCode, 130)

        // 3. 空闲提示符下发 ctrl-c -> interrupted + nil exitCode
        let idleCtrlC = TerminalTools.resolveSendKeyOutcome(
            key: "ctrl-c",
            wasBusy: false,
            isExited: false,
            shellExitCode: nil,
            finishedRecord: nil,
            baseStatus: "done"
        )
        XCTAssertEqual(idleCtrlC.status, "interrupted")
        XCTAssertNil(idleCtrlC.exitCode)

        // 4. 发 ctrl-c 后仍在运行 -> 保持 running
        let stillRunning = TerminalTools.resolveSendKeyOutcome(
            key: "ctrl-c",
            wasBusy: true,
            isExited: false,
            shellExitCode: nil,
            finishedRecord: nil,
            baseStatus: "running"
        )
        XCTAssertEqual(stillRunning.status, "running")
        XCTAssertNil(stillRunning.exitCode)

        // 5. 发 ctrl-d 等结束 -> done + record exitCode / shell exitCode
        let ctrlDExited = TerminalTools.resolveSendKeyOutcome(
            key: "ctrl-d",
            wasBusy: true,
            isExited: true,
            shellExitCode: 0,
            finishedRecord: nil,
            baseStatus: "done"
        )
        XCTAssertEqual(ctrlDExited.status, "done")
        XCTAssertEqual(ctrlDExited.exitCode, 0)
        XCTAssertEqual(ctrlDExited.note, "（shell 已退出，以下是当前屏幕）")

        let ctrlDEofDone = TerminalTools.resolveSendKeyOutcome(
            key: "ctrl-d",
            wasBusy: true,
            isExited: false,
            shellExitCode: nil,
            finishedRecord: TerminalRecorder.CommandRecord(
                n: 4,
                command: "cat",
                cwd: "/tmp",
                startedAt: Date(),
                endedAt: Date(),
                exitCode: 0,
                by: .wai,
                output: "hi",
                truncated: false
            ),
            baseStatus: "done"
        )
        XCTAssertEqual(ctrlDEofDone.status, "done")
        XCTAssertEqual(ctrlDEofDone.exitCode, 0)
    }

    func testTimeoutResultSeparatesNewOutputFromScreenSnapshot() {
        // 1. 无新输出 -> 明确提示「无新输出，以下是当前屏幕」且展示屏幕快照
        let noNewOutput = TerminalTools.formatTimeoutResult(
            session: "s1",
            status: "running",
            wasRunning: false,
            hasMarks: true,
            currentCommandOutput: "",
            beforeScreen: "% ",
            afterScreen: "% sleep 30",
            isAlternateBuffer: false
        )
        XCTAssertEqual(noNewOutput, """
        终端 s1 | status: running
        （无新输出，以下是当前屏幕）
        % sleep 30
        """)

        // 2. 有新输出 -> 只返回新输出，不混入屏幕历史
        let hasNewOutput = TerminalTools.formatTimeoutResult(
            session: "s1",
            status: "running",
            wasRunning: false,
            hasMarks: true,
            currentCommandOutput: "line 1\nline 2",
            beforeScreen: "% old",
            afterScreen: "% old\n% cmd\nline 1\nline 2",
            isAlternateBuffer: false
        )
        XCTAssertEqual(hasNewOutput, """
        终端 s1 | status: running
        （命令仍在运行，以下是目前已产生的新输出）
        line 1
        line 2
        """)

        // 3. 进入备用屏（vim / top）-> 提示已进入备用屏并展示屏幕快照
        let altScreen = TerminalTools.formatTimeoutResult(
            session: "s1",
            status: "running",
            wasRunning: false,
            hasMarks: true,
            currentCommandOutput: "",
            beforeScreen: "% ",
            afterScreen: "VIM - Vi IMproved",
            isAlternateBuffer: true
        )
        XCTAssertEqual(altScreen, """
        终端 s1 | status: running
        （已进入备用屏，以下是当前屏幕）
        VIM - Vi IMproved
        """)

        // 4. 无 marks 且屏幕未变化 -> 提示「无新输出，以下是当前屏幕」
        let noMarksUnchanged = TerminalTools.formatTimeoutResult(
            session: "s1",
            status: "running",
            wasRunning: false,
            hasMarks: false,
            currentCommandOutput: nil,
            beforeScreen: "$ ",
            afterScreen: "$ ",
            isAlternateBuffer: false
        )
        XCTAssertTrue(noMarksUnchanged.contains("（无新输出，以下是当前屏幕）"))

        // 5. 无 marks 且屏幕有变化（或原本就在跑）-> 提示「等待超时，以下是当前屏幕」
        let noMarksChanged = TerminalTools.formatTimeoutResult(
            session: "s1",
            status: "running",
            wasRunning: true,
            hasMarks: true,
            currentCommandOutput: "ignored",
            beforeScreen: "% a",
            afterScreen: "% b",
            isAlternateBuffer: false
        )
        XCTAssertTrue(noMarksChanged.contains("（等待超时，以下是当前屏幕）"))
    }
}
