# Agent Note: CEF 外部消息泵对齐官方单定时器 33 ms 兜底实现

Status: implemented

## Problem

在 [2026-12-07-cef-event-pump-and-bounded-local-storage.md](./2026-12-07-cef-event-pump-and-bounded-local-storage.md) 中，内置浏览器的 CEF 桥接移除了 30 Hz 兜底定时器、改为纯 `OnScheduleMessagePumpWork` 事件驱动，并为停放标签新增了 `WasHidden` 节流。该方案在实际运行中暴露出两个根因性缺陷：

1. **纯事件驱动会导致 CEF 外部消息泵永久死锁**：CEF 开启 `external_message_pump = true` 后使用 `MessagePumpExternal`，单次 `CefDoMessageLoopWork()` 的时间片硬上限为 `10 ms`（`max_time_slice_ = 0.01f`）。当浏览器创建、子进程拉起或页面加载超过 `10 ms` 且仍有待处理立即任务时，`MessagePumpExternal::Run()` 直接 `break` 返回而不回调 `OnScheduleMessagePumpWork`，同时 Chromium 的 `WorkDeduplicator` 状态停留在 `State::kDoWorkPending`。此后任何新任务（如 `CreateBrowser`、`LoadURL`、Mojo IPC）触发 `OnWorkRequested()` 时，因状态不等于 `State::kIdle` 均被去重抑制，`OnScheduleMessagePumpWork` 不再回调，内置浏览器完全无法打开任何网页；超过 `10 ms` 的延迟任务同样不会触发调度。
2. **有窗口 Alloy 模式下 `WasHidden` 为空操作**：`WAICEFBrowser` 采用 `SetAsChild` 有窗口嵌入（`windowless_rendering_enabled = false`）。CEF 仅在无窗口离屏渲染（OSR）下支持 `CefBrowserHost::WasHidden`，有窗口模式下 `AlloyBrowserHostImpl::WasHidden` 直接命中 `DCHECK(false)` 并提前返回，不能实际挂起渲染。

## Decision

本决策取代 [2026-12-07-cef-event-pump-and-bounded-local-storage.md](./2026-12-07-cef-event-pump-and-bounded-local-storage.md) 中的第 1 项（CEF 消息泵与 `WasHidden` 节流）；该文档的第 2、3 项（`logs_2.sqlite` 容量与级别约束、`computer-events` 14 天 TTL 清理）继续有效。

1. **对齐 CEF 官方 `MainMessageLoopExternalPumpMac` 实现**（`app-desktop/CEFBridge/WAICEF.mm`）：
   - 全程维护单一单次 `NSTimer`（`gPumpTimer`，注册在 `NSRunLoopCommonModes`），收到新的 `OnScheduleMessagePumpWork(delayMs)` 时通过 `WAICEFPumpHandler` 以 `performSelector:onThread:NSThread.mainThread:... modes:@[NSRunLoopCommonModes]` 异步切回主线程（避免在自绘菜单/模态循环阻塞主队列时丢调度），先取消旧定时器再调度。
   - `delayMs <= 0` 立即执行 `DoWork()`；`delayMs > 0` 夹紧至 `kPumpMaxTimerDelayMs = 1000 / 30`（33 ms）后重设单次定时器。
   - 嵌套调用触发重入时由 `PerformPumpWork()` 记录 `gPumpReentrancyDetected = YES`，外层 `CefDoMessageLoopWork()` 返回后立即异步补派 `ScheduleWork(0)`；未发生重入且当前无挂起定时器时，无条件补派 `kPumpTimerDelayPlaceholder` 挂上 33 ms 兜底定时器（若期间已有更早调度先到达则忽略占位调度）。
   - 关闭流程在调用 `CefShutdown()` 之前先将 `gRunning = NO` 并销毁 `gPumpTimer`，防止退出途中或退出后再次进入 `CefDoMessageLoopWork()`。
2. **移除有窗口模式下无效的 `WasHidden` 封装与租约状态**：
   - 删除 `WAICEFBrowser.setHidden:`、`BrowserSession` 的 `isParked` / `automationLeases` / `didShow` / `beginAutomation` / `endAutomation` 及 `BrowserTools` 中的租约调用。

## Alternatives considered

- **恢复原版双通道（永久 30 Hz 重复 `NSTimer` + 每次 `dispatch_after`）**：最强理由是实现最短、不会死锁。不采用是因为 `dispatch_after` 无法取消旧调度，活跃浏览时会与周期定时器叠加触发冗余的 `CefDoMessageLoopWork()`，且重入时直接丢弃回调会导致白等最多 33 ms。
- **在官方单定时器基础上增加「全停放/无网页标签时放宽兜底至 250–500 ms」**：最强理由是既不会死锁，又可将空载唤醒频率降一个数量级。不采用是因为需要维护 Swift 与 `CEFBridge` 间的活跃状态联动，且停放标签在后台播音频、下载或处理回调时一旦命中 10 ms 截断会引入百毫秒级偶发延迟；同时 WAI 采用懒启动 CEF，从未打开网页标签前本身零唤醒。
- **将内置浏览器切换为 CEF 无窗口离屏渲染（OSR）以启用 `WasHidden`**：最强理由是能让停放标签真正挂起渲染。不采用是因为 OSR 需自行承接输入法、滚轮、Retina 合成与硬件视频呈现，复杂度远高于收益。

## Consequences

- **收益**：彻底消除 CEF 外部消息泵死锁、延迟任务丢失与重入过期定时器卡死问题；相比最初的双通道轮询，活跃期调度严格合批且重入立即续泵，同时清除了有窗口模式下无效的 `WasHidden` 链路与 Debug 断言风险。
- **代价**：同一进程内一旦懒启动过 CEF，即便后续收起面板或关闭全部网页标签，主线程仍会维持 30 Hz（33 ms）的单次兜底唤醒直至应用退出。
- **验证**：`swift build -c debug`、`swift test --filter "Browser|RightPanel"`（22 项全通过），以及独立 CEF 沙盒端到端冒烟测试（对照复现旧实现首屏超时，新实现完整通过 `didCreate`、`data:` / `file://` / 本地 `http://` 页面加载、`didClose` 与 `CefShutdown`）。
