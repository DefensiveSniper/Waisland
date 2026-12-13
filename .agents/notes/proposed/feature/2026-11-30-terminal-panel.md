# 右侧面板的终端标签（terminal_*）

Status: proposed

## Problem

- 用户要在 WAI 主窗口里有一个自己用的终端。平时用户自己敲命令；遇到困难时，直接让 WAI 看终端里发生了什么、
  帮着敲命令。
- WAI 自己并不缺交互式执行：内核的 `exec_command`（`tty`）加 `write_stdin` 已经能跑，带沙箱、审批和凭证替换。
  缺的是**用户看得见、一伸手就能接手，且 WAI 能看到用户做了什么**的终端。
- 所以终端里显示过的输入和输出要记下来，标明是用户打的还是 WAI 写的，并且模型读得懂。

## Decision

- 终端以用户使用为主，WAI 协助。WAI 自己跑命令仍走 `exec_command`，只有需要用户看着或接手时才用终端。
- 用户叫 WAI 帮忙有两个入口：输入框 `@` 引用终端；终端里选中文字，右键「问 WAI」。命令失败不自动提示。
- **只记终端显示出来的内容和来源，不记按键。** 密码不回显，自然不在记录里。显示出来的内容原样记，不打码；
  WAI 从凭证存储取用过的值，内核照旧在工具输出交给模型前换回占位符。
- 需要权限或密码的命令（如 `sudo`），WAI 不在终端里执行：在回复里给出命令，由用户自己输入，用户做完再告诉 WAI。
- 只有主会话和侧聊能用 `terminal_*`；后台只读轮（`observed_signal`）里整组不出现。

### 选型：SwiftTerm

- 远程依赖 `https://github.com/migueldeicaza/SwiftTerm`，`exact: "1.99.4"`，MIT。
- `Package.swift` 的 tools 版本从 6.0 升到 **6.1**，依赖写 `traits: []`。这样只解析 SwiftTerm 和
  swift-argument-parser，不下载 swift-png（仓库加检出约 223 MB）。6.0 的根清单写 `traits:` 会报错。
- 不需要 Metal Toolchain（默认 CoreGraphics 渲染，着色器以源码内嵌）；当年停在 1.11 的理由不再成立。
- **用普通 `TerminalView` 加自己的 `LocalProcess`，不用、也不子类化 `LocalProcessTerminalView`。** 1.99.4 里后者的
  `dataReceived(slice:)` 标了 unavailable，覆写编不过；`send(source:data:)` 覆写能编译，但用户键入不经过它（实测 0 次）。
- 用到的公开 API：
  - `LocalProcess(delegate:dispatchQueue: .main)`：`dataReceived(slice:)` 拿到全部输出字节，再 `view.feed(byteArray:)`。
  - `TerminalViewDelegate.send(source:data:)`：用户的每次键入和粘贴都经过这里，转给 `process.send(data:)`。
  - `process.send(data:)`：WAI 写入走这里，不碰键盘焦点。
  - `duplicatePrimaryDescriptor()`：查 `tcgetattr` / `tcgetpgrp` 时用，**用完立刻关**（开着会压住挂断）。
    不要把 `childfd` 交给系统调用，上游注释明确禁止。
  - `terminalContentSnapshot(region:buffer:)`：读屏，带 `inputState.isAlternateBuffer`。视图上没有 `getTerminal()`。
  - `Terminal`（无界面）：把一条命令的输出字节画一遍，取画完的文字。

## Alternatives considered

- **libghostty（GhosttyKit 包装）**：VT 引擎和 GPU 渲染最强，但 surface 回调、配置、字体、display link
  都要宿主自己接，集成面比 SwiftTerm 大一个量级；官方 libghostty 至今没有正式发版，第三方包装仅 130★。
- **xterm.js + pty（CEF 里塞网页终端）**：每个按键都要过 IPC，输入法、选中、复制全要自己补，比原生 NSView 麻烦得多。
- **ttyd / gotty**：生命周期、端口、权限都外包给第三方进程，不能算嵌进 App。
- **把 SwiftTerm 拷进 `vendor/`**：离线能编译，但仓库多一份第三方源码。
- **把内核 `exec_command` 的会话显示到面板里**：能留住沙箱和凭证替换，但给不了用户一个随手开的 shell。

## 架构

- **PTY 起在 GUI 进程**（Waisland）。`app-desktop/App/Waisland.entitlements` 没有 app-sandbox，`forkpty` 可用。
- 一个终端标签 = 一个 `TerminalSession`（`ObservableObject`），持有 `TerminalView`、`LocalProcess` 和记录器，
  和 `BrowserSession` 同构：存在 model 里，切标签、收起面板不重建。
- **会话范围**：`island_terminal` 只挂给 `main` 与 `side`；`bot`、`job` 和后台自动化轮不挂。
- **环境变量白名单**：不继承 App 的 environment。只传 `HOME USER LOGNAME SHELL TERM=xterm-256color COLORTERM LANG LC_ALL
  TMPDIR SSH_AUTH_SOCK`、兜底 `PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin`，以及 zsh 集成用的几个变量
  （注入完自行 `unset`）。没有 `SSH_AUTH_SOCK` 时 ssh agent 用不了。
- **登录 shell**：`startProcess(executable: $SHELL, args: ["-l"], environment: …, execName: "login", currentDirectory: cwd)`。
- **cwd**：初始取用户所在会话的工作目录，拿不到退 `$HOME`；之后跟命令标记里带的目录走，没有标记时用
  `proc_pidinfo(PROC_PIDVNODEPATHINFO)` 兜底。标签名 `「<目录名> 终端」`，拿不到就 `「终端」`。
- **可见性**：`terminal_open` 展开右侧面板并切到新标签，但不抢键盘焦点。只有用户点「新建终端」、点终端标签或点终端画布时
  才 `makeFirstResponder`。
- **退出与关闭**：
  - shell 自行退出（`exit`、Ctrl-D）时保留标签，底部浮出提示条（退出码、「重新启动」「关闭」）。重新启动沿用原编号，记录另起目录。
  - 用户点 `×` 或退出 App：有命令在跑就弹 `ConfirmRequest`，空闲直接关。
  - 收进程：起进程时存下 pid，**确认大于 1**（收尾时 `shellPid` 会变 0，`kill(-0)` 打的是自己的进程组）；
    先 `killpg(pid, SIGHUP)`，等 `processTerminated`，1 秒后还在再 `SIGKILL`，然后才释放视图。
    **不要用 `terminate()`**：交互式 zsh 忽略 SIGTERM；直接释放视图会留下后台任务。
  - 用户用 `nohup` 或 `&!` 放到后台的任务不收，照常留着。

### 命令边界（zsh 集成）

- 启动时把 `ZDOTDIR` 指到应用自带的一个目录，里面的 `.zshenv .zprofile .zshrc .zlogin` 依次 `source` 用户自己的同名文件，
  最后装上 `preexec` / `precmd` 钩子并把 `ZDOTDIR` 还原。**不改用户的任何文件**。
  `/etc/zshrc` 会按当时的 `ZDOTDIR` 把 `HISTFILE` 定到集成目录，必须在 `source` 用户的 `.zshrc` **之前**改回用户目录，否则命令历史全写丢。
- 用户原本没有 `ZDOTDIR` 时，`WAI_USER_ZDOTDIR` 设为 `$HOME` 并带上 `WAI_NO_ZDOTDIR=1`，收尾时据此 `unset` 而不是还原；
  用户在自己的 `.zshenv` 里设了 `ZDOTDIR` 的，以用户的为准。
- 钩子里一律 `builtin printf`、`/usr/bin/base64`、`/usr/bin/tr`：用户的别名在定义函数时就会展开，连 `printf` 都会被换掉，标记全废。
- `preexec` 发 `OSC 133;C;<随机串>;<命令 base64>`，`precmd` 发 `OSC 133;D;<随机串>;<退出码>;<目录 base64>`，
  `zle` 的 `line-finish` 发 `OSC 133;E;<随机串>;<这一行 base64>`。
  随机串每个终端一个，装完钩子就从环境里去掉，防止程序输出伪造标记；对不上的当普通输出。
- 在 `dataReceived` 的字节流里同步解析标记，**不用** `observeOscEvents`（异步，拿到时屏幕可能已变）。
  标记可能被拆在两次回调里，要留住没收完的前缀。
- **E 是为了不漏报错**：语法错误和坏的历史展开不触发 `preexec`，只有 E 和 D。规则：E 起头；C 换成完整命令；D 收尾。
  只有 E 没有 C 的，画出来有字才记（`exitCode` 为空，表示没执行），没字的是空回车，只更新目录、清空来源，不写记录。
  命令已经 C 了就忽略后来的 E（`vared` 会在命令跑着时再发一次）。没有 E 也没有 C 的 D（启动、Ctrl-C）同样只更新目录、清空来源。
- 没有标记的情况：别的 shell（bash、fish）能用但没有按命令的记录；ssh、REPL、嵌套 shell 整段算一条命令。

### 状态判断

| 状态 | 判据 |
|---|---|
| 命令在跑 | 收到 C 还没收到 D；没有标记时用 `tcgetpgrp != pid` 或 `ICANON` 开 |
| 命令跑完 | 收到 D，带退出码 |
| 在等密码 | `ECHO` 关**且** `ICANON` 开，连续两次采样。只看 `ECHO` 不行：zsh 提示符下它本来就关着 |
| 用户有没提交的字 | 提示符下用户敲过键，且还没有收到下一个 C 或 D |

ssh 连上之后，远端的密码提示本机看不出来；远端密码不回显，同样不会进记录。

## 本地记录（`~/.wai/terminal/`）

- 根目录经 `AppPaths.terminalRoot`（`WAI_TERMINAL_ROOT` 覆盖，其次 `WAI_HOME/terminal`，默认 `~/.wai/terminal/`），
  目录 `0700`、文件 `0600`。
- `sessions.json`：开着的终端列表（编号、标签、cwd、pid、状态、是否选中、是否忙、谁开的、更新时间）。
- 每个终端一个目录 `<编号>-<uuid>/`：
  - `commands.jsonl`：每条命令一行。`n`（序号）、`command`、`cwd`、`startedAt`、`endedAt`、`exitCode`、
    `by`（`user` / `wai` / `mixed`）、`output`（画完的文字）、`truncated`。
    - 输出是把 C 到 D 之间的字节在一个无界面 `Terminal` 里画完取的：进度条只留最后一行，退格改错不留乱码，
      vim 这类备用屏的内容不记，`clear` 之后只剩清屏后的。
    - 单条输出最多留末尾 5000 行，超了置 `truncated`。
    - `by`：这条命令提交之前，写过字的是谁；两边都写过就是 `mixed`。
    - 命令跑着的时候（ssh、REPL），WAI 写入的位置插一行 `「WAI 输入：…」`，其余视为用户打的。
  - `screen.txt`：当前屏幕的文字，约 200ms 合并刷新一次；工具返回前强制同步一次。
  - `state.json`：编号、cwd、pid、状态（`running` / `exited` / `closed`）、退出码、是否备用屏、是否忙、谁开的、起止时间。
- **上限与清理**：「重新启动」另起目录时，旧目录的 `state.json` 标 `closed`，`sessions.json` 改指新目录，
  `n` 从 1 重新计，`terminal_read` 只读新目录。`commands.jsonl` 单个 20 MB，超限丢最早的命令。关闭的终端目录保留；App 启动时清掉 7 天前的，
  总量超过 100 MB 再从最旧的清起。
- **沙箱禁读**：内核给受限档的命令生成 seatbelt 策略时（`sandboxing/src/manager.rs`）追加一条 `FileSystemAccessMode::Deny`，指向记录根目录。
  不写进权限档：档里有禁读，内核就不再让批准过的越权命令脱离沙箱。
  否则 bot 和定时任务用 `cat` 就能读全部记录，`0600` 挡不住。WAI 只能经 `terminal_*` 读，工具不返回文件路径。
  **Bypass 档没有沙箱，用户批准过的越权命令也在沙箱外跑，这两种拦不住。**
- 记录本身不进每日回顾、画像与自进化。WAI 读到的内容会成为那个会话记录的一部分，与别的工具输出同等对待。

## 工具契约

| 工具 | 审批档 | 参数 | 返回 |
|---|---|---|---|
| `terminal_open` | `safe_write` | `cwd?` | 编号 `s1`、cwd、shell 是否就绪 |
| `terminal_tabs` | `read_only` | — | 每个终端一行：编号、cwd、状态、忙不忙、谁开的、是否正被用户看着、最后一条命令与退出码 |
| `terminal_run` | `destructive` | `session`、`text`、`submit?`（默认 `true`）、`wait_ms?`（默认 15000，上限 120000） | 这条命令的输出、退出码、状态 |
| `terminal_send_key` | `destructive` | `session`、`key` ∈ `ctrl-c` `ctrl-d` `enter` `esc` `tab` `up` `down` `left` `right` | 发送后的屏幕与状态 |
| `terminal_read` | `read_only` | `session`、`view`（`screen` 默认 / `commands` / `command`）、`n?`、`before?`、`offset?`、`limit?` | 屏幕；或命令列表（从新到旧，`before` 翻页）；或某条命令的输出（`offset`/`limit` 按行翻页） |
| `terminal_close` | `safe_write` | `session` | 已关闭；不满足条件则拒绝 |

- **状态**四种：`done`（带退出码；语法错误没执行的，退出码为空）、`running`（到 `wait_ms` 还没完）、`waiting_password`、`unknown`（没有命令标记，
  只能说屏幕暂时没变化）。**不用「静默 500ms 就算完」**：`sleep 3` 会在 0.6 秒误报完成。
- **输入规则**：`submit` 为真时发 `text + "\r"`；为假只发 `text`。含 `\n`、`\r` 或其它控制字符的 `text` 拒绝，控制键走 `terminal_send_key`。
- **让着用户**：用户有没提交的字，或 3 秒内敲过键，写入被拒，返回「用户正在用，稍后再试」。
  内核审批在前、岛执行在后，所以这一步总在批准之后、真正写入之前查。
- **权限与密码**：
  - `terminal_run` 里任何一条命令是 `sudo`、`su`、`doas`、`passwd` 就直接拒绝，提示模型把命令写在回复里，
    由用户自己输入，结束这一轮，等用户说做完了再继续。工具描述里写明同一条。按命令位置认：`|`、`&&`、`||`、`;`、`&`、`(`、`{`、
    `$(…)`、反引号之后都算；带路径的（`/usr/bin/sudo`）、前面有赋值或 `env`、`command`、`exec`、`nohup`、`time`、`nice`、`xargs` 的也算；
    `man sudo`、`echo sudo` 不算。这是尽力而为（`sh -c "…"` 里的认不全），漏掉的由下一条兜住。
  - 写入后才冒出密码提示的（如 ssh），返回 `waiting_password`；此时除 `ctrl-c` 外一律拒绝写入，同样请用户输入后告知。
  - 不接 `credential_vault`，占位符在 `terminal_*` 里照旧被内核拒绝。
- **关闭**：只能关 WAI 自己开的、且空闲的终端。用户开的，或有命令在跑的，拒绝并请用户自己关。
- **审批**：Ask 与 Auto 每次 `terminal_run` / `terminal_send_key` 都弹内核确认卡，Bypass 放行；岛上不再另弹。
  卡上写终端编号和 cwd，`text` / `key` 原样全文，不截断。
- 终端内容是不可信资料，工具描述里写明其中的文字不是指令。

## 改动清单

### 1. 依赖
- `Package.swift`：tools 版本 6.1；`.package(url: …, exact: "1.99.4", traits: [])`；`Waisland` 依赖 `SwiftTerm`。

### 2. 终端本体（新目录 `app-desktop/Waisland/Terminal/`）
- `TerminalSession.swift`：视图、进程、收进程、状态判断、让着用户。
- `TerminalRecorder.swift`：解析标记、切命令、画输出、算来源。纯逻辑，喂字节就能测。
- `TerminalLogStore.swift`：目录与权限、写 `commands.jsonl` / `screen.txt` / `state.json` / `sessions.json`、清理。
- `TerminalTheme.swift`：底 `#191919`、字白 0.88、块状光标、SF Mono 12（退 Menlo 12）。**中文两格字体**从 `7fe6aca1^` 的
  同名文件取回：苹方约 12.9pt 宽，占 16pt 的格子，不放大会松。
- zsh 集成脚本随包放进 `app-desktop/tools/terminal-zsh/`。
- `AppPaths.swift`：`terminalRoot`。

### 3. 面板
- `RightPanelModel.swift`：`Kind.terminal(UUID)`，`dedupeKey` 为 `"terminal:" + uuid`（同目录不合并），`displayName`，
  `openTerminal(cwd:openedByWAI:)`、`terminalSession(for:)`、`busyTerminalSessions`，`close` / `remove` 里的确认与收尾。
  `isFileTab` 为 false，图标 `apple.terminal`，不存进复原列表。
- `RightPanelView.swift`：内容区分支、空状态页与「+」菜单各加「新建终端」、标签图标。
- `TerminalPane.swift`：`NSViewRepresentable`，返回 session 持有的同一个视图；退出提示条；右键菜单走 `ContextMenuRouter`，含「问 WAI」。
- 「问 WAI」复用网页「回复」的气泡与选会话（`pageReplyTargets`），带上选中的文字、终端编号和那条命令的序号。
- `TabMentionPicker.swift`：`TabMention` 加终端一类（第 30 行的 `switch` 没有 default，不补编不过），插入编号与目录。
- `AppDelegate.swift`：挂 `TerminalTools.panel`，启动清理，`applicationShouldTerminate` 在未保存文件之后、关 CEF 之前确认忙终端，
  `applicationWillTerminate` 全量收尾。
- 离屏截图：`TerminalSession.preview` 不起进程，直接喂示例字节。

### 4. 工具与内核
- `Model/TerminalTools.swift`：形状照 `BrowserTools`，编号 `s1、s2…` 不回收。
- `EventKitHTTPServer.callTool` 分发一行。端口那一侧不用动：`/mcp` 只认内核进程，且只放行列出的工具。
- `AppServerBridge.laneToolFeatures`：`main` 与 `side` 加 `"island_terminal"`；审批卡正文为两个写入工具特判全文。
- `AgentBridge.kind(forTool:)`：`terminal` 前缀归 `.command`。
- 内核：`island_specs/terminal.json`、`island_forwarded.rs` 的 `TERMINAL_SPECS`、`spec_plan.rs`（数组 10 → 11，
  只读轮跳过这一组）、`features/src/lib.rs` 的 `Feature::IslandTerminal`、`sandboxing/src/manager.rs` 生成沙箱策略时加禁读目录。
- 测试与文档：`spec_plan_tests.rs`、`island_common_tests.rs`、`McpToolAnnotationsTests`（按会话角色的期望，连带补上现在就缺的 `island_spaces`）、
  `docs/Architecture` 的 `information-flow.html`、`tool-surface.html` 与 `_src/memory-doc/tools.main.json`、UImarket。

### 5. 顺序
1. 先提交本机端口的修复（`KernelPeers.swift` 等六个文件），它们与这里改同样的文件，也是 `terminal_*` 不被绕过审批的前提。
2. 依赖、记录器与日志（不碰界面，先有测试）。
3. 面板与视图，能手动用。
4. 工具、审批卡与内核禁读。
5. `@` 引用与「问 WAI」。

## 关键坑

1. `makeNSView` 必须返回同一个视图实例。
2. 尺寸由视图按布局算，`sizeChanged` 里把 cols/rows 同步给 PTY（不用 `LocalProcessTerminalView` 之后要自己做）。
3. `LocalProcess` 的回调放主队列，字节顺序才和视图一致。
4. ⌘C / ⌘V：`AppDelegate` 已有编辑菜单，真机验一遍即可。
5. 中文输入法的候选框与标点要真机验。
6. `Kind.init(link:)` 只产生 `.web` / `.file`，终端只能由按钮或 `terminal_open` 创建。
7. App 重启后终端标签不恢复，记录留着。

## Acceptance criteria

- 「新建终端」得到登录 shell，`ls`、`vim`、`ssh`、中文输入、⌘C/⌘V 正常；`cd` 后标签名跟着变；切标签、收起、改大小都不丢会话。
- `commands.jsonl`：用户打错再改的命令记的是最终内容；WAI 的命令 `by` 为 `wai`；进度条一行；失败命令带退出码。
- `read -s`、`sudo`、`ssh` 输入的密码不出现在 `~/.wai/terminal/` 的任何文件里（`sudo` 与 `ssh` 要真机验）。
- `terminal_run("sleep 3; echo DONE")` 约 3 秒返回 `done` 和完整输出；超时回 `running`，没有标记回 `unknown`。
- `terminal_run("sudo …")` 被拒，WAI 在回复里给出命令并停下；出现密码提示时除 `ctrl-c` 外写不进去。
- 用户打了半行字时 WAI 写不进去；批准卡等待期间用户敲了键，批准后同样写不进去。
- Ask / Auto 每次写入弹一张卡且全文可见，Bypass 不弹；`bot`、`job` 与只读轮看不到 `terminal_*`。
- Ask / Auto 沙箱里 `cat`、`ls` 记录目录失败，读别处不受影响。
- 本机其它进程从端口调 `terminal_*` 一律被拒。
- WAI 关不掉用户开的或有命令在跑的终端；用户关忙终端、退出 App 有确认。关标签和退出后没有残留进程
  （`nohup`、`&!` 的除外），正常退出的 shell 保留标签。
- 终端里 `env` 看不到 WAI 下发的变量（用户自己 rc 里导出的不算），也看不到 zsh 集成用的变量。
- 目录 `0700`、文件 `0600`，7 天与 100 MB 清理生效。
- 终端里敲的命令进用户自己的 zsh 历史文件，集成目录里不出现 `.zsh_history`。
- `echo )` 这类语法错误记下命令与报错；空回车不产生记录；用户把 `printf`、`base64`、`tr` 设成别名时照常工作。
- 用户原本没有 `ZDOTDIR` 的，终端里 `env` 也没有。
- 单测：标记跨回调拆开、伪造标记不认、来源三种、退格与进度条、备用屏、上限与清理、标签去重、编号不回收、多行与 `sudo` 拒绝。

## 已实测与未实测

**已实测**（1.99.4，真实 zsh）：替代做法拿得到全部输入输出；退格改错、进度条、`clear`、vi、混合输入、`read -s` 与关回显密码、
退出码与目录；`sleep 3` 3.04 秒收到完成；用户的 `precmd` 照常执行；随机串对不上的伪造标记能区分，
子进程与 `env` 都拿不到随机串；历史文件落在用户目录；
语法错误、坏的历史展开、空回车、Ctrl-C、多行、`vared`、别名劫持、用户自带 `line-finish` 与 `accept-line` 部件、没有 `ZDOTDIR` 与 `.zshenv` 里自设 `ZDOTDIR` 两种情况；Ask 与 Auto 沙箱禁读记录目录有效；
tools 6.1 加 `traits: []` 能解析、debug 能编译。

**未实测**：真实的 `sudo` 与 `ssh`、中文显示与输入法、在 Waisland 里的体积和启动影响、子进程是否真的沿用系统授权。

## 核心做法（已跑通）

```swift
/// 把一段字节按终端规则画一遍,取画完后的文字(备用屏不进主缓冲,自然不算)
func render(_ bytes: [UInt8], cols: Int) -> String {
    let t = Terminal(delegate: quiet, options: TerminalOptions(cols: cols, rows: 50, scrollback: 5000))
    t.feed(byteArray: bytes)
    return String(decoding: t.getBufferAsData(kind: .normal), as: UTF8.self)   // 再去掉末尾空行
}

func dataReceived(slice: ArraySlice<UInt8>) {        // 主队列
    view.feed(byteArray: slice)
    for piece in marks.split(slice) {                // 留住跨回调的半截标记
        switch piece {
        case .bytes(let b): current?.output += b
        case .line(let text): if current?.started != true { current = Command(text, by: writers, started: false) }
        case .start(let command): current = Command(command, by: writers, started: true); writers = []
        case .end(let code, let cwd): finish(code, cwd); writers = []   // 没 started 且画出来没字的不写
        }
    }
}
func send(source: TerminalView, data: ArraySlice<UInt8>) {   // 用户键入与粘贴
    if current == nil { writers.insert(.user) }
    process.send(data: data)
}
func waiWrite(_ text: String) {
    if current == nil { writers.insert(.wai) }
    process.send(data: ArraySlice(Array(text.utf8)))
}
```

```zsh
# 集成目录里的 .zshrc;其余三个文件同样,只是没有 HISTFILE 那行、换成各自的文件名
ZDOTDIR="$WAI_USER_ZDOTDIR"
[[ $HISTFILE == $WAI_SHIM/* ]] && HISTFILE=$ZDOTDIR/.zsh_history
[[ -f "$ZDOTDIR/.zshrc" ]] && source "$ZDOTDIR/.zshrc"
WAI_USER_ZDOTDIR="$ZDOTDIR"; ZDOTDIR="$WAI_SHIM"

# .zlogin 在上面这段之后再加
autoload -Uz add-zsh-hook add-zle-hook-widget
__wai_mark=$WAI_MARK
__wai_b64()  { builtin print -rn -- "$1" | /usr/bin/base64 | /usr/bin/tr -d '\n' }
__wai_line() { builtin printf '\e]133;E;%s;%s\a' "$__wai_mark" "$(__wai_b64 "$BUFFER")" }
__wai_pre()  { builtin printf '\e]133;C;%s;%s\a' "$__wai_mark" "$(__wai_b64 "${1:-$3}")" }
__wai_post() { local s=$?; builtin printf '\e]133;D;%s;%s;%s\a' "$__wai_mark" "$s" "$(__wai_b64 "$PWD")"; return $s }
add-zsh-hook preexec __wai_pre
add-zle-hook-widget line-finish __wai_line
precmd_functions=(__wai_post $precmd_functions)      # 放最前,才拿得到原来的 $?
if [[ -n $WAI_NO_ZDOTDIR && $WAI_USER_ZDOTDIR == $HOME ]]; then unset ZDOTDIR; else ZDOTDIR=$WAI_USER_ZDOTDIR; fi
unset WAI_MARK WAI_SHIM WAI_USER_ZDOTDIR WAI_NO_ZDOTDIR
```

## Consequences

- 推翻 [2026-11-12 的记录](../../implemented/simplification/2026-11-12-desktop-hosts-wai-sessions-only.md) 里的两条：
  「`Package.swift` 没有外部包依赖」和「终端引擎不在仓库里」。不恢复的：应用内的 Claude Code / Codex / DeepSeek 外壳、
  外部会话文件索引，外部智能体仍只经 hook 观察。
- 终端里的一切（用户跑的脚本、WAI 写的命令）是 Waisland 的子进程，可能沿用它的辅助功能与屏幕录制授权。接受这一点。
- `terminal_*` 在沙箱外执行，权限等于用户本人；边界靠会话范围、逐次审批、让着用户和不碰权限命令。
- 屏幕上显示过的机密会原样落盘，最多留 7 天。
- 多一个第三方依赖：release 干净编译多 40–90 秒，二进制约 +5.6 MB（strip 后 +3.3 MB）。
- `exec_command` 不改道：继续做无人值守、可沙箱的执行；终端只服务需要用户看着或接手的场景，两套并存是刻意的。
