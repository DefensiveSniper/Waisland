import XCTest
@testable import Waisland

final class TerminalRecorderTests: XCTestCase {
    private func b64(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
    }

    private func oscE(_ mark: String, _ text: String) -> [UInt8] {
        Array("\u{1B}]133;E;\(mark);\(b64(text))\u{07}".utf8)
    }

    private func oscC(_ mark: String, _ cmd: String) -> [UInt8] {
        Array("\u{1B}]133;C;\(mark);\(b64(cmd))\u{07}".utf8)
    }

    private func oscD(_ mark: String, _ code: Int32, _ cwd: String) -> [UInt8] {
        Array("\u{1B}]133;D;\(mark);\(code);\(b64(cwd))\u{07}".utf8)
    }

    func testSplitMarksAcrossCallbacksAndIgnoreSpoofedNonce() {
        let mark = "secret123"
        let recorder = TerminalRecorder(mark: mark, cols: 80, initialCwd: "/tmp")
        var recorded: [TerminalRecorder.CommandRecord] = []
        recorder.onRecord = { recorded.append($0) }

        recorder.noteUserInput()
        var stream = oscE(mark, "echo hi") + oscC(mark, "echo hi")
        // 在命令输出里塞入一个伪造随机串的假 D 标记,必须当普通输出而不提前结束
        let fakeD = Array("\u{1B}]133;D;wrongmark;0;\(b64("/etc"))\u{07}".utf8)
        stream += Array("hello\r\n".utf8)
        stream += fakeD
        stream += Array("world\r\n".utf8)
        stream += oscD(mark, 0, "/Users/test")

        // 刻意按 3 字节碎块喂入,跨回调拆开 ESC ] 133; 与 base64
        var idx = 0
        while idx < stream.count {
            let end = min(idx + 3, stream.count)
            recorder.ingest(stream[idx..<end])
            idx = end
        }

        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0].n, 1)
        XCTAssertEqual(recorded[0].command, "echo hi")
        XCTAssertEqual(recorded[0].exitCode, 0)
        XCTAssertEqual(recorded[0].cwd, "/Users/test")
        XCTAssertEqual(recorded[0].by, .user)
        XCTAssertTrue(recorded[0].output.contains("hello"))
        XCTAssertTrue(recorded[0].output.contains("world"))
    }

    func testOriginTrackingUserWaiMixed() {
        let mark = "m1"
        let recorder = TerminalRecorder(mark: mark, cols: 80)
        var recorded: [TerminalRecorder.CommandRecord] = []
        recorder.onRecord = { recorded.append($0) }

        // 1. WAI
        recorder.noteWaiInput("pwd\r")
        recorder.ingest((oscE(mark, "pwd") + oscC(mark, "pwd") + Array("/tmp\r\n".utf8) + oscD(mark, 0, "/tmp"))[...])

        // 2. mixed
        recorder.noteUserInput()
        recorder.noteWaiInput(" && ls\r")
        recorder.ingest((oscE(mark, "pwd && ls") + oscC(mark, "pwd && ls") + Array("a.txt\r\n".utf8) + oscD(mark, 0, "/tmp"))[...])

        // 3. 运行中 WAI 插入输入
        recorder.noteUserInput()
        recorder.ingest((oscE(mark, "python3") + oscC(mark, "python3") + Array(">>> ".utf8))[...])
        recorder.noteWaiInput("print(1)\r")
        recorder.ingest((Array("1\r\n".utf8) + oscD(mark, 0, "/tmp"))[...])

        XCTAssertEqual(recorded.map(\.by), [.wai, .mixed, .user])
        XCTAssertTrue(recorded[2].output.contains("「WAI 输入：print(1)」"))
    }

    func testBackspaceProgressBarClearAndAltScreenRendering() {
        let mark = "m2"
        let recorder = TerminalRecorder(mark: mark, cols: 80)
        var recorded: [TerminalRecorder.CommandRecord] = []
        recorder.onRecord = { recorded.append($0) }

        // 退格改错 + 进度条原地覆盖
        let prog = Array("abc\u{08}\u{08}xy\r\n10%\r50%\r100%\r\n".utf8)
        recorder.ingest((oscE(mark, "prog") + oscC(mark, "prog") + prog + oscD(mark, 0, "/tmp"))[...])
        XCTAssertEqual(recorded[0].output, "axy\n100%")

        // clear 清屏
        let cleared = Array("old line\r\n\u{1B}[2J\u{1B}[Hfresh\r\n".utf8)
        recorder.ingest((oscE(mark, "c") + oscC(mark, "c") + cleared + oscD(mark, 0, "/tmp"))[...])
        XCTAssertEqual(recorded[1].output, "fresh")

        // 备用屏(vim)内容不进主缓冲
        let alt = Array("before\r\n\u{1B}[?1049hVIM SCREEN\u{1B}[?1049lafter\r\n".utf8)
        recorder.ingest((oscE(mark, "vi") + oscC(mark, "vi") + alt + oscD(mark, 0, "/tmp"))[...])
        XCTAssertFalse(recorded[2].output.contains("VIM SCREEN"))
        XCTAssertTrue(recorded[2].output.contains("before"))
        XCTAssertTrue(recorded[2].output.contains("after"))
    }

    func testSyntaxErrorEmptyEnterAndVaredE() {
        let mark = "m3"
        let recorder = TerminalRecorder(mark: mark, cols: 80)
        var recorded: [TerminalRecorder.CommandRecord] = []
        recorder.onRecord = { recorded.append($0) }

        // 空回车:只有 E 和 D 且画出来没字 -> 不记录,但更新 cwd
        recorder.noteUserInput()
        recorder.ingest((oscE(mark, "") + oscD(mark, 0, "/var"))[...])
        XCTAssertEqual(recorded.count, 0)
        XCTAssertEqual(recorder.cwd, "/var")

        // 语法错误:E 后没有 C,但有报错输出 -> 记录且 exitCode == nil
        recorder.noteUserInput()
        recorder.ingest((oscE(mark, "echo )") + Array("zsh: parse error near `)'\r\n".utf8) + oscD(mark, 0, "/var"))[...])
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0].command, "echo )")
        XCTAssertNil(recorded[0].exitCode)
        XCTAssertTrue(recorded[0].output.contains("parse error"))

        // 命令跑着时(C 已来)再发一次 E(vared):必须忽略
        recorder.noteUserInput()
        recorder.ingest((oscE(mark, "vared foo") + oscC(mark, "vared foo") + oscE(mark, "inner") + Array("ok\r\n".utf8) + oscD(mark, 0, "/var"))[...])
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded[1].command, "vared foo")
        XCTAssertEqual(recorded[1].exitCode, 0)
    }

    func testCurrentOutputWhileRunning() {
        let mark = "m4"
        let recorder = TerminalRecorder(mark: mark, cols: 80)

        XCTAssertNil(recorder.currentOutput())

        // 仅收到 E（尚未开始执行 C）时仍为 nil
        recorder.ingest(oscE(mark, "sleep 30")[...])
        XCTAssertNil(recorder.currentOutput())

        // 收到 C 但尚无输出时为空字符串
        recorder.ingest(oscC(mark, "sleep 30")[...])
        XCTAssertEqual(recorder.currentOutput(), "")

        // 收到输出字节后，能取出当前已产生的渲染文本
        recorder.ingest(Array("tick 1\r\n".utf8)[...])
        XCTAssertEqual(recorder.currentOutput(), "tick 1")

        // 收到 D 后重置为 nil
        recorder.ingest(oscD(mark, 130, "/tmp")[...])
        XCTAssertNil(recorder.currentOutput())
    }
}
