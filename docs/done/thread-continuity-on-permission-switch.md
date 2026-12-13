# 切权限不再丢上下文（线程连续性）

状态：doing（代码与协议验证已完成，待真机手测）

## 问题

会话 `019fd0cf-3c50-7250-8361-d471520919cc`（2026-08-05 15:24）里，WAI 对「我按照方案1做了」答非所问。
排查结论：**不是模型上下文丢失，是岛把这句话发进了一条全新的内核线程。**

证据链：

- 15:22:33 方案 1/2/3 在会话 `019fd0c9-5e4e` 里给出；15:24:30 的下一句落进了新线程 `019fd0cf-3c50`，
  rollout 第一条 user message 就是这句，前面什么都没有。
- `~/.wai/logs_2.sqlite`：两条线程由**同一个内核进程** `pid:48624:0f526d21-…` 服务
  （process_uuid 完全一致），即进程没崩、bridge 实例没换。
- 同一进程上的 JSON-RPC 序号连号：`thread/resume`(id=6) → `turn/start`(id=7) → `thread/start`(id=8)。
  对照全新 bridge 的开局是 `initialize`(1) → `thread/start`(2)，可判定是同一个 `AppServerBridge` 实例
  在原地把 `threadID` 丢了。
- 触发点：用户在这两分钟里把权限档切到「完全控制」又切回「自动」。
  `AppServerBridge.setPermissionMode` 的旧实现是 `threadID = nil; pendingResumeThreadID = nil`
  （注释 `new posture → new thread`），而岛上的 transcript 一个字没动 —— 用户看到的还是原对话，
  模型拿到的却是白纸。

同源的第二个洞：`handleServerExit`（内核进程意外退出）同样把 `threadID` 清空，
注释写「本轮上下文随进程丢失,无法挽回」——不成立，rollout 在盘上，resume 即可接回。

## 方案

不是「换个姿态 resume 回原线程」，而是**根本不碰线程**：

- `turn/start` 原生支持 per-turn 覆盖 `approvalPolicy` / `permissions`，文档写明
  "for this turn and subsequent turns"（`wai/app-server-protocol/src/protocol/v2/turn.rs`）。
- `permissions` 用内核内建权限档名（`wai/protocol/src/models.rs`）：
  Ask=`:read-only`、自动=`:workspace`、完全控制=`:danger-full-access`。
  **刻意不用 `sandboxPolicy`** —— 那是结构化策略，客户端手工拼会与 `config.toml` 的
  workspace-write 设置脱节；档名走内核自己的 ConfigOverrides 展开，与 `thread/start` 的 sandbox mode 同源。
- 岛已声明 `capabilities.experimentalApi = true`，`turn/start.permissions` 可用。

### 改动

`Sources/Waisland/Model/AppServerBridge.swift`

- 新增 `appliedPermissionMode`：已在当前内核线程上生效的姿态。
- `setPermissionMode` 只改 `permissionMode`，不再重置线程。
- `reply()` 组装 turnParams 时，姿态与线程不一致就带一次 `approvalPolicy` + `permissions`，
  `turn/start` 成功后记账。**覆盖与本轮原子**——覆盖失败即整轮失败，不会出现「以为切了其实没切」。
- `thread/start` / `thread/resume` 成功后记账（这两条 RPC 本就带策略）。
- `handleServerExit`：`threadID` 转存进 `pendingResumeThreadID`，进程重启后自动 `thread/resume` 接回。
- `stopServer` / `reset`：清 `appliedPermissionMode`（进程或线程没了，线程配置状态无从谈起）。

`Sources/Waisland/Model/IslandViewModel.swift`

- `runAgentTurn` 加哨兵：transcript 非空却没有线程 id 时，先在会话里吵一句
  「没接上原会话线程」。正常路径（切权限、进程重启）都已保住线程 id，走到这里即预期外状态。

## 验证

- `tools/tests/test_turn_permission_override.py`（真二进制、隔离 WAI_HOME）：
  - 换档恰好下发一次 `thread/settings/updated`，profile 与 approvalPolicy 都对；
    不带覆盖的下一轮不重复下发（覆盖对后续轮次持续生效）。
  - auto → bypass → auto 全程**只有一条 rollout** —— 换档不再分叉线程。
- `swift build --product Waisland` 通过；`swift test` 95 项全绿。
- 待真机手测：切「完全控制」再切回「自动」后追问上一轮的内容，模型应记得。

完成时间：2026-08-05（协议验证与代码改动）

## 手测结论

2026-08-05：用户真机验过——切「完全控制」再切回「自动」后追问上一轮内容，模型记得，
权限档也确实生效。状态转 done。
