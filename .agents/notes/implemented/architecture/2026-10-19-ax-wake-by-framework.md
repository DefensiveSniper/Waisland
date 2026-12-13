# Agent Note: 按 UI 框架向应用要 AX 树

Status: implemented

## Problem

一部分 UI 框架出于性能不对外暴露 AX 树，要等收到「有辅助技术在场」的信号才开始构建。CU 读到的只有菜单栏和空 AXGroup，于是退回视觉。原来的唤醒只覆盖两种情况：浏览器名单，以及「已有 AXWebArea 却没有 AXLink」的兜底。实测没唤醒的 Electron 窗口里**根本没有 AXWebArea**，所以兜底对 Electron 永远不触发：QQ、VS Code、Obsidian、Claude 等一律被当成非 AX 应用。另外，旧实现对所有被唤醒的应用同时设两个属性，EUI 打到嵌了 WKWebView 的原生应用上会让它进入读屏模式，而且撤不回。

## Decision

- 按框架发信号，EUI 只发给识别出的 Chromium/CEF/Flutter：

  | 框架 | 识别（`Contents/Frameworks`） | 信号 |
  |---|---|---|
  | Electron | `Electron Framework.framework`；或有 `* Helper (Renderer).app`，且主框架二进制里有 `Electron/`（改名的 QQNT） | `AXManualAccessibility` |
  | Chromium 系（Chrome/Edge/Lark） | 有渲染进程 helper，但主框架二进制里没有 `Electron/` | `AXEnhancedUserInterface`，每次读状态都重新设一次 |
  | CEF | `Chromium Embedded Framework.framework` | EUI；运行时无效则改走启动参数 `--force-renderer-accessibility` |
  | Flutter | `FlutterMacOS.framework` | EUI |
  | 识别不出 | — | 仅当 app 元素的 `AXManualAccessibility` 可写时设 Manual |
  | 自绘（名单 `wake: none`） | — | 不发，直接走视觉 |

- 时机：每个 pid 第一次被 `get_app_state` 读到、且窗口内可交互元素 < `omniparser_min_marks`（30）时要一次。先等界面指纹离开唤醒前的状态，再按常规 settle 收尾，上限 `ax_wake_budget_ms`（默认 8000；案例应用实测 Electron 5 次里有 4 次要 2–7s）。之后的每一步照常走 diff。
- 成功判据与视觉回退共用同一个阈值：元素 ≥ 30 才算成功。所以唤醒失败等价于回退到视觉。
- 唤醒时岛的状态行显示「正在请求「X」暴露界面结构…」（cursor sink 的 `kind=status`）；状态文本附一行 note，写明前后元素数。
- CEF：
  - CU 自己拉起的 CEF 应用直接带上开关启动。
  - 应用已在运行且运行时要不出树时，用 `request_user_input` 问用户：「重启一次 / 以后都自动重启 / 不要，走视觉」。
  - 重启用 `NSRunningApplication.terminate` 优雅退出，8 秒内退不掉就放弃，绝不强杀；再用 `open -g … --args` 在后台拉起，不抢前台。
- 名单 `~/.wai/ax-wake/list.json` **只由岛写**。
  - 内核只读名单。名单里没有的应用当场做静态扫描，按 (bundle 路径, 版本) 缓存；唤醒结果追加写到 `observations.jsonl`。
  - 岛在启动时、每个 `turn/completed` 后、每次 MCP 调用时合并：先把文件改名再读，避免与内核的追加互相干扰。
  - 条目分两部分：
    - **事实**（framework/wake/verified/before/after/app_version）按 UTC 时间戳新者胜；
    - **策略**（enabled/cef_relaunch）只能由卡片选择或 `ax_wake_set` 写，自动学习不碰。
  - 版本号对不上的条目，事实作废、重新扫描，策略保留。唤醒完全没起作用（after ≤ before）且不是 CEF 的应用，记为 `wake: none`。
  - 内置种子：`app-desktop/Resources/AXWake/seed.json`。
- Waisland MCP 提供四个工具：`ax_wake_list`、`ax_wake_scan`、`ax_wake_set`、`ax_wake_verify`。内置系统 skill `ax-wake`（`wai/skills/src/assets/samples/ax-wake`）说明何时使用它们。
- 开关（`computer-flags.toml` 的 `[feature]` 段）：`web_ax_enable` 为总闸，另有 `ax_wake_runtime`、`ax_wake_cef_launch_arg`、`ax_wake_cef_relaunch`。
- 测试：`tools/cu-ax-wake-fixtures` 下有 Electron（原名 + 改名）、CEF、Flutter 四个同内容案例应用，原生对照组是 WaiMatrixTarget。用 `python3 tools/cu-action-matrix/matrix.py --suite wake` 跑，`WAI_HOME` 指向临时目录。

## Alternatives considered

- **只靠 AXWebArea / 稀疏树启发式**：唤醒前判据观察不到，对 Electron 永远不触发。
- **所有应用都设两个属性**：EUI 会污染原生应用，且撤不回。
- **往自绘应用里注入、自建暴露接口**：微信启用了 Hardened Runtime，且没有 disable-library-validation / allow-dyld，注入或加载 Qt 无障碍插件都会被拒绝，只能去签名重签，等于篡改第三方应用。已否决；「视觉合成无障碍树」另立课题。
- **内核与岛都直接写名单**：有并发写风险。沿用知识库的单写者 + 提案队列模式。
- **只用随包名单，不在本地学习**：跟不上用户自己安装的应用。

## Evidence（2026-10-19 本机实测）

| 应用 | 框架 | 结果 |
|---|---|---|
| QQ | Electron 37（QQNT.framework） | Manual 149→500：会话列表、页签、输入框都能读到 |
| Obsidian | Electron | Manual 212→1031；2s 时尚未出现，约 3s 出现 |
| 网易云音乐 | CEF | 运行时 Manual 被拒、EUI 等 5s 无效（窗口 0 个子元素）；带开关重启后 198→1660 |
| LocalSend | Flutter | EUI 225→242 |
| 微信 4.x | Qt + mmui/Skia | Qt 已激活，主窗口仍只有红绿灯和空 AXGroup；两种属性都无效 |
| 钉钉 | AppKit 为主 + Qt + WKWebView | 不需要唤醒，一读就有 432 个节点；短板是约 30 个图标按钮没有标签 |

- 窗口不在当前 Space 时 AXWindows=0，与框架无关。
- 置位不可撤销：置回 false 时 EUI 返回 -25208、Manual 返回 -25205；EUI 设置时返回 -25208 也可能已经生效。
- 来源：
  - Chromium `chrome_browser_application_mac.mm`（只认 EUI，2s 防抖）
  - Flutter `FlutterEngine.mm`（监听 `NSApplicationDidChangeAccessibilityEnhancedUserInterfaceNotification`）
  - Qt `qnsview_accessibility.mm`（被查询即 `setActive(true)`）
  - screenpipe#3884（Chromium 在 AT 断连时回放击键）
  - trycua/cua#4640（EUI 污染原生应用）
