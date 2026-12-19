# Chat Completions 协议取代 Gemini 原生协议，namespace 工具在非 Responses 协议下摊平

Status: implemented

## Problem

内核讲 Responses、Anthropic Messages、Gemini 原生三套协议。DeepSeek / Kimi / 通义 / GLM 的官方 API、
OpenRouter、Ollama / LM Studio / vLLM 这类上游只开 `/chat/completions`，接不进来；`wire_api = "chat"`
还是继承自 Codex 的「已移除」报错。Gemini 本身提供 OpenAI 兼容的 chat 入口，单独维护一套原生协议
（请求翻译、SSE 解析、schema 净化、`/v1`↔`/v1beta` 地址联动、原生模型列表）是重复的。
Anthropic 与 Gemini 两条协议的工具序列化器把 namespace 工具（MCP、多代理）整组丢弃，岛上的提醒、
日历等 MCP 工具在这两条协议下模型根本看不到。

## Decision

内核协议收敛为三套：`chat`（`POST {base_url}/chat/completions`，Bearer，HTTP SSE）、`responses`、`anthropic`。
`WireApi::Gemini` 与 `wai-api` 的 `endpoint/gemini.rs`、`sse/gemini.rs`、`tools` 的 Gemini schema 净化整删，
配置里写 `gemini` 得到通用的「未知协议」报错。Gemini 走 chat：Google 官方地址是
`https://generativelanguage.googleapis.com/v1beta/openai`，网关用它的 `/v1`。

实现：`wai-api/src/endpoint/chat_completions.rs`（请求体与历史回放）、`wai-api/src/sse/chat_completions.rs`
（流解析）、`tools/src/tool_spec.rs` 的 `flat_function_tools`（chat 与 Anthropic 共用的摊平）、
`core/src/client.rs` 的 `build_chat_request` / `stream_chat_api`。

**请求体**只放各家都认的字段：`model`、`messages`、`stream`、`stream_options.include_usage`；有工具时带
`tools` + `tool_choice:"auto"`，需要关闭并行才发 `parallel_tool_calls:false`；不发输出上限。
`reasoning_effort` 只对模型目录里声明了推理档位的模型下发（含目录里的 gemini 模型，Gemini 兼容层把它映射到
思考深度），未收录的模型不发——gpt-4o、grok-4 这类收到这个字段直接 400。参数 schema 的 `required` 收敛为同层
`properties` 的子集（Gemini 3 对悬空 `required` 报 400）。

**历史回放**：
- 同一轮模型输出（思考、文本、全部工具调用）合成一条 assistant 消息，其后紧跟每个 `tool_call_id`
  一条 `role:"tool"` 消息；中途补充的 user 输入顺延到这批 tool 消息之后。
- 每条 assistant 消息带回自己的 `reasoning_content`（DeepSeek 带工具时、Kimi 都要求历史里每条都带，缺失即 400）。
  只回放 chat 自己产出的明文思考，带 `encrypted_content` 的思考来自别的协议，跳过。
- 工具调用的 `extra_content` 原样回传：Gemini 3 把思考签名放在 `tool_calls[].extra_content.google.thought_signature`，
  缺了第二轮工具调用 400。流解析把它存成紧邻该调用之前的 Reasoning 条目（明文为空，`encrypted_content` =
  `wai-chat-extra-content:` + JSON），回放时挂回紧随的那个调用。
- 内联思考条目回放时包回 `<think>…</think>` 放在正文开头（`<think>{思考}</think>\n\n{正文}`），不走
  `reasoning_content`，要求保留它的模型看到的上下文与它自己写的一致。
- 工具结果里的图：tool 消息只放文本，图在这批 tool 消息之后另起一条 user 消息（`image_url` 分块）。
- 中途的 system / developer 消息按 user 处理，连续的 user 内容合成一条；纯文本 content 发字符串。
- Responses 旧会话里的 namespace 调用按摊平名回放（Anthropic 同样），freeform 调用回放成 `{input}` 函数调用。

**流解析**：`delta.content` 是正文，`delta.reasoning_content`（或 `reasoning`）是思考，进 Reasoning 条目的
`content`；本轮正文以 `<think>` 开头时（MiniMax、部分 Qwen / R1 蒸馏部署），标签内的部分切成思考条目
（`encrypted_content` = `wai-chat-inline-think`），`</think>` 后紧跟的空白吞掉，标签被拆在分片边界上也认得出；
没闭合就结束的思考照样算思考；正文中途出现的标签原样当正文。工具调用碎片按 `index` 缓冲（Gemini 不给 `index`，按数组位置），`finish_reason` / `[DONE]` / EOF 时按
顺序整块发出，缺 id 时合成 `{response_id}-fc-{n}`，同一 index 换了新 id 视为新调用；`end_turn` 只看本轮有没有
工具调用；`[DONE]` 与 EOF 都算正常收尾；usage 取末块，`cached_tokens` 与 DeepSeek 的 `prompt_cache_hit_tokens`
都认；流内 `{error}` 按 code / message 映射成上下文超限、限流可重试、请求错误。

**工具面**：
- namespace 工具在 chat 与 Anthropic 的序列化器里摊平成普通函数，名字取 `ToolName::flattened_name`
  （namespace 去尾 `_`、name 去头 `_`，`__` 相连，与 MCP hook 名同一函数）。工具注册表在 namespace 缺失时先按
  摊平名精确反查，再走原有的裸名唯一匹配；命中后分发时把调用名规整回注册名，hook 与遥测看到的是真实工具。
- `search_tool_enabled` 只在 Responses wire 为真：其余 wire 发不出 `tool_search`，开着会把 MCP 工具延迟到
  永远看不见的地方。
- `ConfiguredModelProvider::capabilities` 在非 Responses wire 关掉 `web_search`：hosted 搜索只有 Responses
  能表达，关掉后客户端 `web_search` 工具顶上。

**岛**：
- 协议分段为「自动 / Chat Completions / Responses / Anthropic」；「自动」按模型名选：claude → anthropic、
  gemini → chat、其余 → responses。地址不再随协议在 `/v1` 与 `/v1beta` 之间改写。
- 启动时 `GeminiWireRetirement.run` 先于提供商迁移执行：三个用途旧键、提供商列表里的 `gemini` 改成 `chat`，
  网关地址的 `/v1beta` 回到 `/v1`，Google 官方地址换到 `/v1beta/openai`；旧预设在提供商迁移时同样换算。
- 测试按钮对 chat 发 `POST /chat/completions` 最小请求；固定协议探测扩成 Responses / Anthropic / Chat 三路，
  前两者都不通而 chat 通时选 chat；固定选了 chat 的提供商直接测 chat。模型列表去掉 Google 兼容层 id 的
  `models/` 前缀。服务模板：Gemini 改为兼容入口 + chat，新增 Ollama（`http://localhost:11434/v1`）。

## Consequences

- 远程线程配置的 proto 没有 Chat 变体，映射为 Unspecified，远程下发 chat 不在支持范围。
- OpenRouter 的 `reasoning_details`（带签名的思考）不回放；经 OpenRouter 用 Claude / Gemini 的思考跨工具轮不连续。
- Gemini 经官方兼容层不返回思考摘要（未发 `include_thoughts`），岛上看不到 Gemini 的思考过程。
- 打包的 Waisland.app 要重跑 `build-app.sh` 才带上新的内核。
- 验证：`cargo test -p wai-api --lib`、`-p wai-tools --lib`、`-p wai-model-provider --lib`、`-p wai-core --lib tools::`；
  `swift test --filter "ChatWireTests|ModelProvidersTests"`；真实 `wai-app-server` 对本地模拟服务器跑四条端到端：
  chat 普通工具轮、chat + 桩 MCP、chat + Gemini 风格签名回传、anthropic + 桩 MCP。
