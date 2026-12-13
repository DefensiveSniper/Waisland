# wai 内核 feedback（OpenAI Sentry 上传通道）整体移除

## 完成了什么（2026-07-31）

背景：wai/ 字母表清理 f–i 轮发现 `wai/feedback/`（1051 行）虽在 wai-app-server 生产闭包内且有真实 RPC 接线（`feedback/upload`），但唯一功能是把诊断包/日志环形缓冲上传到 **OpenAI 的 Sentry**（DSN 硬编码 `o33249.ingest.us.sentry.io`）。岛前端从不调用该 RPC，功能恒休眠。经用户裁决外科摘除，彻底消除该隐私出口。

摘除内容：
- `wai/feedback/` crate 整删；根 Cargo.toml 的 `sentry = "0.46.0"` 工作区依赖（唯一消费者）一并移除。
- app-server：`feedback_processor.rs` + `feedback_doctor_report.rs`（共 490 行）整删；`FeedbackUpload` RPC 改为协议面兜底错误；lib.rs 摘除 CodexFeedback 的两个 tracing 层（logger_layer 日志环形缓冲 + metadata_layer 标签捕获）；in_process/message_processor 摘除 `feedback`、`log_db` 字段穿参（log_db 在 lib.rs 的 tracing layer 用途保留）。
- core / model-provider：模型请求路径上的 `emit_feedback_request_tags_with_auth_env` 发射点（client.rs 三处 + models_endpoint.rs 一处）删除——每处旁边都有并行的常规结构化日志，feedback_tags 版本纯为 Sentry 捕获而生，死后是重复噪声。随之整链修剪两条死数据链：`AuthRequestTelemetryContext.auth_mode`（7 个调用点）与 `auth_env_telemetry`（state 字段→3 个 build_*_telemetry→ApiTelemetry 字段，共 ~20 处）。
- **保留**：core 自己的 `feedback_tags!` 宏与 `emit_feedback_auth_recovery_tags`（无 wai-feedback 依赖，作为本地 tracing 诊断继续工作，util.rs 注释已更新说明）。
- 顺手修复既有测试签名漂移（与本次无关的历史遗留）：`mcp_tool_call_tests.rs` 六处 `custom_mcp_tool_approval_mode` 缺第 5 参 `plugin_id: None`。

## 验证

- `cargo check -p wai-app-server --all-targets` / `-p wai-core --all-targets` / `-p wai-model-provider --all-targets` / `--workspace`：全部 0 error。
- `cargo test -p wai-core --lib`：保留的 feedback_tags 宏测试、auth_recovery_tags 两测试、auth_request_telemetry 测试全过。
- 全仓 grep `wai_feedback|CodexFeedback|sentry`：仅剩 util.rs 说明性注释与测试 fixture 里无关的 MCP server 名。
- 本轮累计净删约 11,600 行（含 d 轮 wai/docs 两篇死文档）；wai/ 顶层 67→66。

注意：出货二进制需下次 `cargo build --release` + 重新打包后生效。

完成时间：2026-07-31
