# wai 内核 ChatGPT 云端侧整体移除（backend-client / chatgpt / cloud-config）

## 完成了什么（2026-07-31）

背景：wai/ 字母表清理 b/c 轮发现三个云端侧 crate 全部只服务「ChatGPT 账号 OAuth 登录态」——本产品走 API-key 网关，本机无 `~/.wai/auth.json`，岛前端零调用相关 RPC，功能上全线休眠。经用户确认（明确不考虑将来加 ChatGPT OAuth 登录），连根摘除。

删除的三个 crate：
- `wai/backend-client/`（1463 行）：OpenAI 官方后端 HTTP 客户端（`/wham/…`、`/api/codex/…`：限额、账号检查、token 用量画像、加额度邮件、云任务、云配置 bundle）。
- `wai/chatgpt/`（651 行）：Codex 云任务本地侧（get_task/apply_command）、ChatGPT 连接器目录取数、工作区 beta 设置门。
- `wai/cloud-config/`（2327 行）：云下发配置 bundle 的传输/缓存/刷新层。

消费点残端处理（原则：与「无 ChatGPT 登录」的既有行为完全等价，不破坏任何本地功能）：
- `app-server/src/request_processors/connectors_local.rs`（新增）：原 `wai_chatgpt::connectors` 的本地替身。云目录取数按上游 `apps_enabled_for_auth(false)` 恒假的既有行为改为确定性空返回（`Some(vec![])` / `Ok(vec![])`）；纯本地合并逻辑 `connectors_for_plugin_apps` / `merge_connectors_with_accessible`（plugin apps 列表仍依赖）原样保留并带 4 个单测。hub 经 `use self::connectors_local as connectors;` 让 apps/plugins processor 调用面零改动。
- `account_processor.rs`：三个 ChatGPT 账务 RPC（rateLimits / tokenUsage / addCreditsNudge）保留原鉴权检查语义，后端调用改为协议面兜底错误；摘除 `chatgpt_base_url` 参数链与登录后 cloud-config loader 刷新。
- `catalog/apps/plugins` 三 processor：`workspace_codex_plugins_enabled` 收敛为恒放行（无 ChatGPT 登录时本就恒 `Ok(true)`），`WorkspaceSettingsCache` 字段与装配链全部摘除。
- `config_manager.rs` / `lib.rs`：删除 `replace_cloud_config_bundle_loader` 与启动时的 loader 安装；`CloudConfigBundleLoader`（wai-config 侧类型）保留为默认空 bundle，配置装载链不动。
- `memories/write`：删除 `guard.rs`（codex 限额启动守卫，无 ChatGPT 后端时恒放行），phase1/2 直接启动。
- Cargo 登记：根 members/workspace-deps 三处清除；app-server 补 `wai-connectors` 直接依赖（原经 wai-chatgpt 传递）。
- 顺手修复既有测试编译错误：`app-server/tests/suite/v2/plan_item.rs` 的 `ev_output_text_delta` 调用缺 `item_id` 参（与本次改动无关的历史遗留）。

## 验证

- `cargo check -p wai-app-server --all-targets`：0 error（剩 4 个 warning 均为 core/command_exec 既有遗留，本次未触碰的文件）。
- `cargo check -p wai-memories-write --all-targets`：0 error 0 warning。
- `cargo check --workspace`：0 error。
- `cargo test -p wai-app-server --lib connectors`：connectors_local 4 个单测全过（保留合并逻辑行为锁定）。
- 全仓 grep `wai_backend_client|wai_chatgpt|wai_cloud_config`（含 Cargo.toml）：仅剩解释性注释，零代码引用。
- 净删约 8800 行（三 crate 4441 行源码 + 消费点 405−38 行）；wai/ 顶层 71→68 目录。

注意：出货二进制 `wai-app-server` 需在下次打包（`cargo build --release` + build-app.sh）后生效。

完成时间：2026-07-31
