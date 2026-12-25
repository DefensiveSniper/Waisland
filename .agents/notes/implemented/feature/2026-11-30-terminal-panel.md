# 右侧面板的交互终端

Status: implemented

## Problem

用户需要在桌面窗口中操作 shell，并能把当前屏幕或命令结果交给 WAI 协助处理。

## Decision

- 面板以 SwiftTerm 显示本地 PTY。`TerminalSession` 管理进程和输入，`TerminalRecorder` 解析命令边界，按用户、WAI 或混合来源记录命令。模型自行执行的任务走 `exec_command`。
- 内置文件管理器右键「在此打开终端」以目标文件夹为工作目录，列表空白处取当前目录。目录作为启动参数传给新终端，原标签中的进程与输入保留。
- 终端右键「在内置文件管理器中打开」在执行时按本地 shell 的进程号读取当前目录。只在存在本地工作目录时提供入口，外部程序输出的路径不参与定位。菜单来源标签已切走时放弃本次跳转。
- Swift 桥为主会话、侧聊和科研会话声明终端工具。通过 `terminal_open` 和 `terminal_tabs` 定位标签，`terminal_read` 读取屏幕、命令列表或单条输出。`terminal_close` 只允许关闭 WAI 打开的标签。
- 打开、列举、读取终端或查看终端上下文时，宿主按标签和会话保存 shell 实例、当前目录及目录的设备号和文件编号。审批卡读取发起会话看到的位置。命令、按键和关闭运行中标签在派发前重新核对，目录变化、进程重启或无法定位时暂停，WAI 可重新读取当前状态。关闭标签或重置会话时清除对应记录。
- `TerminalRecorder` 通过 `onRecord` 交付命令记录，通过 `onCommandFinish` 通知会话刷新状态。空回车也可能产生结束标记，只有实际生成记录时才更新最近命令。
- `TerminalTools` 在 `terminal_run` 内轮询命令编号和结束状态，缺少标记时观察输出变化。等待密码时交给用户。发送控制键使用 `terminal_send_key`。
- `TerminalLogStore` 在 `~/.wai/terminal/` 用 `sessions.json` 索引标签。每个会话保存 `commands.jsonl`、`screen.txt` 和 `state.json`。目录权限 0700，文件权限 0600。命令文件上限 20 MiB，已关闭记录按 7 天和总计 100 MiB 清理。

## Alternatives considered

- 复用内核命令进程可保留执行沙箱，但用户需要持续交互的 shell 和原生输入焦点。
- 网页终端有成熟的渲染组件，但键盘、选区与输入法需要跨进程传递。SwiftTerm 可直接嵌入 AppKit。

## Consequences

终端子进程使用本机用户权限。屏幕与命令输出可能包含敏感信息，凭证由用户亲自输入。外部智能体的 [hook 观察](../simplification/2026-11-12-desktop-hosts-wai-sessions-only.md) 与终端控制分开。

### 待手动验证

真实 sudo 和 SSH 的密码交接、中文显示与输入法、应用体积与启动影响、子进程继承系统授权的实际范围。
