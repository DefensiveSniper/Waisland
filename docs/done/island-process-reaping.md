# 退出岛时的子进程回收

> 状态：done
> 立项日期：2026-09-01 ｜ 改动日期：2026-09-01

---

## 终态摘要

> 本区允许覆盖修改，每次修改同步「改动日期」。后续会话默认只读本区。

### 结论

退出岛时收内核子进程，**必须先关它的 stdin 写端，不能直接发 SIGTERM**。

内核派生的命令进程在 `pre_exec` 里调过 `detach_from_tty()`（即 `setsid()`），有自己的会话和
进程组，**SIGTERM 传不到它们**；而默认处置的信号不跑析构函数，内核那两处 `Drop` 里的
`terminate()` 一行都执行不到，命令于是脱离成孤儿继续跑完。

关写端走的是内核 `shutdown_when_no_connections = true` 的正常退出路径：析构函数照常执行，
命令进程随之回收，rollout 也补齐收尾条目。

### 实测（同一条三段式命令，在第一段落盘后动手）

| 收尾方式 | 内核进程 | 命令进程 | 工作区 | rollout |
|---|---|---|---|---|
| 关 stdin 写端 | 退出码 0 | **被回收** | 只有 `1.txt` | 12 行，收尾在 `turn_aborted` |
| 直接 SIGTERM | 退出码 -15，4ms | **孤儿，ppid→1** | `1.txt 2.txt 3.txt` | 8 行，断在 `function_call` |
| 强杀岛（SIGKILL） | 退出码 0 | 被回收 | 只有 `1.txt` | 12 行 |
| Cmd+Q（旧实现） | 已退出 | **孤儿** | 三个都有 | 8 行 |

**反直觉的一条：强杀岛反而是干净的。** 内核把岛的 fd 一起关掉，helper 收到 EOF 走正常路径；
而岛自己那段清理代码发的是 SIGTERM，结果比什么都不做更糟。

### 真正的危害

不是「命令做了一半」——命令会**跑完**。危害是**模型被告知它没做成**：

rollout 断在没有配对输出的 `function_call` 上，resume 时内核的 `ensure_call_outputs_present`
会合成一条 `"aborted"` 补齐（这一步是有意设计，不是 bug，上行 input 是良构的）。于是模型认为
命令被中止，很可能重跑——对 `git push`、`rm`、迁移脚本这类非幂等操作就是重复执行。

### 已否证的死路

- ❌ **「内核 helper 会变成游离进程」不成立**。两条路下 helper 本身都会退出，不堆积。
  游离的是它派生的命令进程（孙进程）。
- ❌ **「把内核的优雅信号排空打开就行」不成立**。`graceful_signal_restart_enabled` 在 stdio
  模式下从设计之初就是关的（D-3 前的条件是 `!single_client_mode`），那套排空只服务已删除的
  守护进程模式。缺的不是信号处理，是岛没走已经存在的干净退出路径。
- ❌ **「置空 `stdinHandle` 就等于关写端」不成立**。`Process.standardInput` 持有 `Pipe`，
  置空 bridge 自己的引用关不掉 fd，helper 永远等不到 EOF。必须显式 `close()`。

### 覆盖范围

岛的其余派生点不是同类缺陷，无需改动：

- `EvolvePipelineRunner` → python → `app_server_turn.py` → app-server：SIGTERM 打死 python
  后它持有的管道 fd 被内核关掉，app-server 收到 EOF 走正常退出，与强杀岛同机制。
- `EmbeddingService` / `ComputerUseSidecar`：没有 stdin 管道，子进程也不 setsid，SIGTERM 直达。

同时满足「持有未关闭的 stdin 管道」与「子进程会 setsid 出孙进程」两个条件的只有
`AppServerBridge`。

---

## 过程日志

> 本区仅支持追加，严禁修改。

### 2026-09-01 立项与定位

起因是在裁剪线上核对一组守护进程模式的信号测试时，发现内核的优雅排空在 stdio 下从来没启用过，
进而怀疑「退出岛时正在跑的一轮」会留下脏状态。

用假网关 + stdio JSON-RPC 驱动搭了探针：起真实 `wai-app-server`，让模型调 `exec_command` 跑一条
三段落盘、中间各睡 4 秒的命令，在第一段落盘后动手，然后量三面——内核进程、命令进程、rollout。

四组对照见终态摘要。孤儿的直接证据是 ppid 变化：

```
杀之前:  77135  ppid=77042(app-server)  pgid=77135   /bin/zsh -lc echo one ...
杀之后:  77135  ppid=1                  pgid=77135   /bin/zsh -lc echo one ...
```

`pgid` 是它自己（setsid 的结果），所以信号从来传不到；`ppid` 变 1 是被 launchd 收养。

### 2026-09-01 修复与验证

`AppServerBridge` 的收尾改成三段式：**关写端 → 等 → SIGTERM → 等 → SIGKILL**。
`stopServer()` 改为交还 `ShutdownToken`（进程 + stdin 写端）而不再自行开枪；启动失败回滚也走
同一条回收路径。

退出岛那条路改成两段：`shutdownAllSessions()` 先给每个会话 `beginShutdown()`（只关写端，内核
开始并行自行退出），再统一 `awaitShutdown` ——否则逐个等会把耗时累加起来。实测关写端后内核
约 19ms 退出，三个会话的收尾成本在几十毫秒量级。

等待用 `terminationHandler` + 信号量而非轮询，顺带由 Foundation 回收僵尸；先装 handler 再查
`isRunning`，避免漏掉两步之间就退出的情况。

**验证**：新增 `SessionShutdownTests` 两例——一例用「读到 EOF 才落标记」的假内核，断言退出码为 0
且标记存在（证明是自行退出而非被信号打死）；一例用「吞掉 EOF 与 SIGTERM」的假内核，断言仍在
有限时间内被 SIGKILL 收掉。把旧行为临时塞回去跑过一遍，第一例如期失败（退出码 15、无标记），
确认测试抓得住这个回归。Swift 全量 301/0。

**完成时间：2026-09-01。**

### 2026-09-01 归档

开发者实机验过：开会话跑长命令、Cmd+Q 退出，无残留子进程。移入 `docs/done/`。
