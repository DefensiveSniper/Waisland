# WAI 浏览器端到端基准

33 个任务分成 11 类。比较文案时，A 使用指定提交中的浏览器工具说明和系统提示词，B 使用工作区版本，两组共用桌面测试包。比较浏览器实现时，A、B 各用匹配的内核和桌面包。

## 运行

需要 macOS、Python 3.11+、项目的 Rust 和 Swift 工具链、已安装的自编 CEF，以及由本机当前 CEF 构建的 `build/WAI.app/Contents/Frameworks`。脚本用 APFS 克隆 release-fast 缓存。先运行本地自检。

```sh
python3 -B tools/tests/test_browser_bench.py
```

本地回放可验证直调保留快照正文与元素编号，以及 QuickJS 如何在同一段脚本内检查派发回执、变化行、截断和错误。回放由本地进程生成模型响应，实际调用内核与 CEF。以下命令只访问本地测试页，构建工具可能读取依赖缓存。

```sh
(
  set -e
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  (cd wai && cargo build --profile release-fast -p wai-app-server)
  bash tools/browser-bench/build-host.sh "$work"
  export WAI_BROWSER_BENCH_HOST="$work/BrowserBench.app"
  python3 -B tools/tests/test_browser_bench.py
  python3 -B tools/tests/test_browser_interaction.py
)
```

网关配置文件默认为 `~/.config/wai-browser-bench/gateway.json`。将文件权限设为 600，配置 `base_url`（HTTPS 地址，含 API 前缀，末尾不含 /responses）、`WAI_LOCAL_API_KEY` 和 `wire_api`（responses）。参数 `--gateway` 可指定其他文件。密钥只由本地转发进程读取。

以下命令使用真实网关，会消耗模型额度。默认每个任务运行两次，每组一次。报告目录用新路径。测试只使用合成表单数据和公开页面。

```sh
bash tools/browser-bench/compare.sh 35754d5e "$HOME/.config/wai-browser-bench/run-01" --live --jobs 5
```

- `--only form enter languages` 只跑指定任务。任务名见 [cases.py](cases.py)。
- `--mode mixed` 每类前两项走 Code Mode，第三项直调。可选 `code` 或 `direct` 固定模式。每项两组使用相同模式，先后次序按任务交替。
- 自备两个已编译的内核时，先用 `bash tools/browser-bench/build-host.sh "$work"` 在独立临时目录构建桌面包，再用 `python3 -B tools/browser-bench/bench.py --live --before "$a" --after "$b" --host "$work/BrowserBench.app" --out "$out"`。同一组二进制及运行参数支持从已有目录跳过已完成任务。
- 比较整条调用链时，在两份代码中分别构建内核和桌面包，给上面的命令加 `--before-host "$old/BrowserBench.app"`。此时 `--host` 只供 B 使用。报告记录两组内核与桌面程序的 SHA-256。内核与桌面端的回执格式须匹配。
- `python3 -B tools/browser-bench/report.py "$out"` 从单次记录重新生成 `index.html`、`summary.json` 和 `traces.json`。记录含测试提示、页面片段和模型回答。仅在网关或中继传输中断时，用同一构建、相同参数加 `--only` 把受影响场景两组重跑到 `$out/repeat`，再从父目录生成报告。首跑和补测分别汇总，逐项对比和工具覆盖采用补测后的整对记录。

若本地页实现有误，先用独立 CEF 复现并修复。用原内核和桌面包将受影响任务的两组结果写入 `$out/fixture`，再从父目录生成报告。报告保留修正页的指纹。原目录中的单次文件保留原始失败记录。

## 桌面端耗时

在两份源码中分别执行 `bash tools/browser-bench/build-host.sh "$work" release`，使用不同的临时构建目录。省略第二个参数时使用 Debug。下面的命令只访问回环地址，无需网关。将 `$old` 和 `$new` 指向相同构建模式的两个输出目录，`$out` 指向报告目录。

```sh
python3 -B tools/browser-bench/desktop_cost.py \
    --before-host "$old/BrowserBench.app" --host "$new/BrowserBench.app" \
    --out "$out/desktop.json"
```

两个独立 CEF 进程复用各自的标签。每项预热 3 次，计时从发送工具请求到解析桌面回执。短页、纯按键、95 张图、长页截断、长页完整读取和页底滚动各交替运行 24 对。附快照的点击与按键受渲染帧时序影响，各随机排列 32 对 AB 和 32 对 BA。另在同一标签连续执行 32 次再切换宿主，按 AB、BA、BA、AB 排列，每个场景各 128 对，单列在 `batches`。脚本核对每对的快照正文指纹，比较前统一编号占位符，保存原始耗时和配对差值中位数。报告中的 `ms` 包括本地进程通信。

## 测量边界

测试客户端通过 initialize、thread/start 和 turn/start 启动真实 wai-app-server。内核使用内置提示、工具目录和浏览器工具策略。直调通过 tool_search 发现工具，Code Mode 通过 exec 的工具目录和 QuickJS 调用。每次 island/tool/call 都核对线程、回合、工具名与桌面角色，再调用 DesktopToolDispatcher、BrowserTools、RightPanelModel 和 CEF。临时桌面包只替换 UI 启动入口。测试客户端接管 JSON-RPC 传输，界面交互、会话恢复、人工审批和用户个人配置不参与计时。浏览器使用 auto 权限。独立测试宿主仅对本地测试页和本轮临时目录中的合成附件自动批准文件审批卡，其余文件请求拒绝。

每个任务使用独立 HOME、WAI_HOME、CEF 配置和临时线程。显式打开和导航仅允许本次任务的站点。各组共享同一任务地址，使用不同资料目录。计时从 turn/start 开始，到 turn/completed 结束。既有标签场景先准备两个标签。实时网关请求通过回环地址转发，检查模型和 high 参数。单轮最多 15 次模型请求，超时 210 秒。并发数限制同时运行的任务对。总秒数是各任务耗时之和。

| 类别 | 场景 |
|---|---|
| 导航 | 打开页面、同标签指定地址、后退前进刷新 |
| 表单 | Selenium 填写和勾选、下拉选择、单选与多选 |
| 键盘 | TodoMVC 回车保存、Tab 切换、方向键选择 |
| 动态交互 | Wikipedia 展开列表、延迟候选、异步报价 |
| 阅读 | 长文末尾、表格合计、95 张图的图集 |
| 滚动 | 页尾、二次加载、嵌套容器 |
| 标签 | 查找预置标签、新标签、关闭特定标签 |
| 弹窗和框架 | 新窗口、自动关闭回执、跨源 iframe |
| 视觉 | Canvas 柱状图、SVG 标签、正文与画布混合 |
| 异常恢复 | 挂起图片、换页后更新编号、连接中断后导航到备份页 |
| 通用交互 | 富文本与附件提交、条件等待、截图坐标点击 |

成功要求回合完成、实际执行指定工具、回答包含预期信息，并满足该场景的页面断言。场景中有明确指定的工具，例如正文和截图，适合验证执行能力。独立的页面检查发生在计时后。性能配对只纳入双方通过的任务，首跑成功率保留失败。每个场景只有一对观测，不能把差异直接当作稳定收益。

报告单列打开网页的耗时。非滚动统计在双方通过的配对中剔除页尾、二次加载、嵌套容器三个场景。快照按回执中的 RootWebArea 识别。连续重读要求前后两次都取得同一标签的快照，且后一次单独调用 browser_snapshot。无障碍树文本有变化时，重读可能提供新的证据。前后文本相同也可能有视觉变化。

网关耗时包含从发出请求到响应结束的时间。流式响应与工具执行可能重叠，两者不能直接相加。输出和推理 Token 取自网关返回的用量。

16 个本地任务有独立的终态编号。报告分别记录首次带编号的浏览器回执、该次变化摘录是否含编号、首次在工具输出中携带该编号且得到完整响应的模型请求，以及两次观察之后各有多少浏览器调用。同一段脚本拿到编号后继续操作，计入前者。编号只用于本地核验。脚本字段统计按 exec 源码中的字段名计数，仅能证明提及。工具输出中出现执行状态，说明反馈已进入请求。两者都无法证明模型据此作出了决定。
