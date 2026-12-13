# session-mining — agent 健康周期报告

把三个常开证据源蒸馏成「agent 可优化点」报告（只读，不写任何生产数据）：

| 源 | 提供 |
|---|---|
| `~/.wai/sessions/**/rollout-*.jsonl` | 轮次边界、工具调用成败/延迟、token/请求数、重试风暴指纹、中断、压缩、按模型归因（turn_context） |
| `~/.wai/logs_2.sqlite` | 内核 ERROR/WARN 按 thread_id（=会话 id）交叉归因 |
| `~/.wai/computer-events/<sid>/` | CU 动作成败、冗余读屏（连续 state.read≥3） |

与 `tools/eval/score.py` 的分工：score.py 答「调度走没走对路」（快路 vs 慢路、按 App）；
本工具答「agent 运行健康不健康」。response_item 解析复用 score.py 共享层。

## 用法

```bash
./mine.py                                    # 近 14 天，终端报告
./mine.py --days 30 --top 15
./mine.py --md docs/session-mining/$(date +%F).md   # 周期沉淀（协议：报告落 docs/session-mining/）
```

## 工作协议

1. 周期跑（建议每周），`--md` 落 `docs/session-mining/YYYY-MM-DD.md`；
2. 机器报告下面人工追加「📌 钻取发现」段——确认过的病灶 + 修复方向；
3. 发现→立项修复→下一期用同一报告对比前后（eval 的 baseline 精神）。

## 关键指纹定义

- **重试风暴**：同一轮内连续 ≥3 条 `token_count` 的 `last_token_usage` 完全相同且中间无
  response_item（x666 流断排障实证的特征；≥3 是为了排除正常收尾后的同用量 tail 补发）。
- **空手完成**：`task_complete` 且 `last_agent_message` 为空——用户什么都没收到。
- **上下文压力**：单次请求 `last_token_usage` 的 input+output 峰值 / `model_context_window`
  （不能用 total_token_usage，那是会话累计、天然超窗）。
