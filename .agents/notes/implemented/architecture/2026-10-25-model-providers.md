# Agent Note: 模型提供商与按用途选模型

Status: implemented

## Problem

设置 ▸ 模型页有对话、后台摘要、蒸馏三个用途，每个用途各填一遍 Base URL、协议、API Key 和模型，各自缓存一份模型列表。
同一个网关要配三遍，岛上的模型菜单只认对话模型那一份列表，换到另一家上游只能改整套配置。会话的内核配置从唯一一份
Base URL + Key 起步，一个会话换上游会连带改掉其它会话下次重启时用的地址和 Key。

## Decision

**提供商是一张列表，每个用途存一对「提供商 id + 模型 id」；选择回写成内核与后台工具一直在读的旧键。**

- **数据**：`ModelProvider`（名称、Base URL、协议、兼容头、全部模型、勾选的模型、上次测试结论）存 UserDefaults
  `wai.modelProviders.v1`；Key 存钥匙串 `modelProvider.<id>`。用途包含四个：`对话模型`（`wai.providerID` / `wai.model`）、`生图模型`（`image.providerID` / `image.model`，留空 = 未配置，见 [独立可配置生图模型后端](../feature/2026-12-08-configurable-image-generation-backend.md)）、`后台摘要模型`（`skysight.providerID` / `skysight.model`）、`蒸馏模型`（`distill.providerID` / `distill.model`）。后台两个用途的提供商留空 = 跟随对话模型。
- **协议与拉取**：`auto` 按模型名选（`WireRouting.autoWire`，Gemini 走 OpenAI 兼容 `chat`）。Google 官方域名 `generativelanguage.googleapis.com` 的 URL 统一归一到 `/v1beta/openai`（兼容用户粘贴 `/v1beta` 或 `/v1beta/interactions`）；拉取模型列表时 Google 官方域名优先走原生 `v1beta/models`（`x-goog-api-key`）并在 401/403/404 时回退 `/v1beta/openai/models`（`Bearer`）。测试器对远程地址跟随系统代理、回环地址直连；纯生图模型（`nano-banana` / `gpt-image` 等）用只读模型元数据探测，避免走聊天端点误判。
- **桌面端请求**。模型列表、连接测试和会话标题生成共用 `NetworkPolicy` 的回环判断与临时会话配置，各自持有独立连接。回环网关直连，远程默认使用系统代理。标题生成单独处理显式代理。三个入口的请求超时分别为 15、60、15 秒，标题请求的资源超时为 20 秒。
- **回写**：`ModelRoles.sync` 把四个用途解析成 `wai.baseURL / wireApi / anthropicBeta`、`image.baseURL / wireApi`、`skysight.*`、`distill.*`，并在环境变量指纹变化时安排 `SharedAppServerDaemon` 在空闲期平稳重启。
  跟随对话模型时清空后台用途的旧键，`ToolModelEnvironment` 两个后台用途都回落到对话模型那一整套；生图模型经 `ImageGenSettings.apply` 注入 `WAI_IMAGE_GEN_*` 环境变量。
  对话模型的协议只在换对话模型时跟着新模型变；改提供商或其它用途时，「自动」提供商保留已存的协议（可能是岛上手动选的）。
- **会话**：`ModelPosture` 带 `providerID`，`AppServerBridge.Config.apply` 从那一家取地址、Key 和兼容头。岛上模型菜单按提供商分组、
  只列勾选的模型；选中后改当前会话，并把对话用途同步成这一对，新会话沿用。
- **界面**：上面「按用途选择模型」四行（对话、生图、后台摘要、蒸馏，去掉底部说明），下面「模型提供商」分组列表，点一行原地展开编辑，
  模型区是带搜索的勾选列表，用途在用的模型锁住勾选；末尾「添加模型提供商…」打开三步向导，点「添加」才入库。对话模型在用的那一家不能删；删除别的家时，生图用途清空、后台用途改为跟随对话模型。联网搜索与 Embedding 两块排在后面。
- **迁移**：首次启动 `ModelProviderMigration.run` 把三个用途的旧配置与旧预设折成提供商：地址相同（`/v1beta` 视同 `/v1`）且 Key 相同
  或一方为空的合成一家；每份配置的协议都与模型名推断一致时协议设为 `auto`；全部模型默认勾选，菜单内容与迁移前一致。

## Alternatives considered

- **读取方直接读提供商与用途**：只有一份真相，不存在旧键与新数据不一致的窗口。不用它是因为内核启动参数、SkySight 与蒸馏的 Python 工具、
  离屏快照和现有测试都读旧键，回写把改动收在设置层，由一个 `sync` 负责。
- **保留三块独立配置，只加共享的预设库**：每个用途完全隔离，互不影响。不用它是因为同一网关仍要配三遍、模型列表存三份，
  岛上菜单也表达不了「这个模型属于哪一家」。
- **编辑放在弹出面板里**：面板空间大，取消编辑天然丢弃草稿。原地展开让地址、Key 和模型清单与列表同屏，改完不用来回开关窗口，故用展开。
- **内置一份常用提供商目录**：开箱即有条目。端点会变，内置条目又删不掉；模板只在添加时用一次，列表里每一家都能删。

## Consequences

- 一家网关配一次；岛上菜单可以跨提供商切模型，各会话按自己的提供商取地址和 Key。
- 后台摘要「跟随」现在跟的是对话模型那一整套（地址、协议、Key、模型）；旧版不填地址时走内核 config.toml 默认。
- 旧预设库只读：Embedding 远程地址菜单仍从它选，迁移时也并进提供商。
- 验证：`swift test --filter "ModelProvidersTests|ToolModelEnvironmentTests|MultiSessionTests"`；
  离屏 `WAI_SNAPSHOT_SETTINGS_HEIGHT=1500 WAI_SNAPSHOT_ONLY=settings-model` 出收起、展开、新增三张图。
