# 残留无输出工具调用导致会话持续「思考中」

> 状态：done
> 立项日期：2026-09-14
> 改动日期：2026-09-14

## 终态摘要

### 现象

会话在一次中断后，每轮都停在「思考中」：重发消息、重启 Waisland 均无效；`logs_2.sqlite` 无任何 ERROR，
该线程最后一条日志停在 `models cache: no usable cache entry`，之后无采样请求。

### 根因链

1. 模型在 code mode `exec` 里重启 `wai-app-server`，而被杀的正是承载它自己的内核进程；该 `custom_tool_call`
   来不及写回 `custom_tool_call_output`，rollout 留下一条无输出的调用。
2. 每轮组装 prompt 时 `ContextManager::for_prompt → ensure_call_outputs_present` 会为缺输出的调用补 "aborted"，
   但 `CustomToolCall` / `LocalShellCall` 两个分支先走 `error_or_panic`。
3. 岛内打包的 helper 是 debug 构建，`error_or_panic` 在 `debug_assertions` 下即 `panic!`；turn 所在的 tokio 任务
   死掉，不发 `turn/completed` / `error`，岛永远等不到终态。
4. resume 重放同一份历史，所以重启后必然复现。panic 只进 stderr，日志库里看不到。

### 最终方案

| 改动 | 位置 |
|---|---|
| 缺输出的 `CustomToolCall` / `LocalShellCall` 改为 `warn!` 后照补 "aborted"，与 `FunctionCall` 一致 | `wai/core/src/context_manager/normalize.rs` |
| 两条「补缺失输出」用例去掉 release 限定，debug 下同样断言补全结果；删去对应的 debug `should_panic` 用例 | `wai/core/src/context_manager/history_tests.rs` |
| `build-app.sh` 默认 CONFIG 为 `release`（Swift 与 helper 同步），`./build-app.sh debug` 仅用于调试内核 | `build-app.sh` |

**关键取舍**

- 进程在工具返回前被杀是可恢复的正常路径，不属于内部不变量被破坏，因此不该 panic。
- 孤儿 output（有输出无调用）仍保留 `error_or_panic`：它无法由进程被杀产生，出现即说明历史构造有 bug。
- 日常包使用 release helper：debug helper 会让所有 debug 断言在真实会话中生效，任何一处都可能把会话静默卡死。

### 已损坏会话的救回方法

内核修复后无需处理（直接补 "aborted" 继续）。旧构建下救单个会话：备份 rollout，在该 `custom_tool_call` 行之后
**就地**插入一行 `{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"<id>","output":[{"type":"input_text","text":"aborted"}]}}`
（同 inode 改写，避免正在追加的内核句柄失效），再重启 Waisland。

### 排障方法（可复用）

- 独立起一个 `wai-app-server` 子进程，`thread/fork {path}` 复制会话后发 `turn/start`，**抓 stderr 找 `panicked`**；
  原 rollout 不受影响。
- 截断 / 剔除 rollout 行后分别 fork，二分定位触发条目。
- 用假 API Key 即可区分「卡在采样前」与「已到网关」（后者返回 401）。
- 探针产生的 fork 会话需从 `~/.wai/sessions`、`shell_snapshots` 与 `state_5.sqlite` 的 `threads` 表清掉。

### 遗留问题

- turn 任务 panic 时内核不向客户端上报失败，岛仍会停在「思考中」。本次触发点已消除，其他 panic 仍可能表现为同一现象。

## 过程日志

### 2026-09-14 定位

- 完成：确认会话 `01a09dc6…` 在 03:58 模型 kill 自身内核后，rollout 第 993 行 `exec` 调用无输出；之后三轮
  均停在 `list_models` 之后。
- 验证：新建会话（同一套 `-c` 与 MCP 配置）正常到达网关，排除配置 / MCP / 网关；fork 原会话复现卡死；
  仅剔除第 993 行的副本正常；stderr 捕获 `panicked at core/src/util.rs:94: Custom tool call output is missing for call id: call_0fBH4zFK…`；
  bundle 内 helper 380MB 为 debug 构建。

### 2026-09-14 修复与交付

- 完成：rollout 就地补 "aborted" 输出（备份 `~/.wai/tmp/rollout-01a09dc6.before-repair.jsonl`）；内核两处改 `warn!`
  并调整测试；`build-app.sh` 默认 release；`cargo build --release -p wai-app-server` + `./build-app.sh` 重新打包（helper 143MB）。
- 验证：修复后的 rollout 在旧 debug helper 上 fork 发轮次到达网关、无 panic；`RUST_MIN_STACK=33554432 cargo test -p wai-core --lib normalize_`
  14 通过 0 失败（debug）；用户重启 Waisland 后会话恢复正常。
