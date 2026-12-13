import AppKit
import ImageIO
import SwiftUI

/// True-to-life snapshotting: renders the island in a real (offscreen) window and
/// captures the actual AppKit view tree — so NSTextField text and the NSScrollView
/// reply render for real, unlike ImageRenderer. Triggered by `WAI_SNAPSHOT_DIR`.
enum SnapshotRenderer {
    /// 只出需要的图：`WAI_SNAPSHOT_ONLY=settings-shortcuts,composer-typed`（逗号分隔，
    /// 名字即产物文件名去扩展，前缀也算命中 —— `settings` 出全部设置页）。留空则全量。
    private static let wantedNames: [String] = {
        (ProcessInfo.processInfo.environment["WAI_SNAPSHOT_ONLY"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }()

    /// 未命中的图整张跳过：渲染每张都要起离屏窗口 + 跑 0.4–0.7s runloop，只看改动那处时
    /// 没必要把全量代价付一遍。
    static func wanted(_ name: String) -> Bool {
        wantedNames.isEmpty || wantedNames.contains { name == $0 || name.hasPrefix($0) }
    }

    /// 有标题栏的窗口一显示就会被系统拉回屏幕可见区,设离屏坐标不管用;全透明且不接鼠标才真正看不见。
    /// 出图走 cacheDisplay 由视图自绘,不受窗口透明度影响。
    static func hideFromScreen(_ window: NSWindow) {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
    }

    @MainActor
    static func snapshot(toDirectory path: String) {
        // 离屏渲染走未签名 debug 二进制,读签名版 app 的钥匙串项会弹授权框、无人点 → 卡死。
        // 渲染只是布局/像素,不需要真实密钥;全程跳过钥匙串(get→nil、set→no-op)。
        KeychainStore.bypass = true
        // 表格复制按钮是 hover 才浮出的,离屏没有鼠标 → 强制常显才拍得到
        MarkdownCodeCopyButton.forceVisibleForSnapshot = true
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 展开态真实窗口高度 = 内容高度 + 顶栏高度（与 targetFrame 同公式），
        // 否则快照里顶栏会挤掉内容区，与真机不符。
        let titleBar = IslandGeometry.titleBarHeight(notchHeight: NSScreen.main?.notchHeight ?? 38)

        capture(size: CGSize(width: Layout.expandedWidth, height: Layout.composerHeight + titleBar),
                name: "composer-typed", dir: dir) { vm in
            vm.mode = .expanded
            vm.input = "帮我把这张截图保存到桌面"
        }

        capture(size: CGSize(width: Layout.expandedWidth,
                             height: Layout.composerHeight + Layout.attachmentStripHeight + 10 + titleBar),
                name: "composer-attachments", dir: dir) { vm in
            vm.mode = .expanded
            vm.input = "看看这张图，帮我描述一下"
            vm.attachments = [
                Attachment(url: URL(fileURLWithPath: AppPaths.devRoot).appendingPathComponent("ref/settings-pages/settings-general.png")),
                Attachment(url: URL(fileURLWithPath: AppPaths.devRoot).appendingPathComponent("README.md")),
            ]
        }

        capture(size: CGSize(width: Layout.expandedWidth, height: Layout.answeringHeight + titleBar),
                name: "sent-attachments", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "看看这张图，帮我描述一下",
                            imagePaths: [AppPaths.devRoot + "/ref/settings-pages/settings-general.png"],
                            filePaths: [AppPaths.devRoot + "/README.md"]),
                ChatMessage(role: .assistant, text: "好的，这是 WAI 的设置界面截图，左侧是分组导航……"),
            ]
        }

        capture(size: CGSize(width: Layout.expandedWidth, height: Layout.answeringHeight + titleBar),
                name: "answering", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "帮我整理今天的下载文件夹"),
                ChatMessage(role: .assistant, text: "好的，我来看看下载文件夹里今天的文件，按类型归类。"),
            ]
        }

        // 长会话渲染窗口:默认只出最近一页,栅栏十格;翻阅过一页后滚到顶,首行提示 + 栅栏可滑动。
        let longTranscript = (0..<30).flatMap { index in
            [ChatMessage(role: .user, text: "第 \(index + 1) 个问题：帮我看看这段配置哪里写错了"),
             ChatMessage(role: .assistant, text: "第 \(index + 1) 轮回答：缩进不一致，`timeout` 应该放在 `server` 节下面。")]
        }
        capture(size: CGSize(width: Layout.expandedWidth, height: Layout.answeringHeight + titleBar),
                name: "transcript-window", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = longTranscript
        }
        capture(size: CGSize(width: Layout.expandedWidth, height: Layout.answeringHeight + titleBar),
                name: "transcript-window-top", dir: dir, configure: { vm in
            vm.mode = .expanded
            vm.messages = longTranscript
            vm.transcript.revealEarlierHistory()
        }, afterLayout: { _ in
            NotificationCenter.default.post(name: .islandTranscriptScrollToTop, object: nil)
        })
        // 翻阅后停在底部、复位计时到点:窗口收回一页,视口仍贴底(应与 transcript-window 一致)。
        capture(size: CGSize(width: Layout.expandedWidth, height: Layout.answeringHeight + titleBar),
                name: "transcript-window-reset", dir: dir, configure: { vm in
            vm.mode = .expanded
            vm.transcript.windowResetDelay = .milliseconds(300)
            vm.messages = longTranscript
            vm.transcript.revealEarlierHistory()
        }, afterLayout: { _ in })

        // 表格复制按钮(A 案):表头带右侧、精灵左侧,hover 浮出(离屏强制常显)。
        capture(size: CGSize(width: Layout.expandedWidth, height: 420 + titleBar),
                name: "md-table-copy", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "把插件榜给我"),
                ChatMessage(role: .assistant, text: """
                星数为快照值，点表头右侧的按钮可整表复制：

                | # | 原生 DSH 插件/包 | Stars | 类型 |
                | --- | --- | --- | --- |
                | 1 | zhu1090093659/dsh-web-ui | 929 | Web UI 插件聚合包 |
                | 2 | liustack/modlens | 858 | 视觉、OCR、结构化图像理解 |
                | 3 | ccch1mneyyy/dsh-TUI | 488 | Claude Code 风格终端 UI |

                窄表同样有：

                | 通道 | 状态 |
                | :-- | --: |
                | profile | 维持现状 |
                | skill | 全量切换 |
                """),
            ]
        }

        // resume 路径(多段封板)+真实会话内容:公式与 <br> 在表格与正文里都必须渲染。
        capture(size: CGSize(width: Layout.expandedWidth, height: 860 + titleBar),
                name: "md-math-resume", dir: dir) { vm in
            vm.mode = .expanded
            let seg1 = """
                基于两篇飞书 Wiki 的理论推导与计算化学结果，对 5 个代表性酶体系建立横向比较。

                | 比较维度 | SLO-1 | MADH | DHFR |
                |---|---|---|---|
                | 化学反应 | 亚油酸 + $\\text{O}_2 \\rightarrow$ 13(S)-HPOD；限速步为 C11 双烯丙位 C–H 键抽取 | 甲胺氧化脱氨：甲胺 + $\\text{H}_2\\text{O} \\rightarrow$ 甲醛 + $\\text{NH}_3$ | $\\text{DHF} + \\text{NADPH} + \\text{H}^+ \\rightleftharpoons \\text{THF} + \\text{NADP}^+$ |
                | Transfer Particle | $\\text{H}^\\bullet$ (氢原子)<br>HAT / PCET（质子给 OH，电子给 $\\text{Fe}^{3+}$） | $\\text{H}^+$ (质子)<br>质子转移（电子同步离域入 TTQ 环系） | $\\text{H}^-$ (氢负离子)<br>带双电子的重叠子转移 |
                | 实验 KIE | • 一级校正本征 KIE $\\approx$ **76–84**<br>• 严格温度无关 ($\\Delta E_a \\approx 0$)<br>• $A_H/A_D \\ll 1$ | • 一级 KIE $\\approx$ **16.8 ± 0.5**<br>• Arrhenius 曲线显著弯曲 | • 一级 KIE $\\approx$ 2.5–3.5<br>• 显著温度依赖 |
                | React-OT / QM 建模难度 | **中等偏高 (Medium-High)**<br>涉及开壳层过渡金属 $\\text{Fe}^{3+}$ ($d^5$ 高自旋态) | **中等/适中 (Medium)**<br>闭壳层有机反应，势能面光滑 | **高 (High)**<br>反应强依赖毫秒级构象切换 |
                | 是否适合 de novo 设计 | **中等 (条件适合)**<br>几何刚性预组织极好 | **极高 (首选推荐)**<br>活性位由局部残基刚性预组织 | **极低 (不推荐)**<br>双大分子辅因子结合口袋极难设计 |
                """
            let seg2 = """
                **优选体系 (Primary Choice)：MADH（甲胺脱氢酶）**

                - [x] 隧穿强度与物理图景极佳：转移粒子为质子（$\\text{H}^+$，质量轻）
                - [ ] Theozyme / React-OT 约束构建难度低：
                  供体–受体距离 $\\text{C}_5 \\cdots \\text{O}_1$ 压缩在 $2.6\\text{–}2.7\\text{ \\AA}$；
                  关键催化二联体约束 $\\text{Asp428(O}_1\\text{)} \\cdots \\text{Thr474(OG1)}$ 氢键配位
                - [x] QM 建模成本适中：闭壳层体系，$\\pi\\text{–}\\pi$（疏水包埋）易于处理
                """
            let msg = ChatMessage(role: .assistant, text: seg1 + "\n\n" + seg2)
            msg.sealedSegments = [seg1, seg2]      // resume 后的多段封板形态
            // 分批车道:每段之前一批步骤,首批收起、次批展开(一张图看全两种态)。
            msg.steps = [
                AgentStep(id: "l1", title: "读取文件…", detail: "madh.pdb", state: .done,
                          failureNote: nil),
                AgentStep(id: "l2", title: "联网搜索 “MADH 隧穿”…", detail: nil, state: .done,
                          failureNote: nil),
                AgentStep(id: "l3", title: "运行 python…", detail: "theozyme.py", state: .done,
                          failureNote: nil),
            ]
            msg.segmentStepMarks = [2, 3]
            vm.messages = [
                ChatMessage(role: .user, text: "把这 5 个酶体系做一版横向比较"),
                msg,
            ]
        }

        // 行内公式:符号/希腊字母/上下标/分式/根号,以及表格单元格里的公式与 <br> 换行。
        capture(size: CGSize(width: Layout.expandedWidth, height: 560 + titleBar),
                name: "md-math", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "这几个体系的动力学同位素效应怎么比？"),
                ChatMessage(role: .assistant, text: """
                SLO-1 的一级校正本征 KIE $\\approx$ 76-84，且 $\\Delta E_a \\approx 0$，
                说明基态穿垒；$\\alpha$-二级 KIE 校正后为 1.1-1.2，$A_H/A_D \\ll 1$。

                供体是亚油酸 C11 位 pro-S 碳（$\\text{C-H}$，$\\text{BDE} \\approx 75\\text{ kcal/mol}$），
                受体为 $\\text{Fe(III)-OH}$ 辅因子氧原子（$\\text{Fe}^{3+}$）。速率比写成 $\\frac{k_H}{k_D}$。

                | 体系 | 实验 KIE | 温度依赖 |
                |---|---|---|
                | SLO-1 | $\\approx 81$<br>远超半经典极限 (7-10) | $\\Delta E_a \\approx 0$ |
                | MADH | $16.8 \\pm 0.5$ (298 K) | $\\Delta\\Delta H^\\ddagger \\approx 0$ |
                | ADH | $3-4$ | $1\\text{-}2\\text{ kcal/mol}$ |
                """),
            ]
        }

        // B 案像素窗表格:数字列(带刻度条)、纯文本列、显式对齐、窄表四种形态一次锁定。
        capture(size: CGSize(width: Layout.expandedWidth, height: 640 + titleBar),
                name: "md-tables", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "汇总一下 DSH 原生插件生态"),
                ChatMessage(role: .assistant, text: """
                已排除仅打 dsh-plugin 标签的兼容项目，星数为快照值：

                | # | 原生 DSH 插件/包 | Stars | 类型 |
                | --- | --- | --- | --- |
                | 1 | zhu1090093659/dsh-web-ui | 929 | Web UI 插件聚合包 |
                | 2 | liustack/modlens | 858 | 视觉、OCR、结构化图像理解 |
                | 3 | ccch1mneyyy/dsh-TUI | 488 | Claude Code 风格终端 UI |
                | 4 | omdsh-dev/DSH-better-sidebar | 374 | 文件、终端、Git、子代理侧栏 |
                | 5 | Small-tailqwq/dsh-deep-whale | 241 | 鲸鱼娘主题皮肤包 |

                纯文本表(无数字列、显式居中)走同一套像素窗，不出刻度条：

                | 通道 | 说明 | 状态 |
                | :-- | :-: | --: |
                | profile | 画像固结 | 维持现状 |
                | skill | 会话蒸馏成 skill 草稿 | 全量切换 |
                """),
            ]
        }

        // B3 像素窗代码块边界形态:无语言裸块(窗头只剩精灵) + 超长行(不折行,窗内横滚)。
        capture(size: CGSize(width: Layout.expandedWidth, height: 480 + titleBar),
                name: "md-code", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "配置文件和拉模型的命令给我"),
                ChatMessage(role: .assistant, text: """
                配置在这（无语言围栏，窗头只留精灵）：

                ```
                ~/.wai/config.toml
                [model_providers.local]
                ```

                拉模型列表（超长行不折行，窗内横滚）：

                ```bash
                curl -fsSL https://gateway.example.com/v1/models -H "Authorization: Bearer $WAI_KEY" | jq '.data[].id' | sort | head -20
                ```
                """),
            ]
        }

        // 代码块的两条硬约束一次锁住:①中西混排的 ASCII 图按终端网格对齐(汉字=两格)、
        // 不折行(超宽走横滚,窗底出指示条);②嵌在列表里的围栏按 CommonMark 剥掉开栏缩进后顶格。
        capture(size: CGSize(width: Layout.expandedWidth, height: 560 + titleBar),
                name: "md-code-grid", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "工具调用的闭环讲一下"),
                ChatMessage(role: .assistant, text: #"""
                在一个真实的天气查询场景中，整个工程流程是：

                ```text
                用户 (User)              工程后台 (Your Backend)             大模型 (LLM)               真实天气服务 (Weather API)
                   |                             |                             |                               |
                   | 1. "北京今天天气如何？"      |                             |                               |
                   |---------------------------->|                             |                               |
                   |                             | 2. 组装 Prompt + Tool Schema|                               |
                   |                             |---------------------------->|                               |
                   |                             | 3. 返回: "我想调 get_weather, |                               |
                   |                             |<----------------------------|                               |
                ```

                1. **大模型到底输出了什么？**
                   - 模型并没有自己去访问网络。它只是输出了一段结构化数据（JSON）：
                     ```json
                     {
                       "name": "get_weather",
                       "arguments": "{\"city\": \"北京\"}"
                     }
                     ```
                """#),
            ]
        }

        // 审批卡：悬浮覆盖在会话区底部；窗口按覆盖层高度预留（短命令卡上方仍露着上下文）。
        capture(size: CGSize(width: Layout.expandedWidth,
                             height: Layout.composerHeight + Layout.overlayHeight + titleBar),
                name: "approval", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "把改动推到远端"),
                ChatMessage(role: .assistant, text: "改动已提交，接下来推送到 origin。"),
                ChatMessage(role: .assistant, text: "当前分支领先远端 3 个提交，推送前先确认一下。"),
            ]
            vm.isBusy = true
            vm.pendingApproval = ApprovalRequest(command: "git push origin main", cwd: nil) { _ in }
        }

        // 文件改动 / 权限升级两类审批卡。正文一律经真实解析函数产出（喂协议形状的 params），
        // 快照因此同时锁住卡片样式与解析结果，避免又退回 (an action) 那种空壳。
        let home = NSHomeDirectory()
        capture(size: CGSize(width: Layout.expandedWidth,
                             height: Layout.composerHeight + Layout.overlayHeight + titleBar),
                name: "approval-filechange", dir: dir) { vm in
            vm.mode = .expanded
            let live = ChatMessage(role: .assistant,
                                   text: "找到端口号了，在 README 的「本地运行」一节，我改一下。",
                                   isStreaming: true)
            live.sealedSegments = [live.text]
            live.steps = [
                AgentStep(id: "g1", title: "搜索内容…", detail: "rg \"8317\" -n", state: .done, failureNote: nil),
            ]
            live.stepsTextMark = 1
            vm.messages = [
                ChatMessage(role: .user, text: "把 README 里的端口号改成 8080"),
                live,
            ]
            vm.isBusy = true
            let changes: [[String: Any]] = [
                ["path": "\(home)/Project/mac-helper/README.md", "kind": ["type": "update"],
                 "diff": "--- a/README.md\n+++ b/README.md\n-端口 8317\n-默认 8317\n+端口 8080"],
                ["path": "\(home)/Project/mac-helper/docs/setup.md", "kind": ["type": "update"],
                 "diff": "--- a/docs/setup.md\n+++ b/docs/setup.md\n-8317\n+8080"],
            ]
            vm.pendingApproval = ApprovalRequest(
                kind: .fileChange,
                command: AppServerBridge.fileChangeApprovalBody(changes) ?? "",
                cwd: nil, reason: "把本地运行端口从 8317 换成 8080") { _ in }
        }

        capture(size: CGSize(width: Layout.expandedWidth,
                             height: Layout.composerHeight + Layout.overlayHeight + titleBar),
                name: "approval-permissions", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "顺便把 ~/Library/Logs 里的崩溃日志也看一眼"),
                ChatMessage(role: .assistant, text: "这个目录在工作区之外，我需要额外的读取权限。"),
            ]
            vm.isBusy = true
            let permissions: [String: Any] = [
                "fileSystem": ["entries": [["path": ["type": "path", "path": "\(home)/Library/Logs"],
                                            "access": "read"]]],
                "network": ["enabled": true],
            ]
            vm.pendingApproval = ApprovalRequest(
                kind: .permissions,
                command: AppServerBridge.permissionsApprovalBody(permissions, cwd: nil),
                cwd: nil, reason: "查看崩溃日志需要越出工作区") { _ in }
        }

        capture(size: CGSize(width: Layout.expandedWidth,
                             height: Layout.composerHeight + Layout.overlayHeight + titleBar),
                name: "approval-mcp", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "记一下：我以后都用中文"),
                ChatMessage(role: .assistant, text: "好的，我把这条写进长期记忆。"),
            ]
            vm.isBusy = true
            // _meta 键名与内核 protocol/mcp_approval_meta 对齐。
            let meta: [String: Any] = [
                "codex_approval_kind": "mcp_tool_call",
                "tool_title": "remember",
                "tool_description": "把一条长期事实写入「关于你」",
                "tool_params_display": [
                    ["name": "content", "display_name": "content", "value": "用户偏好中文回复"],
                    ["name": "scope", "display_name": "scope", "value": "user"],
                ],
            ]
            vm.pendingApproval = ApprovalRequest(
                kind: .mcp,
                command: AppServerBridge.mcpApprovalBody(
                    meta: meta, message: "Allow the waisland MCP server to run tool \"remember\"?"),
                cwd: nil,
                reason: meta["tool_description"] as? String,
                subject: AppServerBridge.mcpToolLabel(meta: meta)) { _ in }
        }

        // 问答卡：展开态（占据会话区）与收起态（细条贴底、上下文露出来）。
        let planQuestions = [
            UserInputQuestion(id: "order", header: "页序与视觉", question: "确认按此 4 页页序与 Pantone 视觉方向生成 HTML 成品吗？",
                              isSecret: false,
                              options: [
                                UserInputOption(label: "确认生成（推荐）", description: "以预览 A 的深色工程系统风完成四页 HTML。"),
                                UserInputOption(label: "修改视觉", description: "改用预览 B、C，或调整配色与氛围。"),
                              ]),
        ]
        capture(size: CGSize(width: Layout.expandedWidth,
                             height: Layout.composerHeight + Layout.overlayHeight + titleBar),
                name: "user-input", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [ChatMessage(role: .user, text: "把这份提案做成四页 HTML")]
            vm.isBusy = true
            vm.pendingUserInput = UserInputRequest(questions: planQuestions) { _ in }
        }

        capture(size: CGSize(width: Layout.expandedWidth, height: Layout.answeringHeight + titleBar),
                name: "user-input-minimized", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "把这份提案做成四页 HTML"),
                ChatMessage(role: .assistant, text: "页序我按「问题 → 方案 → 证据 → 报价」排，视觉走深色工程系统风。"),
                ChatMessage(role: .assistant, text: "开工前先跟你确认一下方向。"),
            ]
            vm.isBusy = true
            vm.pendingUserInput = UserInputRequest(questions: planQuestions) { _ in }
            vm.userInputMinimized = true
        }

        // 审批卡最坏形态：命令满 5 行 + 说明行。卡高 239pt 必须仍装得进会话区，
        // 顶栏与输入框都不许被挤出岛外（曾因窗口不预留而上下双溢出）。
        capture(size: CGSize(width: Layout.expandedWidth,
                             height: Layout.composerHeight + Layout.overlayHeight + titleBar),
                name: "approval-long", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "把同步脚本的超时改成 30 秒"),
                ChatMessage(role: .assistant, text: "我用一个补丁脚本改，改完再跑一次同步。"),
            ]
            vm.isBusy = true
            vm.pendingApproval = ApprovalRequest(
                command: """
                /bin/zsh -lc "cat > /tmp/wai_apply_patch.py <<'PYEOF'
                p = \"~/.wai/evolve/skills/sync-feishu-docs-markdown/scripts/sync_feishu_docs_markdown.zsh\"
                orig = open(\"/tmp/wai_sync_backup.zsh\").read()
                s = orig.replace(\"timeout 10\", \"timeout 30\")
                open(p, \"w\").write(s)
                PYEOF
                python3 /tmp/wai_apply_patch.py"
                """,
                cwd: NSHomeDirectory() + "/Project/mac-helper") { _ in }
        }

        capture(size: CGSize(width: Layout.expandedWidth, height: Layout.answeringHeight + titleBar),
                name: "approval-minimized", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "把改动推到远端"),
                ChatMessage(role: .assistant, text: "改动已提交，接下来推送到 origin。"),
                ChatMessage(role: .assistant, text: "当前分支领先远端 3 个提交，推送前先确认一下。"),
            ]
            vm.isBusy = true
            vm.pendingApproval = ApprovalRequest(command: "git push origin main", cwd: nil) { _ in }
            vm.approvalMinimized = true
        }

        // 多会话并行：标题栏下的会话条（方案 A），前台在跑 + 后台一个完成未读、一个等确认。
        // 窗口高度按真实公式叠加会话条（targetFrame 的 hasSessionStrip 分支）。
        capture(size: CGSize(width: Layout.expandedWidth,
                             height: Layout.answeringHeight + Layout.sessionStripHeight + titleBar),
                name: "multi-session", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "帮我修权限面板的日历判定"),
                ChatMessage(role: .assistant, text: "正在改 PermissionsSettingsTab 的判定分支……"),
            ]
            vm.isBusy = true
            vm.activity = "编辑文件…"
            vm.activeChat.queuedInputs = [QueuedInput(text: "顺便把设置页的字号也调小一点", attachments: [])]
            let done = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
            done.messages = [ChatMessage(role: .user, text: "查竞品定价")]
            done.unread = true
            let waiting = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
            waiting.messages = [ChatMessage(role: .user, text: "重构评审")]
            waiting.isBusy = true
            waiting.pendingApproval = ApprovalRequest(command: "git push", cwd: nil) { _ in }
            let dormant = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
            dormant.messages = [ChatMessage(role: .user, text: "键盘选购")]
            dormant.isDormant = true
            vm.chatSessions.append(contentsOf: [done, waiting, dormant])
        }

        // 收束态胶囊：左翼小机 + 右翼护目镜的四种状态各出一张（精灵是逐帧动画，
        // 快照抓的是随机一帧，只用于核对造型/配色/尺寸，节奏得看真机）。
        let notch = NSScreen.main?.notchWidth ?? 0
        let pill = CGSize(width: IslandGeometry.leftWing + notch + IslandGeometry.rightWing,
                          height: IslandGeometry.collapsedHeight)
        for (name, setup) in Self.pillStates {
            capture(size: pill, name: "pill-\(name)", dir: dir) { vm in
                vm.mode = .collapsed
                setup(vm)
            }
        }

        // 左翼精灵单体：四个状态各一张放大图，供设计核对格子与配色。
        for (name, state) in [("idle", SessionDotState.idle), ("running", .running),
                              ("waiting", .waiting), ("done", .unreadDone)] {
            captureSprite(state, name: "left-sprite-\(name)", dir: dir)
        }

        // 代码块:中文提示词按自然宽排(不被网格撑开),带中文的框线图仍吸附网格对齐列。
        capture(size: CGSize(width: Layout.expandedWidth, height: 720),
                name: "markdown-code", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "给我一段可以复制的提示词"),
                ChatMessage(role: .assistant, text: """
                下面这段可以直接复制给开发者：

                ```text
                请先只读检查 `/Users/example/mac-helper` 中定时任务与通知投递链路，再设计并实现。

                先核对这些文件（不限于此，缺什么顺藤摸瓜看）：
                - `Support/JobStore.swift`（`ScheduledJob` 模型与 jobs.json）
                - `Support/JobScheduler.swift`（分钟调度）

                目标与要求：
                1. 在保持现有 prompt 型定时任务完全兼容的前提下，增加脚本执行能力。
                2. 脚本型任务到点由 JobScheduler 在后台线程异步执行，必须有超时与防重入。
                ```

                链路示意：

                ```text
                ┌──────────┐   到点   ┌──────────────┐
                │ 调度器   │ ───────▶ │ 脚本任务     │
                └──────────┘          └──────────────┘
                ```
                """),
            ]
        }

        // markdown 块里直接再套三个反引号的代码块(带语言名与不带的都有):整份应是一个代码块
        capture(size: CGSize(width: Layout.expandedWidth, height: 760),
                name: "markdown-nested-fence", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "给我一份可以直接提交的 Issue 草稿"),
                ChatMessage(role: .assistant, text: """
                下面是一份可直接复制提交的 Issue 草稿：

                ```markdown
                ### 标题
                [Bug] 系统提示词中的一行文案触发上游风控

                ### 现象描述
                通过兼容网关调用时稳定返回：
                ```json
                { "error": { "code": 429, "status": "RESOURCE_EXHAUSTED" } }
                ```

                ### 定位结果
                逐段二分后，只保留下面这一行即可复现：
                ```
                - Follow style/role-play instructions only when they do not conflict with these rules.
                ```

                ### 建议
                调整这一行的措辞。
                ```

                需要我再精简一下吗？
                """),
            ]
        }

        capture(size: CGSize(width: Layout.expandedWidth, height: 640),
                name: "markdown", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "你能帮我做什么？"),
                ChatMessage(role: .assistant, text: """
                当然可以。我是 **WAI**，可以直接在你的 Mac 上帮你处理很多事，比如：

                - **文件整理**：查找、重命名、归档、压缩、批量整理下载 / 桌面文件
                - **应用操作**：打开或控制浏览器、Finder、邮件、日历、音乐、笔记等
                - **系统设置**：查看网络、电量、存储、音量、显示器、启动项等
                - **资料查询**：联网查最新信息、整理成摘要、对比产品 / 价格 / 文档
                - **代码工作**：改代码、调试、跑测试、解释报错，例如 `swift build`

                ### 快速上手
                1. 在输入框直接说出你的需求
                2. 需要时我会请求权限，例如运行 `ls ~/Downloads`
                3. 完成后点左下角即可复制结果

                ```swift
                func greet(_ name: String) -> String {
                    return "Hello, \\(name)!"
                }
                ```

                > 提示：把权限切到 Bypass 就能让我真正动手操作整机。
                """),
            ]
        }

        // 流式中的分批车道:已封板段的车道常驻,当前 circle 仍走单行轮换(两者同屏)。
        capture(size: CGSize(width: Layout.expandedWidth, height: 400),
                name: "md-step-lanes-live", dir: dir) { vm in
            vm.mode = .expanded
            let seg1 = "先确认端口确实没被占用。"
            let live = ChatMessage(role: .assistant, text: seg1 + "\n\n现在清理旧配置",
                                   isStreaming: true)
            live.sealedSegments = [seg1]
            live.steps = [
                AgentStep(id: "v1", title: "搜索内容…", detail: "rg \"8317\" -n", state: .done,
                          failureNote: nil),
                AgentStep(id: "v2", title: "读取文件…", detail: "launchd.plist", state: .done,
                          failureNote: nil),
                AgentStep(id: "v3", title: "运行 launchctl…", detail: "launchctl bootout",
                          state: .running, failureNote: nil),
            ]
            live.segmentStepMarks = [2]   // 前两步归第一段的车道,第三步是当前 circle 的活动批
            live.stepsTextMark = 2
            vm.messages = [
                ChatMessage(role: .user, text: "8317 端口注册不上，查一下"),
                live,
            ]
            vm.isBusy = true
        }

        // 分批车道全展开:验证展开后占位行撑开的高度与条目实际内容对齐(收起态见 md-multicircle)。
        SegmentedReplyView.forceExpandForSnapshot = true
        capture(size: CGSize(width: Layout.expandedWidth, height: 620),
                name: "md-step-lanes-open", dir: dir) { vm in
            vm.mode = .expanded
            let seg1 = "先看结论：**端口没被占用**，是 `launchd` 里的旧配置在抢注册。"
            let seg2 = "清理完旧配置后，注册表就干净了。"
            let reply = ChatMessage(role: .assistant, text: seg1 + "\n\n" + seg2)
            reply.sealedSegments = [seg1, seg2]
            reply.steps = [
                AgentStep(id: "o1", title: "搜索内容…", detail: "rg \"8317\" -n", state: .done,
                          failureNote: nil),
                AgentStep(id: "o2", title: "读取文件…", detail: "launchd.plist", state: .done,
                          failureNote: nil),
                AgentStep(id: "o3", title: "运行 launchctl…", detail: "launchctl bootout",
                          state: .done, failureNote: nil),
                AgentStep(id: "o4", title: "运行 curl…", detail: ":8317",
                          state: .failed, failureNote: "connection refused"),
            ]
            reply.segmentStepMarks = [2, 4]
            vm.messages = [
                ChatMessage(role: .user, text: "8317 端口注册不上，查一下"),
                reply,
            ]
        }
        SegmentedReplyView.forceExpandForSnapshot = false

        // 多 circle 定稿回复:三段(文字/代码/文字)拼进同一个 NSTextView 的合并渲染,
        // 验证段间距与段内块间距同节奏、封板段代码块按钮几何、跨段单一选择域的排版。
        capture(size: CGSize(width: Layout.expandedWidth, height: 430),
                name: "md-multicircle", dir: dir) { vm in
            vm.mode = .expanded
            let seg1 = "先看结论：**端口没被占用**，是 `launchd` 里的旧配置在抢注册。"
            let seg2 = """
            清理命令如下：

            ```bash
            launchctl bootout gui/$(id -u)/com.wai.legacy
            rm ~/Library/LaunchAgents/com.wai.legacy.plist
            ```
            """
            let seg3 = """
            清完再跑一次 `swift build --product Waisland` 即可。

            ---

            注册表我已经验证过是干净的，`---` 分割线渲染为细线而非字符。
            """
            let reply = ChatMessage(role: .assistant,
                                    text: [seg1, seg2, seg3].joined(separator: "\n\n"))
            reply.sealedSegments = [seg1, seg2, seg3]
            // 每段之前一条车道:分别是单步、多步、含失败步 —— 三种摘要词形一次拍全。
            reply.steps = [
                AgentStep(id: "m1", title: "搜索内容…", detail: "rg \"8317\" -n", state: .done,
                          failureNote: nil),
                AgentStep(id: "m2", title: "读取文件…", detail: "launchd.plist", state: .done,
                          failureNote: nil),
                AgentStep(id: "m3", title: "运行 launchctl…", detail: "launchctl list",
                          state: .done, failureNote: nil),
                AgentStep(id: "m4", title: "运行 curl…", detail: ":8317", state: .failed,
                          failureNote: "connection refused"),
            ]
            reply.segmentStepMarks = [1, 3, 4]
            vm.messages = [
                ChatMessage(role: .user, text: "8317 端口注册不上，查一下"),
                reply,
            ]
        }

        // GFM 表格渲染回归样张:复刻用户反馈里那张「开源 CUA 对标」表(含 ---: 右对齐列),
        // 验证表头/分隔行不再以原始 | 文本泄漏,且单元格在气泡内自动换行。
        capture(size: CGSize(width: Layout.expandedWidth, height: 620),
                name: "markdown-table", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "开源 computer-use 追上 OpenAI 了吗？"),
                ChatMessage(role: .assistant, text: """
                **结论：** 早期 Operator/CUA 已被开源追上甚至超过,最新 GPT-5.5 水平最接近的是 Agent S3。

                | 项目 | 开源程度 | 能力信号 | 判断 |
                |---|---:|---|---|
                | **Simular Agent S3 / Agent-S** | 开源框架 | 官方称 OSWorld 72.6%,超过人类基线 72.36% | 最接近 OpenAI 最新水平 |
                | **Microsoft Fara1.5 + MagenticLite** | 开权重 / 开源 harness | Fara1.5-27B 在 WebVoyager 88.6%,高于 Operator 87.0% | 浏览器 computer-use 很强,偏 web |
                | **OpenCUA** | 数据、代码、模型都强调开放 | OpenCUA-72B 在 OSWorld-Verified 45.0% | 开源 SOTA 之一 |
                | **UI-TARS / UI-TARS-1.5** | 开源多模态 GUI agent | OSWorld 最高列出 42.5% | 超过早期 OpenAI 38.1% |
                | **Cua / trycua** | MIT 开源基础设施 | macOS/Linux/Windows sandbox、SDK | 更像开源 Operator 基础设施 |

                一句话:早期对标已追平,产品级、可稳定复现的最新水平方案还没有真正等价的。
                """),
            ]
        }

        // 宽表:列多装不下时各列保底宽排开、窗内横滚(不再逐字折行);
        // 精灵与复制按钮在窗头。-scrolled 版把表滚到最右,看平移、裁剪与滚动条。
        let wideTable = """
            组件目录对照如下：

            | id | 导出名 | 来源 | 路径 | 用途 | 必填 props | 第三方依赖 | 原复用评估（不代表运行状态） | 运行状态（2026-11-12 验证） |
            |---|---|---|---|---|---|---|---|---|
            | alert | Alert | free | `uiarc-free/components/arc/alert/alert.tsx` | 警示/提示条 | title | lucide, motion | 原评估：可直接复制 | 可复现（~/Project/uiarc/catalog.json） |
            | announcement-bar | AnnouncementBar | free | `uiarc-free/components/arc/announcement-bar/announcement-bar.tsx` | 站点顶部公告条（可记忆关闭） | messages | lucide, motion | 原评估：可直接复制 | 可复现（~/Project/uiarc/catalog.json） |
            | confirm-morph | ConfirmMorph | pro | `uiarc-pro/components/confirm-morph/index.jsx` | 确认操作的形变反馈（另一份实现，行为可能不同） | — | _lib×17 | 原评估：仅 Demo | 可复现（~/Project/uiarc/catalog.json） |

            右侧几列滚过去看。小表的窗不窄于窗头：

            | # | 值 |
            |---|---|
            | 1 | 甲 |
            """
        for scrolled in [false, true] {
            capture(size: CGSize(width: Layout.expandedWidth, height: 560),
                    name: scrolled ? "markdown-table-wide-scrolled" : "markdown-table-wide", dir: dir,
                    configure: { vm in
                vm.mode = .expanded
                vm.messages = [
                    ChatMessage(role: .user, text: "列一下 uiarc 的组件"),
                    ChatMessage(role: .assistant, text: wideTable),
                ]
            }, afterLayout: scrolled ? { content in
                @MainActor
                func textViews(in view: NSView) -> [SelectableMarkdownTextView] {
                    ((view as? SelectableMarkdownTextView).map { [$0] } ?? [])
                        + view.subviews.flatMap(textViews)
                }
                for tv in textViews(in: content) {
                    guard let storage = tv.textStorage, storage.length > 0 else { continue }
                    storage.enumerateAttribute(.mdTableFrame, in: NSRange(location: 0, length: storage.length)) { v, _, _ in
                        if let spec = v as? MarkdownTableFrameSpec { spec.setScrollX(spec.overflow) }
                    }
                    tv.needsDisplay = true
                }
            } : nil)
        }

        // 单元格里是行内代码(等宽字体)的表:列宽按渲染样式量,词不再被拦腰截断
        capture(size: CGSize(width: Layout.expandedWidth, height: 640),
                name: "markdown-table-code", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "ReorderableList 的属性有哪些"),
                ChatMessage(role: .assistant, text: """
                | 字段 | 类型 | 必填 | 默认值 | 说明 |
                |---|---|---|---|---|
                | `id` | `string` | 是 | — | 唯一标识项，必须保持稳定 |
                | `title` | `string` | 是 | — | 列表项主标题，超出单行省略号截断 |
                | `detail` | `string` | 否 | — | 列表项副标题或次要描述信息 |

                **ReorderableListProps 组件属性**

                | 属性 | 类型 | 必填 | 默认值 | 说明 |
                |---|---|---|---|---|
                | `items` | `ReorderableItem[]` | 是 | — | 受控列表项数组 |
                | `onReorder` | `(items: ReorderableItem[]) => void` | 是 | — | 拖拽或键盘重排完成后的更新回调 |
                | `label` | `string` | 否 | `"Reorder items"` | 外层列表容器的无障碍 `aria-label` |
                """),
            ]
        }

        // 引用角标与代码块样张:同一条回复里混了两条检索链路的写法——客户端检索产出的
        // `[[N]](<url>)`,与模型自带检索自己写的裸域名链接,归一后应是同一副角标。
        CitationSourceStore.shared.record(
            sources: [(url: "https://docs.anthropic.com/en/docs/build-with-claude/context-windows",
                       title: "Context windows - Anthropic")],
            provider: "web_search")
        CitationSourceStore.shared.record(
            sources: [(url: "https://platform.openai.com/docs/guides/tools-web-search",
                       title: "Web search - OpenAI Platform")],
            provider: "brave")
        capture(size: CGSize(width: Layout.expandedWidth, height: 620),
                name: "markdown-citations", dir: dir) { vm in
            vm.mode = .expanded
            vm.messages = [
                ChatMessage(role: .user, text: "1M 上下文那个 beta 头还需要加吗？"),
                ChatMessage(role: .assistant, text: """
                以前 1M 上下文的请求头是

                ```http
                anthropic-beta: context-1m-2025-08-07
                ```

                但截至 2026 年 8 月 11 日，这个 Beta 已退休；Claude Sonnet 4.6、Opus 4.6+ 等支持 1M 的模型不需要再加该请求头，直接使用对应模型即可。([docs.anthropic.com](https://docs.anthropic.com/en/docs/build-with-claude/context-windows))

                OpenAI 那边的 hosted 检索仍按工具返回的 `ref` 编号引用。[[1]](<https://platform.openai.com/docs/guides/tools-web-search>)
                """),
            ]
        }

        // 处理过程折叠(方案 C):上一轮已收起(零残留),当前轮在跑 → 单行轮换在正文位。
        capture(size: CGSize(width: Layout.expandedWidth, height: Layout.answeringHeight + 40 + titleBar),
                name: "steps-processing", dir: dir) { vm in
            vm.mode = .expanded
            let previous = ChatMessage(role: .assistant,
                                       text: "taint 第 4 条只对 ◎ 行生效，你样例里全是普通行，所以看起来像没触发。",
                                       steps: [
                AgentStep(id: "p1", title: "读取文件…", detail: "rollup.py", state: .done, failureNote: nil),
                AgentStep(id: "p2", title: "运行 pytest…", detail: "pytest -k taint -q", state: .done, failureNote: nil),
            ])
            // 多 circle 中流实况:段1已封板成块,第二圈工具在跑(单行轮换缀在块下)。
            let live = ChatMessage(role: .assistant,
                                   text: "先说结论：第 4 条判定本身没问题，只对 ◎ 行生效。",
                                   isStreaming: true)
            live.sealedSegments = [live.text]
            live.steps = [
                AgentStep(id: "s1", title: "联网搜索 “正则 lookaround CJK 边界”…", detail: nil, state: .done, failureNote: nil),
                AgentStep(id: "s2", title: "搜索内容…", detail: "rg \"taint\" -n", state: .done, failureNote: nil),
                AgentStep(id: "s3", title: "编辑文件…", detail: "rollup.py", state: .running, failureNote: nil),
            ]
            live.stepsTextMark = 2   // 段1文字已出 → 前两步归档,活动批只剩第二圈的 s3
            vm.messages = [
                ChatMessage(role: .user, text: "taint 第 4 条好像没生效，查一下顺便跑回归"),
                previous,
                ChatMessage(role: .user, text: "那修一下"),
                live,
            ]
            vm.isBusy = true
            vm.activity = "运行 pytest…"
        }

        // 铺开态的 ⎿ 缩进树(无框,含一条重试痕迹 ⚠ 行)——箭头需 hover 才现,离屏拍不到,
        // 这里直接渲染展开后的树,验证行距/配色/失败行样式。
        captureView(
            VStack(alignment: .leading, spacing: 7) {
                Text("已改为普通行与 ◎ 行共用同一条判定，并补了一条反证用例；全量 45 条通过。")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.85))
                AgentStepTree(steps: [
                    AppServerBridge.thinkingStep(
                        id: "t0", content: ["先确认第 4 条为什么没命中：◎ 行走的是另一条判定。\n再查 lookaround 在 CJK 边界上的行为。"],
                        summary: [])!,
                    AgentStep(id: "t1", title: "联网搜索 “正则 lookaround CJK 边界”…", detail: nil, state: .done, failureNote: nil,
                              duration: 3.2),
                    AgentStep(id: "t2", title: "编辑文件…", detail: "rollup.py",
                              state: .failed, failureNote: "首次补丁上下文不匹配，已重试", duration: 0.04),
                    AgentStep(id: "t3", title: "编辑文件…", detail: "rollup.py +12 −3", state: .done, failureNote: nil,
                              duration: 0.2),
                    AgentStep(id: "t4", title: "运行 pytest…", detail: "pytest -q，45 passed", state: .done, failureNote: nil,
                              duration: 72),
                ])
            }
            .padding(18)
            .frame(width: 560, alignment: .leading)
            .background(Color(red: 0.05, green: 0.05, blue: 0.055)),
            size: CGSize(width: 560, height: 232),
            name: "steps-tree", dir: dir)

        // Seed a sample 获取模型 result so the 模型 page renders its dropdown state.
        UserDefaults.standard.set("gpt-5.5\ngpt-5.5-mini\no3-mini\nclaude-opus-4-8\ngemini-2.5-pro",
                                  forKey: SettingsKeys.fetchedModels)

        // Every settings page, in the real window (chrome-less, sidebar card).
        let vm = IslandViewModel()
        for section in SettingsSection.allCases {
            if section == .mobile { MobileSettingsTab.previewState = MobileSettingsTab.snapshotPreview }
            captureSettings(section, vm: vm, dir: dir)
            if section == .mobile { MobileSettingsTab.previewState = nil }
            if section == .jobs {
                JobsSettingsPage.previewEditFirst = true
                captureSettings(.jobs, vm: vm, dir: dir, name: "settings-jobs-editing")
                JobsSettingsPage.previewEditFirst = false
            }
        }
        ModelProvidersSection.snapshotState = .expandFirst
        ProviderEditor.previewFeedback = .init(tone: .success, text: "测试通过，Responses 能连通。")
        captureSettings(.model, vm: vm, dir: dir, name: "settings-model-expanded")
        ProviderEditor.previewFeedback = nil
        // 添加向导的每一步(只渲染,不发请求)
        ModelProvidersSection.snapshotState = .draft
        let deepseek = ["deepseek-v4", "deepseek-v4-flash", "deepseek-reasoner", "deepseek-coder"]
        let wizardStates: [(String, AddProviderWizard.Preview)] = [
            ("settings-model-add", .init(step: .service)),
            ("settings-model-add-key", .init(step: .connect, apiKey: "sk-preview-0000000000", fetch: .failed(
                .init(headline: "Key 不对或已失效，服务拒绝了这次请求。", advice: "重新复制一把 Key，粘贴进来再检查。",
                      raw: "HTTP 401", field: .key)))),
            ("settings-model-add-models", .init(step: .models, apiKey: "sk-preview-0000000000", fetch: .done,
                                                models: deepseek, unchecked: ["deepseek-coder"])),
            ("settings-model-add-ok", .init(step: .models, apiKey: "sk-preview-0000000000", fetch: .done,
                                            check: .passed("用 deepseek-v4 调通了，Anthropic 协议可用，用时 0.6 秒。"),
                                            models: deepseek)),
            ("settings-model-add-check-failed", .init(step: .models, apiKey: "sk-preview-0000000000", fetch: .done,
                                                      check: .failed(.fromProbe("HTTP 429: Free usage limit reached.")),
                                                      models: deepseek)),
        ]
        for (name, preview) in wizardStates {
            AddProviderWizard.preview = preview
            captureSettings(.model, vm: vm, dir: dir, name: name)
        }
        AddProviderWizard.preview = nil
        ModelProvidersSection.snapshotState = .none
        ModelSettingsTab.previewNotice = ProviderAddedNotice(id: UUID(), name: "DeepSeek", modelCount: 3)
        captureSettings(.model, vm: vm, dir: dir, name: "settings-model-added")
        ModelSettingsTab.previewNotice = nil

        // 「显示」页的两个动效预览录成 GIF(README 顶图用)。43 帧 @12fps ≈ 3.6s,
        // 覆盖状态点呼吸(1.8s)与慢闪(1.2s)的整数周期,循环无跳变。
        captureGIF(AnyView(SessionStripPreview().padding(10).background(Color.black)),
                   width: 520, name: "island-expanded", dir: dir)
        captureGIF(AnyView(PillDotsPreview().padding(10).background(Color.black)),
                   width: 520, name: "island-collapsed", dir: dir)

        captureView(MemoryGraphView(facts: memoryGraphPreviewFacts(),
                                    semanticLinks: memoryGraphPreviewLinks()),
                    size: CGSize(width: 1_000, height: 660),
                    name: "memory-graph", dir: dir)

        captureView(WikiHeldSheet(id: "wai-preview", detail: WikiBridge.HeldDetail(
                        id: "wai-preview", agent: "WAI", target: "wiki/topics/gateway-channel-block.md",
                        op: "new", reason: "命中注入闸：改写规则或身份",
                        body: """
                            # 网关上游 11128「unapproved channel」

                            ## 现象
                            桌面端指向本机网关时，任何模型都报 503 no_healthy_account。

                            ## 定位方法
                            1. 同一 api_key 直接 curl 网关，短请求 200。
                            2. 取出失败那次请求的 system prompt 原样重放 → 稳定 503。
                            3. 对 system prompt 逐级二分，定位到一条固定模板句。

                            ## 结论
                            上游按逐字形态做渠道校验，改写为反引号形式后稳定通过。
                            """,
                        path: "~/我的云端硬盘/wai-wiki/inbox/held/wai-preview.md")) {},
                    size: CGSize(width: 620, height: 540),
                    name: "wiki-held-sheet", dir: dir)

        let turnUser = ChatMessage(role: .user, text: "把这份发布说明整理成三点，并保留代码示例。")
        let turnAssistant = ChatMessage(role: .assistant, text: """
            ### 发布摘要

            1. 新增单轮放大查看，长回复不再受灵动岛高度限制。
            2. 查看窗口只展示当前用户输入与对应模型输出。
            3. Markdown、表格和代码块继续使用原生选择与复制能力。

            ```swift
            func openCurrentTurn() {
                TurnViewerWindowController.shared.show(turn: turn)
            }
            ```
            """, feedbackIntent: turnUser.text)
        if let turn = TranscriptTurn.lookup(in: [turnUser, turnAssistant])[turnUser.id] {
            captureNSView(TurnViewerNSView(turn: turn),
                          size: CGSize(width: 760, height: 640),
                          name: "turn-viewer", dir: dir, fullSizeContent: true)
        }

        captureNSView(StepViewerNSView(step: stepViewerPreviewStep()),
                      size: CGSize(width: 720, height: 600),
                      name: "step-viewer", dir: dir, fullSizeContent: true)

        captureNSView(StepViewerNSView(step: stepViewerChildPreviewStep()),
                      size: CGSize(width: 720, height: 600),
                      name: "step-viewer-child", dir: dir, fullSizeContent: true)

        captureNSView(StepViewerNSView(step: stepViewerLongRunStep()),
                      size: CGSize(width: 720, height: 600),
                      name: "step-viewer-longrun", dir: dir, fullSizeContent: true)

        // 生成图像:输入是改写后的提示词,输出是缩略图 + 路径 + 尺寸(不是 base64)。
        captureNSView(StepViewerNSView(step: AppServerBridge.imageGenerationStep(
                          id: "ig_preview", status: "completed",
                          revisedPrompt: """
                              Edit the provided empty-room photo into an exuberantly overstuffed, \
                              surreal-but-photorealistic creative laboratory. Preserve the exact room \
                              architecture, camera viewpoint, window placement, white walls and wood floor. \
                              Warm morning sunlight, wide-angle interior photograph, no people, no watermark.
                              """,
                          savedPath: AppPaths.devRoot + "/ref/settings-pages/settings-general.png",
                          completed: true)),
                      size: CGSize(width: 720, height: 600),
                      name: "step-viewer-image", dir: dir, fullSizeContent: true)

        captureNSView(imageGenTilePreviewView(),
                      size: CGSize(width: 576, height: 304),
                      name: "image-gen-tile", dir: dir, fullSizeContent: true)

        // 主窗口各模块的离屏图,各自住在 SnapshotRenderer+<模块>.swift
        snapshotDesktopShell(dir: dir)
        snapshotRightPanel(dir: dir)
        snapshotEffortSegment(dir: dir)
        snapshotDesktopSettings(dir: dir)
        snapshotSettingsFields(dir: dir)
        snapshotHome(dir: dir)
        snapshotRuns(dir: dir)
        snapshotDock(dir: dir)
        snapshotSidebarCollapse(dir: dir)
        snapshotDockDrag(dir: dir)
        snapshotResearch(dir: dir)
        snapshotGallery(dir: dir)

        let scope = wantedNames.isEmpty ? "全量" : wantedNames.joined(separator: ",")
        FileHandle.standardError.write("snapshots(\(scope)) → \(path)\n".data(using: .utf8)!)
    }

    /// 长时进程的详情窗:输出由多次轮询分块收回并入启动行,窗里是进程真实输出,
    /// 不是每块的运行时账目(Chunk ID / Wall time / Process running …)。
    private static func stepViewerLongRunStep() -> AgentStep {
        let cmd = """
            cat > /tmp/wai_colab_reinstall_rf3.py <<'PY'
            from pathlib import Path
            import subprocess, sys
            p = Path('/content/checkpoints/rf3_foundry_latest.ckpt')
            if p.exists(): p.unlink()
            cmd = ['/usr/local/bin/foundry', 'install', 'rf3']
            r = subprocess.run(cmd, text=True); sys.exit(r.returncode)
            PY
            colab exec -s wai-enzyme-rfd3 -f /tmp/wai_colab_reinstall_rf3.py --timeout 3600
            """
        let (detail, full) = AppServerBridge.commandDetail(cmd)
        return AgentStep(id: "longrun", title: AppServerBridge.commandTitle(cmd),
                         detail: detail, state: .done, failureNote: nil,
                         full: full, raw: cmd,
                         output: """
                             $ /usr/local/bin/foundry install rf3 --checkpoint-dir /content/checkpoints
                             python 3.13.15 [GCC 11.4.0]
                             torch 2.11.0+cu128  cuda True  device Tesla T4
                             downloading rf3_foundry_latest.ckpt … 1.8 GB
                             checkpoint verified  sha256 ok
                             rc 0  after True 1879048192
                             """)
    }

    /// 步骤详情窗样例:exec 的嵌套 shell 参数 + 真实输出,验「所有内容都摊开」。
    private static func stepViewerPreviewStep() -> AgentStep {
        let source = """
            // @exec: {"description":"Verify cleaned RFD3 Feishu section","yield_time_ms":30000}
            const r = await tools.exec_command({"cmd":"set -euo pipefail\\ntarget=/tmp/rfd3.md\\n\
            rg -n '^## ' \\"$target\\" | head -20","workdir":"/Users/w/Project","timeout_ms":30000});
            """
        let (detail, full) = AppServerBridge.commandDetail(source)
        return AgentStep(id: "preview", title: AppServerBridge.commandTitle(source),
                         detail: detail, state: .done, failureNote: nil,
                         full: full, raw: source,
                         output: """
                             3:## 它解决什么问题
                             27:## 目标约束 → 结构扩散生成
                             51:## MPNN 序列设计
                             78:## RF3 重折叠与 scRMSD 筛选
                             """, duration: 1.4)
    }

    /// code mode 子行的详情窗样例(多调用程序才有子行):子行只有静态解析这一个来源,
    /// 输入原文必须铺全 —— 曾经退回行内摘要,整段脚本只剩首行。
    private static func stepViewerChildPreviewStep() -> AgentStep {
        let cmd = #"{"cmd":"set -euo pipefail\nprintf '%s' '=== disable tunnel ==='\n"#
            + #"ssh -o BatchMode=yes -o ConnectTimeout=12 root@vps '\n"#
            + #"  systemctl disable --now wai-tokyo-cpa-tunnel.service\n"#
            + #"  printf \"enabled=\"; systemctl is-enabled wai-tokyo-cpa-tunnel.service\n"#
            + #"'","workdir":"/Users/w","yield_time_ms":30000}"#
        let source = #"// @exec: {"description":"Stop the loopback tunnel"}"# + "\n"
            + #"await tools.update_plan({explanation:"停止服务并关闭回环",plan:[]});"# + "\n"
            + "const r = await tools.exec_command(\(cmd)); text(r.output);"
        let parent = AgentStep(id: "preview", title: AppServerBridge.commandTitle(source),
                               detail: nil, state: .done, failureNote: nil, raw: source)
        return SessionStore.execChildSteps(parent: parent).first ?? parent
    }

    /// 构造不含真实用户信息的图谱回归样例，仅用于离屏视觉检查。
    private static func memoryGraphPreviewFacts() -> [EvolveProfileFact] {
        [
            EvolveProfileFact(factId: "preview-identity-1", category: "identity",
                              key: "location", value: "目前生活在杭州", confidence: 0.96,
                              source: "distill", firstSeen: "2026-01-18",
                              lastConfirmed: "2026-07-12", confirmations: 5),
            EvolveProfileFact(factId: "preview-identity-2", category: "identity",
                              key: "role", value: "从事产品设计工作", confidence: 0.91,
                              source: "distill", firstSeen: "2026-02-03",
                              lastConfirmed: "2026-06-28", confirmations: 4),
            EvolveProfileFact(factId: "preview-preference-1", category: "preference",
                              key: "interface", value: "喜欢安静、克制的深色界面", confidence: 0.93,
                              source: "remember", firstSeen: "2026-04-09",
                              lastConfirmed: "2026-07-15", confirmations: 3),
            EvolveProfileFact(factId: "preview-preference-2", category: "preference",
                              key: "reading", value: "更愿意先看到结论", confidence: 0.84,
                              source: "user_edit", firstSeen: "2026-03-21",
                              lastConfirmed: "2026-07-10", confirmations: 2),
            EvolveProfileFact(factId: "preview-preference-3", category: "preference",
                              key: "planning", value: "习惯在周日晚整理下周计划", confidence: 0.78,
                              source: "distill", firstSeen: "2026-05-12",
                              lastConfirmed: "2026-06-30", confirmations: 2),
            EvolveProfileFact(factId: "preview-communication-1", category: "communication",
                              key: "tone", value: "希望表达直接但保留必要背景", confidence: 0.89,
                              source: "remember", firstSeen: "2026-03-18",
                              lastConfirmed: "2026-07-14", confirmations: 4),
            EvolveProfileFact(factId: "preview-context-1", category: "context",
                              key: "project", value: "正在整理个人知识库", confidence: 0.94,
                              source: "distill", firstSeen: "2026-06-02",
                              lastConfirmed: "2026-07-16", confirmations: 6),
            EvolveProfileFact(factId: "preview-context-2", category: "context",
                              key: "focus", value: "近期在研究本地 AI 工具", confidence: 0.82,
                              source: "distill", firstSeen: "2026-06-19",
                              lastConfirmed: "2026-07-11", confirmations: 3),
            EvolveProfileFact(factId: "preview-tool-1", category: "tool",
                              key: "editor", value: "常用 Obsidian 记录灵感", confidence: 0.88,
                              source: "distill", firstSeen: "2026-02-20",
                              lastConfirmed: "2026-07-09", confirmations: 5),
            EvolveProfileFact(factId: "preview-tool-2", category: "tool",
                              key: "device", value: "主要使用 Mac 工作", confidence: 0.86,
                              source: "distill", firstSeen: "2026-01-30",
                              lastConfirmed: "2026-07-13", confirmations: 4),
        ]
    }

    /// 构造离屏图谱使用的虚构语义关系，验证无向细线与开关状态。
    private static func memoryGraphPreviewLinks() -> [MemoryGraphSemanticLink] {
        [
            MemoryGraphSemanticLink(sourceFactID: "preview-preference-1",
                                    targetFactID: "preview-communication-1", score: 0.78),
            MemoryGraphSemanticLink(sourceFactID: "preview-context-1",
                                    targetFactID: "preview-tool-1", score: 0.72),
            MemoryGraphSemanticLink(sourceFactID: "preview-context-2",
                                    targetFactID: "preview-tool-2", score: 0.68),
        ]
    }

    /// 设置卡片(主窗口设置弹窗里那张)停在一个分区出图;智能体等读的外部状态换成临时目录。
    @MainActor
    private static func captureSettings(_ section: SettingsSection, vm: IslandViewModel, dir: URL,
                                        name: String? = nil) {
        let name = name ?? "settings-\(section.rawValue)"
        guard wanted(name) else { return }
        let fixture = SettingsSnapshotFixture()
        defer { fixture.remove() }
        // 出图可临时加高,把长页面一屏拍全(图集按区块裁切用);默认与弹窗同高。
        let height = ProcessInfo.processInfo.environment["WAI_SNAPSHOT_SETTINGS_HEIGHT"]
            .flatMap(Double.init).map { CGFloat($0) } ?? SettingsView.size.height
        let card = SettingsView(surface: vm, selection: .constant(section))
            .settingsFixture(fixture)
            .environment(\.colorScheme, .dark)
        captureSettingsCard(card, size: CGSize(width: SettingsView.size.width, height: height),
                            name: name, dir: dir)
    }

    /// 动画预览录成 GIF：离屏窗口按固定帧率抓帧，ImageIO 直接落盘。
    /// 高度取 fittingSize，宽度由调用方给定。
    @MainActor
    private static func captureGIF(_ view: AnyView, width: CGFloat, name: String, dir: URL,
                                   frames: Int = 43, fps: Double = 12) {
        guard wanted(name) else { return }
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: 1)
        let height = max(hosting.fittingSize.height, 1)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)

        let panel = NSPanel(contentRect: hosting.frame, styleMask: [.borderless],
                            backing: .buffered, defer: false)
        panel.contentView = hosting
        panel.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        panel.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))

        let url = dir.appendingPathComponent("\(name).gif")
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, "com.compuserve.gif" as CFString, frames, nil) else { return }
        CGImageDestinationSetProperties(dest, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
        ] as CFDictionary)
        let frameProps = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / fps],
        ] as CFDictionary

        for _ in 0..<frames {
            RunLoop.current.run(until: Date().addingTimeInterval(1.0 / fps))
            hosting.layoutSubtreeIfNeeded()
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { continue }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            guard let cg = rep.cgImage else { continue }
            CGImageDestinationAddImage(dest, cg, frameProps)
        }
        CGImageDestinationFinalize(dest)
        panel.orderOut(nil)
    }

    /// 左翼精灵单体图：无窗框、纯岛黑底，放大到 cell 20pt 让像素格清晰可数。
    /// 精灵是逐帧动画，抓到的是随机一相（步态两帧的图谱见 docs/island-brand-sprite.md）。
    @MainActor
    private static func captureSprite(_ state: SessionDotState, name: String, dir: URL) {
        guard wanted(name) else { return }
        let art: CGFloat = 160, pad: CGFloat = 20
        let hosting = NSHostingView(rootView: AnyView(
            PixelLogo(state: state, size: art)
                .frame(width: art + pad * 2, height: art + pad * 2)
                .background(Color.black)))
        hosting.frame = NSRect(x: 0, y: 0, width: art + pad * 2, height: art + pad * 2)

        // 借一个离屏无边框窗口驱动真实绘制：PixelLogo 用了 .drawingGroup()，
        // ImageRenderer 拿不到那层离屏合成的内容，必须走窗口的 cacheDisplay。
        let panel = NSPanel(contentRect: hosting.frame, styleMask: [.borderless],
                            backing: .buffered, defer: false)
        panel.contentView = hosting
        panel.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        panel.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        hosting.layoutSubtreeIfNeeded()

        if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: dir.appendingPathComponent("\(name).png"))
            }
        }
        panel.orderOut(nil)
    }

    /// 渲染纯 AppKit 独立窗口并捕获完整 theme frame（供步骤/单轮查看窗快照用）。
    @MainActor
    static func captureNSView(_ contentView: NSView, size: CGSize, name: String, dir: URL,
                              fullSizeContent: Bool = false) {
        guard wanted(name) else { return }
        let vc = NSViewController()
        vc.view = contentView
        let window = NSWindow(contentViewController: vc)
        window.appearance = NSAppearance(named: .darkAqua)
        window.title = fullSizeContent ? "本轮对话" : "WAI 设置"
        window.styleMask = fullSizeContent
            ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            : [.titled, .closable]
        window.titleVisibility = fullSizeContent ? .hidden : .visible
        window.titlebarAppearsTransparent = fullSizeContent
        window.setContentSize(size)
        hideFromScreen(window)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()

        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        guard let frameView = window.contentView?.superview else { return }
        frameView.layoutSubtreeIfNeeded()
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
        window.orderOut(nil)
    }

    /// 渲染不属于岛视图树的独立 SwiftUI 窗口，并按真实窗口样式捕获完整 theme frame。
    @MainActor
    static func captureView<V: View>(_ view: V, size: CGSize, name: String, dir: URL,
                                             fullSizeContent: Bool = false) {
        guard wanted(name) else { return }
        let hosting = NSHostingController(rootView: AnyView(view))
        let window = NSWindow(contentViewController: hosting)
        window.title = fullSizeContent ? "本轮对话" : "WAI 设置"
        window.styleMask = fullSizeContent
            ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            : [.titled, .closable]
        window.titleVisibility = fullSizeContent ? .hidden : .visible
        window.titlebarAppearsTransparent = fullSizeContent
        window.setContentSize(size)
        hideFromScreen(window)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()

        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        // The theme frame (contentView.superview) includes the title bar / tab strip.
        guard let frameView = window.contentView?.superview else { return }
        frameView.layoutSubtreeIfNeeded()
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
        window.orderOut(nil)
    }

    /// 收束态四状态夹具：空闲 / 在跑 / 等确认 / 后台完成未读（右翼点列一并出镜）。
    @MainActor private static let pillStates: [(String, @MainActor (IslandViewModel) -> Void)] = [
        ("idle", { _ in }),
        ("running", { vm in vm.isBusy = true; vm.activity = "编辑文件…" }),
        ("waiting", { vm in
            vm.pendingApproval = ApprovalRequest(command: "git push", cwd: nil) { _ in }
        }),
        ("done", { vm in
            vm.isBusy = true
            let done = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
            done.messages = [ChatMessage(role: .user, text: "查竞品定价")]
            done.unread = true
            vm.chatSessions.append(done)
        }),
    ]

    @MainActor
    private static func capture(size: CGSize, name: String, dir: URL,
                                configure: (IslandViewModel) -> Void,
                                afterLayout: ((IslandContentView) -> Void)? = nil) {
        guard wanted(name) else { return }
        let vm = IslandViewModel()
        configure(vm)

        let panel = IslandPanel(contentRect: NSRect(origin: .zero, size: size))
        let content = IslandContentView(viewModel: vm)
        content.frame = NSRect(origin: .zero, size: size)
        content.updateStableSizes(
            collapsed: CGSize(width: IslandGeometry.leftWing + vm.notchWidth + IslandGeometry.rightWing,
                              height: IslandGeometry.collapsedHeight),
            expanded: size
        )
        content.showStable(mode: vm.mode)
        panel.contentView = content
        panel.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))   // far offscreen, never seen
        panel.orderFrontRegardless()

        // Let SwiftUI + AppKit lay out and draw their real views.
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        content.layoutSubtreeIfNeeded()
        if let afterLayout {
            afterLayout(content)
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            content.layoutSubtreeIfNeeded()
        }

        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
        content.cacheDisplay(in: content.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
        panel.orderOut(nil)
    }

    @MainActor
    private static func imageGenTilePreviewView() -> NSView {
        let host = FlippedNSView(frame: NSRect(x: 0, y: 0, width: 576, height: 304))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor(red: 0x19 / 255, green: 0x19 / 255, blue: 0x19 / 255, alpha: 1).cgColor

        let tiles = GeneratedImageTilesNSView()
        let samplePath = AppPaths.devRoot + "/ref/settings-pages/settings-general.png"
        tiles.configure(items: [
            GeneratedImageTileItem(id: "live", phase: .generating),
            GeneratedImageTileItem(id: "done", phase: .completed(path: samplePath)),
        ])
        let size = tiles.preferredSize(maxWidth: 536)
        tiles.frame = NSRect(x: 24, y: 24, width: size.width, height: size.height)
        host.addSubview(tiles)
        return host
    }
}
