# wai/ 字母表全量审计总结（a–z 完成）

## 完成了什么（2026-07-31）

按字母表逐文件夹理清 wai/ 每个 crate 的实际作用，判据 = 是否在唯一出货二进制 `wai-app-server` 的生产闭包内（`cargo tree -e normal,build` 实算）+ 全仓反向引用（含 dev-dependencies）。每项删除均经用户逐一确认。

**删除清单（12 项 + 2 次外科手术）**：
- `app-server-client/`（已删 TUI/exec 的孤儿门面）
- `backend-client/` + `chatgpt/` + `cloud-config/`（ChatGPT 云端侧三件套，外科摘除，见 docs/wai-chatgpt-cloudside-removal.md）
- `docs/`（两篇上游死文档）
- `feedback/`（OpenAI Sentry 上传通道，外科摘除，见 docs/wai-feedback-sentry-removal.md）
- `lmstudio/` + `utils/oss/`（--oss 本地模型引导孤儿链）
- login/ 内 ChatGPT OAuth 登录机器（深度清理，见 docs/wai-login-oauth-removal.md）
- `ollama/`（--oss 家族余党）、`wai-backend-openapi-models/`（云端侧余党）
- `utils/approval-presets` `utils/elapsed` `utils/fuzzy-match` `utils/sandbox-summary`（四个 TUI 遗物，零引用）

**明确保留的边缘项（用户裁决）**：
- `agent-graph-store/`（闭包外零引用，备将来多 agent 图）
- `evolve/`（闭包外，用户原生自进化内核数据层，与 Sources/tools/evolve 共数据形状）
- `utils/sleep-inhibitor/`（闭包外零引用，留作岛长任务防睡眠的接线候选）
- `test-binary-support/`、`utils/cargo-bin/`（测试基建，dev-dep 真消费者）

**结果**：wai/ 顶层 72→63 目录（utils/ 子 crate 20→16），累计净删约 3 万行；每轮删除后 `cargo check -p wai-app-server`（必要时 --workspace --all-targets）验证通过。

**方法论沉淀**：
- 「在闭包」≠「功能在用」——ChatGPT 三件套/feedback/login OAuth 都在闭包内但被鉴权门恒闭，功能休眠；深挖触发条件才能定性。
- 「闭包外」≠「该删」——dev-dep 不进 normal 闭包（test-binary-support 差点误判）；用户原生在建资产（evolve）更不能删。
- 外科摘除残端原则：与既有「不可达分支」行为完全等价（空返回/恒放行/协议面兜底错误），并用测试锁定。

完成时间：2026-07-31
