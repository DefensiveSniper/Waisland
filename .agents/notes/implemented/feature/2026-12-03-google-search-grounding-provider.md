# Agent Note: Google Search grounding 接入 web_search 一等 provider

Status: implemented

## Problem

原有客户端联网搜索后端只支持 Brave 与豆包（默认顺序 `brave,doubao`），Gemini 的 Google Search grounding 仅在主对话模型为 Gemini 时通过复用的对话 provider 鉴权触发（见 [wai 内核接入 Gemini 自有搜索](./2026-11-25-gemini-native-web-search.md)）。此外，`spec_plan` 对 `supports_hosted_web_search = true` 的模型（如 GPT 系 `gpt-6.2-sol`）始终优先下发服务端 hosted 搜索，即使用户配置了独立 Google Search Key 也无法走客户端 Google Search grounding；同一查询在短时间内重复触发还会产生不必要的计费。

## Decision

将 Gemini API 的 Google Search grounding 作为 `wai-web-search-extension` 的一等客户端 provider（`id = "google"`），全模型通用，并与 Brave / 豆包组成统一回退链：

- **独立后端 `GeminiBackend`（`id = "google"`）**：
  - 凭证与配置经环境变量下发：`WAI_WEB_SEARCH_GOOGLE_KEY`、`WAI_WEB_SEARCH_GOOGLE_ENDPOINT`（默认 `https://generativelanguage.googleapis.com`）、`WAI_WEB_SEARCH_GOOGLE_MODEL`（默认 `gemini-3.5-flash-lite`）。
  - 在 `gemini.rs` 抽取不依赖 `SharedModelProvider` 的 `search_with_gemini_api_key(endpoint, api_key, model, query, count)`，请求 `POST {endpoint}/v1beta/models/{model}:generateContent?key=<key>`，请求体为 `{"contents": [{"role": "user", "parts": [{"text": "<query>"}]}], "tools": [{"google_search": {}}]}`，非流式、60s 超时。
  - 响应复用 `gemini.rs` 的 `groundingMetadata` 解析与跳转链接还原，按 URI 去重映射 `groundingChunks[].web.{uri,title}` 到 `SearchHit{title,url,snippet}`（`source = "google"`），保留 `candidates[0].content.parts[].text` 摘要与 `webSearchQueries`（写入调试日志、步骤动作与工具输出），并输出 `ref` 与 `citation_format` 供模型直接引用。
  - 错误与脱敏：429 明确提示「Google 搜索今日 1500 次额度已用尽」并自动回退下一 provider；401/403 明确提示 Google API Key 问题；所有网络与上游错误均剥离 URL 并脱敏 API Key。
- **默认顺序与回退**：默认 `WAI_WEB_SEARCH_PROVIDERS` 改为 `google,brave,doubao`。当后端链已包含 `google` 时，即使主对话模型为 Gemini 也遵循用户配置的 provider 顺序；未配置 `google` 时保留 Gemini 对话模型原有自有搜索路径。
- **覆盖 hosted 判定**：`spec_plan::standalone_web_search_enabled` 在检测到 `WAI_WEB_SEARCH_GOOGLE_KEY` 已配置且 `google` 未被 `WAI_WEB_SEARCH_PROVIDERS` 排除（或显式设置 `WAI_WEB_SEARCH_FORCE_LOCAL=1/true`）时优先挂载客户端 `web_search`，覆盖 hosted 判定，同时继续遵守 `web_search_mode != Disabled` 与只读轮门禁。
- **缓存与同轮去重**：新增 `SearchCache`（由 `WebSearchExtension` 持有并注入 `WebSearchTool`），对归一化后的 query 按 10 分钟 TTL 复用成功结果，并通过 `tokio::sync::watch` 合并同 `turn_id` 内的并发重复检索请求，避免重复计费；错误响应不入缓存。
- **设置页与展示**：macOS 设置页 `WebSearchSection` 改为三家有序列表（Google（Gemini）、Brave、豆包），支持上下调整排序与各自 `SecretField` Key 输入（存入钥匙串 `webSearch.<provider>.apiKey`，通过 `WebSearchSettings.apply` 注入环境变量）；`AppServerBridge.webSearchProviderLabel` 补齐 `google` → `Google`。

## Alternatives considered

- **继续复用对话 provider 鉴权，仅放宽 `is_gemini_model` 限制**：少一组设置项与 Keychain 条目。不用它是因为非 Gemini 聊天模型（如 `gpt-6.2-sol`）的对话 provider 通常是 OpenAI / 第三方网关而非 Google API，鉴权与端点均不兼容。
- **把 Google Search 强制开关做成 TOML 配置字段 `web_search.force_local` 而非跟随 `WAI_WEB_SEARCH_GOOGLE_KEY`**：控制更显式，但用户配完 Google Key 后仍需多开一个开关才能在 GPT 系模型上生效，容易踩空；改为配好 Google Key 即自动覆盖 hosted，并保留 `WAI_WEB_SEARCH_FORCE_LOCAL` 给需要强制 Brave/豆包的场景。
- **仅在进程级全局静态表做查询缓存**：实现略简单，但单元测试并行执行时会跨用例污染；由 `WebSearchExtension` 持有 `Arc<SearchCache>` 注入工具实例，生产期跨轮共享、单测天然隔离。

## Consequences

- **收益**：任意聊天模型（包括 GPT 系 `gpt-6.2-sol`、Claude、Gemini 等）只要配置 Google Key 即可使用 Google Search grounding，限流或失败时无缝回退 Brave / 豆包，10 分钟缓存与同轮并发合并有效控制每日 1,500 次项目额度消耗。
- **代价**：直连官方 `generateContent` 每次检索需一次独立 Gemini 调用（60s 超时上限，含最多 3s 的跳转链接还原）；修改设置页顺序或 Key 后仍需新会话/重启内核让新环境变量生效。
- **验证**：`cargo test -p wai-web-search-extension`、`cargo test -p wai-core --lib tools::spec_plan`、`cargo check`、`swift test --filter WebSearchSettingsTests`。
