import SwiftUI

extension SnapshotRenderer {
    /// 技能车道的几种样子拼成一张:收起、展开、超过 10 行的滚动框、在跑、在写字、还没有步骤
    @MainActor
    static func snapshotStepLanes(dir: URL) {
        guard wanted("desktop-step-lanes") else { return }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var clock: TimeInterval = 0
        func step(_ id: String, _ title: String, _ detail: String?, _ kind: AgentStep.Kind,
                  _ state: AgentStep.State = .done, took: TimeInterval? = nil,
                  parent: String? = nil, fail: String? = nil) -> AgentStep {
            var made = AgentStep(id: id, title: title, detail: detail, state: state, failureNote: fail, parentID: parent)
            made.kind = kind
            made.startedAt = start.addingTimeInterval(clock)
            made.duration = took
            clock += (took ?? 0.4) + 0.2
            return made
        }
        let all = [
            step("a", "读取状态 Microsoft Edge", nil, .computer, took: 0.8),
            step("b", "思考", "The accessibility tree is fully expanded, continue on the current page", .thinking),
            step("c", "运行代码", "browser.find(\"Merge\")", .code, took: 3.6),
            step("d", "读取页面", "github.com/pulls", .browser, took: 1.1, parent: "c"),
            step("e", "点按", "「Merge」按钮", .computer, took: 0.24, parent: "c"),
            step("f", "运行 pytest", "pytest tests/ -q", .command, took: 12.4),
            step("g", "联网搜索 “NSTextView 选区”", "NSTextView 选区 换行", .web, took: 2.1),
            step("h", "编辑文件", "MarkdownTextView.swift +33 −0", .edit),
            step("i", "点按", "「提交」按钮", .computer, .failed, took: 5, fail: "找不到元素"),
            step("j", "读取状态 Microsoft Edge", nil, .computer, took: 0.6),
            step("k", "运行 swift build", "swift build", .command, took: 31.2),
            step("l", "思考", "Build passed, verify the menu next", .thinking),
            step("m", "运行 git", "git status --short", .command, took: 0.09),
            step("n", "调用 wiki_search", "关键词 右键菜单", .tool, took: 1.4),
        ]
        let short = Array(all.prefix(5))
        var running = Array(all.prefix(5))
        running.append(step("r", "运行 swift build", "swift build -c release", .command, .running))

        // 回合已结束、命令转到后台:开始时刻放在 25 秒前,标题与行尾的计时才有数
        var backgrounded = [step("bg-think", "思考", "Starting the command in the background", .thinking)]
        var bgStep = step("bg-run", "运行 sleep", "sleep 30 && echo ok", .command, .background)
        bgStep.startedAt = Date().addingTimeInterval(-25)
        backgrounded.append(bgStep)

        func caption(_ text: String) -> some View {
            Text(text).font(.system(size: 11)).foregroundStyle(.white.opacity(0.35)).padding(.leading, 6)
        }
        let view = VStack(alignment: .leading, spacing: 10) {
            caption("收起")
            StepLaneRow(steps: all, expanded: false, onToggle: {})
                .fixedSize(horizontal: false, vertical: true)
            caption("展开,5 步")
            StepLaneRow(steps: short, expanded: true, onToggle: {})
                .fixedSize(horizontal: false, vertical: true)
            caption("展开,14 步装进滚动框")
            StepLaneRow(steps: all, expanded: true, onToggle: {})
                .fixedSize(horizontal: false, vertical: true)
            caption("在跑")
            LiveStepsView(steps: running)
                .environment(\.liveStepsExpanded, true)
            caption("工具跑完,在写字")
            StepLaneRow(steps: short, expanded: false, live: StepLaneLive(mode: .idle("回复中…")), onToggle: {})
                .fixedSize(horizontal: false, vertical: true)
            caption("回合结束,命令在后台跑:收起")
            StepLaneRow(steps: backgrounded, expanded: false, onToggle: {})
                .fixedSize(horizontal: false, vertical: true)
            caption("回合结束,命令在后台跑:展开")
            StepLaneRow(steps: backgrounded, expanded: true, onToggle: {})
                .fixedSize(horizontal: false, vertical: true)
            caption("还没有步骤")
            StepLaneHeader(steps: [], expanded: false, live: StepLaneLive(mode: .idle("思考中…")))
        }
        .padding(16)
        .frame(width: 680, alignment: .topLeading)
        .background(Color(white: 0.11))
        captureView(view, size: CGSize(width: 680, height: 1080), name: "desktop-step-lanes", dir: dir)
    }
}
