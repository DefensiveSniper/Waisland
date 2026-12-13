# wai login/ 深度清理——ChatGPT OAuth 登录机器整体摘除

## 完成了什么（2026-07-31）

背景：ChatGPT 云端侧删除后，login/ 里的 OAuth 登录机器只剩「还能登录一个不再被任何功能消费的身份」这一个用途。经用户授权深度清理，跨字母表全仓深搜后执行。

**摘除（login crate，7897→约 5300 行）**：
- `server.rs`（1546 行，浏览器 OAuth 登录服务器）+ `pkce.rs` + `src/assets/`（登录成功/失败页）
- `device_code_auth.rs`（设备码登录）
- `auth/revoke.rs`（token 吊销，`logout_with_revoke` → 平删 auth 的 `logout`）
- `login_with_chatgpt_auth_tokens` / `AuthDotJson::from_external_access_token`（外部 ChatGPT 令牌写入口）
- 对应测试套 login_server_e2e / device_code_login / logout

**摘除（app-server）**：
- account_processor 三条 ChatGPT 登录流（浏览器/设备码/外部令牌）全删，`account/login/start` 的三个 chatgpt 系 variant 改协议面兜底错误（协议类型保留）；ActiveLogin 取消机器整删（`account/login/cancel` 恒返 NotFound）
- message_processor 的 `ExternalAuthRefreshBridge`（ChatGPT 令牌过期回调 RPC 桥）+ 无条件安装点
- 连带死链：`sync_default_client_residency_requirement`（residency 由 initialize_processor 启动时设置，不受影响）、`OutgoingMessageSender::send_request` 薄包装（底层 `send_request_to_connections` 保留）
- 测试：删 21 个 ChatGPT 流/external-auth 集成测试与 mock 助手；**新增 `login_account_chatgpt_returns_removed_error` 锁定兜底行为**

**明确保留（承重核实过）**：
- `AuthManager`/`CodexAuth` 身份 oracle + API-key 登录（`login_with_api_key` RPC 实测通过）
- `default_client`（全内核出站 UA/originator/residency）
- `BearerTokenRefresher`（external_bearer，API-key 族 provider 外部命令刷新——ExternalAuth trait 的另一实现）
- PAT / AgentIdentity（remote-control websocket 鉴权在用）
- token_data + 刷新/401 恢复机制（core client UnauthorizedRecovery 在用；存量 auth.json 读取兼容保留），`get_account_with_chatgpt` 系测试保留且通过

## 验证

- `cargo check --workspace --all-targets`：0 error
- `cargo test -p wai-login`：77/78 过；唯一失败 `keyring_auth_storage_compute_store_key_for_home_directory` 经 git stash 复测**确认为既有的机器相关失败**（断言了按本机 `~` 展开算出的哈希），与本次无关
- `cargo test -p wai-app-server --test all account::`：11/11 过（含新锁定测试）
- 全仓残留扫描：仅剩协议层序列化测试（协议面按设计保留）

净删约 6,100 行（login 侧 ~2,600 + app-server 侧 ~3,500 含测试）。出货二进制需下次 release 打包生效。

完成时间：2026-07-31
