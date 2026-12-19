# 换小窗口模型时旧模型压不了就改用当前模型；所有模型上下文统一 500k

Status: implemented

## Problem

主会话曾切到网关上没有的 deepseek-v4.1-flash，那一轮失败。之后换成 sonnet，此后每一轮都在开跑前失败，界面上显示「上下文压缩失败：unknown provider for model deepseek-v4.1-flash」。

原因：
- 内核从上游带来一条规则（`session/turn.rs` 的 `maybe_run_previous_model_inline_compact`）：换到上下文更小的模型、而历史已超过新窗口时，开跑前先用**上一个模型**压缩。
- 当时主会话的历史是在 gemini 的 95 万窗口下攒起来的，sonnet 只有约 35 万，所以触发了这条规则。
- 「上一个模型」只在一轮真正开跑后才更新。每一轮都死在这次压缩上，它就一直停在 deepseek，会话再也跑不起来。

## Decision

- **旧模型压缩失败时退回当前模型**：
  - 用上一个模型压缩失败时（被中断、被叫停除外），记一条 warn，改用当前模型再压。
  - 当前模型装不下全部历史时，inline 压缩本来就会遇到 `ContextWindowExceeded`，从最早的条目丢起，直到装得下。
- **旧模型那次失败不报给客户端**：
  - `run_inline_auto_compact_task` 加了 `report_failure` 参数，传 false 时最终失败不发 `EventMsg::Error`。
  - 否则岛会把一次已经兜住的失败显示成报错横幅，还会把这一轮记成没跑成。
  - 远端压缩（只有 OpenAI、Azure 提供商用）不支持静默，照常上报。
- **所有模型的上下文窗口统一 500k**：
  - `models.json` 里的 15 个条目、未收录 slug 的 fallback，`context_window` 都改成 500,000；按 95% 折算，有效窗口是 475,000。
  - `max_context_window` 不动，`-c model_context_window` 仍可在其范围内调整。
  - 改之前：gpt 系是 100 万，claude 和 gemini 是 37.3 万，fallback 是 100 万。
  - 因为现在所有模型窗口一样大，「换到更小窗口」这条规则平时不会再触发；上面的退回是兜底。
- **报错卡读得懂 JSON 报错**（岛侧 `TimelineEntry.Failure`）：
  - 网关常把上游错误包成 `{"error":{"message":"…"}}`，现在按字段取出最里层的 message。原文可能被截断成半截 JSON，所以按字段匹配，不整段解析。
  - 卡上那行原文只显示这条 message，全文悬停可见。
  - 「unknown provider for model X」「model X does not exist」「model_not_found」这类认成「网关上没有这个模型（X），去设置里换一个」。
  - 注意：ICU 正则把 `[:` 开头的字符组当 POSIX 写法，要写成 `[\s:]`。

## Consequences

- 内核改动需要重编 release 版 helper（`cargo build --release -p wai-app-server`），再跑 `build-app.sh`。`self-rebuild.sh --with-rust` 只编 debug 版，打不进默认的 release 包。
- CPA 网关实测约 37.3 万就拒绝（`context_too_large`）。500k 窗口下，37.3 万到 47.5 万之间的请求会先被网关拒，靠已接好的 `ContextWindowExceeded` 触发压缩兜住。
- 验收：
  - `wai-models-manager` 30 项、`wai-core --lib compact` 39 项通过；
  - `wai-core --test all model_switch` 13 项通过，1 项快照失败是 personality 开发者消息的既有差异，与本改动无关；
  - `swift test` 495 项通过。
