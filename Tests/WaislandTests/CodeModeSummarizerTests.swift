import XCTest
@testable import Waisland

/// exec(code mode)步骤的呈现:标题=模型自报意图,行尾=真实 tools.* 调用。
/// 断言经 stepSnapshot 端到端走,与实时展示同一条链。
final class CodeModeSummarizerTests: XCTestCase {

    private func step(_ cmd: String) -> AgentStep? {
        AppServerBridge.stepSnapshot(
            forItem: ["type": "commandExecution", "id": "c", "command": cmd],
            completed: true)
    }

    private let source = """
        // @exec: {"description":"Inspect RFD3 diagrams and bug details","yield_time_ms":10000}
        const doc = await tools.read_file({ path: "rfd3.md" });
        await tools.exec_command({ command: "rg -n TODO" });
        text(doc.length);
        """

    /// 描述没被切时不挂省略号 —— 挂了会被读成「还有没显示完的」。
    func testTitleUsesPragmaDescriptionVerbatim() {
        XCTAssertEqual(step(source)?.title, "Inspect RFD3 diagrams and bug details")
    }

    func testDetailShowsFirstToolCallAndRemainingCount() {
        XCTAssertEqual(step(source)?.detail, "tools.read_file(…) +1")
    }

    /// 回归:JS 源码曾走 shell 词表,`//` 取 basename 得到「运行 /…」。
    func testExecSourceNeverFallsBackToShellWordExtraction() {
        XCTAssertNotEqual(step(source)?.title, "运行 /")
        XCTAssertFalse(step(source)?.detail?.hasPrefix("// @exec:") ?? false)
    }

    /// 只有一个调用时程序就是那次调用:行尾给它的真实参数,不再写「tools.computer(…)」。
    func testNoPragmaStillRecognizedAsExec() {
        let s = step("await tools.computer({ action: \"screenshot\" });")
        XCTAssertEqual(s?.title, "运行代码…")
        XCTAssertEqual(s?.detail, "参数：action=screenshot")
    }

    /// 没有 tools.* 调用时退回脚本原文(认不出就显示原文,不猜)。
    func testPureComputationFallsBackToFirstLine() {
        let s = step("// @exec: {\"description\":\"Sum stored counters\"}\nconst n = load(\"n\") + 1;")
        XCTAssertEqual(s?.title, "Sum stored counters")
        XCTAssertEqual(s?.detail, "const n = load(\"n\") + 1;")
    }

    /// 悬停展开:意图全文 + 每个调用一块(工具名 + 真实参数),行内摘要里的
    /// `(…)` 必须在这里摊开。裸键字面量经归一后取主参数值,不再糊一整行 JS。
    func testFullSplitsIntoPerCallBlocks() {
        XCTAssertEqual(step(source)?.full, """
            Inspect RFD3 diagrams and bug details

            tools.read_file
            rfd3.md

            tools.exec_command
            rg -n TODO
            """)
    }

    /// 主参数是 JSON 时取解出的原值:`\\n` 还原成真换行,其余键压成一行。
    func testFullUnescapesNestedScriptAndFoldsOtherKeys() {
        let src = #"// @exec: {"description":"Rescan site"}"# + "\n"
            + #"await tools.exec_command({"cmd":"set -euo pipefail\nssh root@host 'bash -s'","#
            + #""workdir":"/tmp","yield_time_ms":30000});"#
        XCTAssertEqual(step(src)?.full, """
            Rescan site

            tools.exec_command
            set -euo pipefail
            ssh root@host 'bash -s'
            参数：workdir=/tmp，yield_time_ms=30000
            """)
        // 单调用:行尾给那次调用的实质命令行(`set -euo pipefail` 这类壳词行让位)。
        XCTAssertEqual(step(src)?.detail, "ssh root@host 'bash -s'")
    }

    /// 嵌套括号不能把参数扫断(Promise.all 里套调用是常见写法)。
    func testNestedParenthesesDoNotTruncateArguments() {
        let src = "// @exec: {\"description\":\"Batch\"}\n"
            + "const r = await Promise.all([tools.a({\"cmd\":\"echo (x)\"}), tools.b({\"path\":\"p\"})]);"
        XCTAssertEqual(step(src)?.full, """
            Batch

            tools.a
            echo (x)

            tools.b
            p
            """)
    }

    func testLongShellCommandExpandsToUnwrappedScript() {
        let cmd = #"/bin/zsh -lc "set -euo pipefail\ncargo test -p wai-core --all-features -- --nocapture""#
        XCTAssertEqual(step(cmd)?.full?.hasPrefix("/bin/zsh"), false, "外壳必须剥掉")
        XCTAssertEqual(step(cmd)?.full?.contains("--nocapture"), true, "行内被截断的尾巴要能看到")
    }

    /// resume 从 rollout 重建的步骤,词形必须与实时链一致 —— 两条链各写各的 detail 时,
    /// 历史步骤的行尾停在旧词形(糊着 exec 的 pragma),且永远拿不到悬停全文。
    @MainActor
    func testRolloutRebuildMatchesLiveDerivation() {
        let rebuilt = SessionStore.rolloutStep(id: "c", name: "exec",
                                               args: [:], rawInput: source)?.step
        XCTAssertEqual(rebuilt?.title, step(source)?.title)
        XCTAssertEqual(rebuilt?.detail, step(source)?.detail)
        XCTAssertEqual(rebuilt?.full, step(source)?.full)
        XCTAssertEqual(rebuilt?.detail, "tools.read_file(…) +1")
    }

    /// Anthropic/Chat 降级后的 exec 走 function_call（源码在 args["input"]），重建不可退化为空白「执行命令」。
    @MainActor
    func testDowngradedFunctionCallExecRebuildsFromInputArgument() {
        let js = #"const r = await tools.write_stdin({ session_id: 76619, chars: "", yield_time_ms: 240000 });"#
        let rebuilt = SessionStore.rolloutStep(id: "c-fn", name: "exec",
                                               args: ["input": js], rawInput: nil)?.step
        XCTAssertEqual(rebuilt?.kind, .code)
        XCTAssertEqual(rebuilt?.title, "运行代码…")
        XCTAssertNotNil(rebuilt?.detail)
        XCTAssertTrue(rebuilt?.detail?.contains("session_id=76619") ?? false)
        XCTAssertEqual(rebuilt?.raw, js)
    }

    func testExecParentStepUsesParsedDescriptionWhenProvided() {
        let step = AppServerBridge.execParentStep(
            callID: "c-live",
            source: #"await tools.exec_command({ cmd: "ls" });"#,
            description: "列出目录内容",
            state: .done
        )
        XCTAssertEqual(step.title, "列出目录内容")
        XCTAssertEqual(step.detail, "ls")
        XCTAssertEqual(step.kind, .code)
    }

    func testCodeModeArgumentsSyncBothFlags() {
        XCTAssertEqual(
            AppServerBridge.codeModeArguments(enabled: true),
            ["-c", "features.code_mode=true", "-c", "features.code_mode_only=true"]
        )
        XCTAssertEqual(
            AppServerBridge.codeModeArguments(enabled: false),
            ["-c", "features.code_mode=false", "-c", "features.code_mode_only=false"]
        )
    }

    /// 真 shell 命令不得被误判成 exec。
    func testShellCommandsUnaffected() {
        XCTAssertEqual(step("set -euo pipefail\ncargo build")?.title, "运行 cargo…")
        XCTAssertEqual(step(#"/bin/zsh -lc "ls tools.d""#)?.title, "运行 ls…")
    }

    // MARK: - 父子树

    /// resume 链的子行:嵌套调用不入 rollout,静态解析 JS 是唯一来源。
    /// 顺序、归属、标题词形都锁住 —— 词形与实时链共用 nestedCallTitle。
    @MainActor
    func testExecChildStepsFromStaticParse() {
        guard let parent = SessionStore.rolloutStep(id: "c", name: "exec",
                                                    args: [:], rawInput: source)?.step else {
            return XCTFail("exec 父行应生成")
        }
        let children = SessionStore.execChildSteps(parent: parent)
        XCTAssertEqual(children.count, 2, "两个 tools.* 调用应各铺一行")
        XCTAssertEqual(children.map(\.parentID), ["c", "c"], "子行必须挂在父行下")
        XCTAssertEqual(children.map(\.id), ["c#0", "c#1"], "id 由父行派生,重建才稳定")
        XCTAssertEqual(children[0].title, "调用 read_file…")
        XCTAssertEqual(children[1].title, "执行命令…")
        XCTAssertEqual(children[1].detail, "rg -n TODO", "行尾取主参数,不是 JS 原文")
    }

    /// 非 exec 的普通命令不该长出子行。
    @MainActor
    func testShellCommandHasNoChildren() {
        guard let parent = SessionStore.rolloutStep(id: "s", name: "exec_command",
                                                    args: ["cmd": "ls -la"],
                                                    rawInput: nil)?.step else {
            return XCTFail("命令行应生成")
        }
        XCTAssertTrue(SessionStore.execChildSteps(parent: parent).isEmpty)
    }

    /// 实时链父行(内核 cell 载荷合成)与 resume 链父行(rollout)必须同 id 同词形 ——
    /// 这是父子挂载的锚点,漂了子行就会挂空。
    @MainActor
    func testLiveParentMatchesRolloutParent() {
        let live = AppServerBridge.execParentStep(callID: "call-9", source: source, state: .done)
        let rebuilt = SessionStore.rolloutStep(id: "call-9", name: "exec",
                                               args: [:], rawInput: source)?.step
        XCTAssertEqual(live.id, rebuilt?.id)
        XCTAssertEqual(live.title, rebuilt?.title)
        XCTAssertEqual(live.detail, rebuilt?.detail)
        XCTAssertEqual(live.full, rebuilt?.full)
    }

    /// 子行标题词表:实时链的真实 item 与 resume 链的静态解析必须说同一句话。
    /// MCP 在 JS 里叫 `mcp__<server>__<tool>`,实时链的 item 只有裸名。
    @MainActor
    func testNestedTitleMatchesLiveVocabulary() {
        XCTAssertEqual(AppServerBridge.nestedCallTitle("computer"),
                       AppServerBridge.computerStatusLabel)
        XCTAssertEqual(AppServerBridge.nestedCallTitle("apply_patch"), "编辑文件…")
        XCTAssertEqual(AppServerBridge.nestedCallTitle("mcp__waisland__recall"), "调用 recall…")
    }

    // MARK: - 详情窗给不删减的那一份

    /// 单调用程序不铺子行:输入与父行逐字相同、又没有输出,铺出来只是复读。
    @MainActor
    func testSingleCallProgramHasNoChildRow() {
        let js = "const r = await tools.exec_command({\"cmd\":\"set -euo pipefail\\n"
            + "ssh host 'systemctl is-active x'\"});"
        guard let parent = SessionStore.rolloutStep(id: "c", name: "exec", args: [:],
                                                    rawInput: js)?.step else {
            return XCTFail("exec 父行应生成")
        }
        XCTAssertTrue(SessionStore.execChildSteps(parent: parent).isEmpty)
        XCTAssertEqual(parent.detail, "ssh host 'systemctl is-active x'", "行尾接管子行的摘要")
    }

    /// 规划/提问/权限申请不算步骤:顶层不铺行,程序里也不铺子行(词形与实时链一致)。
    @MainActor
    func testPlanCallsNeverBecomeChildRows() {
        let js = "await tools.update_plan({explanation:\"先看主机\",plan:[]});"
            + "\nconst r = await tools.exec_command({cmd:\"ls\"});"
        guard let parent = SessionStore.rolloutStep(id: "c", name: "exec", args: [:],
                                                    rawInput: js)?.step else {
            return XCTFail("exec 父行应生成")
        }
        let children = SessionStore.execChildSteps(parent: parent)
        XCTAssertEqual(children.map(\.title), ["执行命令…"], "规划那一行不该出现")
        XCTAssertEqual(children.map(\.id), ["c#1"], "id 仍按原始调用序,过滤不移位")
    }

    /// 回归:rollout 里 exec/computer 的输出是内容块数组,`as? String` 会整段丢掉,
    /// 详情窗因此一条输出都没有。图片块只有 base64,不进正文。
    @MainActor
    func testRolloutOutputAcceptsContentBlocks() {
        let blocks: [[String: Any]] = [["type": "input_text", "text": "Script completed\n"],
                                       ["type": "input_text", "text": "active=inactive\n"],
                                       ["type": "input_image", "image_url": "data:image/jpeg;base64,AA"]]
        XCTAssertEqual(SessionStore.rolloutOutputText(blocks),
                       "Script completed\nactive=inactive\n")
        XCTAssertEqual(SessionStore.rolloutOutputText("Exit code: 0"), "Exit code: 0")
        XCTAssertNil(SessionStore.rolloutOutputText(nil))
        XCTAssertNil(SessionStore.rolloutOutputText([["type": "input_image"]]))
    }

    // MARK: - JS 对象字面量归一

    /// 真实程序的实参多是裸键形态(`{action:"click"}`),归一后子行才拿得到主参数。
    @MainActor
    func testBareKeyLiteralParsesToStructuredDetail() {
        let js = """
            // @exec: {"description":"Click and verify"}
            const a = await tools.computer({action:"click",app:"Microsoft Edge",element_index:"43"});
            """
        let calls = CodeModeSummarizer.toolCalls(js)
        XCTAssertEqual(calls.count, 1)
        // action 不在 mainKeys 里,压成 · k=v 一行;关键是不再是整行 JS 原文。
        let detail = CodeModeSummarizer.callDetail(calls[0]) ?? ""
        XCTAssertFalse(detail.hasPrefix("{"), "裸键字面量应被归一,而不是回退原文:\(detail)")
        XCTAssertTrue(detail.contains("action=click"), detail)
    }
}
