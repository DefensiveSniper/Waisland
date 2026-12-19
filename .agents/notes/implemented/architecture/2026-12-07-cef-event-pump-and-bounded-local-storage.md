# 本地日志容量与操作事件保留期限

Status: implemented

## Problem

SQLite 日志与操作事件持续增长，单线程限额无法约束整个日志库。

## Decision

1. **`logs_2.sqlite` 降噪、全局封顶与空闲页回收**：
   - `wai/app-server/src/lib.rs` 将 SQLite 日志层默认级别从 `TRACE` 降至 `WARN`（支持 `WAI_LOG_DB_LEVEL=error|warn|info|debug|trace` 按需开启排查）。
   - `wai/state/src/runtime/logs.rs` 新增 `prune_logs_to_global_cap`（全局 50 MiB 上限），并在启动维护删除过期或超额日志后执行 `PRAGMA incremental_vacuum(256)` 归还磁盘页。
2. **`computer-events` 14 天 TTL 清理**：
   - `wai/core/src/tools/handlers/computer/event_stream.rs` 新增 `prune_expired_sessions`（14 天 TTL，跳过当前活动 session 目录），每进程首次写入时通过 `OnceLock` 轻量触发一次，与 SkySight 的 14 天保留窗口对齐。

## Alternatives considered

- **默认开启 `Feature::LocalThreadStoreCompression` 将历史 rollout 压成 `.jsonl.zst`**：当前 Swift `SessionStore` 与 Python `evolve` 语料扫描器尚未兼容读取 `.jsonl.zst`，贸然默认开启会导致旧会话历史与自进化语料不可读。待上层读取器支持 zstd 后再启用该开关。

## Consequences

- **代价**：日常 `logs_2.sqlite` 仅记录 `WARN`/`ERROR`（深度排查需显式设置 `WAI_LOG_DB_LEVEL=debug` 或 `trace`）；超过 14 天的 `computer-events` 历史目录会自动清除。
