# 后台命令：前台等得住，放后台由模型决定，跑完叫醒发起它的会话

Status: proposed（第一版「跑完叫醒、车道后台状态、起因行」已实现未提交；本稿是第二版，替换第一版的挂起规则）

## Problem

- 第一版之前：`exec_command` 等不到结束的进程留在后台跑，模型一结束这一轮就不知道它什么时候跑完；
  岛把还在跑的命令收成「完成」，迟到的结束事件被旧回合过滤丢掉。第一版已解决（见第 6–8 节，保留）。
- 第一版上线后，12-03 改 PPT、装字体那段会话（`~/.wai/sessions/2026/12/03/rollout-…01a23a58…jsonl`）暴露了新问题：
  - 模型下载 25MB 字体时要的等待是 180、240、300 秒，内核按 `MAX_YIELD_TIME_MS = 30_000`
    （`wai/core/src/unified_exec/mod.rs:64`）悄悄截到 30 秒，一两分钟的下载必然转到后台。
  - 模型在代码模式里调 `tools.exec_command`：`exec` 单元默认 10 秒就交回控制权
    （`wai/code-mode/src/runtime/mod.rs:27-28`，记录里 9 次 `Script running with cell ID … Wall time 11.0 seconds`），
    模型再调 `wait`，每 10 秒多跑一轮模型。
  - 模型以为命令还在自己手上，写了 `sleep 45`、`sleep 60`、`sleep 75`、`sleep 90` 去等，这些命令自己也超过 30 秒，
    又各自变成后台命令。
  - 第一版的挂起规则（命令在它那一轮还在跑时退出、模型没用 `write_stdin` 查，报告挂到这一轮结束）让 6 条报告
    在 05:46 一起到达，内核又起了一轮，模型只能解释成「延迟回执」。05:29 发起、跑了 30 多秒的命令，报告拖到 05:37 才交。
- 停止按钮只结束回合、不杀前台在等的命令；它在那之后退出，第一版会立刻起新一轮，和「停止 = 让用户补充信息」冲突。
- 内核自起的那一轮用了通知轮的标记，和通知轮「正文不上屏、只认 `tell_user`」的改造撞上，正文被藏起来（已修，见第 7 节）。

## 方案

参照 Claude Code：命令默认在前台等到跑完，有上限；放后台是模型主动的选择；后台的输出落盘随时可读；
跑完由系统通知，等条件有专门的工具；前台的等待由工具层拦下，不靠提示词。WAI 与它不同的一处：
前台等到上限时不杀进程，转到后台，跑完照样报告。

### 1. 前台等待

- `exec_command` 默认等到命令结束，上限 5 分钟：`MAX_YIELD_TIME_MS` 改成 `300_000`，`yield_time_ms` 的默认值改成
  `300_000`。模型要的值在 250 毫秒到 5 分钟之间照给，不再截到 30 秒。
- 到上限还没结束：进程转到后台，工具结果写明「已等 5 分钟，命令转到后台，结束时会收到 `<exec_report>`」。
- 代码模式与它一致：`DEFAULT_EXEC_YIELD_TIME_MS`、`DEFAULT_WAIT_YIELD_TIME_MS` 改成 `300_000`，
  脚本里的 `tools.exec_command` 照上面的规则等。
- 等待期间你在会话里发了消息（插话进了这一轮的待处理输入），前台等待提前结束：`exec_command` 返回当前输出、
  进程转到后台；代码模式的 `exec` / `wait` 返回「脚本还在跑」。模型在下一步就看到你的话。
  内核的待处理输入在写入时发一个通知，`collect_output_until_deadline` 与代码模式的让出计时同时等它。
- 停止按钮照旧中断回合；前台在等的命令不杀，转到后台。

### 2. 放后台由模型决定

- `exec_command` 加参数 `background: bool`。为 true 时进程起来后立刻返回进程编号、日志路径，不等输出。
- 加参数 `description: string`（可选）：一句人话写这条命令在做什么，例如「下载 Noto 宋体」。
  协议的命令开始、结束事件与 `ThreadItem::CommandExecution` 带上它（`description`，可缺省），
  岛在车道、任务面板、起因行里显示它；没有时显示命令原文。

### 3. 拦下前台的等待

- `exec_command` 执行前用内核的 tree-sitter-bash 解析（`wai/shell-command/src/bash.rs` 的 `try_parse_shell`，
  已实测能认出 `sleep 45; ls`、`until … do sleep 2; done`、`while`、`for` 里的 `sleep`）。命中下面任一条、
  又没带 `background: true`，直接拒绝：
  - 单独一条 `sleep`，秒数 ≥ 5；
  - `while_statement`、`for_statement` 循环体里有 `sleep`。
- 拒绝的工具结果：「这条命令是在等。等某个条件成立用 `wait_for`；等一条命令跑完，把它放后台（`background: true`），
  或者直接结束这一轮，跑完会收到 `<exec_report>`。」
- 代码模式脚本里的 `setTimeout` 不拦：`exec` / `wait` 改成最多等 5 分钟后，脚本里的等待不再引出模型轮次，
  效果和前台等一条命令相同。

### 4. `wait_for`：等一个条件成立

- 新工具 `wait_for`，参数：
  - `check`：检查命令，退出码 0 算成立，例如 `test -f x`、`curl -sf localhost:3000`；
  - `interval_seconds`：间隔，默认 5，最小 1；
  - `timeout_seconds`：最多等多久，默认 600，最大 3600；
  - `description`：等的是什么。
- 实现：内核把它拼成一条后台命令交给 unified exec（不经第 3 节的拦截）：

  ```
  end=$((SECONDS+<timeout>)); until <check>; do [ $SECONDS -ge $end ] && exit 124; sleep <interval>; done
  ```

  立刻返回编号；之后的显示、停止、报告与后台命令完全一样。退出码 0 报 `matched`，124 报 `timeout`。

### 5. 后台命令的日志

- 进程转到后台的那一刻（调用返回时还活着，或 `background: true`），把 transcript 已有的内容写进
  `$TMPDIR/wai-exec/<线程 id>/<进程编号>.log`，之后的输出边收边追加。路径在工具结果与报告里都给出，
  模型随时用读文件的方式看进度，不用 `write_stdin` 轮询。
- 岛按同一规则算出路径，任务面板读它的末尾几行（第 10 节）。
- 内核启动时删掉 7 天前的日志目录。

### 6. 报告：什么时候交、交什么

替换第一版的挂起规则（删掉 `held_report`、`take_held_exit_reports` 与回合收尾处的交出）：

- 判重不变：进程退出、输出读完后持 `process_store` 锁看登记项。登记项已被拿走（工具调用拿到了退出码，
  或会话收掉了进程）、或有工具调用正在等它（`awaited`）、或已经报告过：不报告。
- 要报告时，登记项不拿走，只记一个 `reported`，之后模型再 `write_stdin` 照样拿到退出码，不会查不到进程。
- 交到哪里：
  - 会话正在跑一轮：注入这一轮，模型在下一步就看到（`inject_if_running`）。不等这一轮结束。
  - 会话空闲：内核自己起一轮（`try_start_turn_if_idle`）。
  - 会话空闲，但这条命令所属的那一轮是被你按停止停下的：只记进历史（`inject_no_new_turn`），不替你起一轮，
    你下次说话时模型一起看到。登记项上记 `owner_interrupted`，在 `abort_all_tasks` 里给那一轮的登记项打上。
- 报告格式：

  ```
  <exec_report call="<call id>" status="completed" exit_code="0" duration="1m51s">
  你之前放到后台的命令已经结束，根据结果继续手上的任务。
  说明：下载 Noto 宋体
  命令：curl -fL … -o NotoSerifCJKsc-Regular.otf
  目录：/tmp/wai_ppt
  完整输出：$TMPDIR/wai-exec/<线程>/<编号>.log
  输出末尾：
  …（最后 30 行）
  </exec_report>
  ```

  `status`：`completed`（退出码 0）、`failed`（非 0，或没跑起来）、`stopped`（你在界面上停的）、
  `matched` / `timeout`（`wait_for`）。模型自己停的不报告。
- 不改协议类型：岛靠迟到的 `item/completed` 回填那一步、靠 `rawResponseItem/completed` 放起因行；
  app-server 对 `<exec_report` 开头的用户消息单独转发这一条（`maybe_emit_exec_report_item_completed`，
  `thread_lifecycle.rs`），其余原始 item 照旧只发给开了 `experimentalRawEvents` 的客户端。

### 7. 岛：接住内核自起的回合

- 桥接层 `routeBackgroundExec` 在旧回合过滤之前分流：岛没有在起、没有在跑的回合时来的 `turn/started`
  是内核起的，`adoptKernelTurn` 建回复流交给会话。
- 会话 `runAgentTurn(…, islandNotice: true, adopting: stream)`：不出用户气泡；它不是通知轮
  （`notice = islandNotice && kernelStream == nil`），正文照常上屏，你这时发的话照常插进去。

### 8. 车道、起因行、重建（第一版，保留）

- `AgentStep.State` 有 `.background`、`.interrupted`；回合收尾时带进程编号的命令收成 `.background`。
  迟到的结束事件按 id 回填原来那一步；内核进程没了，剩下的改成 `.interrupted`。
- 车道标题：这一批里有命令在后台时，画在跑时同款的精灵状态行：精灵、「后台运行中」、说明或命令、已跑时长、步数。
- 起因行是 `CardReceipt.Body.execReport`，画成一行灰字，按报告交到的位置钉段；有 `description` 时写说明。
  `stopped` 写「后台命令 … 被你停了」，`matched` 写「等到了：…」，`timeout` 写「没等到：…，等了 10 分钟」。
- 重建：内核自起的一轮另起一条回复；`<exec_report>` 生成起因行并回填对应那一步；没等到结束的记为已中断。

### 9. 模型知道后台还剩什么

- 每轮开始，内核在这一轮的开发者消息里列出仍在跑的后台命令：编号、说明或命令、已跑多久、日志路径。没有就不加。
- 岛重建出「已中断」的后台命令时，下一轮 `turn/start` 的 `additionalContext` 里告诉模型一次：
  「上次会话结束时这些后台命令被中断了：…」，送到即清。
- 基础指令（`prompt.md`）写明：
  - 三条路：能在 5 分钟内跑完的命令前台直接跑；更长、或你想同时干别的，放后台；等某个条件，用 `wait_for`。
  - 不要用 `sleep` 等（会被拒绝）。
  - 结束一轮时还有后台命令，告诉用户还剩哪些、跑完会接着处理。

### 10. 停止与任务面板

- 新工具 `exec_stop(session_id)`：模型停自己的后台命令，结束后不报告。
- app-server 新请求 `thread/backgroundTerminals/stop`（`threadId`、`processId`）：界面停一条，报 `stopped`。
- 输入框上方的后台任务面板：和子智能体折叠卡同一种样子。每条一行：说明或命令、已跑多久、日志最后 3 行、停止按钮。
  有后台命令时出现，全部结束后收起。

### 11. 会话生命周期

- `ChatSession.hasRunningBackgroundWork` 把还在跑的后台命令算进去。现有的两处判定就此生效：
  - `canHibernate`（`ChatSession.swift:235`）：侧聊、工单 bot 有后台命令时不休眠，不会连进程一起关掉；
  - 主会话静置换线程（`SessionCenter+MainRotation.swift:26`）：有后台命令时不换，报告不会交到换下来的旧线程。
- 会话列表的状态点：有后台命令在跑时显示成「在跑」，用现有的会话进行时样式（`dotState`）。
- 定时任务：一次运行的回合结束时，会话还有后台命令就不收（`finishJobRun` 推迟）；报告叫醒的那一轮结束、
  且没有后台命令了，再记结果、收会话。从首次推迟起最多等 30 分钟，到点停掉剩下的后台命令再收。
- 首页运行卡片：最新一步是前台在跑的命令时，不按 3 分钟没进展变黄（`LiveRun.stallAfter`），
  从这一步开始算超过 5 分钟才变黄。工单 bot 的「没动静」是 10 分钟（`BotCluster.stalledAfter`），不受影响。
- 退出 App、关闭侧聊或工单时还有后台命令在跑：先弹确认，写明会停掉几条、各是什么。

### 12. 文档

- 同步 `prompt.md`、`exec_command` 与新工具的说明、`docs/Architecture/information-flow.html`（按原路径重新发布）、
  `docs/Architecture/tool-surface.html`。

## 验收

自动化：

- 内核集成测试：
  - 前台命令跑 40 秒：一次调用等到结束，不转后台。
  - 前台命令超过上限：转后台；会话空闲时退出，内核起一轮带 `status="completed"` 的报告。
  - `background: true`：立刻返回；同一轮里退出，报告在下一步注入这一轮，不等这一轮结束、不另起一轮。
  - 模型 `write_stdin` 等到了退出：不报告。
  - 前台等待期间插话：调用提前返回，命令转后台。
  - 停止回合后命令退出：不起新一轮，报告记进历史，下一轮请求里带着它。
  - `sleep 45` / `until … sleep …` 不带 `background`：被拒绝；带 `background` 放行。
  - `wait_for` 条件成立报 `matched`，超时报 `timeout`。
  - `exec_stop`：不报告；`thread/backgroundTerminals/stop`：报 `stopped`。
- app-server 测试：内核自起回合、迟到结束事件、报告的原始 item 依次到达客户端（第一版已有）。

重打包后手测：

- 让 WAI 下载一个一两分钟的大文件：前台直接下完，没有 sleep、没有回执。
- 让 WAI 起一个 10 分钟的任务并放后台：任务面板出现一行，车道标题显示后台运行中；结束这一轮后会话列表状态点仍是在跑；
  跑完内核起一轮，回复里有起因行，模型接着处理。
- 后台跑着时插话、按停止、关侧聊、退出 App，各自符合第 1、6、11 节。

## 这次不做

- 后台命令超过 64 条时被挤掉的那条不另报告。
- 切模型、切权限档等需要重启内核的操作不因后台命令另外提示。
- 子智能体跑完叫醒派它的会话：另写 note（内核已有邮箱 `trigger_turn`，岛里有补发通知，合并前要先确认不会叫醒两次）。
