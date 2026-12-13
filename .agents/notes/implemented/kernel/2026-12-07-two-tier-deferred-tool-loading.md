# Agent Note: 直调模式两层工具加载（常驻核心 + 全协议 `tool_search` 按需查询池）

Status: implemented

## Problem

在默认直调模式（关闭 Code Mode）下，Waisland 的交互会话每轮都会把通道内全部已授权工具（75–90 个工具定义，约 28K–30K tokens）直接写入 `tools[]` 前缀，即便普通问答或编码回合只会用到其中不到 20%。内核原本自带的 `tool_search` 与 `ToolExposure::Deferred` 仅支持 OpenAI Responses 专属协议（`ToolSpec::ToolSearch`），在 Anthropic Messages 与 Chat Completions 协议下自动失效，导致云端多协议路由无法享受延迟加载收益。

## Decision

1. **新增功能开关 `Feature::DeferredToolLoading`（`deferred_tool_loading`）**：
   - 定义于 `wai/features/src/lib.rs`（内核默认 `false`），桌面端 `AppServerBridge.launchArguments` 对交互会话统一开启 `features.deferred_tool_loading=true`。
   - 仅在 `ToolMode::Direct`（直调模式）生效；开启 Code Mode（`CodeMode` / `CodeModeOnly`）时自动退让给 `exec`，避免两套机制叠加。
2. **两层划分（常驻核心 vs 按需查询池），严格服从原有通道权限边界**：
   - 权限裁剪仍在 `spec_plan.rs::add_tool_sources` 先完成；随后 `apply_two_tier_deferred_exposure` 仅在「本通道已授权的工具」中做二元拆分，绝不会开放或暴露未授权工具，所有审批档位与只读轮拦截保持不变。
   - **常驻核心**：Shell/统一执行（`exec_command`/`write_stdin`/`wait_for`/`exec_stop`/`apply_patch`）、记忆与知识库核心（`remember`/`recall`/`wiki_search`/`wiki_read`/`wiki_submit`）、交互刚需（`tell_user`/`web_search`/`update_plan`/`view_image`/`send_image`/`request_user_input`/`request_permissions`）、通道必选（`main` 的 `ticket_open`/`ticket_list`、`side`/`bot` 的 `session_memory_*` 与 `ticket_report`/`ticket_handback`）及 `tool_search`。
   - **按需查询池**：`computer` 与 4 个 `ax_wake_*`（共享同一能力词条，搜 `computer`/`桌面`/`ax_wake` 一步同时激活）、`browser_*`、`jobs_*`、EventKit 日历提醒、`terminal_*`、`ablesci_*`、`space_*`、`credential_*`、技能管理、`memory_history`/`wiki_status`/`wiki_withdraw`、`list_sidechats`/`read_sidechat`、`ticket_send`/`ticket_read`/`ticket_end`、`multi_agent_v2`、`image_gen`、MCP 资源与全部外部 MCP 工具。
3. **全协议通用 `tool_search` 与会话级追加激活**：
   - `ToolSearchHandler::new_universal` 将 `tool_search` 暴露为标准 `ToolSpec::Function`，兼容 OpenAI Responses / Anthropic Messages / Chat Completions；工具描述动态渲染本通道实际存在的按需能力清单，检索同时结合中英文子串、精确/前缀名与 BM25 排序。
   - `SessionState::activated_deferred_tools` 按激活顺序只增不删地记录已加载工具；`build_model_visible_specs_and_registry` 先输出固定常驻核心与 hosted 工具，再按激活顺序将已激活工具追加在 `tools[]` 尾部，保证核心前缀字节稳定以维护 KV 缓存。
4. **同步系统提示词与桌面步骤文案**：
   - 更新 `wai/models-manager/prompt.md` 说明 `tool_search` 按需加载规则；`AppServerBridge.swift` 补充 `tool_search` 的中文步骤标题「查找工具…」。

## Alternatives considered

- **把按需工具硬拆成 10 个具名分组并新增 `load_tools(groups: [...])`**：组边界与命名需要跨代码和提示词双端维护，新增工具时必须归组，且一次整组加载容易把无关工具一并塞入上下文。改用二元常驻/按需标记配合中英文 + 前缀 + BM25 检索，只需维护单一开关位且按需精准召回。
- **把 `computer` + `ax_wake_*` 放进常驻核心**：桌面操控首次可省一次 `tool_search` 往返，但每轮纯对话/编程多花 ~2.9K 工具 Token。将 `computer` 与 `ax_wake_*` 合并归入按需池并在检索词条上绑定，日常纯文本会话再降 ~2.9K Token，操作桌面时一次 `tool_search("computer")` 即可同时加载两者。
- **仅在 OpenAI Responses 协议开启 `ToolSpec::ToolSearch`**：对 Anthropic Claude 与 Chat Completions 路由零收益，无法覆盖多模型网关场景。采用标准 `ToolSpec::Function` 形态即可一套代码通吃三协议。

## Consequences

- **收益**：关闭 Code Mode 的默认直调模式下，交互会话初始工具前缀从约 28K–30K tokens 降至约 7.5K–8.5K tokens（减少 ~70%），并完整保留通道隔离、审批安全边界与核心前缀 KV 缓存稳定。
- **代价**：同一会话内首次使用按需池工具时增加 1 次 `tool_search` 往返，且当轮激活后下一次请求会触发一次尾部工具扩展的缓存重写，随后恢复 100% 命中；重编 release 版 `wai-app-server` 并打包后在 `WAI.app` 生效。
- **验证**：`cargo test -p wai-core --lib tools::spec_plan`、`tools::handlers::tool_search`、`tools::router`、`cargo check -p wai-app-server` 及 `swift test --filter "CodeModeSummarizerTests|DesktopSettingsTests"` 全部通过。
