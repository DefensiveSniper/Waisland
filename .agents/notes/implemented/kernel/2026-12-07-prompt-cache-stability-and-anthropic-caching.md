# Agent Note: Anthropic Prompt Caching 与压缩/只读轮工具表前缀稳定化

Status: implemented

## Problem

三个内核路径导致长对话与多步工具循环的 KV 前缀缓存长期失效或产生多余思考开销：

1. **Anthropic 协议未发缓存断点且未透传思考强度**：`wai-api/src/endpoint/anthropic_messages.rs` 把 `system` 当纯字符串发送，未在 `tools`、`system`、`messages` 挂任何 `cache_control: {"type": "ephemeral"}` 断点，使 Anthropic 协议缓存命中率为 0%；同时 `core/src/client.rs` 把任意 `effort.is_some()` 都映射为无约束 `thinking: {"type": "adaptive"}`，未发 `output_config.effort`，选 `low` 或 `none` 也会开启无约束思考。
2. **本地压缩清空 `tools`**：Waisland 使用自定义本地 Provider，压缩走 `core/src/compact.rs`。压缩请求用 `Prompt { ..Default::default() }` 将 `tools` 置为空数组，而 `tools` 位于 KV 缓存最前端，导致每次在满上下文触发压缩时 100% 击穿缓存。
3. **只读信号轮篡改客户端工具表**：`turn_context.read_only_tools = true` 时，`spec_plan.rs` 从 `tools[]` 移除 shell、computer、apply_patch、terminal、多代理与客户端 `web_search`/`imagegen` 工具，导致主会话收到观察信号时工具表变化击穿缓存，下一轮用户发言恢复工具表时再击穿一次。

## Decision

1. **Anthropic 4 断点滚动缓存与 `output_config.effort` 透传**：
   - `AnthropicMessagesRequest` 新增 `output_effort: Option<String>`。`build_anthropic_request` 将 `None` / `ReasoningEffort::None` 映射为关闭思考且省略 `output_config`；`Minimal` 映射为 `low`；其余档位按 `as_str()` 原样透传至 `output_config.effort`，与 `thinking: {"type": "adaptive"}` 配套发送。
   - `build_anthropic_messages_body` 按 Anthropic 的 `tools -> system -> messages` 前缀顺序显式挂载最多 4 个 `{"type": "ephemeral"}` 断点：
     - 最后一个工具定义对象；
     - 转为内容块数组的 `system`；
     - `messages[len - 3]`（当 `len >= 3` 时锚定上一轮已写入缓存的用户/工具结果边界）与 `messages[len - 1]`（写入本轮增量）。
   - 消息断点倒序查找最后一个非 `thinking` / `redacted_thinking` 内容块，避免 Anthropic 因在思考块挂断点返回 400。
2. **本地压缩保留当前会话工具表**：
   - `core/src/compact.rs` 在压缩重试循环前调用 `built_tools(...)` 并传入 `tools: tool_router.model_visible_specs()` 与 `parallel_tool_calls: turn_context.model_info.supports_parallel_tool_calls`，与 `compact_remote.rs` 保持一致。
3. **只读轮客户端工具表不变，限制前移至派发层硬拦截**（与 [侧聊收尾整理分身](../architecture/2026-12-01-sidechat-wrapup-fork.md) 同一模式；同步更新 [观察信号漏斗](../architecture/2026-11-12-observation-signal-funnel.md)）：
   - `spec_plan.rs` 在 `read_only_tools = true` 时不再剔除任何客户端工具，保持 `tools[]` 与常规回合逐字一致；**仅**在 `hosted_model_tool_specs` 继续剔除服务端托管 `web_search` / `image_generation`（服务端在回到内核前直接执行，无法在本地派发层拦截）。
   - `core/src/tools/registry.rs` 的 `dispatch_any_with_terminal_outcome` 在钩子、凭证替换与处理器执行之前检查 `invocation.turn.read_only_tools && blocked_in_read_only_turn(&invocation.tool_name)`，拒绝全部 shell / unified_exec、`computer`、`apply_patch`、code-mode `exec`/`wait`、`terminal_*`、多代理工具及客户端 `web_search`/`imagegen`；MCP 与其余岛内写工具继续由 `mcp_tool_call.rs` 按 `readOnlyHint` 拒绝。

## Alternatives considered

- **使用 Anthropic 顶层自动缓存 `cache_control` 替代显式块断点**：顶层自动缓存更简洁且无需手动计算滚动索引，但 Waisland 的 `anthropic` 协议需同时兼容官方 API、DeepSeek Anthropic 入口与 `new-api` 等中转网关，部分兼容网关不识别顶层 `cache_control` 字段。显式块级 `cache_control` 兼容面最广，且 4 断点覆盖工具、系统提示词与双滚动窗口，效果一致。
- **为观察信号轮单独起独立会话并经 `thread/inject_items` 注入主会话**：可以彻底不触碰主会话，但信号决策需要依赖主会话上下文判断「用户是否刚说过或已知情」，拆分会话会丢掉主会话语境。保留在主会话内、通过稳定工具表 + 派发层硬拦截既保留完整语境又不击穿缓存。
- **在本地压缩里改传 `tool_choice: "none"`**：可进一步防止模型在压缩轮误调工具，但部分上游在 `tool_choice` 变化时会令工具段缓存失效，且 `drain_to_completed` 本身不会执行工具调用，与 `compact_remote.rs` 一致保持 `auto` 更稳妥。

## Consequences

- **收益**：Anthropic 协议正式启用全链路前缀缓存并按档位控制思考预算；本地压缩与主会话观察信号轮不再击穿 KV 缓存。
- **代价**：若模型在只读信号轮里主动尝试调用被禁止的客户端工具，会消耗一次工具拒绝往返（而非完全看不到该工具）；系统提示词与信号通知已明确告知本轮只读，实际触发概率极低。托管 OpenAI 搜索开启且无本地搜索密钥时，Responses 只读轮仍会移除托管搜索项以守住外发边界。
- **后续交付**：需重编 release 版 `wai-app-server` 并跑 `build-app.sh` 才会打入 `WAI.app`。
- **验证**：`cargo test -p wai-api --lib anthropic`（16 项）、`cargo test -p wai-core --lib tools::spec_plan`（27 项）、`cargo test -p wai-core --lib tools::registry`（15 项）、`cargo test -p wai-core --lib compact`（39 项）、`cargo test -p wai-core --lib mcp_tool_call::tests::read_only_turn_declines_tools_without_read_only_hint` 及 `cargo check -p wai-app-server` 全部通过。
