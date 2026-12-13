# Computer Use 加固与 Jev 评估

- **状态**：done（Jev 集成已于 2026-10-08 按用户裁决整体移除；文档保留 CU 侧结论与 Jev 评估记录）
- **立项日期**：2026-09-20
- **改动日期**：2026-10-08

---

## 终态摘要

### 终态
Jev 集成已整体移除：内核的 `pick` 动作与 Jev 客户端、岛侧「Jev 快速落点」设置区块与 `WAI_JEV_*` 下发、`tools/jev-shadow` 探针与计算器闭环、动作矩阵的 `--trace` 输出，全部删除。保留的是这段期间落地的 CU 加固：统一返回契约、17 个动作的动作面、动作矩阵测试工具、快照内坐标命中、缩略图截图判定、滚动位置证据、执行层铁律。

### Jev 评估记录（已移除，留作判断依据）
Jev 是 TypeSafe 的 System One 判读模型（文本状态 + 带类型的问题 → 受约束答案 + 校准概率）。接入前后的实测结论：
- 延迟：热连接 p50 约 0.5s，冷连接约 3.3s，网络往返主导；相对大模型一轮约 15s 是数量级差距。
- 落点（意图 → 元素号）可靠：计算器 42/42、端到端 6 道算式全过，置信度与正确性一致。
- 序列跟踪不可靠：让 Jev 自定下一步时，正确答案的置信度也常在 0.3–0.7，无法当闸门；计划必须留给大模型或代码。
- 完成判定只能半交：失误全在「该确认没确认」一侧（零误确认），根因是契约缺证据、字面包含、预期写得含糊，不是提示词能救。
- 按字面读状态：同一事物两种写法会整体跑偏。
- 隐私代价：被操作窗口的控件文字要发给第三方，这也是该功能默认关的原因。

### 执行层铁律
- **永不移动用户的真实光标**（移走再移回也不行）；CU 只有自己的虚拟光标。
- **永不把目标 app 置前。** 合成输入只投给目标进程；目标 app 自己跳到前台时，前台守卫把前台还给用户。
- 只有目标在前台才收得到的输入（未命中菜单项的 ⌘ 组合、剪贴板粘贴）在后台不强求，如实回报未送达。
- 测试工具同样遵守：靶子后台启动，不激活任何 app。

### 统一返回契约（已实现）

所有变更类动作（click / type_text / press_key / scroll / drag / set_value / select_text / perform_secondary_action / select_menu / window）执行前后各取一次轻量 AX 观察，产出同一份 `Outcome`：

```json
{ "ok": true, "action": "click", "result": "<与直调文本同源>",
  "effect": "changed | unchanged | unobserved",
  "changes": [{ "kind": "focus | focus_value | target_value | scroll_position | window_title | structure", "to": "…" }],
  "path": "ax_press | ax_select | ax_focus | ax_open | ax_value | ax_menu_item | ax_confirm_cancel | ax_scroll | ax_action | ax_selection | ax_window | window_event | pid_key_event | clipboard_paste" }
```

- 直调面渲染成文本（click/press_key 的措辞与此前一致），code mode 面拿到上面的 JSON，事件流 `events.jsonl` 每条动作新增 `effect` 与 `path` 字段。
- `unchanged` 的含义是 **AX 层未观察到变化**，像素级与异步变化不在观察范围；`unobserved` 表示目标进程未知、无从判断。
- 观察项：焦点元素（角色/标签/值）、key window 标题与结构指纹、动作目标元素自身的值（数值与布尔值转文本，覆盖勾选框与滑杆）、滚动动作所在滚动区的滚动条位置。
- 失败不进契约：动作失败在 exec 里是 promise reject，在直调面是错误文本，与此前一致。

### 动作面覆盖核查
动作面现为 17 个动作。靶子处于后台、真实光标与用户前台全程不变的条件下，直调面与 exec 面各 31 个用例**全部可被模型调用，且地面真值确认全部抵达 app**。悬停与触控板手势在执行层铁律下没有可行的投递途径，列为不支持。详见「动作面覆盖」一节。

### 关键取舍
- 拍到缩略图时不把图发给模型：一张 96 像素的图读不出内容，却会让模型照着它估坐标。判据是像素宽不到窗口逻辑宽的一半。此时坐标参数按屏幕点解释，与 `elements` 里的 `center` 同系。
- 坐标动作的命中测试查本 turn 的快照（取包含该点的最小元素，并核对它此刻仍盖着该点），不问 app：后台窗口视觉上不在逻辑位置，app 的实时命中会指到别处，进而让 AXPress 按错元素。实时命中只在目标是用户真实前台时兜底。
- 无变化提示分两档：click / press_key 无变化时明确叫停重复；scroll、drag 等的变化常在 AX 之外，只陈述事实，不劝阻重试。
- 执行路径用线程本地记录（与 `timing` 同构），执行函数签名不变，每个成功分支只加一行。
- 动作后的观察是即时的，不等 settle；异步生效的动作会先报 `unchanged`，由随后的 `get_app_state` diff 补证。
- 悬停不做成动作：投得出事件却驱动不了悬停态，留一个无效动作只会误导模型。

### 已否证的死路
- 给台前调度侧边条里的窗口拍全尺寸截图：SCK 按窗口过滤（显式指定逻辑尺寸）、私有的 `CGSHWCaptureWindowList`、`screencapture -l` 三条途径拿到的都是约 96×210 的缩略图（SCK 那张还带透视变形）。窗口服务器手里只有缩略图。教训：捕获接口读的是窗口服务器的呈现，不是 app 的后备缓冲；被遮挡的窗口拍得到，被缩放的拍不到。
- 「SCK 窗口过滤会 SIGABRT」的成因是进程没初始化 CoreGraphics 服务连接（断言 `CGS_REQUIRE_INIT`），先调一次 `CGMainDisplayID()` 即不崩。窗口过滤在这里没有收益，未启用。
- 「真实点击」（Session 级投递，先移真光标再移回）与「借前台」（临时把目标置前再发事件）：违反执行层铁律，代码已删除。教训：送达率不能拿用户的光标与前台去换，送不到就如实回报。
- 把 `AXFocused` 当作通用的「点击」：自绘视图也可聚焦，聚焦成功被报成点击成功而 app 一个鼠标事件都没收到。现仅限文本输入角色。

### 遗留
- 台前调度侧边条里的后台窗口没有可读截图：读屏如实回报「无截图，按元素号操作」，`zoom` 与视觉兜底此时不可用。无 AX 的自绘 app 落进侧边条时既无树也无图，只能等它回到舞台。
- 坐标落在快照未索引的位置且目标在后台时，识别不出点到的元素：点击按精确坐标投递，审批判定此时放行。未改成从严，是因为无 AX、无文字的图标区在自绘 app 里很常见，逐次弹审批卡不可用。
- 像素级生效证据（自绘区域）：自绘区点击在契约里常是 `unchanged`，而地面真值显示已送达。
- 决策记录的归属：仓库规则现以 `.agents/notes/` 记录工程决策，本文档仍在 `docs/` 下。

---

## 动作面覆盖

测法：`tools/cu-action-matrix`——假网关逐轮回放工具调用（直调面每动作一轮；exec 面同一批动作写成一个程序），靶子 app 把真实收到的输入落盘作为地面真值。靶子用 `open -g` 后台启动，全程不激活任何 app。下表为 2026-09-20 的结果，两面一致，31 项全部通过。

| 动作 | 用例 | app 收到 | 执行路径 |
|---|---|---|---|
| click | AXPress 按钮 / 勾选框 | ✅ | `ax_press` |
| click | 自绘区：单击、双击、三击、右键、中键、坐标 | ✅ 落点与元素中心一致 | `window_event` |
| click | ⌘ 修饰键 | ✅ 事件带 cmd | `window_event` |
| click | 长按 600ms | ✅ 按住时长 ≥500ms | `window_event` |
| set_value | 输入框 / 滑杆（数值型） | ✅ | `ax_value` |
| select_text | 输入框内选中 | ✅ | `ax_selection` |
| type_text | 聚焦输入框后键入 | ✅ | `ax_value` |
| press_key | 回车 / 裸字母键 / ⌘⇧P | ✅ | `ax_confirm_cancel` / `pid_key_event` / `ax_menu_item` |
| scroll | 滚动区内的内容元素 | ✅ | `window_event`（落在所属滚动区中心） |
| scroll | 坐标 | ✅ | `window_event` |
| drag | 坐标 / 元素起点 + ⇧ | ✅ 事件带 shift | `window_event` |
| perform_secondary_action | 滑杆 AXIncrement | ✅ | `ax_action` |
| select_menu | 无快捷键的菜单项 | ✅ | `ax_menu_item` |
| window | resize / move | ✅ | `ax_window` |
| wait / find_elements / inspect_element / zoom / list_apps / batch | 观察与组合 | 不适用 | — |

矩阵查出并已修复的缺陷：
- 数值型 AXValue（滑杆、步进器、勾选框）按字符串写入被拒，`set_value` 报错。
- 点击不可按的自绘元素时只聚焦了它就回报成功，app 没收到鼠标事件。
- 按元素滚动：AX 滚动动作的返回码没检查，失败也报成功；回落的滚轮事件落在内容元素自身的中心，长文档的中心在可视区之外。

契约与地面真值的对应：自绘区点击、滚轮、拖拽这类动作在契约里常是 `effect=unchanged`，而地面真值显示已送达——`effect` 只回答「AX 层变没变」，「是否达成预期」需要调用方给出预期再对照 `changes`，或像素级证据。

**动作面的边界**

| 操作 | 结论 |
|---|---|
| 悬停 | 不支持。窗口定向的 MouseMoved 已随点击投递，靶子的 NSTrackingArea 收不到进入与移动事件；悬停态由窗口服务器的真实光标驱动，而真实光标不可动。悬停才出现的控件走 AX 动作或 `perform_secondary_action` |
| 触控板手势（捏合、旋转、三指轻扫） | 不支持。没有进程级投递的途径 |
| 关闭窗口 | 不单列动作。走 `press_key` 的 ⌘W 或 `select_menu`，两者都经菜单项标题的审批判定 |
| 只有目标在前台才收得到的输入（未命中菜单项的 ⌘ 组合、⌘V） | 后台不强求，如实回报；优先用 `select_menu` 直达菜单项 |

---

## 过程日志

### 2026-09-20
- 完成：调研 Jev 与社区 CU 用法（Cua jev-use、browser-use jev-ultrafast、awlevin/typesafe-computer-use、jev-shield）；勘察 `computer` 工具链路；确定三角色协作管线与三个调用面的边界。
- 完成：统一返回契约——新增 `computer/outcome.rs`，`dispatch_action` 对全部变更类动作统一做前后观察，`ActionResult::Done` 贯通直调文本、code-mode JSON、batch 与事件流。
- 验证：`cargo check -p wai-core --lib` 通过，无新增告警；`outcome` 单测 6 项通过。

### 2026-09-20（动作矩阵）
- 完成：新增 `tools/cu-action-matrix`（靶子 app + 假网关回放 + 地面真值核对），直调面与 exec 面各 24 个用例。
- 完成：据矩阵修两处缺陷——`ax_activate` 的 `AXFocused` 分支仅限文本输入角色；`ax_set_value` 对数值型 AXValue 按 CFNumber 写入，回读统一走 `copy_value_text`。
- 验证：两面各 24 项，未通过 3 项（滚轮、拖拽未抵达；AX 翻页未测）；exec 面每个变更类动作都带回 `effect` / `path`；结果见「动作面覆盖」。

### 2026-09-20（执行层铁律）
- 完成：按用户裁决删除 `real_click` / `use_real_click`、`with_foreground_borrow` 及其开关与快照字段；`press_key`、`type_text`、`click` 不再把目标置前，送不到的输入如实回报；保留前台守卫（只把前台还给用户）。同步 `docs/Architecture/overall.md`、两份 README。动作矩阵改为 `open -g` 后台启动靶子、不激活任何 app。
- 验证：`cargo check -p wai-core --lib` 与 `cargo build -p wai-app-server` 通过；全仓无 Session/HID 级投递与置前调用残留。铁律落地后动作矩阵尚未重跑。
- ❌已否证：真实点击、借前台、`AXFocused` 通用点击，结论见终态摘要。

### 2026-09-20（新基底与动作面补全）
- 完成：rebase 到含窗口定向投递的 main；清掉合入的前台借用残留。
- 完成：`click` 增 `modifiers` 与 `hold_ms`；`drag` 增元素端点、`modifiers`、`hold_ms`；新增 `select_menu`（按标题路径直达菜单项，经菜单项标题的审批判定）、`window`（移动、缩放、最小化、还原、缩放按钮、进出全屏）、`wait`；按元素滚动沿祖先链找可滚元素，失败回落到所属滚动区中心的滚轮事件。同步工具 schema、code-first 宣告文案与系统提示词。
- 验证：动作矩阵两面各 31 项全部通过，靶子全程在后台；`cargo check -p wai-core --lib` 无新增告警。
- 发现：后台窗口的截图不可用、后台坐标 AX 命中测试不准，已列入遗留；悬停在执行层铁律下不可行，结论见「动作面的边界」。

### 2026-09-20（坐标命中）
- 完成：快照为每个元素记录边框（含视觉兜底元素）；新增纯几何命中 `element_snapshot::hit_test`；`hit_element` 取代六处实时命中调用（点击的 AX-first 与吸附、双击 AXOpen、滚轮与拖拽的窗口归属、光标叠层、坐标点击的审批判定）。
- 验证：单测 103 项通过；动作矩阵 exec 面 32 项全过，后台坐标点击的回执正确报出命中元素，坐标落在按钮上时走 `ax_press` 且按钮回调触发。

### 2026-09-20（后台截图）
- 完成：独立探针对三条捕获途径做对照（靶子后台、处于台前调度侧边条）；读屏增加缩略图判定，命中时走既有的无截图回复；动作矩阵适配无截图读屏（坐标用屏幕点，`zoom` 记为前提不满足）。
- 验证：单测 105 项通过；动作矩阵 exec 面 32 项无失败，无截图状态下坐标点击、滚轮、拖拽全部抵达靶子。
- ❌已否证：侧边条窗口的全尺寸截图、SCK 窗口过滤崩溃的旧归因，结论见终态摘要。

### 2026-09-20（Jev 影子探针）
- 完成：新增 `tools/jev-shadow`；动作矩阵增加 `--trace`（元素表 + 每步契约返回 + 地面真值）并给 10 个用例标注意图、目标与预期。
- 验证：官方端点返回 `jev-1.13.0`；延迟、选目标 11/11、判完成二值 6/10 与三态 7/10，无一例误确认；结论见终态摘要。

### 2026-09-20（计算器闭环）
- 完成：新增 `tools/jev-shadow/calc_loop.py`，假网关逐轮把计算器的按钮表交给 Jev 选键，内核真实执行，代码核对显示值；`ground` 与 `auto` 两种出题方式。
- 验证：`ground` 6/6、落点 42/42；`auto` 三轮 17/18。脚本初版在 `auto` 模式下有三处设计问题（固定步数、历史用中文标签、结果行校验过松），修正后的两轮为 6/6 与 6/6；结论见终态摘要。

### 2026-09-21
- 完成：生效证据加入滚动条位置（`scroll_position`）；内核新增 `pick` 动作与 `computer/jev.rs` 客户端；`calc_loop.py` 增加 `kernel` 模式。
- 验证：单测 110 项通过；动作矩阵 exec 面 32 项无失败，按元素滚动回报 `changed` 且带滚动位置；`kernel` 模式 6/6 算式、42/42 落点，结论见终态摘要。

### 2026-09-21（岛侧设置入口）
- 完成：设置 ▸ 模型 增加「Jev 快速落点」区块（`JevSection`）；`JevSettings.apply` 在启动内核时下发三项环境变量；Key 存钥匙串（`jev.apiKey`）。
- 验证：`swift build --product Waisland` 通过；`JevSettingsTests` 3 项通过（默认关、无 Key 不下发、三项齐发）；离屏快照核对过区块的排版。

### 2026-10-08（移除 Jev 集成）
- 完成：按用户裁决整体移除 Jev——删除 `computer/jev.rs` 与 `pick` 动作（含 `PickRequest`/`Json` 两个结果变体、`intent` 参数、条件进 schema 的逻辑）、岛侧 `JevSection` 与 `JevSettings`、钥匙串 `jev.apiKey` 存取、`JevSettingsTests`、`tools/jev-shadow`、动作矩阵的 `--trace` 与用例上的意图/预期标注。CU 加固部分原样保留。
- 验证：`cargo build -p wai-app-server`、`cargo test -p wai-core --lib tools::handlers::computer`、`swift build --product Waisland` 通过；动作矩阵 exec 面重跑无失败；仓库内 `jev` 引用只剩文档。
