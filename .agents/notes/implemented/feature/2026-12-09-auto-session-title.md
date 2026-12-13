# Agent Note: 侧聊首轮并行自动生成会话标题

Status: implemented

## Problem

新建侧聊在用户未执行 `/rename` 或 `/side 话题` 前，侧边栏、灵动岛会话条与历史会话列表只能截断展示首条用户消息前 24 字。长提问、粘贴代码或纯附件消息会导致会话列表辨识度差。

## Decision

在侧聊首轮用户消息发出时，通过独立的非流式旁路 HTTP 请求调用「后台摘要模型」（未单独配置时跟随对话模型），与主回答并行生成短标题并持久化到内核线程名。

### 触发边界与防覆盖不变量

- **仅作用于未命名侧聊首轮**：仅当 `chat.role == .side`、`!islandNotice`、`kernelStream == nil`、`reusedReply == nil`、会话此前无用户消息、`!chat.autoTitleAttempted`、`!chat.titleLockedByUser` 且 `customTitle` 为空时触发一次；主会话、工单、定时任务、历史恢复会话与失败重试均不触发。
- **用户手动命名最高优先级**：`/side 话题`、`/rename`、侧边栏改名与恢复带名历史会话统一经 `ChatSession.setManualTitle(_:needsThreadSync:)` 置位 `titleLockedByUser`、取消在途 `titleTask` 并清空待同步暂存；即使在途请求晚返回也绝不覆盖。
- **双序竞争与线程落盘**：并行标题可能在 `.turnStarted` 返回 `threadID` 之前或之后到达。若 `threadID` 已就绪，更新 `chat.customTitle` 后立即通过 `thread/name/set` 写入 `session_index.jsonl`；若早于 `.turnStarted` 到达，先更新 `chat.customTitle` 刷新界面并暂存 `pendingThreadTitleSync`，待 `.turnStarted` 到达后由 `syncPendingSideChatTitle` 补写落盘（同时覆盖尚未建线程的 `/side 话题`）。
- **静默降级**：标题返回前沿用首条用户消息截断占位；网络异常、超时（15s）、网关报错或清洗后为空时静默放弃，不阻塞主回答也不弹错误提示。

### 输入裁剪、多协议调用与输出清洗

- **数据源单一入口**：复用 `ToolModelEnvironment.backgroundSummaryConfig()` 读取 `ModelRole.summary`（及其「跟随对话模型」回退逻辑），并支持 `ProxySettings.url()`（本地回环直连）与 `NetworkPolicy.insecureKeyTransport` 校验。
- **输入裁剪（`SessionTitleGenerator.prepareSource`）**：将 `TabReference`（`@空间` / `@浏览器标签` / `@终端` / `@应用窗口`）压缩为标题短语，围栏代码块替换为 `[代码片段]`，超长文本保留首 310 字 + 尾 80 字，纯图片/文件首轮补简短附件标记，并包在 `<user_message>` 定界标签内防提示词注入。
- **三协议与 SSE 兜底**：支持 `anthropic`（`/messages`）、`chat`（`/chat/completions`，不传 `max_tokens` 兼容推理端点）与 `responses`（`/responses`，补齐 `include`、`prompt_cache_key` 与结构化 `input`）；响应体兼容标准 JSON 与部分网关忽略 `stream:false` 返回的 SSE 帧。
- **强清洗（`SessionTitleGenerator.cleanTitle`）**：剥离 `<think>` 块、兼容 `{"title": "..."}` JSON、取首行非空正文、循环剥离常见前缀/成对引号书名号/末尾标点、过滤拒答模板并按中英文分别封顶长度（中文 20 字 / 拉丁 48 字符）。

## Alternatives considered

- **等首轮「用户 + 助手回复」结束后再生成标题**：在首句极模糊（如「你好」）时准确度更高；但会拖慢侧边栏标题出现时机，用户首轮通常需要等数秒至数十秒才能看到整理后的标题，因此优先采用首轮并行触发。
- **通过内核另起一条后台 `wai-app-server` 线程生成标题**：可复用内核全部模型路由；但起线程会落盘 rollout 记录、拉起子进程且受制于对话模型而非「后台摘要模型」，开销远高于单次轻量 HTTP 请求。

## Consequences

- **收益**：侧聊标题在主回答流式输出期间即可自动就位并持久化至 `ThreadTitleStore`，跨重启与恢复历史会话一致；不污染主会话上下文与 Prompt Cache；测试可通过 `SessionCenter.titleGenerator` 确定性验证，不产生真实外网请求。
- **代价与约束**：`SessionTitleGenerator` 在 App 侧直接维护三种协议的最小请求体与回包解析；后续新增协议族时需同步更新 `ProviderTester` 与 `SessionTitleGenerator`。
