# wai otel 默认 Statsig 外发出口移除

## 完成了什么（2026-07-31）

审计后续深挖发现：otel 三条信号线中 logs/traces 默认关闭，但 **metrics 的缺省 exporter 是 `Statsig`**（用户不写 `[otel]` 配置即生效），release 构建下解析为 POST `https://ab.chatgpt.com/otlp/v1/metrics` + 硬编码 `statsig-api-key`——即出货 helper 默认持续把运行指标（工具调用/API 请求/回合耗时等计数）发往 OpenAI 的 A/B 遥测端点（debug 构建自动关闭，故本地开发期从未观察到）。性质同已移除的 feedback→Sentry，且默认开启。

经用户确认整链移除，otel 框架本身保留（显式配置 otlp-http/otlp-grpc 自有端点仍可用）：
- `otel/src/config.rs`：删 `STATSIG_OTLP_HTTP_ENDPOINT`/`STATSIG_API_KEY` 常量、`OtelExporter::Statsig` variant、`resolve_exporter`（Statsig 展开层，删后恒等，三个调用点内联）、`StatsigMetricsSettings` 跨进程交接结构（全仓本就零消费者）及 metrics/provider 侧的安装与匹配臂。
- `config/src/types.rs`：`OtelExporterKind::Statsig` variant 删除；`OtelConfig::default` 的 metrics_exporter 改 `None`。
- `core/src/config/otel.rs`：缺省解析 `unwrap_or(Statsig)` → `unwrap_or(None)`（带中文注释说明）。
- `core/src/otel_init.rs`：Kind 映射臂删除。
- 默认值测试改名并改断言：`metrics_exporter_defaults_to_none_when_missing`。

## 验证

- `cargo check --workspace --all-targets`：0 error。
- `cargo test -p wai-core --lib metrics_exporter_defaults`：通过（锁定新默认 None）。
- 全仓 grep `statsig|ab.chatgpt.com`：仅剩解释性注释。

至此内核三个默认/潜在云端外发出口全部清除：feedback→Sentry、login OAuth（含外部令牌）、otel→Statsig。剩余出站仅：用户配置的模型网关、用户显式接入的 MCP 服务器、analytics（下一个值得核查的对象——本次未动）。出货二进制需下次 release 打包生效。

完成时间：2026-07-31
