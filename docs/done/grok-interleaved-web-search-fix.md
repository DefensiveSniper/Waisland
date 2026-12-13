# Grok 交错 Web Search 流修复

## 问题

Grok 可能先创建空的 assistant message，再并行插入多个 hosted Web Search item，搜索完成后继续向原 message 发送文本 delta。旧状态机只保存一个 `active_item`，搜索 item 会覆盖并清除 message，后续文本因此触发 `OutputTextDelta without active item`；debug 构建会 panic，前端收不到 `turn/completed`，持续显示“联网搜索”。

## 修复不变量

- 所有文本与推理 delta 必须携带上游 `item_id`。
- 已开始的流式 item 按 `item_id` 独立保存，允许 message、reasoning 和 hosted tool 交错存在。
- `output_item.done` 只能完成相同 ID 的 item，不能清除其他活动 item。
- delta 引用未知 ID 或条目缺少 ID 时返回结构化流错误，不允许 panic 后遗留僵死 turn。

Responses、Anthropic 和 Gemini 适配器统一遵守同一事件契约；非 Responses 协议由适配器生成稳定 item ID。

## 回归场景

核心集成测试覆盖以下顺序：

```text
message added
web search A added
web search B added
web search A done
web search B done
message text delta
message done
response completed
```

验证搜索分别完成、文本 delta 仍归属原 message，并最终产生 `TurnComplete`。

## 验证

- `cargo test -p wai-api --lib sse::`
- `cargo test -p wai-core --test all suite::items::`
- `cargo test -p wai-core --test all suite::pending_input::`
- `cargo check -p wai-memories-write`
- `cargo build -p wai-app-server`
- `./build-app.sh debug`
