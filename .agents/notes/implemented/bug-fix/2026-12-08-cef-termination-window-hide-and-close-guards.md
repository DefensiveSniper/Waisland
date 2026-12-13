# Agent Note: CEF 退出前先隐藏窗口并阻止关闭回调引发的标签竞态

Status: implemented

## Problem

开启过内置浏览器（CEF）后按 `Cmd+Q` 退出 WAI，存在两类问题：

1. **窗口滞留 2–3 秒**：`AppDelegate.finishTermination` 在 `WAICEFRuntime.isRunning == true` 时返回 `.terminateLater`，期间主窗口与灵动岛保持可见，用户需直视界面等待所有浏览器关闭及 `CefShutdown()` 完成（真实资料目录含缓存与多子进程时耗时显著）。
2. **退出期关页回调竞态与模态循环阻塞**：
   - `WAICEFRuntime.shutdownWithDeadline:` 直接关闭活跃 `WAICEFBrowser`，触发 `BrowserSession.cefBrowserDidClose` → `onSelfClose` → `RightPanelModel.webTabDidCloseItself`。多网页标签场景下，删除当前标签会把 `selectedID` 切到下一个尚未加载的恢复标签，在 `gRunning` 仍为 `YES` 期间拉起新的 `WAICEFBrowser`，干扰 `CefShutdown()` 并可能在防抖写盘时覆盖原标签存档。
   - `WAIClient::DoClose` 与 `OnBeforeClose` 的弹窗兜底使用主队列异步派发（`dispatch_async` / `dispatch_after` 到 `dispatch_get_main_queue()`）；当退出由主队列块触发时，`NSApplication.terminate:` 的嵌套模态循环不派发主队列，导致视图无法摘除并撞满 3 秒关闭上限。

## Decision

1. **退出确认后立即隐藏全部可见窗口**：
   - `AppDelegate.finishTermination` 引入 `isTerminating` 防重入，在同步落盘后先调用 `hideWindowsForTermination()` 立即 `orderOut` 所有可见窗口（含通过 `IslandWindowController.hideForTermination()` 清理 `settingsHandoffUntil` 与失焦观察者，避免收尾期间面板被重新拉起），再异步执行 `BrowserRuntime.shutdown`。
2. **冻结右侧面板与 `BrowserSession` 的退出期状态**：
   - `RightPanelModel.prepareForTermination()` 先同步调用 `saveTabs(synchronous: true)`，再置 `isTerminating = true`、取消防抖自动保存 `saver`，并对所有 `BrowserSession` 调用 `prepareForTermination()` 置 `tornDown = true`、清空 `onSelfClose`、中止在飞 CDP 请求；同时屏蔽 `webTabDidCloseItself`、`openWebLink`、`openPopup`、`onOpenInNewTab`。
   - `BrowserSession.cefBrowserDidClose` 在 `tornDown` 守卫前即清空 `self.browser`，保证退出期关闭仍正常释放引用且不触发自关回调。
3. **CEF 桥接增加退出闸门并统一走 `NSRunLoopCommonModes` 定时器**：
   - `app-desktop/CEFBridge/WAICEF.mm` 增加 `gShuttingDown` 与 `gShutdownCompletions`：进入 `shutdownWithDeadline:completion:` 后即锁定，拒绝 `startWithConfig:`、`initPopupWithDelegate:`（含 `initWithURL:`）、`OnBeforePopup`、`OnOpenURLFromTab` 新建浏览器或弹窗，并合并重复退出回调；`BrowserRuntime` 同步记录 `isShuttingDown` 阻止 `ensureStarted()`。
   - `WAIClient::DoClose` 与 `OnBeforeClose` 弹窗兜底改用 `RunLater`（注册在 `NSRunLoopCommonModes` 的 `NSTimer`），与 [2026-12-08-cef-external-message-pump.md](../architecture/2026-12-08-cef-external-message-pump.md) 的泵调度方式一致，消除主队列块触发退出时的 3 秒假死。

## Alternatives considered

- **直接跳过 `CefShutdown()` 立即 `.terminateNow`**：最强理由是进程结束最快、实现零复杂度。不采用是因为跳过优雅落盘会丢失最近写入的 cookie / 登录态与存储状态，且易残留 Chromium 子进程。
- **仅调用 `NSApp.hide(nil)` 隐藏界面**：最强理由是一行代码隐藏应用。不采用是因为灵动岛 `IslandPanel` 与部分浮层设置了 `hidesOnDeactivate = false`，无法保证随 `NSApp.hide` 立刻消失；且不清理 `IslandWindowController` 的失焦回调仍可能在手递窗口期内被重新拉前。

## Consequences

- **收益**：确认退出后界面即时消失，体感与无网页标签时一致；退出期间不再误删标签、覆写存档或在 `CefShutdown()` 前拉起新浏览器；主队列触发的退出不再因 `DoClose` 卡满 3 秒。
- **代价**：进程仍会在后台完成 `CefShutdown()` 与子进程回收（通常数十毫秒至数秒），期间不可在同一进程内重新初始化 CEF。
- **验证**：`swift test --filter "RightPanelModelTests|BrowserAddressTests"`（21 项全通过，含新增退出冻结回归用例）；独立 CEF 沙盒探针验证 `orderOut` 下 `Cmd+Q`（47.6 ms）与主队列触发 `terminate:`（53.5 ms）均完成 `OnBeforeClose`、`CefShutdown()` 且拦截关闭回调内的新建浏览器请求。
