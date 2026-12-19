# Agent Note: 主窗口只承载 WAI 会话,外部智能体只经 hook 观察

Status: implemented

## Problem

主窗口同时做两件事:承载 WAI 自己的会话,又充当 Claude Code、Codex、DeepSeek Harness 的外壳
(内置终端运行前两家的 TUI,解压并回放第三家的会话记录,索引三家落盘的会话文件)。
外壳这一半要长期跟三家的命令行、会话文件格式与终端行为,带进来一个终端引擎和一个解压库,
而这三家各有自己的 App 与终端,用户在那里用它们。WAI 要回答的只有一个问题:此刻它们谁在跑、谁在等我。

## Decision

主窗口、设置和灵动岛同进程，共用会话状态。WAI 会话由桌面端承载，首页集中展示待处理事项和运行状态，[侧边栏按会话组织](../ui/2026-11-17-remove-projects.md)。

- `wai-hook`、`HookServer` 和 `LiveAgentRegistry` 提供外部智能体的实时状态。事件按来源和会话标识关联，携带工作目录、工具摘要和宿主入口。
- 选择外部会话时跳到对应 App、终端或 IDE，审批在原宿主中完成。观察事件不授予会话控制权。
- [交互终端](../feature/2026-11-30-terminal-panel.md) 使用 SwiftTerm，服务于用户操作 shell。外部会话状态仍只取自 hook。

## Alternatives considered

- 直接托管第三方命令行可以在一个窗口继续对话，但需要维护各家的会话格式与终端行为，还会改变子进程权限边界。
- 读取历史文件便于按目录浏览，但不能可靠反映此刻谁在等待确认。实时提示依赖宿主上报。

## Consequences

外部会话只有在收到事件后才可见。用户从首页跳转时保留 WAI 当前页面。主动委派的授权范围见[本机外部智能体提案](../../proposed/architecture/2026-08-19-local-harness-delegation.md)。
