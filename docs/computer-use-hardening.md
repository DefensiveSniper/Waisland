# Computer Use 正确性与安全加固

- **状态**：doing
- **立项日期**：2026-09-14
- **改动日期**：2026-09-20

---

## 终态摘要

### 范围
对照 `ref/cc-haha` 的 macOS Computer Use 实现，结合本机 `~/.wai/computer-events`（2026-06-12 至 09-14，123 个会话、1816 个动作）与 rollout 数据：
- 第一阶段：修复内核 `computer` 工具中会静默出错、丢数据或绕过审批的 7 处问题（第 1–7 项）。
- 第二阶段：清除内核里最后一条会移动真实光标的路径，所有合成鼠标输入改为窗口定向投递；自制光标在 CU 开始时即出现（第 8–9 项）。

### 最终方案
| # | 问题 | 方案 | 主要位置 |
|---|---|---|---|
| 1 | 跨 app 下标串号：动作只看本 turn 最后一次 get_app_state 的快照，各 app 的 id 都从 0 编号 | id 改为线程级统一编号（跨 app 不撞号，视觉元素也从同一编号源预留）；动作前 `bind_target`：显式 `app` 选中本 turn 读过的对应快照，否则按 element_index 的归属切换快照；`app` 与下标归属冲突时报错 | `tree_diff.rs`、`session_store::ScopedSnapshotStore::bind`、`computer.rs::bind_target` |
| 2 | elements_json 的 `center` 是屏幕点，而 x/y 按截图像素解释 | 新增 `element_snapshot::PixelMap`（取代 `ViewMap`），`center` 输出到与 x/y 相同的坐标系；get_app_state 改为先分配 id、截图后再渲染正文 | `element_snapshot.rs`、`tree_diff::render_state` |
| 3 | 视觉兜底阈值（可标号元素 < 30）同时决定「动真光标的真实点击」，误伤备忘录、时钟、通讯录等原生 app | 视觉注入阈值保持 < 30，只负责「看」；真实点击整体移除（见第 8 项），视觉元素的点击与其他坐标点击走同一条窗口定向投递 | `computer.rs::get_app_state` |
| 4 | 物理鼠标让位永不触发：程序坞的全屏透明窗口（layer 20）排在所有窗口之前 | 命中测试跳过「非 0 层且铺满整屏」的别家窗口，自家窗口只跳穿透叠层（岛保留） | `user_yield::skip_for_pointer_hit`、`computer.rs::topmost_input_window_owner_at` |
| 5 | 不可逆审批只管 click/set_value/secondary；密码框检测在读不到焦点时放行 | press_key 纳入审批：退出/注销/锁屏/强制退出组合键、菜单项标题分类、回车会按下的焦点按钮与默认按钮；读不到焦点且窗口内有密码框时拒绝会打出字符的输入 | `sensitivity::{classify_menu_command, classify_system_combo}`、`computer.rs::{press_key_risk, hard_deny_block}` |
| 6 | 剪贴板兜底只备份纯文本（图片被抹掉），固定 90ms 后无条件覆盖 | NSPasteboard 租约：完整备份每项每种类型；⌘V 前后校验 changeCount；等文字落地后只在剪贴板仍是本次写入时恢复；无法完整备份则放弃剪贴板路径 | `clipboard.rs`、`computer.rs::do_type_via_clipboard` |
| 7 | 提示词前后矛盾 | 删除教 System Events 操作界面的段落；按 R2 写明 exec 下变更动作的调用方式；「AX 无变化 ≠ 界面无变化」写进工具描述、diff 文案与提示词 | `wai/models-manager/prompt.md`、`computer.rs` 工具描述、`tree_diff.rs` |
| 8 | 视觉兜底 app 的坐标点击经 Session tap 投递，会移动真实光标并借前台；其余 `post_to_pid` 鼠标事件窗口号为 0，被 AppKit 静默丢弃（点击、拖拽、滚动在原生 app 上都不生效） | 删除 `real_click`。点击/双击/右键/拖拽/滚动一律写入窗口号（字段 51 与 91/92）和窗口内坐标（私有 SPI `CGEventSetWindowLocation`，左上原点不翻转，按 AX 报的逻辑窗口边框计算）；按下与抬起共用事件号。后台目标先收合成激活通知（窗口有 `AXActivationPoint` 时发窗口级通知并在该点补一次按下/抬起，否则 app 级），确认 `AXFrontmost` 后再投点击；真实前台不变。合成焦点在 turn 结束、用户接管或换目标时撤销（失去键盘焦点 + 失活）；真实前台按窗口服务器的前台进程判断（`GetFrontProcess`，前台是 Electron app 时 AX 读不到），真实前台的 app 永不发失活。找不到目标窗口时拒绝并说明，不再发送必被丢弃的事件 | `targeted_input.rs`、`computer.rs::{resolve_target_window, prepare_input, release_turn_focus, do_click, do_scroll, do_drag}`、`computer.rs::release_focus_after_turn` |
| 9 | 自制光标只在第一个带坐标的变更动作时出现，读屏阶段看不到 | get_app_state 解析出目标 app 与窗口后、读树截图之前发 state（带窗口号与逻辑边框）；岛收到后把光标放在目标窗口此刻露出的位置（中心优先，再试九宫格），已停在目标上则不动；被遮住后目标重新露出时原地现身 | `computer.rs::get_app_state`、`AgentCursorOverlay.present`、`EventKitHTTPServer.handleOverlayCursor` |

### 关键取舍
- 第 1 项：元素编号在一个会话线程内持续增长，数字会比按 app 分开编号时更大。
- 第 5 项：回车只看焦点按钮与窗口默认按钮，不看输入框内容；聊天输入框里回车发送消息不在拦截范围。⌘⌫ 不列为系统组合键，访达的「移到废纸篓」由菜单项标题识别。
- 第 8 项：turn 进行期间，被点击过的后台 app 自认处于前台（窗口标题栏呈激活态，聊天类 app 可能据此标记已读），turn 结束才撤销；换来点击打开的菜单、弹层能保持到下一步动作。
- 第 8 项：目标未确认激活时仍投递点击，并在结果里提示模型用 get_app_state 核对，不直接报错。
- 第 9 项：目标窗口整个被其他窗口盖住、或在台前调度里只剩侧边缩略图时，光标不出现（画在别人的窗口上会误导）；目标露出后自动现身。

### 已否证的死路
- 「`post_to_pid` 的鼠标事件前台后台都投不进 AppKit 视图，伪焦点零收益」（2026-08-04 靶子实测）：当时事件缺窗口号与窗口内坐标，且未与合成激活组合。教训：判定平台边界前，要用会落盘的靶子把完整配方（窗口号 + 窗口内坐标 + 事件号配对 + 合成激活）逐项做单变量对照。
- 用 CGWindowList 的窗口边框算窗口内坐标：台前调度开启时，后台 app 的窗口服务器几何是侧边缩略图（实测 15,869,77×114 对应逻辑边框 1420,756,340×292），点击落到窗口外被丢弃。教训：给 app 自己用的坐标一律取 AX 逻辑几何，窗口服务器几何只描述屏幕上看得见的样子。

### 遗留
- 真机验证（重打包后）：多 app 交替操作、微信/QQ 点击（确认不动真实光标且生效）、让位、回车删除对话框、剪贴板含图片时的粘贴兜底、CU 开始即出现光标。
- 键盘路径不再把目标置前：未命中菜单项的 ⌘ 组合与 ⌘V 粘贴只在目标本就是用户前台时送达，否则如实回报未送达；⌘V/⌘A 在真实 app 上改用合成焦点尚未验证。
- 未纳入本轮：像素级生效证据、AX 调用超时、元素 id 列表插入后错位等（见对照分析的 P1/P2）。

---

## 过程日志

### 2026-09-14
- 完成：7 项代码与提示词修改（见终态摘要表）。
- 验证：
  - 只读探针确认程序坞全屏窗口（1800×1169，layer 20）在任意屏幕点都排在最前。
  - rollout 统计：微信可索引元素 4–8、QQ 4–5，时钟 16–30、通讯录 35–93、备忘录 121–137，据此定真实点击阈值 8。
  - 单元测试与编译结果见下一条日志。

### 2026-09-14（验证）
- 完成：`bind_target` 的判定下沉为 `ScopedSnapshotStore::bind`（纯逻辑，可单测）；新增注释按两行上限精简；新增代码按 rustfmt 格式化（未改动既有格式问题）。
- 验证：
  - `cargo check -p wai-core --lib` 通过，无新增告警。
  - 主树 `wai-core` 测试目标当前因工作区内其他进行中的改动无法编译（报错集中在 `config_tests.rs`、`client_tests.rs`、`tasks/mod_tests.rs`，computer 模块零报错），单测改在临时 crate 中以 `#[path]` 引用改动文件离线运行：37 项全部通过，覆盖线程级 id、坐标映射、快照绑定、让位窗口过滤、菜单命令与组合键分类、按键辅助函数，以及用独立命名 NSPasteboard 的剪贴板租约往返。
  - 未验证：依赖 AX/窗口服务器的端到端行为需重打包 helper 后真机确认（见终态摘要「遗留」）。

### 2026-09-15
- 完成：第 8、9 项（真实光标路径清除、窗口定向鼠标输入与合成焦点、CU 开始即出现光标）；新增 `targeted_input.rs`、`appkit.rs`（剪贴板与合成焦点共用的 AppKit 按需加载）。
- 验证：
  - 靶子 app（逐条落盘收到的事件）单变量对照，目标在后台：现行 `post_to_pid` 与「只写窗口号」都收不到；「窗口号 + 窗口内坐标 + 合成激活」收到，缺窗口内坐标则收不到。双击、右键、拖拽、滚动（滚动无需激活）均送达；前台 app 始终不变，被遮住的目标窗口层级不变，撤销通知后目标退出激活。
  - 20 次后台点击期间真实光标位置与硬件移动计数均无变化（投递到进程的事件不经过 HID）。
  - 真实前台切到别的 app 时，被合成激活的目标会收到失活通知，之后的点击被吞掉；重新激活后恢复（只发键盘焦点归还无效）。内核每次点击前重读 `AXFrontmost`，覆盖此情形。
  - 端到端（假网关回放 + 编译后的内核二进制 + 后台靶子 app，零 token）：get_app_state → 双击 → 右键。首轮暴露台前调度下 CGWindowList 边框为缩略图几何导致坐标错位，改用 AX 逻辑边框后连续 9 轮通过：光标 state 事件在 get_app_state 返回前带窗口号与逻辑边框到达；双击 cc=1/cc=2 与右键送达；用户前台不被抢；turn 结束后目标收到失活通知。该流程沉淀为 `tools/cu-background-click-bench/`（运行后自动清理本次会话的 CU 日志）。
  - 用户接管模拟：turn 结束前把靶子切成真实前台，turn 结束后内核未向它发失活，直到前台还给原 app 才出现真实失活。
  - `cargo test -p wai-core --lib tools::handlers::computer` 通过；`swift build --product Waisland` 通过。
  - 未验证：岛上光标的实际显示效果、微信/QQ 等真实 app 上的点击，需重打包后真机确认。

### 2026-09-20
- 完成：删除前台借用（`with_foreground_borrow` 与两个环境变量开关、三个调用点）；`set_app_frontmost` 只保留给前台守卫，用于把前台还给用户。详见 `docs/done/jev-cu-integration.md` 的「执行层铁律」。
- 验证：动作矩阵（`tools/cu-action-matrix`）靶子后台启动，两个调用面各 31 项全部通过，真实光标与用户前台全程不变。
