# Codex Computer Use — 上游 API 逆向

> 目标：`~/Desktop/Codex Computer Use.app`（`com.openai.sky.CUAService`，CFBundleVersion **857**，arm64，SDK macos26.1）
> 方法：Mach-O 字符串表 + `__text` 反汇编 xref + Swift small-string 立即数解码（全部结论有反汇编地址佐证）
> 日期：2026-07-17 · 配套文档：[codex-computer-use-reverse-engineering.md](./codex-computer-use-reverse-engineering.md)（分层能力对比）

## 0. 一句话结论

**这个 app 没有「grounding API」。** 它直连的远程端点**有且只有一个** —— `GET /backend-api/aura/site_status`，一个 **URL 声誉闸**，跟落点识别毫无关系。真正的视觉/AX 落点由**模型自己**完成，模型流量全部经由 `Codex.app` 的 **app-server 子进程**出去，不由本进程发起。

---

## 1. 上游拓扑：三条腿

```
SkyComputerUseService (本 app)
├── [A] 直连 HTTPS ── GET chatgpt.com/backend-api/aura/site_status?site_url=…   ← 唯一直连业务端点
├── [B] 子进程 ────── /Applications/Codex.app/Contents/Resources/codex app-server --listen stdio://
│                     └── 模型流量（含 CUA 回合、skyshot、AX 树）全走这里，本进程不碰
│   └── 子进程 ────── codex exec  -c model_provider="openai-memgen" …           ← Skysight 被动记忆蒸馏
└── [C] 遥测 ─────── Statsig（featureassets.org / prodregistryv2.org / ab.chatgpt.com / statsigapi.net）
```

`https://chatgpt.com/backend-api` 这个字符串在整个二进制里 **xref 恰好只有 1 处**（`0x10010bd2c`），就是 [A] 的客户端构造函数。这是「唯一直连端点」的硬证据，不是推测。

---

## 2. [A] aura/site_status —— 唯一的直连上游

### 2.1 完整契约（逐条反汇编还原）

```http
GET https://chatgpt.com/backend-api/aura/site_status?site_url=<被访问的URL>
Authorization: Bearer <ChatGPT access token>
originator: codex_cua
ChatGPT-Account-ID: <account id>        # 可选，cbz x24 判空后才 set
```
- `timeoutInterval = 60.0`，客户端自身另有 `30.0` 超时字段
- `httpShouldHandleCookies = false`
- 响应：`JSONDecoder` 解码；**`statusCode == 401` 单独抛鉴权错**；非 `NSHTTPURLResponse` → `URLError.badServerResponse`

### 2.2 还原依据

| 元素 | 地址 | 证据 |
|---|---|---|
| baseURL | `0x10010bd2c` | `URL(string: "https://chatgpt.com/backend-api")`，唯一 xref |
| path #1 `aura` | `0x100097e20` | `mov w0,#0x7561`+`movk w0,#0x6172,lsl#16` → x0=`0x61727561`；x1=`0xE4…` → 小字符串 len=4 |
| path #2 `site_status` | `0x100097e48` | `appendingPathComponent`，x1 top=`0xEB` → len=11 |
| query `site_url` | `0x100097f14` | `URLQueryItem(name:value:)`，x1 top=`0xE8` → len=8 |
| `Authorization: Bearer ` | `0x1000821d8`–`0x10009822c` | `String.append` 拼 `"Bearer "` + token |
| `originator: codex_cua` | `0x100098238`–`0x100098268` | 见下 |
| `ChatGPT-Account-ID` | `0x10009827c` | 字面量池，唯一 xref |
| 401 分支 | `0x1000983b0` | `cmp x0, #0x191` |

> **为什么 `aura` 不在字符串表里**：Swift 对 ≤15 字节的字符串走 small-string 优化，直接编码进 `mov`/`movk` 立即数。`aura`(4B)、`site_status`(11B)、`codex_cua`(9B)、`originator`(10B) **全部**如此。只跑 `strings` 会 100% 漏掉这个端点 —— 这是本次逆向的关键坑。

### 2.3 它是干什么的

配套字符串（`0x100096720`）：

> `Computer Use stopped due to encountering a disallowed URL: `

类名 `ComputerUseURLBlocklistCache`。即：**agent 每次导航到新 URL，先问上游这个站点准不准碰；不准就整轮停机**。这是服务端护栏，不是能力。

### 2.4 `originator: codex_cua` —— 指纹位

Codex CLI 自己发的是 `originator: codex_cli_rs`。这个 app 用 **`codex_cua`**。这是 OpenAI 后端区分调用方产品线的标识位，也意味着 **`aura/*` 这组端点大概率对 originator 有准入判断**。

---

## 3. [B] app-server 腿 —— 模型流量在这里

启动命令（3 处 spawn 点，`0x15531288`/`0x15531376`/`0x15531464` 附近）：

```
/Applications/Codex.app/Contents/Resources/codex app-server --listen stdio://
```

相关类/错误串：
- `CodexAppServerAuthCache` / `CodexAppServerIdentityConnection` / `CodexAppServerThreadEventObserver`
- `Codex app-server did not return a valid model list` / `… a turn id` / `… a thread id`
- 事件名：`item/agentMessage/delta`、`turn/completed`
- 回合元数据 `codexTurnMetadata`：`session_id` / `turn_id` / `turn_started_at_unix_ms` / `reasoning_effort` / `user_input_requested_during_turn`
- 本地 IPC 另有一层：`ComputerUseIPCJSONRPCSocketConnection`（`com.openai.sky.computer-use-json-rpc-socket`），信封字段 `request`/`ping`/`close`/`clientApiVersion`/`serverApiVersion`/`requestType`/`deadlineUnixMilliseconds`

> **与 Waisland 同源**：这套 `thread/turn/item` 事件模型、app-server over stdio、auth 缓存，跟本仓 `AppServerBridge` + `wai-app-server` 是同一架构谱系（见 [[wai-app-server-protocol]]）。
>
> **模型请求的真实 URL（2026-07-17 已证实）**：`https://chatgpt.com/backend-api/codex`。证据链：`wai/model-provider-info/src/lib.rs:37` `CHATGPT_CODEX_BASE_URL = "https://chatgpt.com/backend-api/codex"`；同文件 `to_api_provider()`（`lib.rs:257-274`）—— `base_url: None` 时，`auth_mode ∈ {Chatgpt, ChatgptAuthTokens, AgentIdentity, PersonalAccessToken}` → 取 `CHATGPT_CODEX_BASE_URL`，否则 `https://api.openai.com/v1`。
>
> **Codex.app 的安装位置**：本机**没有** `/Applications/Codex.app` —— CUA 里那个路径是硬编码的期望值。实际装的是 **`/Applications/ChatGPT.app`，其 `CFBundleIdentifier` 就是 `com.openai.codex`**（v26.707.62119 build 5211）：Electron 壳（Codex Framework = Chromium 150.0.7871.115）+ `Resources/codex`（260MB Rust app-server）+ `app.asar`（195MB）+ `cua_node`（自带 Node 运行时）+ Chrome 企业策略 manifest。

### 3.1 Skysight 蒸馏：`openai-memgen` 私有 provider

被动记忆摘要走**另起一个 `codex exec`**，配置覆盖全量如下（`0x12633920`–`0x12634832`）：

```bash
codex exec --skip-git-repo-check --ignore-user-config \
  -c model_reasoning_effort="medium" \
  -c developer_instructions=<Package_ComputerUse.bundle/…/SkysightSummarizer.md> \
  -c model_provider="openai-memgen" \
  -c model_providers.openai-memgen.name="OpenAI" \
  -c model_providers.openai-memgen.requires_openai_auth=true \
  -c model_providers.openai-memgen.supports_websockets=true \
  -c model_providers.openai-memgen.http_headers='{ "X-OpenAI-Memgen-Request" = "true" }' \
  -c features.memories=false -c features.apps=false -c features.plugins=false \
  -c features.multi_agent=false -c features.tool_search=false -c features.tool_suggest=false \
  -c web_search="disabled" -c apps._default.enabled=false \
  -c analytics.enabled=false -c otel.exporter="none" \
  -c otel.trace_exporter="none" -c otel.metrics_exporter="none" \
  -c project_doc_max_bytes=0 -c skills.bundled.enabled=false -c skills.config=[]
```

### 3.2 `openai-memgen` 到底是什么：**一次伪造，不是模型**

**它不是模型，甚至不是真 provider —— 是内置 `openai` provider 的克隆，唯一存在理由是挂上那个 header。**

内核源码（fork 与出货二进制均含此机制，`x-openai-memgen-request` 字符串在 260MB 的 `Resources/codex` 里可直接 grep 到）：

```rust
// wai/core/src/client.rs:146
pub const X_OPENAI_MEMGEN_REQUEST_HEADER: &str = "x-openai-memgen-request";

// wai/core/src/client.rs:642-659  build_subagent_headers()
if matches!(
    self.state.session_source,
    SessionSource::Internal(InternalSessionSource::MemoryConsolidation)
) {
    extra_headers.insert(X_OPENAI_MEMGEN_REQUEST_HEADER, HeaderValue::from_static("true"));
}
```

即：**内核只在 `session_source == Internal(MemoryConsolidation)`（它自己的记忆固结管线）时才自动打这个头**。`InternalSessionSource` 只有 `MemoryConsolidation` 一个变体（`wai/protocol/src/protocol.rs:2535-2537`）。

而 Skysight 摘要器是**外部起的 `codex exec`**，`session_source` 只会是 `Exec`，**永远拿不到这个头**。于是 CUA 绕道：声明一个自定义 provider，借 `http_headers` 的通用透传把同一个头**伪造**出来 —— 让自己的流量在服务端被归类成「内核内部的记忆生成」。

克隆得有多像（对照 `create_openai_provider()`，`wai/model-provider-info/src/lib.rs:344`）：

| 字段 | `openai-memgen` 声明 | 效果 |
|---|---|---|
| `name="OpenAI"` | = `OPENAI_PROVIDER_NAME` | 同名 |
| `requires_openai_auth=true` | 走 ChatGPT 登录态 | `account_state()` 取 ChatGPT 账号（`wai/model-provider/src/provider.rs:201`）|
| **无 `base_url`** | → `CHATGPT_CODEX_BASE_URL` | **落到 `https://chatgpt.com/backend-api/codex`，跟正常会话同一个端点** |
| `supports_websockets=true` | 同内置 | — |
| `http_headers={X-OpenAI-Memgen-Request:true}` | **唯一实质差异** | 服务端据此分流 |

> ⚠️ 不是完美克隆：自定义 provider 走 TOML 反序列化，拿不到 `create_openai_provider()` 的默认 `http_headers={version:…}` 和 `env_http_headers={OpenAI-Organization,OpenAI-Project}`。

**为什么要伪造**：让「拿用户屏幕数据做记忆蒸馏」这类流量在网关侧和普通用户回合**分账**（计费/限流/路由/滥用策略各自一套）。

### 3.3 另一点值得抄：蒸馏子进程「裸机化」

工具、记忆、搜索、遥测、项目文档、skills **全关**。处理不可信的用户屏幕数据时，把子进程的攻击面削到最小 —— 跟 `SkysightSummarizer.md` 里的 `BEGIN UNTRUSTED OBSERVED INPUT` 围栏是同一套纵深防御。

---

## 4. 服务端下发的 computer-use 策略

`CodexAppServerComputerUsePolicyProvider`（`cachedPolicy` + `cachedAt`），在 `0x10008a4e0`–`0x10008a840` 用 `swift_dynamicCast` **动态字典遍历**（不是 Codable）解出：

```json
{
  "computer_use": {
    "allow_persistent_approval": <Bool>,
    "macos": {
      "denied_bundle_ids":  [String],
      "allowed_bundle_ids": [String]
    }
  }
}
```

即 **「哪些 app 允许被 computer-use 操作」「能不能记住授权」由服务端下发**，客户端只缓存。走 app-server 腿（`backend-api` 只有 1 处 xref，排除直连）。

---

## 5. [C] 遥测与其他

| 端点 | 用途 |
|---|---|
| `featureassets.org/v1/initialize`、`prodregistryv2.org/v1/rgstr`、`ab.chatgpt.com`、`statsigapi.net/v1/sdk_exception` | Statsig 灰度/实验 |
| `chatgpt.com/ces/v1/rgstr`、`chat.openai.com/ces/v1/telemetry/intake` | CES 遥测 |
| `api.openai.com/auth`、`api.openai.com/profile` | 账号 |
| `cloudflare-dns.com/dns-query` | DoH |
| `SUFeedURL: oaisidekickupdates.blob.core.windows.net/mac/cua/alpha/appcast.xml` | Sparkle 自更新（**alpha 通道**，EdDSA 公钥 `5Yw9jM…`） |

遥测属性含 `codex.model` / `codex.reasoning_effort` / `codex.session_id` / `codex.turn_id` / `chatgpt_plan_type` / `chatgpt_user_id` / `chatgpt_account_id`；`CODEX_AUTOMATION_REASONING_EFFORT_{NONE,MINIMAL,LOW,MEDIUM,HIGH,XHIGH,MAX}` 七档。

---

## 6. 对 Waisland 的结论

1. **不存在「上游 grounding API」这种东西，不用去追。** OpenAI 没有独立的落点服务 —— 落点是模型在 responses 回合里直接产出的。本仓 OmniParser + macOS Vision 的视觉落点方案（[[omniparser-visual-grounding-fallback]]）是**架构上平行**的做法，不是落后一层。真正的差距在别处（Record&Replay、Skysight），见配套文档。
2. **唯一值得抄的上游能力是 `aura/site_status`** —— 「导航前先问服务端这站点准不准碰」。这是纯服务端护栏，wai 侧要么不做，要么自建本地黑名单；无法白嫖 OpenAI 的（`originator: codex_cua` 是准入位）。
3. **`X-OpenAI-Memgen-Request` 这个手法可以直接借鉴**：wai 的 evolve/skysight 后台任务（[[wai-exec-removed-app-server-runtime]]）同样是「拿不可信数据喂模型」，用自定义 header + 全量 feature 关闭的裸机子进程做隔离，比现在的做法更硬。
4. **逆向 Swift 二进制必须解 small-string 立即数。** 只跑 `strings` 会漏掉所有 ≤15 字节的路径/header/常量 —— 本次的 `aura`、`codex_cua`、`site_url` 全是这么藏的。解码器：x0=前 8 字节，x1 低 7 字节=剩余，x1 顶字节 `0xE0|len`。

---

## 附：复现方法

```bash
BIN="$HOME/Desktop/Codex Computer Use.app/Contents/MacOS/SkyComputerUseService"
strings -a -t d "$BIN" > /tmp/cua_strings.txt
objdump -d --macho --section=__text "$BIN" > /tmp/cua_disasm.txt   # ~2s, 6.2M 行

# 文件偏移 → vmaddr：__cstring addr=0x100c06650 off=12609104
#   vmaddr = fileoff - 12609104 + 0x100c06650
# xref 扫描：匹配 adrp xN, <page> 后跟 add xN, xN, #<imm>，合成目标地址
# small-string 解码：见 §6.4
```
