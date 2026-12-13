# Agent Note: 内置浏览器弹窗与新标签原位收编进右侧标签栏

Status: implemented

## Problem

内置浏览器的 `WAIClient::OnBeforePopup` 原来直接取消新窗口创建，并把 `target_url` 强行加载回当前标签的主框架。这会导致三个问题：点击 `<a target="_blank">` 或 `window.open(...)` 时冲掉原标签的状态和滚动位置；第三方 OAuth 登录弹窗因 `window.opener` 为空且父页面被跳走而无法通过 `postMessage` 回传凭证并自关；`about:blank` 动态脚本写入弹窗或 `POST target="_blank"` 请求因 `target_url` 为空或方法退化为 `GET` 而失效。

## Decision

由 `CEFBridge`、`RightPanelModel` 与 `BrowserTools` 协同，在 `OnBeforePopup` 中将允许的弹窗与新标签作为真实子浏览器挂载进右侧面板的新网页标签，保持在主窗口单面板内统一展示并可由 WAI 读写：

- **CEF 原生挂载与生命周期接管**：`WAICEFBrowser` 提供 `initPopupWithDelegate:` 创建挂载于 `ParkingWindow` 的空壳视图与 `WAIClient`（不主动调 `CefBrowserHost::CreateBrowser`）。`WAIClient::OnBeforePopup` 在放行前拦截非法协议与 `!user_gesture` 自动广告弹窗，`CEF_WOD_CURRENT_TAB` 原地跳转，其余合法请求通过 `cefBrowser(_:createPopupWithURL:inBackground:)` 取回空壳后设置 `windowInfo.SetAsChild(...)` 与 `CEF_RUNTIME_STYLE_ALLOY` 并返回 `false`；同时在 `OnBeforePopupAborted` 与父浏览器 `OnBeforeClose` 中清理未完成创建的悬空容器，避免泄漏。
- **右侧面板标签与自关焦点回退**：`RightPanelTab` 增加仅内存态的 `openerID`（不落盘），将 `isBlankPage` 收窄为 `kind == .web(Self.blankPage) && openerID == nil` 防止 `about:blank` 弹窗被空白新标签页复用或从 `@` 引用菜单漏出。新标签插在来源标签右侧；`CEF_WOD_NEW_BACKGROUND_TAB` 保持原选中项，其余 disposition 仅在用户当前正看着来源标签时切过去；子页调用 `window.close()` 触发 `cefBrowserDidClose` 时自动关闭对应标签，并在原选中该子页时切回 `openerID`。链接右键菜单同步补上「在新标签页打开」。
- **WAI 驱动不抢焦点并跟进新标签**：`RightPanelModel.agentActingTabID` 标记正在执行 `browser_click` / `browser_press` 的标签，其触发的新标签继承 `openedByWAI = true` 且不抢用户当前焦点、不展开收起的面板；`BrowserTools.actAndReport` 在动作稳定后自动发现新开标签并等待其加载完成，直接返回新标签号与快照（若弹窗在加载过程中已完成并自关，则返回提示并回到原标签快照）。

## Alternatives considered

- **在 `OnBeforePopup` 里仅提取 `target_url` 调 `RightPanelModel.open(.web(url))` 并继续返回 `true`**：改动最少、无需处理 `OnBeforePopupAborted` 和子视图挂载，但 `window.open` 返回 `null`、`window.opener` 与 `postMessage` 断裂，`about:blank` 脚本写入弹窗与 `POST target="_blank"` 也无法保留。
- **将 `CEF_WOD_NEW_POPUP` 单独以页内浮层卡片盖在当前网页上方**：视觉上贴近桌面浏览器的小窗登录体验，但会在右侧窄面板内叠出双层滚动与输入焦点状态，且需要为 `BrowserTools`、`@` 标签引用和右键菜单单独适配浮层实例；统一收进标签栏使人类与 WAI 共用同一套标签编号与状态模型。

## Consequences

- `<a target="_blank">`、`window.open`、`POST target="_blank"` 与第三方授权弹窗均在右侧面板保留原标签并打开独立子标签，授权完成后调用 `window.close()` 自动关闭并切回原标签；缺点是 `popupFeatures` 指定的宽高不再弹窗生效，统一使用右侧面板宽度排版。
- `BrowserDriver` 的 CDP 通道与 `PageReply` 选区监听随 `WAICEFBrowser` 独立实例自然生效，WAI 在 `browser_click` 触发新标签后无需额外调 `browser_tabs` 查找新标签号。
- 验证：`swift test --filter RightPanelModelTests`、`swift build`、`cargo check --manifest-path wai/Cargo.toml -p wai-core`、`WAI_HARNESS_POPUP=1` 实跑 `WAIHarness`（覆盖无手势拦截、`target="_blank"` 与 `window.opener.postMessage` + `window.close()`），以及 `.agents/skills/write-notes-like-deepseek/scripts/verify-agent-note-{tree,format}.ts`。
