# Agent Note: 删除 Pi 会话工具组

Status: implemented

## Problem

`pi_*` 工具组让 wai 开一个本机 Pi 的 RPC 会话、交代任务、过后追问。
Pi 没有自己的模型,和 wai 一样是接第三方模型网关的 harness。把活交给 Pi,等于用同一类模型换一套工具面再跑一遍,
而同样的「交出去、过后追问」wai 自己的工单已经提供([工单制的私人 bot 集群](../../implemented/architecture/2026-11-12-ticket-bot-cluster.md))。

这组工具的维护面不小:岛里一个常驻进程宿主与登记表、一套完成通知与转投规则、任务卡上的一类行、内核里一个功能开关和
三个会话角色的开关表,外加提示词里一整段。[桌面外壳](../../proposed/architecture/2026-11-04-desktop-shell.md) 的外部智能体只接
Claude Code、Codex、DeepSeek Harness,不含 Pi。

## Decision

Pi 会话工具组整组删除,不留开关、不留兼容层。

**内核**

- `core/src/tools/handlers/island_specs/` 没有 Pi 的定义;`island_forwarded.rs` 只转发侧聊查阅与 `ticket_*`。
- `features` 没有 `island_pi`;`spec_plan.rs` 按开关挂七组岛内工具:记忆、技能、定时任务、侧聊查阅、会话记忆、工单、bot 汇报。
- 基础提示词 `models-manager/prompt.md` 不讲 `pi_*`。

**岛**

- 没有 Pi 的进程宿主、`pi_*` 执行端与完成通知;退出、收起任务卡、`island/tool/call` 分发都不经过 Pi。
- 各角色开的岛内工具组:主会话为记忆、技能、定时任务、侧聊查阅、工单;侧聊为记忆、技能、定时任务、侧聊查阅、会话记忆;
  工单的 bot 为记忆、技能、侧聊查阅、会话记忆、汇报。
- 任务卡只列内核子智能体与主会话上的工单行;`SubagentRecord.externalStepCount` 只给工单行用。
- 侧聊与工单没有会话级的通知队列(`pendingIslandNotices`、`flushSessionNotices`):它唯一的生产者是 Pi 完成通知。
  主会话的通知照旧走 `postToMain`;工单上岛发起的静默轮(技能修订)照旧不算唤醒。
- `WorkerTools` 自带结果成形用的 JSON 辅助函数。

**测试与工具**

- Pi 的岛内单测与冒烟脚本 `tools/pi-smoke.py` 删除;`McpToolAnnotationsTests` 的角色开关断言不含 `island_pi`。
- 内核单测 `island_common_tests`、`spec_plan_tests` 不列 Pi 工具。

**保留**

- 本机的 Pi 安装与 `~/.pi` 不动;`~/.wai/pi/` 里的登记表留在盘上,不再被读。
- Pi 的调研笔记(RPC 协议、会话按目录隔离等)只服务于这组工具,随之删除;移除的理由留在本篇。

## Alternatives considered

- **留着代码,默认关掉 `island_pi`。** 最强的理由:零删除风险,以后想再接 Pi 打开开关即可。不选:关掉的代码照样要跟着
  工单、通知、任务卡的改动一起改,桌面外壳拆 `IslandViewModel` 时还得为它保留接口;Pi 不提供 wai 没有的能力,没有再开的理由。
- **把 Pi 当成第四个外部智能体放进项目区**(内置终端起 `pi` 的 TUI)。最强的理由:Pi 会话也按目录落盘,接法与 Claude Code、
  Codex 一样。不选:用户只要这三家;Pi 和 wai 同类,再列一份等于两个入口做同一件事。

## Consequences

- 主会话、侧聊、工单三种角色的工具规格里都没有 `pi_*`;岛少一个常驻子进程宿主,任务卡与通知只剩内核子智能体和工单两类来源。
- 已存在的侧聊或工单线程里,历史上调过 `pi_*` 的轮次 resume 后,模型可能再次尝试调用;工具不存在会报未知工具,不影响会话。
- 已验证:`app-desktop/`、`Tests/`、`tools/`、`wai/` 下没有 `pi_*`、`PiTools`、`island_pi`、`IslandPi`、`pendingIslandNotices`
  (不区分大小写的 `PiSession` 只命中上游的 `ApiSessionSource`);`swift build --product Waisland` 与 `swift test` 通过;
  `cargo build -p wai-app-server` 通过;`cargo test -p wai-core --lib` 里岛内工具组、工单开关与审批档的用例通过;
  app-server 的 `island_tools` 三个用例(岛内工具回调往返、主会话新建与接回时的工具面)通过。
- 内核单测里 `config_schema_matches_fixture`(fixture 未收录 `island_*` 与 `computer_tool`)、
  `managed_network_proxy_decider_survives_full_access_start`(代理回 403)失败,
  `full_access_mode_skips_mcp_tool_approval_for_all_approval_modes` 卡住不结束;三者在删除前的提交上表现相同,与本改动无关。
- 未验证:`tools/ticket-smoke.py` 与岛内手测(侧聊与工单正常结束一轮、不出现多余的静默通知轮)需要运行中的岛实例,未跑。
