# Agent Note: 主窗口只承载 WAI 会话,外部智能体只经 hook 观察

Status: implemented

## Problem

主窗口同时做两件事:承载 WAI 自己的会话,又充当 Claude Code、Codex、DeepSeek Harness 的外壳
(内置终端运行前两家的 TUI,解压并回放第三家的会话记录,索引三家落盘的会话文件)。
外壳这一半要长期跟三家的命令行、会话文件格式与终端行为,带进来一个终端引擎和一个解压库,
而这三家各有自己的 App 与终端,用户在那里用它们。WAI 要回答的只有一个问题:此刻它们谁在跑、谁在等我。

## Decision

主窗口只运行 WAI 会话。外部智能体只观察、不运行:

- **实时上报照常工作。** `wai-hook` 上报程序、`HookServer`、三家的安装器、`LiveAgentRegistry` 构成唯一的外部会话数据源。
  它驱动首页画布上的外部节点、「需要你」里的等确认项、侧边栏「N 项等你」、项目区里的外部会话行,以及项目自动发现。
- **点外部会话 = 跳到它所在的 App。** Claude 桌面、Codex App、DeepSeek Harness 用固定 bundle id,终端与 IDE 用 hook 带来的宿主 bundle id。
  WAI 的页面不变。
- **项目区的行有两种来源。** WAI 会话来自 `ProjectSessionIndex`(只扫 `~/.wai/sessions` 的 rollout);外部会话行来自 hook 登记表,
  标题、cwd、状态都取自事件,不读它们的会话文件。会话结束后外部行消失。
- **项目里新建会话只有一种。** 项目行的「+」与右键菜单直接起一条 cwd 为项目路径的 WAI 侧聊。
- **设置 ▸ 智能体 每家一行**:实时上报的状态与安装、卸载。
- **`Package.swift` 没有外部包依赖**,目标只有 `Waisland`、`wai-hook` 与测试。
- **启动时清掉不再读取的设置键**:`desktop.agent.<家>.path`、`.pathIsManual`、`.enabled`,`desktop.terminal.fontFamily`、`.fontSize`。

hook 事件的字段是 `source`、`event`、`session_id`、`cwd`、工具摘要与入口标记(`entrypoint`、`term_program`、`bundle_id`);
入口判定只分 Claude 桌面、Codex App、DeepSeek Harness、终端、IDE 与其它。

## Alternatives considered

- **保留内置终端,只删会话文件索引与 DeepSeek 预览。** 最强的理由:在 WAI 窗口里就能接着跟 Claude Code、Codex 对话,不用切 App。
  不用:终端引擎的中文排版、滚动、悬停上报都要 WAI 自己修,且外部智能体作为 WAI 的子进程会继承 WAI 的系统授权;
  用户决定应用内不再使用这三家。
- **保留会话文件索引,把历史外部会话只读地列在项目里。** 最强的理由:项目下能看到各家聊过什么。
  不用:点开无处可去(没有终端也没有预览),三家的文件格式没有稳定承诺,行越多 WAI 自己的会话越难找。
- **连 hook 一起去掉。** 最强的理由:WAI 不再碰用户的任何外部配置。
  不用:「谁在等我确认」是首页与侧边栏角标的核心信息,只有 hook 能在一秒内给出;用户明确要保留。

## Consequences

- 项目区不再列外部智能体的历史会话;没有装 hook、或会话早于 WAI 启动的外部会话不出现。
- 外部会话的审批仍在它自己的 App 里作答,WAI 只提示并跳转。
- 终端引擎、解压库、三家会话文件读取器与对应的 fixture、测试、离屏图、性能探针场景都不在仓库里。
- 外部智能体不再是 WAI 的子进程,不继承 WAI 的辅助功能与屏幕录制授权。
- 之后若要在 WAI 里驱动外部智能体,从 hook 的 PermissionRequest 应答入手,单独立项。
