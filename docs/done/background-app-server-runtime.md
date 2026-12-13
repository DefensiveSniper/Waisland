# 后台 app-server 运行时与 evolve App 内自动化

## 目标

Waisland 只打包一个 `wai-app-server` 二进制，同时保持前台会话与后台模型任务隔离：

- 前台：`AppServerBridge` 管理长驻 stdio 进程，身份为 `wai-island`。
- 后台：Python 工具为每个任务启动独立 `wai-app-server --session-source exec`，身份为 `wai_exec`。
- 两者不共享 stdin/stdout、thread、审批请求、进程生命周期或 Provider 启动参数。

Swift 通过 `WAI_APP_SERVER` 把 App 包内 helper 的绝对路径传给 Python。开发态依次回退
`wai/target/debug/wai-app-server`、`wai/target/release/wai-app-server`。

## 共享运行时契约

`Sources/tools/runtime/app_server_turn.py` 负责：

1. `initialize → initialized → thread/start → turn/start`。
2. 采集完整的 `item/completed(type=agentMessage)` 文本。
3. 等待 `turn/completed` 或 `turn/failed`。
4. 拒绝/取消后台无法交互处理的审批、用户提问和 MCP elicitation。
5. 有界保存非 JSON stdout、stderr 和协议错误。
6. 回收临时 app-server 进程。
7. 每轮结束后 best-effort 清理超过 7 天的后台落档（首行 `source=exec` 的 rollout）；
   前台岛会话（`vscode`）与无法识别的文件永不触碰。
   后台 turn 的文本当场就被消费，落档只为「后台会话」列表短期可查与 eval 即时拷走。
8. `rollout_dir` 非空时，turn 结束后把本轮落档从 `~/.wai/sessions` 原子搬进产出模块
   自己的目录（skysight → `~/.wai/skysight/sessions`，evolve → `~/.wai/evolve/sessions`）：
   evolve 的语料捕获只扫 `~/.wai/sessions`，后台排气物理隔离出去后，
   `originator` 噪声过滤降级为兜底防线。eval 不搬（要在原地拷 rollout 记分），
   经 `TurnResult.rollout_path` 直接拿到路径。搬移失败留在原地，仍有过滤 + 清理兜底。
   设置里的「后台会话」列表（SessionStore）同时扫描这些模块目录。

终态和文本是两个独立维度：失败 Turn 如果已经产生完整 `agentMessage`，仍返回该文本并保留
`status=failed`。profile/refine/rollup 可以继续交给各自的解析与安全闸；eval 则仍把该任务记为失败。
只有成功终态允许用流式 delta 兜底，失败终态不能把半截 delta 当完整答案。

进程启动、协议读取、timeout 和 close 都属于工具边界：预期的 `OSError`、
`SubprocessError`、协议错误必须收敛为结果/`None`，不能穿透并打断整轮后台管线。

## evolve 自动化生命周期

不再安装 LaunchAgent。`EvolveAutomationScheduler` 只在 Waisland 进程存活期间维护 6 小时 Timer；
应用退出或关闭自进化时停止后续触发并回收受管 pipeline 子进程。

旧 `~/Library/LaunchAgents/com.wai.evolve.plist` 只做一次性迁移：新开关尚未保存时继承旧开启状态，
之后残留 plist 只能被卸载/删除，不能覆盖用户已保存的新开关。

`EvolvePipelineRunner` 用 generation 协调排队、spawn、注册和 stop：

- stop 会递增 generation、取消待执行任务并终止已登记进程。
- spawn 前后都核对 generation。
- stop 若发生在 `Process.run()` 附近，新进程会被立即终止，不会成为孤儿。

## 删除与派生文件

用户删除配方、事实、连招或实体后走 `pipeline.py --render-only`。该路径：

- 不受“启用自进化”总闸影响。
- 只读取现有数据并重建 `COOKBOOK.md`。
- 不 capture、不蒸馏、不调用模型、不更新画像。
- 使用阻塞 flock，若完整 pipeline 正在运行，会在其后重建，避免删除结果被旧快照覆盖。

`COOKBOOK.md` 统一采用同目录临时文件完整写入、`fsync`、`os.replace`。SIGTERM 发生在替换前时，
正式文件仍保持上一版，不会被截成空文件。

## eval 契约

eval 是开发期评测工具，住在根 `tools/eval/`（按约定不随 .app 分发；工程模块仍在
`Sources/tools/` 随包走）。`tools/eval/run.py` 使用相同 app-server 运行时：

- `--bin` 必须是可执行普通文件。
- `--timeout` 可配置，默认 240 秒。
- 失败任务显示 `✗`，最终进程返回非零。
- 原始协议日志为 `<id>.appserver.jsonl`；诊断写入 `<id>.appserver.stderr.log`。

## 验证重点

- 成功 Turn 返回文本。
- failed Turn 保留完整 `agentMessage`，但 `succeeded=false`。
- 非 JSON stdout 被跳过且进入诊断。
- spawn/close timeout 不向上抛。
- 坏字节 stdout 退化为被跳过的非 JSON 行，读线程死亡也会留哨兵，不空等满 deadline。
- 保留期清理只删超期且 `source=exec` 的文件。
- render-only 不进入学习链路。
- 原子替换失败不破坏旧 COOKBOOK。
- eval 拒绝目录/不可执行 `--bin`，失败时不打印成功标记。
