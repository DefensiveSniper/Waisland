# 内核原生 web_search：按模型分流 hosted / 本地检索

状态：**doing**（设计定稿，待开工）
创建时间：2026-07-31
最后整合：2026-07-31

> **文档说明**：本文档在 2026-07-31 当天经历多轮设计推演，累积了 7 次追加，其中包含
> 对早期结论的多处推翻与更正（尤其是豆包搜索版本选型的反复）。应用户要求，已**整合为
> 单一定稿版本并清除落选方案（豆包 Global 版）的全部信息**，以免实施时误用。
> 定稿前的推演过程不再保留。此后的修改恢复「仅追加」规则。

前置背景见 `docs/done/grok-web-search-and-provider-desync.md`：grok-4.5 经 CPA 云网关
时 hosted `web_search` 被**选择性剥离**（三组对照请求实证），xAI 原生 `search_parameters`
同样无响应，导致模型把 `web_search` 幻觉成 CLI 命令连发 17 次并编造搜索结果。

---

## 一、目标与范围

> 请求的模型如果本身支持 hosted 搜索，就走 hosted 搜索；如果不支持，就走本地
> agent 的搜索（自定义，接入搜索 provider）。

本期范围：

- **只做 Responses wire**。CPA 网关下 claude 亦支持 Responses，用户会把对话线切到
  Responses 协议，故本期不处理 Anthropic wire。
- 搜索 provider 接入 **Brave Search** 与 **豆包搜索 Custom 版**，Provider 与 API Key
  可在设置界面配置，支持**首选与回退顺序**。

---

## 二、现状链路（已完整追踪并交叉验证）

内核对「联网」有两套互斥实现，切换点在 `wai/core/src/tools/spec_plan.rs:260-269`：

```rust
let standalone_web_search_available = standalone_web_search_enabled(turn_context)
    && context.extension_tool_executors.iter()
        .any(|e| e.tool_name() == ToolName::namespaced("web", "run"));
let web_search_mode = (!standalone_web_search_available
    && turn_context.provider.capabilities().web_search)
    .then_some(turn_context.config.web_search_mode.value());
```

**只要检测到客户端搜索工具存在，hosted `web_search` 就自动不下发。**
「二选一」的仲裁逻辑内核已写好，本期不需要新造。

### A. hosted 链路（服务端执行）

配置默认值反直觉：`web_search_mode` 缺省是 **`Cached` 而非 Disabled**
（`core/src/config/mod.rs:2990` 的 `unwrap_or`），所以开箱即用就会下发
`{"type":"web_search","external_web_access":false}`。`Live` 才置 true，`Disabled` 才不下发。
两个 legacy flag（`WebSearchCached` / `WebSearchRequest`）均 Deprecated 且默认关。

hosted 工具彻底消失的两种情况：`use_responses_lite` 为真时 `hosted_model_tool_specs`
整段早退；**Anthropic 协议下 hosted web_search 被直接丢弃**
（`tools/src/tool_spec.rs:97-98`，`create_tools_json_for_anthropic_api` 只处理
Function / Freeform）。

### B. standalone 链路（客户端执行）

完整实现已存在于 `wai/ext/web-search/`（crate `wai-web-search-extension`），
已在 `app-server/src/extensions.rs:52` 注册。但在 Waisland **从未生效**，三道闸全关：

| 闸门 | 位置 | 现状 |
|---|---|---|
| `available` 判定 | `ext/web-search/src/extension.rs:41` | `is_openai()` 即 `name == "OpenAI"`；岛下发 `name="Local"` → 恒 false |
| Feature flag | `features/src/lib.rs:813` | `standalone_web_search` 默认 false（UnderDevelopment 不影响可开启） |
| 后端 | `wai-api/src/endpoint/search.rs:32` | 打 OpenAI 私有 `alpha/search`，需 OpenAI 鉴权，返回**加密 blob** |

### C. 响应回流与 UI（决定自建工具要产出什么）

上游 `web_search_call` → `ResponseItem::WebSearchCall` → `TurnItem::WebSearch` →
`EventMsg::ItemStarted/ItemCompleted` → app-server `item/started` / `item/completed` → 岛。
**没有 web-search 专用实时通道**；legacy `WebSearchBegin/End` 在 app-server 落进
`_ => {}` 被丢弃，只用于 rollout 回放。

岛只读两个字段：`id`（`AppServerBridge.swift:964`，step 行去重覆盖）与 `query`
（`:882-884`，决定显示「联网搜索 "xxx"…」还是「联网搜索…」）。`action` 不消费。

**关键**：extension 侧 `turn_item_emitter.emit_started/emit_completed`
（`ext/web-search/src/tool.rs:106/113`）经 `core/src/tools/handlers/extension_tools.rs:74`
桥成 `TurnItem::WebSearch`，与 hosted 共用**同一个事件出口**
（`session/mod.rs:1824/1837`）——因此自建工具复用这条通道，**岛内 UI 一行 Swift 都不用改**。

> 澄清一处易混：`AppServerBridge.swift:949` 的 `kinds.allSatisfy { $0 == "search" }`
> → 「搜索内容…」读的是 `commandExecution` 的 `commandActions`，来源是内核对 grep/rg
> 的启发式解析，是**本地文件检索**，与联网搜索无关。

---

## 三、设计

### 1. 新增按模型的 hosted 能力位

`ModelInfo` 目前**没有**任何「支持 hosted 搜索」的信号（`supports_search_tool` 是
tool_search 延迟工具发现，不是联网），现有判定粒度只到 provider + config。故新增：

```rust
// wai/protocol/src/openai_models.rs，与隔壁 use_responses_lite 同构
#[serde(default)]
pub supports_hosted_web_search: bool,
```

`#[serde(default)]` ⇒ models.json 未标注的模型一律 false，`model_info_from_slug`
的 fallback（`models-manager/src/model_info.rs:64`）同样是 false。

**这个默认值正是所需语义**：models.json 只收录 14 个条目，而 CPA 网关有 48 个模型
——grok-4.5 走 fallback → false → 自动本地搜索；gpt-5.4/5.5/5.6 精确命中 → 标 true →
走 hosted。无需维护黑名单。

匹配规则是**最长前缀**而非精确相等（`find_model_by_longest_prefix`，
`manager.rs:421-437`，判定 `model.starts_with(&candidate.slug)`），因此
`gpt-5.5-preview` 这类变体会自动继承 `gpt-5.5` 的能力位。

### 2. 分流判定（`core/src/tools/spec_plan.rs`）

在 `is_custom_openai_compatible_provider` 旁新增：

```rust
/// 该模型是否真能用服务端 hosted 搜索。provider 能力位是上限，模型能力位是实际。
fn hosted_web_search_supported(turn_context: &TurnContext) -> bool {
    turn_context.provider.capabilities().web_search
        && turn_context.model_info.supports_hosted_web_search
}
```

改两处：

- `hosted_model_tool_specs`（`:267`）：`provider.capabilities().web_search` →
  `hosted_web_search_supported(turn_context)`，不再下发注定被网关吞掉的工具。
- `standalone_web_search_enabled`（`:604`）：追加 `&& !hosted_web_search_supported(...)`。

分流即闭环：**支持** → standalone 关 → 自建工具被 `:944` 过滤 → hosted 下发；
**不支持** → standalone 开 → 自建工具注册 → `:260` 探测到 → hosted 自动不下发。

`Feature::StandaloneWebSearch` 保留为总开关（可一键回到现状），岛经
`-c features.standalone_web_search=true` 下发（与现有 `features.memories=true` 同套路）。
`apply_map`（`features/src/lib.rs:409-479`）无任何 stage 检查，UnderDevelopment 不影响开启。

### 3. 命名决策：**无命名空间的普通函数工具 `web_search`**

放弃沿用 `ToolName::namespaced("web","run")`，改用 `ToolSpec::Function` +
`ToolName::plain("web_search")`。理由是命名空间形态在本项目有两条实打实的故障史：

1. **撞名**：图片生成**故意没有**启用 standalone，`spec_plan.rs:382-389` 注释写明是
   standalone 的 `image_gen` 命名空间会与网关自身暴露的 `image_gen` 撞名，撞后
   `spec_plan.rs:953` 只 warn 一句静默 skip。`web` 命名空间同风险。
2. **命名空间被网关摊平**：grok 经网关调 MCP 报 unsupported 的根因即请求侧 namespace
   被摊成裸名、回程 function_call 不带 namespace 字段导致查表 miss，靠
   `registry.rs:359` 的裸名兜底才修好。用命名空间等于重走雷区。

plain function 一次绕开两类问题，且是唯一在 Responses 与 Anthropic **两种协议下都存活**
的形态（`tools/src/tool_spec.rs:99`），将来覆盖 claude 线不必重做。

**无冲突验证**：`reserved_tool_names` 仅从 `planned_tools.runtimes()` 收集
（`spec_plan.rs:917-921`），而 hosted spec 走 `hosted_specs` 独立通道，两者不同集合；
何况按设计二者永不同时下发。

代价：需同步改 `spec_plan.rs:260` 与 `:944` 两处按名探测——本就在改动范围内。

### 4. 改造 `ext/web-search` 而非新建 crate

该 crate 已挂在 workspace（`wai/Cargo.toml:37/140`）与 app-server（`Cargo.toml:58`），
`install()` 已在 `extensions.rs:52` 注册。原地改造比新建少动四个文件，也避免两个
executor 重名后被静默 skip。依赖 `reqwest` / `serde` / `urlencoding` 均为现成 workspace
依赖，**不新增第三方库**。

改造点：

- `extension.rs:41` 的 `available`：去掉 `is_openai()` 独占，照 fork 已确立的先例
  （`spec_plan.rs:357-362` 的 `is_custom_openai_compatible_provider`，注释明说该函数就是
  用来「widen OpenAI-only feature gates without touching the official path」）放宽到
  自建 OpenAI 兼容 Responses 网关。
  **注意**：`available` **不得**因「未配置 provider」而摘掉工具——见 §五 L1。
- `tool.rs` 的 `spec()`：换成 plain function + 简单 schema（见 §3.6）。
- `tool.rs` 的 `handle()`：换成 provider 抽象调度（见 §3.6）。
- `output.rs`：`EncryptedSearchOutput` → `wai_tools::JsonToolOutput` 明文。
- **保留** `emit_started` / `emit_completed`（岛内搜索 UI 靠它）。
- **保留** OpenAI `alpha/search` 分支作为 `is_openai()` 为真时的后端，不砍上游能力。

> 硬性要求：`emit_started/completed` 的 `id` 必须显式用 `call_id` 且两次一致，
> 否则多次搜索会在岛内被 `upsertStep` 覆盖成同一行。hosted 路径用了
> `id.clone().unwrap_or_default()`（`event_mapping.rs:189`），自建时不可照抄。

### 5. 配置下发：统一走环境变量

API Key **绝不进命令行参数**（`ps` 泄露；项目内 `WAI_LOCAL_API_KEY` 已是此约定）。
顺序与端点若走 `-c`、Key 走 env 会造成一半一半难以理解，故统一用
`WAI_WEB_SEARCH_*` 前缀的环境变量，由岛从设置读出后注入 app-server 进程。
好处：零改动 `ConfigToml` / `Config`，diff 最小。

| 环境变量 | 含义 |
|---|---|
| `WAI_WEB_SEARCH_PROVIDERS` | 逗号分隔，**顺序即首选→回退**，如 `brave,doubao` |
| `WAI_WEB_SEARCH_BRAVE_KEY` | Brave API Key（钥匙串取出后注入） |
| `WAI_WEB_SEARCH_BRAVE_ENDPOINT` | 可选，覆盖默认端点 |
| `WAI_WEB_SEARCH_DOUBAO_KEY` | 豆包搜索 Key |
| `WAI_WEB_SEARCH_DOUBAO_ENDPOINT` | 可选，覆盖默认端点 |
| `WAI_WEB_SEARCH_HOSTED_MODELS` | 可选，逗号分隔的 slug/前缀，覆盖 §1 的静态能力位 |

遵循 [[provider-url-follows-settings]] 约束：端点一律来自设置，代码内不写死可用地址
（各 provider 的官方默认端点属于协议常量，不属于「网关地址」，可作为缺省）。

### 6. Provider 抽象与工具契约

```rust
#[async_trait]
trait SearchBackend: Send + Sync {
    fn id(&self) -> &'static str;
    async fn search(&self, query: &str, count: usize) -> Result<Vec<SearchHit>, SearchError>;
}

struct SearchHit {
    title: String, url: String, snippet: String,
    published_at: Option<String>, score: Option<f32>, source: &'static str,
}
```

调度：按 `WAI_WEB_SEARCH_PROVIDERS` 顺序依次尝试，**首个返回非空结果者胜出**；
全部失败则返回结构化错误文本（**绝不返回静默空结果**——否则模型会编造，见 §五）。

模型可见的工具 schema 刻意保持简单（只有 `query` 与可选 `count`），**不复刻**
OpenAI `SearchCommands` 那套 `open`/`click`/`find`/`screenshot`/`finance` 命令族——
后端只做检索，暴露做不到的能力会诱导模型走空。

输出为明文 JSON（结果数组 + 每条 title/url/snippet），模型可直接在正文里写成
Markdown 链接；岛的 `MarkdownTextView` 天然渲染为可点链接（`:534-538`），无需
hosted 那套 `\u{E200}cite` marker + annotations 回写机制（客户端工具也注入不了）。

### 7. 岛侧设置

设置 ▸ 模型（或独立分区）新增「联网搜索」区块，沿用 `EmbeddingSection` 的
草稿态 + 保存按钮模式：总开关、provider 顺序（首选/回退）、各 provider 的 Key
（走钥匙串 `ProviderSecret`，参照 `embed.apiKey` 命名）与可选端点覆盖，
外加一个**「重新探测」按钮**（见 §四）。
保存后经 `AppServerBridge` 的 env 注入生效（改设置会重启内核，与现有行为一致）。

---

## 四、Provider 契约（均已本机实测）

### Brave Search —— 用 `/v1/llm/context`

专为 LLM 设计（2026-02 上线，官方在 Web Search 页顶部即引导 agent 场景改用它），
一次调用直出已抽取的正文分块，省掉网页抓取层。

```
POST https://api.search.brave.com/res/v1/llm/context
Headers: X-Subscription-Token: {key}      // 不是 Bearer
         Content-Type: application/json
         Accept: application/json
         Accept-Encoding: gzip            // reqwest 需开 features=["gzip"]
Body:    {"q":"...", "count":20, "maximum_number_of_tokens":8192,
          "context_threshold_mode":"balanced", "freshness":"pw"}
取结果:  resp["grounding"]["generic"] -> [{ url, title, snippets: [String] }]
         resp["sources"] -> { url: { title, hostname, age } }
```

参数要点：`count` 1–50（默认 20）、`maximum_number_of_tokens` 1024–32768（默认 8192）、
`context_threshold_mode` = strict/balanced/lenient/disabled、`freshness` =
`pd`/`pw`/`pm`/`py` 或 `YYYY-MM-DDtoYYYY-MM-DD`（用 `to`，无空格）。
官方提示：`snippets` 可能混入 JSON 序列化的结构化数据，后处理要兼容；建议 30s 超时；
`grounding.generic` 为空要优雅降级。

备用形态 `GET /v1/web/search`：`q`（≤400 字符）、`count` ≤20、`offset` ≤9，
结果在 `web.results[]`，字段 `title` / `url` / `description`(snippet) / `page_age` / `age`。

计费与限流：$5 / 1,000 次，Search 套餐 **50 req/s**，每月赠 $5 credits（≈1,000 次）；
同一套餐同时覆盖 web search 与 llm context。超限 429，响应头
`X-RateLimit-Limit/Remaining/Reset`，**运行时读头，不要硬编码速率**。

### 豆包搜索 Custom 版

> **必须区分**：火山方舟的 **Web Search 联网内容插件**只能挂在 Responses API 的 `tools`
> 里给大模型用，**没有独立检索接口**，不可用。**豆包搜索（SearchInfinity）**才是独立
> HTTP API。另：网传 `https://api.volcengine.com/web_search/v1/query` 是**假端点**
> （实测 302 重定向）。

```
POST https://open.feedcoopapi.com/search_api/web_search
Headers: Authorization: Bearer {key}
         Content-Type: application/json
Body:    {"Query":"...",              // 必填，1~100 字符（超长截断），不支持多词
          "SearchType":"web",         // 必填，web / image
          "Count":10,                 // 最多 50
          "Filter":{"NeedContent":true,"NeedUrl":true,
                    "Sites":"a.com|b.com",      // 指定站点，| 分隔，最多 20
                    "BlockHosts":"c.com",       // 屏蔽站点，| 分隔，最多 5
                    "AuthInfoLevel":0},         // 0 不限 / 1 仅"非常权威"
          "TimeRange":"OneYear",      // OneDay/OneWeek/OneMonth/OneYear
                                      // 或 2024-12-30..2025-12-30（两个点，非 to）
          "ContentFormats":"markdown",// text(默认) / markdown
          "Industry":"finance"}       // 可选 finance / game / gov
```

**实测响应结构**（2026-07-31 本机真实调用）：

```
ResponseMetadata { RequestId, Action, Version, Service, Region, Error? }
Result {
  ResultCount, WebResults[], SearchContext, TimeCost, LogId,
  Choices, Usage, ImageResults, CardResults
}
WebResults[] {
  Id, SortId, Title, SiteName, Url,
  Snippet,        // ~200 字，官方明确「不建议用于大模型场景」——不要取
  Summary,        // 500~1000 字与 query 相关片段，官方推荐喂大模型 ★
  Content,        // 完整正文（text 或 markdown）★
  PublishTime,    // ISO8601，如 2026-05-18T04:57:10+08:00
  LogoUrl, RankScore (0~1), AuthInfoDes, AuthInfoLevel (1~4，1 最权威),
  RuyiInfo, ContentFormats
}
```

**⚠️ 错误处理陷阱（实测确认）**：鉴权失败也返回 **HTTP 200**，错误藏在响应体：

```json
{"ResponseMetadata":{"RequestId":"...","Error":{"CodeN":700901,
  "Code":"invalid_api_key","Message":"invalid api key"}},"Result":null}
```

因此**绝不能只看 HTTP status**，必须两步判定：
① `ResponseMetadata.Error` 是否存在 → ② `Result` 是否为 null。
（实测 Custom 版的 `Result` 内**没有** ErrorCode/ErrorMsg 字段，两步即可。）

错误码：`10400` 参数错、`10403` 账号/权限错、`10406` 免费额度用尽、`10409`/`10410`
套餐模式或套餐缺失、`10412` 套餐额度不足、`10500` 内部错（可重试）、`700429` 超 QPS、
`700901` APIKey 无效。这些**一律**按 §五 L3 归入 `SEARCH_UNAVAILABLE`。

端点域名 `open.feedcoopapi.com` **不在 volcengine.com 域下**，企业网络白名单需单独放行。
鉴权走 API Key + Bearer，**不必碰火山 AK/SK 签名**。

计费与限流：¥0.020/次；每账号每月**免费 500 次**；账号维度默认 **5 QPS**（可工单扩容）。

### 实测：Custom 版的国际覆盖能力（2026-07-31，用户提供 Key）

官方产品对比中并未把「覆盖全球站点」列为 Custom 版特性，但**实测证明它并非只能搜国内站**：

| 测试 | 结果 |
|---|---|
| `Filter.Sites="hltv.org"` + `CS2 major ranking` | ✅ 命中 hltv.org，`Content` 7604 字符、`Summary` 440 字符、`PublishTime`、`RankScore` 0.105、`AuthInfoDes` 正常权威 |
| 无过滤 + `HLTV CS2 team rankings` | 10 条含 sport.ua / talkesport.com / esports.ru / cs2news.com / maisesports.com.br 等国际站，**每条 Summary 与 Content 均非空** |
| 无过滤 + `rust async runtime tokio vs async-std` | 8 条中 7 条为中文站（掘金/CSDN/简书/腾讯云/华为云），仅 1 条 users.rust-lang.org |

**结论**：Custom 版能返回国际站点内容，但**英文技术类检索的排序明显偏好中文源**。
这正好与 Brave 互补——Brave 补英文技术检索，豆包补中文与时效。故**默认顺序
`brave,doubao`**，由用户在设置中调整。

---

## 五、反幻觉防线（本项目的核心诉求）

### 事故机制：grok 收到过错误，但错误从未表达「你没有搜索能力」

从 rollout 提取模型实际收到的工具返回：

- 第一次：`failed to parse function arguments: invalid type: floating point 8000.0, expected usize`
- 其后 16 次：`zsh: command not found: web_search`

这两类错误的语义分别是「**你参数写错了**」和「**这个命令不存在**」。模型据此判断
「我调用姿势不对」，换姿势重试 17 次后放弃，并合理化成「我搜索了 OpenAI、OpenRouter、
Together 的定价页」。

**结论：有报错 ≠ 能防幻觉。** 缺失的是一条权威、语义明确的「你没有联网能力，
也没有拿到任何结果」。

### L1 · 永远暴露 `web_search` 工具，即使一个 provider 都没配置

反直觉但关键：工具**缺席**会逼模型即兴发挥（猜 shell 命令）；工具**在场但明确拒绝**
才给模型可依据的事实。把「沉默的缺席」换成「明确的拒绝」。
未配置属于运行期状态，由 L2 的错误文本承担，**不由工具可见性承担**。

### L2 · 错误文本必须是指令而非描述

`FunctionCallError::RespondToModel(String)`（`tools/src/function_call_error.rs:5-10`）
的内容原样进模型上下文。返回体应形如：

```
SEARCH_UNAVAILABLE: 联网搜索不可用（原因：<具体>）。
你没有执行任何搜索，也没有获得任何搜索结果。
禁止声称你已搜索过，禁止编造来源、链接或引用。
请直接告知用户联网搜索当前不可用。
```

必须用 `RespondToModel` 而非 `Fatal`——后者会中断本轮，而我们要的是让模型**带着这个
事实继续如实回答**。

### L3 · 严格区分「搜到 0 条」与「没搜成」

二者绝不能都返回空数组，否则模型无从分辨，易把失败当「没找到」进而自行补脑：

- `SEARCH_EMPTY`：检索成功但无结果 → 模型可如实说没找到
- `SEARCH_UNAVAILABLE`：根本没搜成 → 触发 L2 的禁令文本

多 provider 回退**全部失败**时，错误体须逐个列出各 provider 的失败原因，
不可笼统一句「搜索失败」（否则无法区分是 Key 错、限流还是网络）。

### L4 · 岛内 UI 必须能显示失败——唯一人类可核验的防线

⚠️ **现存缺口**：`WebSearchItem` 只有 `{id, query, action}`
（`protocol/src/items.rs:131-135`），**没有 status 字段**；岛侧终态判定是
`state = completed ? .done : .running`（`AppServerBridge.swift:977-985`）。
即只要发了 `emit_completed`，该行一律显示成功——**搜索失败时 UI 仍显示绿勾**，
模型嘴上说搜了、界面也"证实"搜了，用户无从察觉。

两个解法：① 给 `WebSearchItem` 加 status 字段（协议 + 岛侧两端改动）——**推荐**，
这是最后兜底；② 失败时把 `query` 写成醒目失败文案（零协议改动，hack）。

### 尚未拆除的诱因

`openai-docs` 系统技能中「Docs MCP 不行就 fallback 到 official-domain web search」
的指令仍在。本地搜索工具就位后危害显著降低，但**若 provider 未配置，该指令仍会把模型
推向同一个坑**——这正是 L1「永远暴露工具」必要性的直接来源。

---

## 六、免维护的能力探测（解决「换网关怎么办」）

### 问题

§三.1 的静态能力位依赖编译进内核的 `models-manager/models.json`
（`include_str!`，改它必须重建 helper）。换 provider 网关、出现新模型时不可能改内核。

### 关键实测：网关的剥离行为在流式响应**第一个事件**里就暴露了

对 CPA 网关实测（grok-4.5 + hosted `web_search`，`stream:true`），`response.created`
——整个 SSE 流的**第一个事件**，早于任何模型输出——payload 即带 `"tools": []`。
我们发了 `web_search`，回显是空数组，**剥离行为此刻已完全可判定**。

而内核当前把这个信息**整个丢掉**：`wai-api/src/sse/responses.rs:337-341` 收到
`response.created` 只回一个空的 `ResponseEvent::Created {}`（`response.completed`
也只取 `id`/`usage`/`end_turn`）。

### 缓存现状

- 远端模型目录缓存落在 `~/.wai/models_cache.json`（`manager.rs:24` 的 `MODEL_CACHE_FILE`）。
- **本机实测该文件不存在** —— CPA 网关不提供 Codex 格式的 `ModelsResponse`，
  内核从未拉到过远端目录，实际候选只有编译进去的 models.json。
- 上游留有 TODO（`manager.rs:360-361`）：缓存**未按 provider 隔离**，换网关会复用
  上一个网关的缓存条目。**我们自建的能力缓存切勿重蹈此覆辙。**

### 三层方案

**必须理解一个不对称性**：被动观测只能学到「发了但被剥离」（true→false），
学不到「没发但其实能用」（false→true）——因为不发就没有回显可观测。

| 方向 | 手段 |
|---|---|
| 未知模型的安全起点 | **静态默认 `false`** —— 换任何网关、任何新模型都自动走本地搜索，无需改内核。最坏是多花一次检索费，**绝不会静默失败导致模型编造** |
| true→false（危险方向） | **带外探测** —— 见下 |
| false→true（省钱方向） | 同上带外探测；`WAI_WEB_SEARCH_HOSTED_MODELS` 作手工逃生口 |

### 恢复检测必须靠主动探测（TTL 本身不够）

TTL **判断不了恢复**：一旦标记为不支持就不再发送 hosted，也就永远没有回显可观测。
TTL 只决定「何时再发一次」，真正要定的是**这一次发送放在哪里**：

| 方案 | 代价 | 结论 |
|---|---|---|
| 甲 · 撞真实流量（TTL 到期后用真实提问试） | 若上游未恢复，该轮**无搜索工具→模型编造** | **不采用** |
| 乙 · **带外探测**：发一次性极小请求（`"hi"` + 最小 `max_output_tokens` + `tools:[web_search]`），**读到 `response.created` 立刻断流** | 生成未开始，仅一次请求开销 | **第一期采用** |
| 丙 · 同轮重试：发现剥离当场断流换工具重发本轮 | 零降级轮，但需中途重跑 `spec_plan` 并重建请求；且本地工具当前会被 `:944` 过滤出注册表 | 二期候选 |

带外探测**不依赖当前判断结果**，因此双向都能学到：首次遇到未知模型先探一次，
在用户第一次需要搜索**之前**就得到真相，连「一轮降级」都不存在。

### ⚠️ 判定规则（必须写死，否则误伤官方 provider）

**只有当 `response.created` 回显的 `tools` 字段「存在且不含 web_search」时，才判定为
被剥离。** 若某 provider 根本不返回 `tools` 字段，属**信息不足**，必须保持原有判断，
绝不可当作剥离——否则会把正常工作的官方 OpenAI provider 误标成不支持。

### 实现草图

1. `responses.rs:337-341`：从 `event.response["tools"]` 提取每项 `type`，
   随 `ResponseEvent::Created { tool_types }` 上抛（当前是空结构体）。
2. core 侧比对本轮发出的 hosted 工具与回显，缺失即记 negative 观测。
3. 落盘 `~/.wai/web_search_capability.json`，**按 provider base_url + 模型 slug 双键**。
4. `hosted_web_search_supported()` 判定顺序：设置覆盖 > 学习到的 negative > 静态位。
5. 第一期只做带外探测 + 设置里的**「重新探测」按钮**；TTL 自动探测留作可选项
   （零后台流量、零隐式行为）。

---

## 七、风险与待确认

1. models.json 改动需 `cargo build --release` 重建 helper 并重打包（`include_str!` 编译期内联）。
2. 本期不覆盖 Anthropic wire；若未把对话线切到 Responses，claude 线无本地搜索。
3. `standalone_web_search` 与 `web_search_mode != Disabled` 是两道独立闸，
   任一关闭都会让自建工具消失（`spec_plan.rs:944`）。
4. Brave 老「2000 次/月免费套餐」对存量账号是否仍有效——官方无公告页，仅二手报道称
   2026-02 已取消改为 $5 credits。**未确认**。
5. Brave 官方限流文档示例值（1 req/s）与定价页（50 req/s）不一致——以运行时
   `X-RateLimit-*` 响应头为准。
6. 独立待办（与本方案无关但同源）：内核对整数参数的严格反序列化会拒绝模型发来的浮点
   （`8000.0` 被 `usize` 拒），这是 grok 首次调用失败的真实原因，也与 session-mining
   发现的「39 条 ERROR 是浮点 timeout 被 u64 拒」同根。建议单独修。

---

## 八、验证计划

- `cargo check -p wai-app-server` + `cargo build --release`（改 models.json 必须）
- 单测：分流判定（支持 hosted 的模型不挂本地工具、不支持的反之）
- 单测：豆包错误体（HTTP 200 + `Result: null`）必须被识别为失败而非空结果
- `swift build --product Waisland` 见到 Linking
- 端到端：grok-4.5 提一个需实时信息的问题，查 rollout 落盘确认出现真实工具调用
  与非空结果；对照 gpt-5.x 确认仍走 hosted（rollout 里有 `web_search_call`）
- 反幻觉：故意清空 Key，确认模型明确告知「联网搜索不可用」而非编造
- 岛内目视：「联网搜索 "xxx"…」状态与处理过程行正常，多次搜索不塌成一行

---

## 2026-07-31 · 实现完成（三层落地）

按 §三 顺序实施完毕，设计未偏离，以下记录与设计不同或值得注意之处。

### 内核 · 按模型分流

- `ModelInfo.supports_hosted_web_search`（`protocol/src/openai_models.rs`，`#[serde(default)]`）。
  models.json 给 9 个 OpenAI 系条目（`gpt-*` / `codex-*`）标 true；claude / gemini 保持
  false 走客户端搜索——经网关的 hosted 能力未经证实，安全默认优先，用户实测后可用
  设置侧覆盖纠正。
- `spec_plan.rs` 新增 `hosted_web_search_supported()`，并改写 `standalone_web_search_enabled()`
  为 `!hosted_supported && (use_responses_lite || Feature::StandaloneWebSearch)`。
- **与设计的偏差**：`standalone_web_search_enabled` 原先要求 `namespace_tools_enabled`，
  本次**移除**该条件——客户端工具已改为无命名空间的普通函数，命名空间能力位与之无关，
  留着会平白多一个失效开关。
- 工具名常量 `WEB_SEARCH_TOOL_NAME` 落在 `wai-tools`（`tool_spec.rs`），core 与 ext 共用，
  避免两处硬编码字符串漂移。hosted spec 的 `name()` 也改为引用该常量。

### 内核 · 检索后端

- 新增 `ext/web-search/src/backend.rs`：`SearchBackend` trait + Brave / 豆包两个实现 +
  `run_search()` 顺序回退调度。新增依赖仅 `reqwest`/`serde`/`tracing`，均为 workspace 现成项。
- **保留上游能力**：`SearchMode::Upstream` 分支仍走 OpenAI `alpha/search`，仅在
  `is_openai()` 为真时启用。**与设计的偏差**：为让内核只需按单一名字探测，上游分支的
  工具形态由 `web.run` 命名空间改为同名普通函数 `web_search`（schema 与描述不变）。
- HTTP 客户端复用 `wai_login::default_client::build_reqwest_client()`——自带
  `WAI_HTTP_PROXY` 代理与自定义 CA 处理，Brave 海外端点因此天然支持岛内的代理设置。

### 岛侧

- `SettingsKeys` 增 `webSearch.*` 五项；Key 走钥匙串（`ProviderSecret.webSearchApiKey`，
  按 provider 分账户）。
- `WebSearchSettings.apply(to:)` 统一注入 `WAI_WEB_SEARCH_*`；`AppServerBridge` 在
  env 段调用，并在启动参数追加 `features.standalone_web_search=true`（受总开关控制）。
- 设置 ▸ 模型 新增「联网搜索」卡片（`Views/WebSearchSection.swift`），沿用
  `EmbeddingSection` 的草稿态 + 保存模式。首选顺序用单一分段控件表达（当前仅两个
  provider，无需排序 UI）。

### 反幻觉防线落地情况

| 层 | 状态 |
|---|---|
| L1 永远暴露工具 | ✅ `provider_eligible()` 不含「是否配了 provider」；未配置时工具仍在 |
| L2 错误文本是指令 | ✅ `unavailable_message()`，走 `RespondToModel`；有回归测试锁住禁令措辞 |
| L3 区分空结果与失败 | ✅ `SEARCH_OK` / `SEARCH_EMPTY` / `SEARCH_UNAVAILABLE` 三态；全部失败时逐个列出 provider 原因 |
| L4 岛内显示失败 | ❌ **未做**，`WebSearchItem` 仍无 status 字段，失败在岛内仍显示为完成 |

L4 需要协议 + 岛侧两端改动，本次未纳入，仍是已知缺口。

### 验证

- `cargo test -p wai-models-manager` 32 项、`cargo test -p wai-core --lib tools::spec_plan`
  23 项、`cargo test -p wai-web-search-extension` 16 项全绿。
- `cargo check -p wai-app-server` 通过；`swift build --product Waisland` 见到 Linking。
- `swift test --filter WebSearchSettingsTests` 4 项全绿（下发链路契约）。
- 新增回归测试重点：豆包「HTTP 200 + Result:null」必须判为失败而非空结果；
  多 provider 回退与全失败时的原因聚合；`SEARCH_UNAVAILABLE` 文本含明确禁令。
- 已知与本次无关的既有问题：`multi_agent_v2_list_agents_filters_by_relative_path_prefix`
  在 debug 构建下栈溢出（改动前后一致，已用 git stash 对照确认）。

**本次追加完成内容**：三层实现全部落地并通过测试；记录三处与设计的偏差（移除
namespace 条件、上游分支改同名函数工具、工具名常量上提至 wai-tools）；标注 L4 仍为缺口。
**完成时间**：2026-07-31。

### 端到端验证（release 二进制实测）

用一个 mock Responses 端点捕获内核**实际下发的 tools 数组**，对照两个模型：

| 模型 | 下发的 web_search 条目 | 判定 |
|---|---|---|
| `grok-4.5`（未收录 → 能力位 false） | `{"type":"function","name":"web_search"}` | ✅ 走客户端工具 |
| `gpt-5.5`（models.json 标 true） | `{"type":"web_search"}` | ✅ 走 hosted 工具 |

反幻觉 L1 单独验证：把 `WAI_WEB_SEARCH_BRAVE_KEY` 置空后重跑 `grok-4.5`，工具**仍然在场**
（仍为 `function/web_search`）——即未配置 provider 不会让工具消失，模型调用时会收到
`SEARCH_UNAVAILABLE` 的明确禁令，而非面对空缺去猜 shell 命令。

验证所用二进制为 `build/Waisland.app/Contents/Helpers/wai-app-server`（release，含新
models.json），非 debug 构建。

---

## 2026-07-31 · 用户三轮真机测试追踪 + Brave 端点修正

追踪 rollout 落盘核对三轮实测是否走本设计路径。**结论：分流全部正确**，但发现
Brave 端点选型错误（已修）。

### 三轮结果

| 轮次 | 模型 | 实际路径 | 判定 |
|---|---|---|---|
| `17-12-18` | grok-4.5 | 调用客户端 `web_search` 5 次，`status=SEARCH_OK`，每次 8~10 条真实结果 | ✅ 符合设计 |
| `17-21-48` | claude-sonnet-5 | 调用客户端 `web_search` 1 次（未传 `count`，走默认 8），`SEARCH_OK` 8 条 | ✅ 符合设计 |
| `17-24-48` | claude-sonnet-5（搜索关闭） | **无 `web_search` 工具**，模型改用 `exec_command` + `computer` 驱动 Edge 查 HLTV | ✅ 开关生效 |

字段映射经真机确认：`title` / `url` / `snippet` / `published_at` / `score` / `source` 全部
正确落位；最终回答均基于真实检索内容，**三轮都没有出现编造**。

第三轮值得记录：关闭搜索后模型并未编造，而是即兴改用 shell + computer-use 开浏览器
（curl HLTV 撞 Cloudflare 拦截页 → curl Liquipedia 得 2KB 拦截页 → 拉起 Edge 读页面）。
本项目具备 computer-use 才有这条退路；这也反证 §五 L1「工具缺席会逼模型即兴发挥」的判断
——只是本次的即兴发挥恰好是良性的。

### ❗ Brave 端点选型错误（已修）

用户两个 Key 都已配置且 `providers=brave,doubao`（Brave 为首选），但**三轮结果的
`source` 全部是 `doubao`** ——说明 Brave 每次都失败后回退。用配置中的真实 Key 复现：

```
POST https://api.search.brave.com/res/v1/llm/context
→ HTTP 400 {"code":"OPTION_NOT_IN_PLAN","detail":"The option is not subscribed in the plan."}
```

**`/llm/context` 需单独订阅**，前期调研认定「Search 套餐同时覆盖 web search 与 llm
context」与实际不符。同一 Key 打 `/v1/web/search` 则 **HTTP 200 正常返回**（GET 与 POST
都支持，实测均 200）。

**修正**：Brave 默认端点改为 `https://api.search.brave.com/res/v1/web/search`（所有套餐
都含）；响应解析改为**同时认两种形态**——有 `grounding.generic[]` 用它，否则用
`web.results[]`（`title`/`url`/`description`/`page_age`）。已订阅 llm/context 的用户在设置
里覆盖端点即可，无需改代码。`count` 上限按较严的 20 取（web/search 上限 20）。

新增回归测试 `brave_maps_plain_web_search_results` 锁住这一点；扩展测试 17 项全绿。

**注意**：修正前 Brave 恒失败，实际是「豆包单 provider 在跑」——回退机制虽按设计工作
（对用户无感），但也**掩盖了首选 provider 完全不可用**这一事实。这印证了 §五 L3 中
「全部失败时须逐个列出 provider 原因」的必要性；未来可考虑在岛内暴露「本轮实际用了哪个
provider」，避免此类静默降级。

**本次追加完成内容**：追踪三轮真机 rollout 确认分流、字段映射与开关均符合设计且无编造；
定位并修正 Brave 端点选型错误（`/llm/context` 需订阅 → 改用通用 `/v1/web/search`，解析
兼容两种形态）；补回归测试。**验证方式**：解析三份 rollout 的 function_call /
function_call_output；用配置中的真实 Key 对两个 Brave 端点做对照请求。
**完成时间**：2026-07-31。

---

## 2026-07-31 · 追加：trace 中暴露实际检索来源（provider）

### 动机

上一节发现 Brave 恒失败、实际全由豆包顶着，而回退机制对用户完全无感——**首选 provider
静默失效无从察觉**。故把「本轮实际由谁执行检索」暴露到岛内处理过程树。

### 协议改动（均为 `Option`，向后兼容）

- `wai/protocol/src/items.rs` · `WebSearchItem` 增 `provider: Option<String>`
- `wai/app-server-protocol/src/protocol/v2/item.rs` · `ThreadItem::WebSearch` 同步增字段，
  并在 `From<CoreTurnItem>` 中透传

### 取值约定

| 路径 | provider 取值 | 说明 |
|---|---|---|
| hosted（`event_mapping.rs`） | `web_search` | 该分支只由服务端 hosted 搜索产生，用工具名标识 |
| 客户端 · 上游 OpenAI 分支 | `web_search` | 同属服务端检索 |
| 客户端 · 本地 provider | `brave` / `doubao` | **实际出结果者**，非配置里的首选 |
| 失败 / 未配置 / 零结果 | `None` | 没有任何 provider 成功 |

**关键设计**：上报**实际出结果的 provider 而非配置首选**。若显示配置值，界面会一直写着
Brave 而实际全是豆包在工作，比不显示更误导——这正是本次 Brave 静默失效能被发现的原因。

`emit_started` 时尚不知道会由谁出结果，provider 留空；`emit_completed` 时才补上。

### 岛侧展示

`AppServerBridge.swift` 的 `webSearch` 分支把 provider 拼在 query 之后：
`联网搜索 "CS2 B.C 战队 赛程"  · 豆包`。显示名经 `webSearchProviderLabel()` 映射
（`web_search`→模型自带搜索、`brave`→Brave、`doubao`→豆包），**未知 id 原样显示**，
将来新增 provider 无需同步改映射表。

### 兼容性说明

rollout 回放走 legacy 的 `WebSearchBegin/End` 事件，其载荷不含 provider，故**历史会话
重建时该字段为空**——只影响旧记录展示，不影响实时链路。

### ⚠️ 本次未解决

失败态在 trace 中**仍显示为完成**（§五 L4 缺口未变）。即「搜索失败」与「搜索成功但无
来源信息」在界面上看起来一样。补 L4 需给 `WebSearchItem` 再加 status 字段——协议通道现已
打通，成本比之前低。

### 验证

`cargo check -p wai-app-server` 通过；`cargo test -p wai-core --lib`
的 event_mapping(15) / extension_tools(5) / spec_plan(23) 全绿；
`cargo test -p wai-app-server-protocol` 通过；`swift build --product Waisland` 见到编译。

**既有失败（与本次无关，已用 git stash 对照确认改动前即失败）**：
`app-server-protocol` 的 `schema_fixtures` 两项——fixture 中仍写着 `codex_protocol`
而生成物是 `wai_protocol`，是 fork 重命名遗留的欠账。未执行 `just write-app-server-schema`
重生成，以免把大片无关的重命名 diff 混入本次改动。

**本次追加完成内容**：新增 provider 字段并打通 内核→app-server→岛 全链路；确立「上报实际
出结果者」的取值约定；岛内以显示名呈现且对未知 provider 保持可扩展；记录 legacy 回放不带
provider 的兼容性边界与 L4 仍未解决。**完成时间**：2026-07-31。

### provider 链路端到端验证（release 二进制 + 真实网关）

拦截 app-server 实际下发的 `item/*` 通知，用 grok-4.5 对真实网关跑一轮：

```
item/started   query='HLTV CS2 events today'        provider=None
item/completed query='HLTV ongoing CS2 tournamen'   provider='brave'
item/completed query='HLTV CS2 events today'        provider='doubao'
item/completed query='HLTV calendar current ongo'   provider='brave'
```

三点确认：

1. **provider 确实透传到 wire**，字段名 `provider`，与岛侧读取一致。
2. **`started` 为 `None`、`completed` 才有值**，符合「开始时尚不知由谁出结果」的设计。
3. **同一轮内不同 query 落到不同 provider**（brave / doubao 混合）——回退是**按次生效**
   而非按会话，正是「上报实际出结果者」才能反映的事实。

同时确认 **Brave 端点修复生效**：工具输出 `status=SEARCH_OK, source={'brave'}`，
修复前 Brave 恒因 `OPTION_NOT_IN_PLAN` 失败、全部回退豆包。

**完成时间**：2026-07-31。

---

## 2026-08-02 · L4 失败可见 + 客户端引用角标

### L4：搜索失败在 trace 中可见（§五 L4 缺口已补）

**岛侧零改动**——`AppServerBridge.swift` 的终态判定本就是通用的
（`status == "failed"` → `.failed`），缺的只是内核没发这个字段。

- `WebSearchItem` / `ThreadItem::WebSearch` 增 `status: Option<McpToolCallStatus>`，
  **复用现有枚举**（InProgress/Completed/Failed 正好是岛侧认的三态），不新造类型。
- hosted 路径取自上游 `ResponseItem::WebSearchCall.status`；**未知取值一律留空**
  而非猜成失败，避免误伤官方链路。
- 客户端路径按检索成败置位；未配置 provider 亦置 `Failed`。
- 缺省 `None` 时客户端沿用「收到 completed 即成功」的旧判定，向后兼容。

### 客户端检索的引用角标

**先澄清一个易误解处**：岛内并无独立的 cite 渲染组件。全仓只有两处相关代码——
`AssistantTextSanitizer` 负责**擦掉** `\u{E200}cite…\u{E201}` 私有区标记（防流式期间
闪现乱码），以及 `MarkdownTextView` 渲染标准 Markdown 链接。

用户看到的 `[1][2]` 角标实为**内核产出**：`render_web_citation_markers`
（`wai-api/src/sse/responses.rs:516`）把上游 cite 标记配合 annotations 回写成
`[[N]](<url>)`——链接文字就是字面的 `[N]`，岛只是当普通链接渲染。

**该回写只在 hosted 路径生效**，因为它依赖服务端产出的 annotations；客户端工具没有这条
通道，模型也注入不了。故上一轮 grok 走客户端搜索时正文无任何角标。

**做法**：让模型直接写出目标形态。工具输出给每条结果加 `ref` 编号，并附 `citation_format`
指令要求用 `[[N]](<URL>)`——**刻意与 hosted 产出对齐**，两条链路在岛内渲染成同一种角标，
前端无需分别适配。新增测试 `citation_instruction_matches_hosted_render_format` 锁住格式，
防止后人改文案时改跑偏。

**已知可靠性差异**：hosted 是**服务端保证**（annotations 是结构化数据，回写确定性），
客户端是**提示词约束模型**，可能漏引或编号错乱。要达同等确定性需让工具输出结构化引用再由
内核回写正文，但客户端工具拿不到 annotations 通道，成本高，暂不做。

### 端到端验证（release 二进制 + 真实网关，grok-4.5）

**A · 正常检索**
```
item/started   provider=None    status='inProgress'
item/completed provider='brave' status='completed'
正文: …including prize pools, lineups, and more. [[1]](https://www.hltv.org/events) …
→ 检出 2 处 [[N]](url) 角标
```

**B · 两个 Key 均置为无效**
```
item/started   provider=None status='inProgress'
item/completed provider=None status='failed'      ← 失败已可见
正文: 目前网络搜索不可用，无法查询HLTV正在进行的CS2赛事。
→ 0 处角标，且**未编造任何结果**
```

B 组同时复验了反幻觉三层：工具仍在场（L1）、错误文本带禁令（L2）、失败与空结果区分（L3），
模型如实告知不可用。

**本次追加完成内容**：补齐 L4（失败态经 status 字段可见，岛侧零改动）；为客户端检索加
`ref` 编号与 `citation_format` 指令使角标与 hosted 对齐；澄清岛内并无独立 cite 渲染组件、
角标实为内核回写的事实。**验证方式**：release 二进制对真实网关跑成功/失败两组，拦截
`item/*` 通知核对 status 与 provider，并正则检出正文角标。**完成时间**：2026-08-02。

---

## 2026-08-02 · 引用角标 hover 气泡（方案 B）

设计候选见 `docs/mockups/cite-hover.html`（四个候选：原生 tooltip / 轻量气泡 / 富卡片 /
底部信息条）。用户选定 **B · 轻量气泡**，并要求气泡内additionally 显示检索 provider。

### 前置：站点标题原本拿不到

正文里的角标只是 `[[N]](<url>)` 这个 Markdown 链接，除 URL 外不携带任何信息；而岛侧从
`item/completed` 只收到 `query` / `provider` / `status`，**不含检索结果**。故先补数据通道。

- `WebSearchItem` / `ThreadItem::WebSearch` 增 `sources: Vec<WebSearchSource>`
  （`{url, title}`，空时不序列化）。
- 客户端路径从 `hits` 填充；**hosted 路径填空**——其检索结果不回流内核（正文引用由服务端
  annotations 回写），属常态而非缺陷，客户端将回退成显示域名。

### 岛侧

- `Model/CitationSourceStore.swift`：按 URL 建 `url → (title, provider)` 表。
  **URL 归一化是要害**——模型写进正文的 URL 与检索结果返回的常有尾斜杠/fragment 差异，
  逐字比对会大面积查不到，气泡就只剩裸域名、功能形同虚设。故去 fragment、去尾斜杠后再比。
  按 URL 而非按会话建表（同一 URL 标题不随会话变，且正文渲染时拿不到会话上下文），
  600 条 FIFO 上限防长跑膨胀。
- `AppServerBridge`：`item/completed` 收到 webSearch 时落表。**必须在正文渲染前落表**——
  completed 先于 agentMessage 到达，否则首次 hover 查不到。
- `Views/Markdown/CitationHoverOverlay.swift`：按鼠标位置反查字符索引 → 判断是否落在
  `.link` 区间 → 浮一个自绘小卡（标题 / URL / 来源 provider）。

### 三处值得记的实现取舍

1. **只对角标弹，不对普通链接弹**：判定可见文字形如 `[数字]` 才弹。正文里的普通链接
   （如「参赛队伍页」）本身已有可读文字，再弹卡片纯属打扰。
2. **用无边框 NSPanel 而非 subview**：正文所在滚动视图会裁剪超出边界的子视图，
   靠近顶部的角标气泡会被切掉。panel 设 `ignoresMouseEvents = true`，鼠标穿透，
   不影响正文选中/复制。
3. **命中要用矩形复核**：`characterIndex(for:)` 会把落在行尾之外的点吸附到最近字符，
   不复核会导致在段落空白处也弹气泡。

`updateTrackingAreas` 追加了 `.mouseMoved` / `.mouseEnteredAndExited`——原来只有
`.cursorUpdate`，收不到移动事件。

### 验证

`cargo check -p wai-app-server` 通过；`wai-core` 的 event_mapping(15) / extension_tools(5)、
`wai-app-server-protocol`(224)、`wai-web-search-extension`(18) 全绿；
`swift build --product Waisland` 见到新文件编译。
新增 `CitationSourceStoreTests` 覆盖查表、尾斜杠/fragment 归一、同 URL 后写覆盖、
未知 URL 返回 nil、空 URL 不入表。

**本次追加完成内容**：按选定方案 B 实现引用角标 hover 气泡；补 `sources` 数据通道使站点
标题可得；记录 URL 归一化、panel-not-subview、命中矩形复核三处取舍。
**完成时间**：2026-08-02。

---

## 2026-08-02 · 修正：hover 事件通道选错 + 正文光标改为箭头

### 根因：`mouseMoved` 在本项目里收不到

首版 hover 用 `NSTrackingArea` 的 `.mouseMoved` 逐点命中链接区间，**实测完全不触发**。

原因是岛为 `NSPanel` 且窗口未开 `acceptsMouseMovedEvents`，该事件根本不会送达。
这个坑本仓库早已踩过并留了记号——`MarkdownCodeCopyOverlay.swift:95` 的注释明写着
「处理代码块 tracking area 的进入事件，**不依赖窗口级 `acceptsMouseMovedEvents`**」。
写新 hover 时没有先看这处既有注释，是本次返工的直接原因。

### 修正：改为逐角标 tracking area（与代码块按钮同一套路）

- `reload(from:enabled:)` 扫出所有「链接 + 可见文字形如 `[数字]`」的区间；
  与代码块按钮同理，**流式期间传 false 直接清空**，避免逐 token 重建 tracking area。
- `layout()` 在 TextKit 排版完成后刷新每个角标的命中矩形——换行位置一变矩形就失效，
  故挂在 `MarkdownTextView.layout()` 里与代码块按钮同一时机。
- 命中区用 `NSTrackingArea(.mouseEnteredAndExited)`，`userInfo` 带索引，
  由 `mouseEntered/mouseExited` 驱动气泡显隐。

顺带修了气泡定位：顶部放不下时翻到角标下方（原实现只处理了左右越界）。

### 正文光标改为箭头

`cursorUpdate` 原本强制 `.iBeam`（当初为解决非激活面板不显示 I 形光标而加）。
按用户要求改为 `.arrow`——岛内正文以阅读为主，I 形会让整片回复看起来像输入框；
**光标形状不影响选中/复制**，交互能力无损。

### 验证

`swift build --product Waisland` 通过；`CitationSourceStoreTests` 6 项全绿
（新增角标识别用例：`[1]`/`[12]`/带空格的 `[3]` 为真，`参赛队伍页`/`[]`/`[a]`/`[1`/`1` 为假）。
已重新打包（含内核 release）。

⚠️ hover 的实际手感（命中范围、气泡位置、边缘避让、是否妨碍拖选）**必须真机手测**，
编译与单测都覆盖不到。

**本次追加完成内容**：定位并修正 hover 事件通道选错（`mouseMoved` → 逐角标
`mouseEnteredAndExited`）；补顶部越界翻转；正文光标由 I 形改箭头。
**完成时间**：2026-08-02。

---

## 2026-08-02 · 修正：气泡 URL 溢出 + 与原生 tooltip 重影

用户截图暴露两个缺陷（其中第二个用户未提及，属截图中同时可见的实际故障）。

### 1 · URL 溢出卡片

原实现让 `fittingSize` 自适应宽度、再把 panel 钳到上限，**顺序反了**：长 URL 把自然宽度
撑到远超上限，panel 被钳窄，标签却仍按自然宽度排版，于是溢出到卡片外（且左侧看起来错位）。

改为**先定宽、再截断**：`update()` 里按各行自然宽度算出卡片宽度（钳在 220…360），
写进 `widthConstraint`；`present()` 只取高度不再取宽度。URL 行设
`maximumNumberOfLines = 1` + `.byTruncatingMiddle`——中间截断能同时保住域名与末段路径，
比尾部截断信息量高。

### 2 · 与系统原生 tooltip 重影

`NSTextView.displaysLinkToolTips` 默认为 true，系统会给 `.link` 区间自动弹一个原生
tooltip 显示 URL，于是**自绘气泡与原生 tooltip 同时浮出**（截图中下方那个圆角小黑框）。
已在 `makeNSView` 里置 `displaysLinkToolTips = false`。

**本次追加完成内容**：修正气泡宽度计算顺序导致的 URL 溢出（改为先定宽后截断，
URL 走中间省略）；关闭系统原生链接 tooltip 以消除重影。**完成时间**：2026-08-02。

---

## 2026-08-02 · 交付完结

功能已全量落地并真机验收，本文档移入 `docs/done/`。

### 交付内容

| 层 | 内容 |
|---|---|
| 分流 | `ModelInfo.supports_hosted_web_search` + `spec_plan` 判定；支持 hosted 的走服务端，其余走客户端，二者互斥自动仲裁 |
| 后端 | `ext/web-search/src/backend.rs`：Brave（`/v1/web/search`）+ 豆包 Custom，按设置顺序回退 |
| 反幻觉 | L1 工具永不缺席 / L2 错误文本带禁令 / L3 区分空结果与失败 / L4 失败态经 `status` 在 UI 可见 |
| 引用 | 客户端结果带 `ref` 编号 + `citation_format` 指令，产出 `[[N]](<url>)`，与 hosted 渲染一致 |
| 可见性 | 处理过程行显示实际 provider；角标 hover 气泡显示站点标题 / URL / 来源 |
| 设置 | 设置 ▸ 模型 ▸ 联网搜索（开关、首选顺序、双 Key、端点覆盖），Key 走钥匙串、经 env 下发 |

### 遗留（均为已知且有意为之，非缺陷）

1. **hosted 路径的 hover 气泡只显示域名**——其检索结果不回流内核，拿不到站点标题。
   要补需从 SSE annotations 侧另开通道。
2. **客户端引用的可靠性弱于 hosted**——前者靠提示词约束模型，后者由服务端 annotations
   确定性回写。可能漏引或编号错乱。
3. **`openai-docs` 系统技能仍会诱导 web search fallback**——本地搜索就位后危害已大幅
   降低，但 provider 未配置时该指令仍会把模型推向老路（正是 L1 存在的理由）。
4. **独立待办**：内核对整数参数的严格反序列化会拒绝模型发来的浮点（`8000.0` 被 `usize`
   拒），是 grok 首次调用失败的真实原因，与 session-mining 发现的「39 条 ERROR 是浮点
   timeout 被 u64 拒」同根。与本方案无关，建议单独修。

### 最终回归

`wai-web-search-extension` 18 / `wai-models-manager` 32 / `wai-app-server-protocol` 224 /
`wai-core` spec_plan 23 / event_mapping 15 / extension_tools 5，全绿。
岛侧 `CitationSourceStoreTests` 6 + `WebSearchSettingsTests` 4 全绿。
release 内核已构建、app 已打包签名，真机验收通过。

**已知既有失败（改动前即存在，已用 git stash 对照确认，未处理以免混入无关 diff）**：
`app-server-protocol` 的 `schema_fixtures` 两项（fixture 中仍写 `codex_protocol`，
fork 重命名遗留）；`wai-core` 的 `multi_agent_v2_list_agents_filters_by_relative_path_prefix`
在 debug 构建下栈溢出。

**完成时间**：2026-08-02。

---

## 2026-08-13 · 两条检索链路的引用渲染归一（doing）

状态：**doing**（已实现并出图自检，待真机手测）。本节对应 `docs/bug-record/bug-record.md`
的「模型自带搜索的cite」。

### 问题

用户反馈：模型自带搜索（hosted）在岛内渲染出来与自配检索不是同一副样子——正文里冒出
`([docs.anthropic.com](url))` 这种裸域名链接，而客户端检索是 `[1]` 角标。

根因不在岛，也不在内核的 `render_web_citation_markers`：那条路只在模型输出里带
`\u{E200}cite` 私有区标记时才生效（ChatGPT 风味后端）。经普通网关走 Responses 时，
annotations 要么被剥、要么模型压根没用标记，只是**自己在句尾写了一条 Markdown 链接**。
两条链路的产出形状因此不同。

### 做法：渲染层归一 + 采用 aicss inline-citations 体裁

新增 `CitationNormalizer`（`app-desktop/Waisland/Views/Markdown/`），在 Markdown 解析
之前把正文里两种写法收敛成同一种 `[[N]](<url>)`：

- **已成型角标**（`[[3]](<url>)`）→ 按消息内首次出现顺序重新编号；
- **裸域名链接**（链接文字去掉 scheme/www 后是该 URL 的前缀）→ 改写成角标；
- 同一 URL（去 fragment/尾斜杠后）复用同一个编号；
- 只包着一个引用的那对括号一并吃掉（`即可。([docs…](url))` → `即可。[1]`）；
- **有可读文字的普通链接不动**——换成数字反而丢信息；代码围栏与行内代码整体跳过。

渲染改成 aicss `inline-citations` 的体裁（取值直接读该站 CSS：chip 12×12 / 圆角 4 /
9px 600 字重 / 上标位）：

- 角标不再走系统链接样式（蓝+下划线），改为 `mdCitationBadge` 属性 + LayoutManager 画
  圆角小方块。**坑**：`NSTextView.linkTextAttributes` 会盖掉逐 run 写好的颜色，必须清空；
  另一个坑是徽底块要按**基线**定位，而 `location(forGlyphAt:)` 已计入 `baselineOffset`，
  再减一次抬升量就会整体偏高。
- 正文末尾追加**来源列表**（上边线 + 每源一行「角标 · 标题 · 域名 ↗」，整行可点）。
  标题优先取 `CitationSourceStore`，查不到时退回模型写的链接文字（通常就是域名）。
  hosted 路径拿不到站点标题的老遗留，因此在 UI 上不再表现为「只有域名」的空壳。
- hover 气泡改为按 `mdCitationBadge` 属性识别角标（原先靠可见文字形如 `[数字]`）；
  来源列表那几行是普通链接，不弹气泡。
- 复制语义：`SelectableMarkdownTextView.writeSelection` 覆写，纯文本这一路把角标还原成
  `[N]`（可见文字只有编号，直接复制会得到裸数字）。

### 顺带：代码块补 aicss code-block 渲染

同一条 bug 里附带的要求。`MarkdownBlock.code` 现在带语言（围栏信息串，原先丢弃）：

- 头部栏：`‹› 语言`（无语言时显示「代码」）+ 右端复制按钮（原先 hover 才现，现常驻弱显、
  hover 提亮），与正文之间一条 0.5pt 分隔线；
- 行号栏：右对齐行号 + 竖分隔线（tab stop 24/38，折行续行与代码左缘对齐）；
- 头部与行号标 `mdCopyExcluded`，**拖选复制不带它们**，复制按钮仍走原有的
  `mdCodeCopyContent` 元数据。

### 验证

- `swift test` 156 + 新增 7 项全绿（`CitationNormalizerTests` 6：裸域名改写、重编号去重、
  普通链接不动、代码不改写、标题优先、复制还原；`MarkdownCodeCopyTests` 新增 1：整块复制
  不带头部与行号）。原 `testCompletedCitationMarkdownRendersClickableLink` 按新体裁改断言
  （角标 2 处 = 正文 + 来源行，复制为 `[1]`）。
- 离屏快照新增常驻场景 `markdown-citations`：同一条回复里混排两条链路的写法，出图确认
  归一后是同一副角标，且来源列表两行齐全。`markdown` / `turn-viewer` 两个既有场景同时
  锁住新的代码块样式。
- 真机手测：待开发者打包确认。

**完成时间**：2026-08-13。

### 遗留（本次追加）

多 circle 轮次的正文按段封板、每段各渲染一个文本视图，来源列表因此**逐段各出一份、编号
按段重排**。段内角标与该段来源列表始终自洽，只是同一条回复里可能出现两份列表。要做成整
条消息统一编号，需把归一从块级上提到消息级（跨段共享 URL→编号表），本次未做。

### 2026-08-13 追加：代码块按开发者反馈收简

出图后开发者指定去掉装饰：删头部与正文之间的横线、行号栏的竖线、整列行号；语言标签从
左上角移到**右上角、复制按钮左侧**（标签段右对齐并让出按钮那一格，`codeCopyButtonLane`）。
`mdCodeGutter` 属性与其绘制随之删除（无消费者）。复制语义不变——标签仍标 `mdCopyExcluded`，
`swift test` 163 项全绿，`markdown` / `markdown-citations` / `turn-viewer` 三个快照复核。

再追加：语言标签**移出文本流**，与复制按钮同一图层（`MarkdownCodeLanguageLabel`，由
`MarkdownCodeCopyOverlay` 随按钮一起建/定位/回收），改由 `mdCodeLanguage` 属性把围栏语言
带给 overlay。此前标签排在文本流里，代码块顶上恒定多占一行；现在两者一起浮在首行右侧，
块高 = 代码本身。标签对命中测试透明（`hitTest` 返回 nil），不挡下面那行的拖选。
`mdCopyExcluded` 属性随之删除（无消费者）。`swift test` 163 项全绿。

再追加：代码块**首行右缩进让开浮层**。每个 `\n` 分隔的代码行本就是一个段落，故只需给首行
单独一份 `tailIndent = -MarkdownCodeLanguageLabel.lane(language)`（按钮那一格 + 标签实测宽度，
标签字体是两处唯一色源/字号源）。长首行因此提前折行，不会钻到标签与复制按钮底下；其余行仍是
常规 -8 右内边距。验证：长首行样张出图确认已避让（临时改样本渲染后已还原），并加了一条断言
首行/其余行 tailIndent 的用例，`swift test` 164 项全绿。

### 交付确认（2026-08-13）

开发者确认可交付，本文档移回 `docs/done/`。本轮引用与代码块两段的实际验收路径：代码块体裁
经开发者**真机截图复核并按反馈两轮收简**（先去装饰与行号、再把语言标签移出文本流并让首行避让）；
引用归一与来源列表以离屏快照 + 164 项自动化用例为证据。**完成时间**：2026-08-13。
