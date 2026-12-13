# Codex 网关兼容 + GPT-5.6 模型接入 + 未收录模型能力位对齐

- 状态：done
- 立项日期：2026-07-10
- 改动日期：2026-08-27

## 终态摘要

- **未收录 slug 的 fallback（`model_info_from_slug`）已对齐收录条目的能力位分布**（2026-08-27）：
  并行工具调用 / apply_patch(freeform) / tokens 截断 / 图像原档细节 / 思考摘要一律拉满；
  `supports_hosted_web_search` 与 `supports_search_tool` **只给 gpt 系 slug**，非 gpt 走
  standalone 客户端搜索。上下文窗一律 1M（有效窗 95% 折算 → 950k）。
- **standalone web_search 的协议门槛已放开**：`provider_eligible` 从「仅 Responses」放宽到
  Responses / Anthropic / Gemini 三条 wire（纯 Function 工具三条 wire 都能序列化与回放）。
  此前 gemini/anthropic wire 上的模型**没有任何搜索工具**，只能手搓爬虫。
- **models.json 的 gpt 系条目 context_window 全部抬到 1M**（max_context_window 同步 ≥1M）。
- **已否证的死路**（2026-08-27 三组 curl 对照实测，经 gateway.example.com）：
  - gemini 原生 googleSearch 与 functionDeclarations 混用 → 400，要求
    `toolConfig.includeServerSideToolInvocations`（Gemini 3 官方 flag），但该 flag 被网关
    剥离（camelCase/snake_case 均拒）→ **经此网关 gemini 自家搜索引擎不可用**，除非升级网关。
  - Claude 原生 `web_search_20250305`（anthropic wire）与 hosted `web_search`（Responses wire）
    均被网关**静默剥离**（上游是 Vertex，`req_vrtx_` 前缀实锤；Vertex Claude 无 Anthropic 搜索）。
  - 结论：经此网关唯一活着的 hosted 搜索 = gpt 系；claude/gemini 的「自家引擎」适配阻塞在网关层，
    内核侧已按此现实布防（非 gpt 一律 standalone）。
- 遗留：网关若升级支持 `includeServerSideToolInvocations` 透传，可在 gemini wire 补 googleSearch
  映射（序列化 + toolCall/toolResponse 回放）让 gemini 用上 Google 引擎。
- 历史结论（2026-07-10 首轮）：new-api 系网关的 codex 指纹三门槛（include 含
  encrypted_content / prompt_cache_key / 结构化 input）；GPT-5.6 三模型接入；详见过程日志。

## 过程日志

> 2026-07-10 首轮内容如下（旧式文档回填，仅追加不改动）。

---

## 1. 现象

- Base URL：`https://anyrouter.top/v1`，协议 `responses`，模型 `gpt-5.6-sol`。
- 岛「模型」设置的**测试按钮**、以及**真实会话**都返回：
  ```json
  {"error":{"message":"invalid codex request (request id: …)","type":"new_api_error",
   "param":"","code":"invalid_responses_request"}}
  ```
- 但**同一个模型走官方/宽松反代却能跑通**——这是关键反差，说明问题不在模型本身、也不在鉴权。

## 2. 排查结论：不是鉴权，是网关的 codex 指纹校验

`anyrouter.top` 是 **new-api 系的 codex 中转**。若鉴权失败会返回 `401`；这里是带 `request_id` 的
`400`，说明**鉴权已通过、请求进了 codex 适配器**，被**请求体形状**卡住。

对该网关做字段级 bisect（curl 实测），得出 **responses 请求的三处硬门槛**，缺任一即
`invalid codex request`（官方/宽松反代不校验这些，所以最小 body 也能通）：

| 硬门槛 | 说明 |
|---|---|
| `include` 必须含 `reasoning.encrypted_content` | **空数组 `[]` 也拒**，必须非空 |
| 必须带 `prompt_cache_key` | 缺失即拒（UUID 即可，无需真命中缓存） |
| `input` 必须是结构化 message 数组 | 纯字符串 `"input":"…"` 会被拒 |

`stream` true/false、`tools`/`tool_choice`/`parallel_tool_calls`/`reasoning`/`text` 等删掉都仍能过——
即该网关只用上面三项做「是不是真 Codex 客户端」的指纹识别。

## 3. 为什么岛发的请求满足不了

### 真实会话（wai 内核）
内核 `build_responses_request`（`wai/core/src/client.rs`）：
```rust
let reasoning = Self::build_reasoning(model_info, effort, summary);
let include = if reasoning.is_some() {
    vec!["reasoning.encrypted_content".to_string()]
} else {
    Vec::new()          // reasoning 为 None → include 空
};
```
而 `build_reasoning` 仅在 `model_info.supports_reasoning_summaries` 为真时返回 `Some`。
`include` 字段在 `ResponsesApiRequest`（`wai/wai-api/src/common.rs`）**没有 `skip_serializing_if`**，
空 Vec 也会序列化成 `"include": []`。

`gpt-5.6-sol` 当时**未收录进 `models.json`** → 走 fallback `ModelInfo`，
`supports_reasoning_summaries = false` → `reasoning = None` → `include = []` → 被网关判非法。

一句话：**岛不认识这个 slug，就当它不支持 reasoning，于是 `include` 发成空数组，恰好触发网关的空-include 拒绝。**

### 测试按钮（`ProviderTester.swift`）
它是**独立探测代码路径**，原本发的是极简 body：`input` 为纯字符串、无 `include`、无 `prompt_cache_key`
——三处门槛全不满足，故对严网关**恒失败**，且与真实会话请求不同形，会造成误判。

## 4. 修复（4 个文件）

### ① `wai/core` 侧不改，改岛下发的 config —— `AppServerBridge.swift`
responses 协议下增加 `-c model_supports_reasoning_summaries=true`。
经 `with_config_overrides`（`wai/models-manager/src/model_info.rs`，**所有 ModelInfo 的唯一收口**，
含 bundled / remote / fallback）无条件把 `supports_reasoning_summaries` 抬为 `true`，
从而 `reasoning` 变 `Some`、`include` 变非空。当代 responses 模型（gpt-5.x / codex 系）本就是
reasoning 模型，抬开无副作用；同时兜住**任意未收录的 responses 网关模型**（岛支持自定义 provider）。

> 副作用（正向）：修复前 `reasoning=None` 时，岛下方 effort 档位连同整个 reasoning 一起被丢弃、
> **纯摆设**；修复后 `reasoning=Some(effort)`，**effort 选择器才真正生效**。

### ② 测试按钮补齐指纹字段 —— `ProviderTester.swift`
responses 探测 body 改为与运行时同形：结构化数组 `input` + `include:["reasoning.encrypted_content"]`
+ `prompt_cache_key`（UUID）。实测该 body → HTTP 200、回复「ok」，`extractReply` 可解析。

### ③ 接入 GPT-5.6 三模型 —— `wai/models-manager/models.json`
基于 `gpt-5.5` 模板新增三条（置顶 priority −3 / −2 / −1）：

| slug | 定位 | 价格($/1M in-out) | 上下文 | effort 档 | 默认 |
|---|---|---|---|---|---|
| `gpt-5.6-sol` | 旗舰 | 5 / 30 | 1.05M | low/medium/high/xhigh/**max** | high |
| `gpt-5.6-terra` | 均衡 | 2.5 / 15 | 1.05M | low/medium/high/xhigh | medium |
| `gpt-5.6-luna` | 最快 | 1 / 6 | 1.05M | low/medium/high/xhigh | medium |

- 全系 1.05M 上下文、128K 最大输出；`gpt-5.6` 是 `gpt-5.6-sol` 的别名。
- `max` reasoning 档为 Sol 独享（GPT-5.6 新增）。
- `bundled_models_json_roundtrips` 测试通过，三条能正确解析进 `ModelInfo`。
- ⚠️ `models.json` 由 `include_str!`（`models-manager/src/lib.rs`）**编译进内核二进制**，
  改动**必须重建 wai helper**，光重打包 Swift 岛不生效。

### ④ 岛 effort 下拉对齐 —— `SettingsStore.swift`（EffortCatalog）
岛的 effort 档位是**岛侧硬编码**的（内核模型目录不经 app-server 暴露给岛），故单独对齐：
- `gpt-5.6-sol` → 五档含 `max`（实测 anyrouter 接受 xhigh / max），默认 high；
- `terra` / `luna` → 走 gpt 默认四档，默认 medium。

## 5. 部署路径

```bash
# 1. 重建 wai helper（models.json 改动只有这步能带进二进制）
cd wai && cargo build --release -p wai-app-server
# 2. 重打包岛（release 瘦身：从 target/release 拷 helper + 打进新 Swift）
cd .. && ./build-app.sh release
# 3. 重启岛，手测：
#    - 对该 provider 点「测试」→ 应变绿（模型可用 · 回复「ok」）
#    - 真实会话发一条 → 正常出词，不再 invalid codex request
#    - Sol 的 effort 下拉应出现 max 档
```

## 6. 备注

- **延迟**：anyrouter 单轮偏慢（low 档实测 ~79s），`max` 档更慢、烧更多 reasoning token，交互场景留意。
- **config override 的取舍**：三个 5.6 模型进目录后，内核按 slug 命中已拿到 reasoning 支持，
  `model_supports_reasoning_summaries=true` 对它们已冗余；保留是为兜住其它未收录的自定义 provider 模型。
  若想只靠目录、更纯粹，可删该行。
- **模型配置三层**：岛 `ProviderPreset`（baseURL/wireApi/apiKey/model）→ 内核 `ModelProviderInfo`
  （连接层：base_url/wire_api/env_key/http_headers/…，wire_api 仅 responses/anthropic/gemini 三值）→
  `models.json` 能力目录（每 slug 的 context_window / reasoning levels / verbosity / … 元数据）。

---

> 以下为 2026-08-27 第二轮追加。

## 7. 第二轮：未收录模型能力位对齐（2026-08-27）

**背景**：岛内 gemini-3.7-flash-high（gemini wire）体感远差于 gpt-5.6，会话数据+源码分析定位为
双因：① gemini wire 序列化器丢弃 namespace/hosted 工具（22→16 个工具，web_search/MCP 全没）；
② 未收录 slug 走 `model_info_from_slug` fallback，能力位全在最低档。

**完成内容**：
1. `wai/models-manager/src/model_info.rs`：fallback 对齐收录条目能力位分布——
   `supports_parallel_tool_calls/supports_reasoning_summaries/supports_image_detail_original=true`、
   `apply_patch_tool_type=freeform`、截断 bytes(10k)→tokens(10k)、context/max 一律 1M；
   `supports_hosted_web_search/supports_search_tool/support_verbosity` 按 `slug.contains("gpt")` 给
   （与收录条目分布一致：gpt 系全 true，claude/gemini 收录条目本来就是 false/None）。
   不改字段（用户指定）：有效窗口 95%、default/supported_reasoning_levels、base_instructions、
   input_modalities。grok Direct tool_mode 特判保留。
2. `wai/ext/web-search/src/extension.rs`：`provider_eligible` 从「仅 Responses」放开到
   Responses/Anthropic/Gemini 三条 wire——standalone 是纯 Function 工具，三条 wire 都能序列化。
3. `wai/models-manager/models.json`：8 个 gpt 条目 `context_window` 全部 373k/272k→1,000,000
   （max_context_window 同步 ≥1M）。claude/gemini/codex-auto-review 条目未动。

**否证记录（三组 curl 对照，经 gateway.example.com，2026-08-27）**：
- ❌ gemini googleSearch+functionDeclarations 混用：400 要求
  `toolConfig.includeServerSideToolInvocations`（Gemini 3 官方 flag，camelCase 实测、官方文档确认），
  但两种命名经网关均仍报同错 → 网关按自有结构重序列化时剥掉了该字段。单挂 googleSearch 可 200。
- ❌ claude Responses hosted `web_search`：200 但响应回显 tools 只剩 functionDeclarations
  （网关静默剥离），且 `req_vrtx_` 前缀实锤上游是 Vertex。
- ❌ claude anthropic wire `web_search_20250305`：200 但模型自述无搜索能力（server tool 被剥）。
- 结论：经此网关唯一可用 hosted 搜索 = gpt 系；claude/gemini「自家引擎」阻塞在网关层，
  内核按现实布防（非 gpt 一律 standalone 客户端搜索，Brave/豆包）。

**测试**：wai-models-manager 35 过（新增 fallback_capabilities_match_bundled_distribution）；
wai-web-search-extension 20 过（新增 gemini_and_anthropic_wires_are_eligible）；
wai-core --lib 修正 2 例受影响测试（hosted 分支显式关 hosted 位、multi_agent 测试关 tool_search
避免 namespace 延迟加载），其余失败为既存 4 例 + 1 例代理环境依赖（净环境下过）。

**验证与完成时间**：2026-08-27，见下条 e2e 追加。

**e2e 验证（2026-08-27）**：release 重建后，离屏隔离 app-server（gemini wire →
gateway.example.com/v1beta，模型 gemini-3.7-flash-high，features.standalone_web_search=true）：
turn 成功、模型真实调用 `web_search`（standalone Brave/豆包）、回答带引用角标 `[[1]]`、
`task_started.model_context_window=950000`（1M×95%）。gemini wire 从零搜索 → 搜索可用闭环打通。
