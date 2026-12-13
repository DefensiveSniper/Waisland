# grok 联网搜索失效排查 + Provider 端点去写死

## 2026-07-31 · 排查与修复

### 起因

岛内用 grok-4.5 问「查一下 gpt-5.4-mini 和 gpt-5.6-luna 的价格」，日志刷屏三类报错：
`read_mcp_resource` / `list_mcp_resources` 验证失败、`web_search` 连续 17 次
`zsh: command not found`。最终模型给出「我搜索了 OpenAI/OpenRouter/Together 等定价页」
——纯幻觉，整轮零真实联网。

### 根因（证据全部来自 rollout 落盘 + 云网关实测）

**触发源：`openai-docs` 系统技能（上游 Codex 原装，`~/.wai/skills/.system/openai-docs/SKILL.md`）。**
该技能指示模型优先用 `mcp__openaiDeveloperDocs__*` 工具，失败后 fallback 到 official-domain
web search。本机这两条当时都是死路，模型沿死路挣扎产生了全部报错。

1. **`list_mcp_resources` 报错**（claude-sonnet-5 会话 11:48/11:51）：
   `resources/list failed: unknown MCP server 'openaiDeveloperDocs'` —— 该 MCP 从未注册。
2. **`read_mcp_resource` 报错**（grok 会话 11:36）：
   `Mcp error: -32601: method not found: resources/read`。skills 广告给模型的是**文件路径**，
   grok 自行编造 `mcp://waisland/skills/openai-docs/SKILL.md`，拿唯一注册的 `waisland`
   服务器去读；waisland（`EventKitHTTPServer.swift` 的 `/mcp`）只实现
   `initialize` / `tools/list` / `tools/call` / `ping`，无 `resources/*`。失败两次后 grok
   正确降级用 `cat` 读文件。**URI 本身是模型编的，不是 waisland 的缺陷。**
3. **`web_search` 刷屏**：rollout 原始形态是
   `{"name":"exec_command","arguments":{"cmd":"web_search","shell":"zsh"}}`
   —— grok 把 `web_search` 幻觉成 CLI 命令。**没有任何请求走到 gpt 的 API。**

**真正的服务端断点：CPA 云网关对 grok 线剥离 hosted `web_search` 工具。**
对 `https://gateway.example.com/v1/responses` 实测（2026-07-31）：

| 请求 | 回显 tools | 结论 |
|---|---|---|
| grok-4.5 + `{"type":"web_search"}` | `[]` | 被吞 |
| grok-4.5 + 自定义 function 工具 | 原样回显 | 网关**会**回显 tools |
| grok-4.5 + 两者同发 | 只剩 function | **选择性剥离 web_search** |

同时 `grok-3-mini` 直接回 402：
`You have run out of credits or need a Grok subscription`——账号池是免费/无额度档。
公开资料亦印证 2026 年 xAI 已把 DeepSearch/联网检索收进付费档。

内核侧无辜：`spec_plan.rs::hosted_model_tool_specs` 确实下发了 hosted web_search
（config.toml 未设 `web_search` → 默认 `Cached`；provider capabilities 默认
`web_search: true`；grok-4.5 不在 models.json，走默认 `use_responses_lite: false`）。
7/20 的纯 grok-4.5 会话里有 4 条真实 `web_search_call`，今天 0 条。

### 本轮修复

**1. 注册 openaiDeveloperDocs MCP（免鉴权，官方托管自更新）**

实测 `https://developers.openai.com/mcp` 匿名 `initialize` + `tools/list` 均 200，
无 session 态、无鉴权。已写入 `~/.wai/config.toml`：

```toml
[mcp_servers.openaiDeveloperDocs]
url = "https://developers.openai.com/mcp"
```

对应内核 `McpServerTransportConfig::StreamableHttp`。用独立 app-server 子进程查
`mcpServerStatus/list` 验证：已连上，`authStatus: unsupported`，暴露
`search_openai_docs` / `fetch_openai_doc` / `get_openapi_spec` /
`list_api_endpoints` / `list_openai_docs`。

**2. Provider 端点去写死（本轮核心整改）**

原则：**所有需要调用 LLM 的接口，Provider URL/模型/协议一律同步当前设置**——
对话模型、后台模型、embedding 模型各自按需同步；代码里不留死网关地址。
（历史上的本地 `:8317` 网关已迁云端 `https://gateway.example.com/v1`，
遗留死地址会造成假探活与静默走错端点。）

- `Sources/tools/skysight/record_distill.py`：**实质缺陷修复**。原先只读 config.toml、
  兜底写死 `:8317`，且 `run_turn` 不下发任何 Provider override——蒸馏永远走内核默认
  Provider，无视「后台模型」设置。现镜像 rollup.py：按 `WAI_SKYSIGHT_*`
  构造 provider override（base_url / wire_api / env_key / anthropic-beta）+ 透传模型，
  探活兜底改空串，并对齐 401/403 视为「可达」的约定。
- `Sources/tools/skysight/rollup.py`：探活兜底由写死 `:8317` 改空串（无设置即判离线，
  不再对着死地址假探活）。
- `Sources/Waisland/Support/ModelFetcher.swift`：原先「获取模型」固定用绕过系统代理的
  session（假设网关在回环）。现按目标 host 分流——回环走直连 session，远程走跟随系统
  代理的 session。
- `SettingsStore.defaultBaseURL` 保留为**首装种子**并加注释说明：运行时所有调用路径
  （AppServerBridge / ToolModelEnvironment / IslandViewModel / ProviderBlock）均已
  「设置优先、空才回落种子」，新代码不得直接引用该常量当可用网关。
- 其余 `:8317` 均为注释残留，已按实际语义改写（AppDelegate / AppServerBridge /
  EventKitHTTPServer / VoiceController / SettingsStore / entities.py）。

**3. waisland MCP 健康校验（不新增实现）**

按「优先查看当前路径、不新增」的要求，未补 `resources/*`。实测 `127.0.0.1:8731/mcp`：
`initialize` 200、`tools/list` 返回 12 个工具（add_reminder / list_reminders /
complete_reminders / delete_reminders / add_event / teach_mode / save_skill /
note_skill_run / propose_skill_revision / remember / recall / run_recipe）、
`tools/call list_reminders` 真实返回提醒事项。`resources/list` 仍回 -32601（符合设计）。

### 验证

- `swift build --product Waisland` → Linking + Build complete（见到 Linking 才算重链）。
- `python3 -m py_compile record_distill.py rollup.py` 通过。
- `python3 -m unittest test_runtime_clients` → 7 tests OK。
- docs MCP：独立 app-server 子进程 `mcpServerStatus/list` 实连成功。
- waisland MCP：三方法实调通过。
- 云网关 grok web_search 剥离：三组对照请求实测。

### 遗留

- **grok 联网搜索仍不可用**，属账号档位/上游策略（免费档无 DeepSearch），非本仓库可修。
  可选缓解：给 grok 线换付费账号，或在网关侧把 hosted web_search 转成自建搜索工具。
- CPA 云网关迁移后本地 `logs/main.log` 自 7/29 18:35 停写，此类问题已无法从本地网关日志
  取证；排查改为直接对云端做对照请求。
- `openai-docs` 系统技能对非 OpenAI 模型仍是陷阱源（诱导 web search fallback）。
  Docs MCP 注册后第 1 条死路已通，但 fallback 诱导仍在——若 grok 线继续无搜索，
  可考虑对该系统技能做裁剪。

---

## 2026-07-31 · 追加：第二条独立证据 + 一处证据链修正

**修正**：撤下 `grok-3-mini` 回 402 这条旁证。用户指出该 402 更可能是**套餐不含该模型**
而非搜索能力受限，判断成立。主结论不依赖它——实锤是 grok-4.5 自身的三组对照。

**追加验证：xAI 原生 `search_parameters` 同样无效。**
绕开 OpenAI hosted 工具那条路，改用 xAI 原生检索参数走 chat/completions：

```
POST https://gateway.example.com/v1/chat/completions
{"model":"grok-4.5", "search_parameters":{"mode":"on","return_citations":true}, ...}
```

HTTP 200，但响应**无 `citations` 字段**，模型正文自述
「I cannot provide the current date without using a web search tool to retrieve
real-time information」——即模型手里根本没有任何检索工具。

**结论收紧**：grok-4.5 经该网关**两条联网路径全断**（OpenAI hosted `web_search`
被剥离；xAI 原生 `search_parameters` 无响应）。

**澄清一个易误读点**：对照实验里的自定义 function 工具是名为 `ping` 的**空壳**
（无实现，那一轮模型也没调用它，输出仅 reasoning + message）。它只是证明「网关 tools
回显通道正常」的试纸，**不代表 grok 能靠 function 工具联网**——hosted 工具自带服务端
执行能力，自定义 function 只是个可被调用的名字，执行得我们自己实现。

**由此得出的唯一可行方向**：既然 grok 愿意调用自定义 function 工具，可在岛侧/网关侧
自建一个搜索工具（自带检索后端）注入给 grok 线，绕开上游缺失的服务端搜索。
