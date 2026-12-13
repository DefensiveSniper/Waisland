# Agent Note: 独立可配置生图模型后端（Google Nano Banana 与 OpenAI GPT Image 双协议）

Status: implemented

## Problem

原有内置生图能力继承自 Codex 上游：默认 hosted `image_generation` 仅在 `WireApi::Responses` 下被序列化，走 `Chat Completions`（如 Gemini 4）或 `Anthropic Messages`（如 Claude）的会话拿不到任何生图工具；而独立扩展 `image_gen.imagegen` 又锁死了 `is_openai()`、ChatGPT/Codex 登录态和硬编码的 `gpt-image-2`，且与 Responses 网关的 `image_gen` 命名空间冲突。同时本地已安装系统技能 `imagegen/SKILL.md`，导致非 Responses 会话被误导去反复 `tool_search` 并翻找本地配置与密钥。此外，用户在设置页粘贴 Google 原生端点（如 `generativelanguage.googleapis.com/v1beta/interactions/`）时，`ModelProvider.trimmedBase` 与 `ModelFetcher` 未识别 Google 官方域名和 `x-goog-api-key` 列表入口，直接报 HTTP 401。

## Decision

在设置页新增一等「生图模型」用途，并在 `wai-image-generation-extension` 中提供全协议可用的客户端工具 `generate_image`，按用户配置的模型与提供商自动路由 Google 与 OpenAI 两套生图协议：

- **设置页与凭据下发（复刻 [模型提供商与按用途选模型](../architecture/2026-10-25-model-providers.md) 与 [Google Search grounding 接入 web_search](../feature/2026-12-03-google-search-grounding-provider.md)）**：
  - `ModelRole` 新增 `.image`（「生图模型」，排在「对话模型」正下方，可选清空，无推理强度列）；由 `ModelRoles.sync` 回写 `image.baseURL` / `image.wireApi`。
  - `ImageGenSettings.apply` 从 UserDefaults 与钥匙串组装 `WAI_IMAGE_GEN_MODEL`、`WAI_IMAGE_GEN_BASE_URL`、`WAI_IMAGE_GEN_API_KEY` 注入 `SharedAppServerDaemon` 子进程环境，纳入 `EnvFingerprint`，改选生图模型后通过 `SharedAppServerDaemon.restartAllIfEnvChanged()` 在空闲期自动重启生效；API Key 不进命令行。
  - Google 官方域名 `generativelanguage.googleapis.com` 在 `ModelProvider.trimmedBase` 中统一归一为 `/v1beta/openai`；`ModelFetcher` 对 Google 官方域名优先以 `x-goog-api-key` 拉取原生 `/v1beta/models?pageSize=1000`（兼容 `AIza...` 与 `AQ.Ab...` Key 并返回包含 `gemini-nano-banana-2.1` 的完整列表），失败时回退 `/v1beta/openai/models`；`ProviderTester` 改为远程走系统代理、回环直连，并对纯生图模型改用只读元数据探测。
- **跨协议客户端生图工具 `generate_image`**：
  - 当 `WAI_IMAGE_GEN_MODEL` 与 `WAI_IMAGE_GEN_BASE_URL` 非空时，`ImageGenerationExtension` 注册普通函数工具 `ToolName::plain("generate_image")`（`ToolSpec::Function`，不带 `image_gen` 命名空间，既免于与 Responses 网关保留命名空间冲突，也能经 `flat_function_tools` 统一发往 `Responses` / `Anthropic` / `Chat` 三协议）。
  - `spec_plan` 检测到 `generate_image` 存在时自动抑制服务端 hosted `image_generation`，并将其归入两层按需加载池的 `image_gen` 能力词条（关键词覆盖 `generate_image` / `imagegen` / `nano banana` / `生图` / `画图`）；`registry::blocked_in_read_only_turn` 拦截只读轮派发。
  - 参数支持 `prompt`（必填，仅 `task: "upscale"` 可省略）、`action`（`generate` 默认 / `edit`）、`aspect_ratio`（完整 14 种比例；`task: "upscale"` 自动沿用原图比例并剥离该字段）、`size`（`1K`/`2K`/`4K`/`8K` 或 16px 对齐 `WIDTHxHEIGHT` / `auto`）、`background`（`auto` / `transparent` 原生透明 RGBA / `opaque`）、`quality`（`auto`/`low`/`medium`/`high`/`xhigh`/`max`）、`complexity`（`low`/`medium`/`high`，映射到 OpenAI `complexity` 与 Google `thinking_level`，Google 侧把 `"low"` 归一为 `"minimal"`、与 `quality` 解耦并在 `flash-image` 系列上忽略 `"medium"`）、`reference_images`（Google 最多 14 张，OpenAI 最多 16 张，单图上限 100 MB）、`mask`（二值 PNG 硬掩码）与 `task`（`upscale` 直接保构图超分）；`edit` / `mask` / `upscale` 未显式传图时自动从对话历史回收用户附图、`view_image` 输出及历史生成图。请求超时放宽至 600s、响应体上限 256 MB 以容纳 8K 输出。
  - 拿到上游返回的 base64 后先经 `wai-utils-image` 的 `validate_and_compress_generated_preview` 一次完成容器完整性校验（文件头、尾标与完整解码）与 75% JPEG 模型预览压缩（`max_dimension=1568`、上限 1 MB，超限时兜底降质至 45%），残图直接按失败拦截不落盘；通过校验后再经 `turn_item_emitter` 发出完整无损原图的 `ExtensionTurnItem::ImageGeneration`，由内核以临时文件 + 原子 `rename` 落盘到 `$WAI_HOME/generated_images/<thread_id>/<call_id>.png`（失败状态或空 payload 直接跳过写盘且不设 `saved_path`）。落盘完成后，`wai-rollout`（`persisted_rollout_items`）与 `wai-app-server-protocol`（`ThreadItem::ImageGeneration`）在 `saved_path.is_some()` 时清空 `result`，Rollout 日志与实时 IPC 仅携带 `saved_path`，不再重复写入或传输数十 MB base64。
  - 在 `wai-utils-image` 提供 `validate_image_data_url`（校验 base64、容器结束标记 PNG `IEND` / JPEG `0xFFD9` / WebP RIFF 长度 / GIF `0x3B` 及完整解码），由 `wai-code-mode` 的 `split_inline_images` 与 `normalize_output_image` 调用：文本中被 `.slice(...)` 截断的内联图片不会再被提升为残缺 `InputImage`，而是替换为提示占位符，同时 `generate_image` 工具描述与 `imagegen/SKILL.md` 明确要求 Code Mode 下直接把返回值交给 `generatedImage(result)`。
- **双协议后端路由**：
  - **Google 模型**（`gemini-nano-banana-x` 等）：Google 官方域名或显式 `/interactions` 端点优先走 **Interactions API**（`POST .../v1beta/interactions`，`x-goog-api-key` + `Api-Revision: 2026-05-20`，透传 `response_format.{background, aspect_ratio, image_size, mime_type}`、`generation_config.{thinking_level, image_config.task}` 与 `base_image` / `mask` annotations，解析 `steps[].content[]` / `outputs[]` / `output_image`），遇 `404/405/501` 自动回退原生 **`v1beta/models/{model}:generateContent`**；第三方网关优先走 `v1beta/models/{model}:generateContent`（双发 `Bearer` + `x-goog-api-key`），遇 `404/405/501` 再回退 OpenAI `/images/generations` 或 `/images/edits`。
  - **OpenAI / 兼容模型**（`gpt-image-x` 含 `flare` / `sunburst` 档位）：走 `POST {base}/images/generations` 与 `POST {base}/images/edits`（`Authorization: Bearer`，使用用户配置的模型名），透传 `quality`、`background`（`transparent` 自动带 `output_format: "png"`）、`complexity`、`mask` 与按 16px 对齐的 `size`，`edit` 在遇到要求 multipart 的网关时自动回退手写 `multipart/form-data`（零新增依赖），响应同时支持 `b64_json` 与 `url` 下载。
- **桌面端 256×256 生图画框与等待动效**：在 `TranscriptRowViews` 新增 `GeneratedImageTilesNSView` / `GeneratedImageTileNSView`（继承 `WaiAnimatedNSView`），通过 `AgentStep.isImageGeneration` 与 `GeneratedImageMedia.partition` 将生图任务与普通 32×32 pt 附图缩略图分流：保留原生文字工具车道，紧跟其下呈现无外框 `256×256 pt` `12×12` C1 石墨灰动态格阵（Pantone 426 C / Cool Gray 11 C / 10 C + 极淡 Cool Gray 9 C「W」呼吸浮现），生图完成后原地以 580ms 对角逐格翻折揭示等比居中裁切的 `256×256 pt` 成品图（点击弹大窗看完整比例并可打开无损原图），不可见或落定后自动停表，遵守 `ReduceMotion`。
- **提示词与技能同步**：更新 `wai/skills/src/assets/samples/imagegen/`（`SKILL.md` 与 `references/*.md`，并同步至 `~/.wai/evolve/skills/.system/imagegen/`）与 `wai/models-manager/prompt.md`，以模糊族名（`gemini-nano-banana-x`、`gpt-image-x`）描述现代生图能力与“用新不用旧”原则，原生支持 `background: "transparent"`、`mask`、`task: "upscale"`、`quality`、`complexity` 与 4K/8K 输出，未配置时直接提示去设置页选择而不扫描本地密钥。

## Alternatives considered

- **继续使用命名空间工具 `image_gen.imagegen`**：与上游 Codex 保持同名。不用它是因为 `image_gen` 属于 Responses 协议保留命名空间，在自定义 Responses 网关上会冲突，且在 `Chat` / `Anthropic` 下会被摊平为 `image_gen__imagegen` 造成名称分裂；普通函数工具 `generate_image` 三协议同名且桌面端 `AppServerBridge.isImageTool` 已原生识别。
- **在设置页为 Google 生图单独做一个专用 Key 输入框（类似联网搜索）**：不改动 `ModelRole`。不用它是因为用户已在「模型提供商」维护了网关与官方账号，允许从统一提供商列表中自由切换 Nano Banana 与 GPT Image 可避免重复配 Key，并复用现有模型拉取、勾选与锁定机制。
- **恢复已下线的内核 `WireApi::Gemini` 聊天协议**：让 Google 官方原生端点重新成为聊天 wire。不用它是因为对话与工具调用统一走 OpenAI 兼容层即可维护一套消息协议；生图模型仅在 `wai-image-generation-extension` 内部直连 Google 原生 Interactions / `generateContent` 端点，不扩大内核聊天 wire 维护面。

## Consequences

- **收益**：任意对话模型（Gemini 4、Claude、GPT、DeepSeek 等）在全部三种协议下均可稳定生图与修图，支持在设置页一键切换 Google Nano Banana（1K/2K/4K、最多 14 张参考图）与 OpenAI GPT Image；粘贴 Google 原生 URL 或使用 `AQ.Ab...` / `AIza...` Key 均可正常拉取并验证模型。
- **代价**：切换生图模型依赖 `SharedAppServerDaemon` 的进程级环境指纹重启（空闲时立即生效，忙碌时延后到回合结束）；未在设置页选择生图模型且主模型不走 Responses 时不会自动暴露 `generate_image`。
- **验证**：`cargo test --manifest-path wai/Cargo.toml -p wai-utils-image -p wai-code-mode -p wai-image-generation-extension -p wai-rollout -p wai-app-server-protocol`、`cargo test --manifest-path wai/Cargo.toml -p wai-core --lib stream_events_utils`、`swift test --filter "ModelProvidersTests|WebSearchSettingsTests|ImageGenerationStepTests"`、note 格式校验脚本，以及 `WAI_SNAPSHOT_ONLY=settings-model,settings-general` 离屏截图核验。
