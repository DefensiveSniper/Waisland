# 网关上下文窗口错配：context_too_large 被吞成"断流" 修复

状态：doing

## 2026-08-15 排障结论 + 两步修复

### 现象

会话 `01a00501`（gpt-5.6-sol via gateway.example.com）连续报
`⚠️ stream disconnected before completion: stream closed before response.completed`，
两个 turn 共 10 次采样全灭。

### 根因链（logs_2.sqlite + rollout 实证）

1. 会话上下文涨到 ~373K input tokens 后，网关在 SSE 流里明确回
   `{"type":"error","code":"context_too_large","message":"Your input exceeds the context window..."}` 然后关流——HTTP 层始终 200 OK，不是网络断。
2. `wai-api/src/sse/responses.rs` 的事件 match 只认 `response.failed`（嵌套 error），
   顶层 `{"type":"error"}` 落进 `_ => trace!("unhandled")` 被静默丢弃；
   流关闭后没等到 `response.completed`，合成"断流"错误，重试层按可重试处理，5/5 打满注定失败。
3. 即使接上映射，`is_context_window_error` 只认 `context_length_exceeded`，
   网关回的 `context_too_large` 也匹配不上 → `ContextWindowExceeded` 不触发 → 自动压缩救不了场。
4. 超窗的源头：models.json 里 gpt-5.6 系声明 `context_window=1,050,000`（内核可用 997,500），
   内核以为 headroom 充足永不压缩；但网关背后真实上限在 ~373K 附近。

### 修复（两步）

1. **models.json 压窗**：所有 `context_window > 373,000` 的模型（gpt-5.6 三个、claude 三个、
   gemini 三个，共 9 个）统一压到 373,000；272K 档模型保持不动（升上去会复刻同样的错配）。
   `max_context_window` 未动（只钳制 -c 覆盖，不影响默认行为）。
   注意 models.json 是 `include_str!` 编译进内核，改动必须 rebuild helper 才生效。
2. **SSE 解析补洞**（`wai/wai-api/src/sse/responses.rs`）：
   - 新增顶层 `"error"` 事件分支，`ResponsesStreamEvent` 补 `code`/`message` 字段，
     复用 `response.failed` 的错误分类逻辑（抽出 `api_error_from_sse_error` 共用）；
   - `is_context_window_error` 兼容 `context_too_large`。
   效果：该错误现在映射为 `ApiError::ContextWindowExceeded`（致命、触发自动压缩），
   不再被当断流盲重试。websocket 路径（responses_websocket.rs）走同一个
   `process_responses_event`，一并覆盖。

### 验证

- 新增回归测试 `top_level_error_event_context_too_large_is_fatal`（复刻网关真实回包），
  `cargo test -p wai-api --lib` 135/135 通过。
- models.json diff 仅 9 行（9 个模型的 context_window 值）。
- helper 已重建 release 并重打包（见下）。

完成时间：2026-08-15

## 2026-08-15 交付确认

开发者确认无问题，文档移入 done/。完成时间：2026-08-15
