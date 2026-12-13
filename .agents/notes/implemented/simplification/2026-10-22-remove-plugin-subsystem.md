# Agent Note: 删除插件子系统(core-plugins / 市场 / 插件工具与协议面)

Status: implemented

## Problem

内核从上游继承了一整套插件系统:`core-plugins`(市场、安装、远程目录、分享)、`plugin`(标识与遥测摘要)、
`utils/plugins`(技能命名空间与连接器过滤)三个 crate,再加散落在 core / app-server / 协议 / hooks /
analytics / core-skills / wai-mcp 里的穿线:插件提供的技能根、钩子、MCP 服务器归属、`plugin://` mention、
`request_plugin_install` 工具建议、14 个 `plugin/*`、`marketplace/*` RPC、三个 feature 开关、配置里的
`[plugins]` / `[marketplaces]` 表与 requirements 里的插件项,岛的「扩展」设置页也留了一个插件标签。
本产品没有插件来源(`plugins` 开关关、用户 config 从未配过插件),这些代码只增加编译面、提示词面
(工具描述里的 plugin 口径)和阅读成本。

## Decision

插件子系统整体移除,技能、钩子、MCP 保持原有行为:

- 删除 crate `core-plugins`、`plugin`、`utils/plugins`;`utils/plugins` 里仍被引用的两段搬到就近位置:
  连接器白名单与名称规整进 `wai-mcp/src/mcp_connector.rs`,`$` mention 符号进 `wai-core-skills`(常量
  `TOOL_MENTION_SIGIL`,core 的 `mention_syntax` 转为再导出)。
- 删除 `core/src/plugins/`(注入、渲染、mention 解析、可发现插件);其中与插件无关的 mention 工具函数
  保留为 `core/src/mentions.rs`。
- 删除 `request_plugin_install` / `list_available_plugins_to_install` 两个工具及 `wai-tools` 的
  `tool_discovery` 模块;`tool_search` 的三个常量与 `ToolSearchSourceInfo` 移入 `tool_search.rs`。
  `tool_suggest` 的「可发现工具」管线(目录连接器建议)随之删除,`Feature::ToolSuggest` 与
  `[tool_suggest]` 配置键保留(仅 `connector` 类型)。
- 协议:删除 `plugin/*` 11 个与 `marketplace/*` 3 个方法及其类型;`v2/plugin.rs` 中与插件无关的
  skills / hooks 类型迁入 `v2/skills.rs`;去掉 `McpToolCall` item 与 `McpToolCallBegin/End` 事件上的
  `plugin_id`、`AppInfo.plugin_display_names`、`HookSource::Plugin`、`HookMetadata.plugin_id`;
  schema fixture 按生成器重生。
- 配置:删 `[plugins]`、`[marketplaces]`、requirements `plugins`、`ToolSuggestDiscoverableType::Plugin`;
  `plugins` / `remote_plugin` / `plugin_sharing` 三个 feature 键进 `features` 的已下线键名单,旧 config
  仍可静默加载。
- `McpManager` 不再持有插件管理器,`Config::to_mcp_config()` 变为同步、只读 `[mcp_servers]`;
  MCP 工具审批策略只看用户 config,工具描述不再附加「This tool is part of plugin …」。
- hooks 只从 config 层与托管需求发现;core-skills 的技能根不再带插件来源,技能名不再加插件命名空间,
  interface 图标只允许在技能自己的 `assets/` 下;skill 渲染不再把插件缓存路径折叠成市场根别名。
- analytics 删 `PluginUsed` / `PluginStateChanged` 事实与 `SkillInvocation.plugin_id`。
- app-server 删 `PluginRequestProcessor` / `MarketplaceRequestProcessor`、启动期插件预热任务与
  `--disable-plugin-startup-tasks-for-tests`、账号登录后的远程插件缓存刷新;随之失去读者的
  `queue_best_effort_refresh` 与几个 processor 字段一并删除。
- 岛:设置 ▸ 扩展 只剩 Skills / MCP 两段,bridge 删 `listExtensionsPlugins`。

## Alternatives considered

- **只关 feature、保留代码**:最强论据是零风险、与上游 diff 最小。不采用:`plugins` 默认开,关掉也只是
  不加载,工具描述、协议方法、配置键和 21.7k 行仍在编译与审计面里;这是本仓库裁剪判据
  (出货闭包内但门控永不点亮)直接命中的对象。
- **保留 `plugin` / `utils/plugins` 两个小 crate 作「公共类型」**:最强论据是它们各只有几百行、被 hooks /
  analytics / core-skills 引用。不采用:它们导出的全是插件概念(`PluginId`、`PluginHookSource`、
  `PluginSkillRoot`),没有插件就没有消费者;真正通用的两段代码已就近搬走。
- **保留 `tool_suggest` 的目录连接器建议**:最强论据是它与插件只是共用一套 `DiscoverableTool` 枚举。
  不采用:连接器目录来自 ChatGPT 云端,本仓库已删云端侧,该路径恒返回空列表,留下只是死分支。

## Consequences

- 工作区减少 3 个 crate、81 个文件;`cargo check --workspace --all-targets` 零错误零警告(与改动前基线一致)。
- 协议面减少 14 个方法;岛侧没有调用方受影响(`plugin/installed` 的唯一调用者是已删的插件标签)。
- 旧 rollout 里 `McpToolCall` item 带 `plugin_id` 字段的记录仍可反序列化(字段未声明即忽略)。
- 代价:再想要「一包技能 + MCP + 钩子」的分发形态时,要以技能目录 + `[mcp_servers]` 的组合自行承担,
  没有安装 / 市场 / 启停的一体化入口。
- 验证:`cargo test` 于 features / config / protocol / app-server-protocol / tools / connectors / wai-mcp /
  hooks / analytics / core-skills 与 `wai-app-server --lib` 全绿;`wai-core --lib`(`RUST_MIN_STACK=33554432`)
  1814 例中 1811 通过,其余三项与本次无关:`config_schema_matches_fixture` 随 `wai-write-config-schema` 重生
  `core/config.schema.json` 后通过;`managed_network_proxy_decider_survives_full_access_start` 因本机代理把
  example.com 解析成 198.18.x(fake-ip)被沙箱判为内网而失败;`full_access_mode_skips_mcp_tool_approval_for_all_approval_modes`
  在 `Prompt` 档等待永不到来的审批而挂起,其路径(`maybe_request_mcp_tool_approval`)本次未改动。
  协议 schema fixture 随生成器重生并通过;`swift build --product Waisland` 通过。
