# Agent Note: CEF 事件驱动消息泵、隐藏标签按需节流与本地日志/事件有界存储

Status: implemented

> 注：本文第 1 项（CEF 纯事件驱动消息泵与 `WasHidden` 节流）已由 [2026-12-08-cef-external-message-pump.md](./2026-12-08-cef-external-message-pump.md) 取代；第 2、3 项（`logs_2.sqlite` 与 `computer-events` 存储治理）继续有效。

## Problem

1. **CEF 空载高频唤醒与隐藏标签持续耗电**：`app-desktop/CEFBridge/WAICEF.mm` 启动后常驻 30 Hz 轮询定时器（`NSTimer`），且 `ScheduleWork` 未合批；同时全局开启 `disable-backgrounding-occluded-windows`，切走或收起到停放窗口（`ParkingWindow`）的网页标签即使没有任何自动化操作也在后台持续出帧与跑定时器。
2. **本地 SQLite 日志与动作事件无界增长**：
   - `wai/app-server/src/lib.rs` 默认将 `Level::TRACE` 全量写入 `logs_2.sqlite`，产生高频刷盘与 CPU 开销。
   - `wai/state/src/runtime/logs.rs` 仅按单分区（每线程/进程 10 MiB）限流而缺少全库总容量封顶，且从未执行 `PRAGMA incremental_vacuum` 归还已删行的空闲页。
   - `~/.wai/computer-events/<session_id>/` 持续追加写入但缺少 TTL 清理。

## Decision

1. **CEF 事件驱动合批消息泵 + 基于自动化租约的按标签 `WasHidden` 节流**：
   - `app-desktop/CEFBridge/WAICEF.mm` 移除永久 30 Hz `NSTimer`，改为单一定时器按 `OnScheduleMessagePumpWork(delayMs)` 精确合批调度（最长夹紧 1s，重入通过 `gReenterPump` 推迟到下一拍），空载时主线程零高频唤醒。
   - `WAICEFBrowser` 新增 `-setHidden:` 透传 `CefBrowserHost::WasHidden`。`BrowserSession` 维护停放状态 `isParked` 与自动化租约计数 `automationLeases`：标签停放且无自动化租约时标记隐藏以允许 Chromium 挂起渲染；标签展示或 `BrowserTools` 执行 `browser_*` 期间持有租约解除隐藏，结束后自动恢复。
2. **`logs_2.sqlite` 降噪、全局封顶与空闲页回收**：
   - `wai/app-server/src/lib.rs` 将 SQLite 日志层默认级别从 `TRACE` 降至 `WARN`（支持 `WAI_LOG_DB_LEVEL=error|warn|info|debug|trace` 按需开启排查）。
   - `wai/state/src/runtime/logs.rs` 新增 `prune_logs_to_global_cap`（全局 50 MiB 上限），并在启动维护删除过期或超额日志后执行 `PRAGMA incremental_vacuum(256)` 归还磁盘页。
3. **`computer-events` 14 天 TTL 清理**：
   - `wai/core/src/tools/handlers/computer/event_stream.rs` 新增 `prune_expired_sessions`（14 天 TTL，跳过当前活动 session 目录），每进程首次写入时通过 `OnceLock` 轻量触发一次，与 SkySight 的 14 天保留窗口对齐。

## Alternatives considered

- **直接移除 `disable-backgrounding-occluded-windows` 全局开关**：Chromium 在停放窗口不可见时会把整个窗口视为遮挡，导致 `browser_*` 自动化在收起面板后的点击与截图卡顿 5 秒。保留进程级防遮挡开关、改用单标签 `WasHidden(bool)` 配合自动化租约，既保证自动化不卡顿，又让闲置停放标签真正休眠。
- **默认开启 `Feature::LocalThreadStoreCompression` 将历史 rollout 压成 `.jsonl.zst`**：当前 Swift `SessionStore` 与 Python `evolve` 语料扫描器尚未兼容读取 `.jsonl.zst`，贸然默认开启会导致旧会话历史与自进化语料不可读。待上层读取器支持 zstd 后再启用该开关。

## Consequences

- **收益**：内置浏览器空载时主线程 30 Hz 唤醒清零、停放标签不再白烧 CPU/GPU；`logs_2.sqlite` 写入量大幅下降且磁盘体积有硬顶并可回缩；`computer-events/` 长期有界。
- **代价**：日常 `logs_2.sqlite` 仅记录 `WARN`/`ERROR`（深度排查需显式设置 `WAI_LOG_DB_LEVEL=debug` 或 `trace`）；超过 14 天的 `computer-events` 历史目录会自动清除。
- **验证**：`cargo test -p wai-state --lib runtime::logs`、`cargo test -p wai-core --lib tools::handlers::computer::event_stream`、`cargo check -p wai-app-server` 及 `swift test --filter "CodeModeSummarizerTests|DesktopSettingsTests"` 全部通过。
