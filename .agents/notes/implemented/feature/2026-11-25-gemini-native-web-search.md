# Agent Note: wai 内核接入 Gemini 自有搜索

Status: implemented

## Problem

内核只在 `models.json` 与未收录兜底里给 GPT 系模型开启服务端 `web_search`，且非 `responses` 协议一律关闭 provider 的服务端搜索能力位。Gemini 模型无论经多模型 `Responses` 网关还是直连 Google 官方 `chat` 兼容端点（见 [Chat Completions 协议取代 Gemini 原生协议](../kernel/2026-10-25-chat-completions-wire.md)），主对话轮都会同时挂载二十余个自定义函数工具，上游会拒绝或剥离混挂的原生搜索工具，导致联网检索全部落到客户端的 Brave 与豆包两个自定义搜索引擎；未填写第三方搜索 Key 或关闭自定义联网搜索开关时，Gemini 模型无法使用自身的 Google Search 能力。

## Decision

Gemini 自有搜索由 `wai-web-search-extension` 的 `web_search` 函数工具以独立子请求承载，保持主对话轮协议与单一 `web_search` 工具名不变：

- **工具装配**：`spec_plan` 对 slug 含 `gemini` 的模型默认放行扩展 `web_search`（不受 `features.standalone_web_search` 开关限制，仍遵守 `web_search_mode != disabled` 与只读轮门禁）。
- **按协议分流独立检索请求**：`WebSearchTool` 在调用方模型为 Gemini 时，复用当前会话 `ModelProvider` 的地址、请求头、查询参数与鉴权（见 [模型提供商与按用途选模型](../architecture/2026-10-25-model-providers.md)）发起流式检索，按分块空闲超时读取响应：
  - **`Responses` 网关路径（优先）**：当 provider 协议为 `responses` 且地址非 Google 官方或显式 `v1beta` 入口时，向 `{base_url}/responses` 发送仅含 `tools: [{"type": "web_search"}]` 与 `reasoning: {"effort": "low"}` 的独立请求，触发多模型网关的专用原生检索通道；解析 `web_search_call`（检索词与来源）及 `output_text` 的 Unicode 字符偏移 `url_citation` 引用，校验至少存在其一以拦截静默剥离。
  - **Google 官方与 `v1beta` 路径**：直连 Google 官方域名（如 `generativelanguage.googleapis.com/v1beta/openai`）或非 `responses` 协议端点时，归一到 `{base}/v1beta/models/{model}:streamGenerateContent?alt=sse`，将非 OAuth 的 Bearer 凭证改写为 `x-goog-api-key`，发送仅含 `tools: [{"googleSearch": {}}]` 的请求，并按 UTF-8 字节偏移解析 `groundingMetadata`。
- **子请求候选链与成功模型缓存**：部分网关对模型名后缀（如 `-xhigh`、`-high`）赋予高于请求体 `effort` 的优先级，也有上游仅对轻量搜索白名单模型（如 `gemini-3.5-flash-lite`）开放原生检索。子请求按 `[剥后缀名, 原模型名, gemini-3.5-flash-lite, gemini-3.1-flash-lite]` 去重构造候选链：对模型未知（400 / 404 / 422）、单模型上游故障（500 / 502 / 503）及 HTTP 200 流内报错或缺失检索元数据的情形自动顺延下一个候选，对 401 / 403 / 429 鉴权限流错误快速失败；进程内按 `(base_url, requested_model)` 以 20 分钟 TTL 缓存最近一次跑通的候选模型，后续请求直接一步命中，若缓存模型后续失败则自动失效并重走候选链。
- **跳转还原与来源口径**：对返回来源中仍带 `grounding-api-redirect/` 的中转链接并发发起不跟随跳转的请求还原真实 URL；完成事件与结果条目统一上报 `provider = "web_search"`，与 GPT 自带搜索共用「模型自带搜索」展示口径。
- **回退边界**：当用户配置独立 `google` 搜索 provider 时优先遵循客户端 provider 顺序（见 [Google Search grounding 接入 web_search 一等 provider](./2026-12-03-google-search-grounding-provider.md)）；未配置 `google` 时，仅在 `features.standalone_web_search` 开启时装配本地 Brave / 豆包后端。Gemini 原生检索失败且本地后端已配置时自动回退，并按实际出结果的后端上报来源；无可用回退时将步骤标为失败并返回 `SEARCH_UNAVAILABLE` 指令。

## Alternatives considered

- **在主对话轮请求体里直接附带 `web_search` 或 `googleSearch`**：检索与最终回复可在一次请求内由服务端完成，少一次网络往返。不用它是因为主对话轮同时挂载大量自定义函数工具，Gemini 2.5 原生与多模型网关的 Antigravity 通道均拒绝或自动剥离与 `functionDeclarations` 混用的 `googleSearch`，`chat/completions` 流也不回传来源网址与标题。
- **所有端点一律改写到 `v1beta` `streamGenerateContent`**：只需维护一套 Gemini 原生请求与响应解析器。不用它是因为多模型 `Responses` 网关（如 `CLIProxyAPI`）在 `/v1/responses` 的单工具 `web_search` 入口上才会构造专用检索信封并由服务端解包跳转链接，直接打 `/v1beta` 不会触发专用检索通道。
- **恢复独立的 `WireApi::Gemini` 会话协议**：主对话全程走原生接口。不用它是因为单独维护第三套完整历史翻译与思考签名回放与协议收敛方向相悖，且主轮混挂自定义函数与 `googleSearch` 的上游限制依然存在。

## Consequences

- Gemini 模型无论走 `Responses` 统一网关（支持跨三家模型无缝切换会话）还是直连 Google 官方端点，均无需第三方搜索 Key 即可使用自身的 Google Search 能力，在 `exec` 代码模式里同样可调。
- 每次 Gemini 检索多一次独立的低思考预算检索请求（直连 `v1beta` 或未在网关解包时另含最多 3 秒的跳转头还原开销）；既不支持 `Responses` `web_search` 也不暴露 `v1beta` 的纯兼容上游会落回已配置的本地搜索引擎。
- 验证：`cargo test -p wai-login --lib`、`cargo test -p wai-web-search-extension`、`cargo test -p wai-core --lib tools::spec_plan`、`cargo check -p wai-app-server`。
