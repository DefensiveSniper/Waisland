# 岛上审批卡三缺口（doing）

内核 app-server 会发五类「等客户端应答」的 server→client 请求，岛侧全部收敛到两张卡上。
收敛本身没问题，但收敛时丢了参数、回包形状对不上、拒绝语义放大了一档。本文记录这三个
缺口的现象、根因与修法，供后续开工。

## 一、现状盘点（2026-08-06）

岛内**可交互**的样式只有两种：

| 样式 | 位置 | 长相 | 承接的内核请求 |
|------|------|------|----------------|
| ApprovalBanner（橙） | `Sources/Waisland/Views/ComposerView.swift:101` | 🖐「WAI 想执行」+ 等宽命令块（≤4 行）+ 拒绝/允许 | `item/commandExecution/requestApproval`、`item/fileChange/requestApproval`、`item/permissions/requestApproval`、`mcpServer/elicitation/request` |
| UserInputBanner（紫） | `ComposerView.swift:147` | ❓标题 + 逐题单选/文本/SecureField + 提交 | `item/tool/requestUserInput`（另复用于技能自我修订「发现更优路径」） |

外围三个提示不承载决策：系统通知（`NotificationManager.swift:65,74`）、会话点橙·慢闪
`.waiting`（`ChatSession.swift:8`）与标题栏「等你确认…」（`IslandViewModel.swift:267`）、
命中已验证配方的静默放行（`AppServerBridge.swift:855`，只留一行处理过程）。

路由入口：`AppServerBridge.swift:635` 用 `method.hasSuffix("/requestApproval")` 一把抓三类审批，
`:643` 单独接 MCP elicitation。

## 二、缺口 1：文件改动 / 权限升级的审批卡是空壳

- **现象**：卡上显示 `(an action)`，看不到改哪个文件、要什么权限、为什么要。
- **根因**：`handleApprovalRequest` 只读 `params["command"]`（`AppServerBridge.swift:846`），
  而 `FileChangeRequestApprovalParams` 只有 `reason`/`grantRoot`，`PermissionsRequestApprovalParams`
  只有 `cwd`/`reason`/`permissions`——两者都没有 `command` 字段，必然落 fallback。
  exec 侧同样丢弃了 `reason`、`commandActions`、`networkApprovalContext`。
- **影响**：apply_patch 走审批时，用户是盲签；文件名只在「处理过程」步骤行里另行出现
  （`AppServerBridge.swift:1110` 的 fileChange 摘要），两处信息不同源。
- **修法**：`ApprovalRequest` 从只带 `command: String` 改为带请求种类 + 结构化载荷（命令 /
  文件变更列表 / 权限清单），`ApprovalBanner` 按种类换标题与正文块。

## 三、缺口 2：权限审批点「允许」实际授不到权

- **现象**：`item/permissions/requestApproval` 上点允许，模型拿不到任何新权限，且无报错。
- **根因**：岛统一回 `{"decision": "accept"}`（`AppServerBridge.swift:877`），但协议要的是
  `PermissionsRequestApprovalResponse { permissions, scope }`。内核反序列化失败后被
  `unwrap_or_else` 兜成**空授权 + Turn 作用域**
  （`wai/app-server/src/bespoke_event_handling.rs:1844`），所以不挂起、不报错，静默失效。
- **影响**：这是三个缺口里唯一「UI 说成功、实际没生效」的一类，排障成本最高。
- **修法**：审批回包按请求种类分流——exec/fileChange 回 `{decision}`，permissions 回
  `{permissions, scope}`（`scope` 由卡上「本次 / 本会话」两颗按钮决定）。

## 四、缺口 3：拒绝=中止整轮，且缺挡位

- **现象**：点「拒绝」不是「别跑这条」，而是整轮打断。
- **根因**：岛发 `cancel`（`AppServerBridge.swift:864`），内核映射
  `CommandExecutionApprovalDecision::Cancel → ReviewDecision::Abort`
  （`bespoke_event_handling.rs:2017`；fileChange 同理见 `:1907`）。协议里的 `decline`
  （拒这条、模型可换路继续）岛上根本没有出口。
- **连带缺失**：`acceptForSession`（本会话不再问）、`acceptWithExecpolicyAmendment`
  （同类命令以后免问，`proposedExecpolicyAmendment` 已随请求送到岛但被丢弃）、
  MCP elicitation 的 `form` 模式表单未渲染（回空 `content: {}`，见 `AppServerBridge.swift:931`）、
  `url` 模式的链接不展示。
- **修法**：拒绝改发 `decline`，中止整轮交给既有的停止入口；「本次允许 / 本会话允许」
  作为主按钮的次级选项；execpolicy 修正案与已验证配方（EvolveStore 自治线）合流，别做两套。

## 五、验证与待办

**已完成（2026-08-06）**：岛侧 Swift 与内核 Rust/协议 schema 对读，三个缺口的根因均定位到
具体文件与行号，回包形状与决策映射均在内核源码侧确认（含内核对错误形状的兜底行为）。

**验证方式**：静态对读 + 协议 schema 比对（`wai/app-server-protocol/schema/typescript/`），
**尚未真机复现**。最小复现步骤留待开工时执行：

1. 缺口 1：Ask 档下让模型改一个仓库内文件 → 观察审批卡是否显示 `(an action)`。
2. 缺口 2：触发 `request_permissions` 工具后点允许 → 看内核日志是否出现
   `failed to deserialize PermissionsRequestApprovalResponse`。
3. 缺口 3：Ask 档下拒绝一条命令 → 看该轮是 Abort 收尾还是模型换路继续。

**修复优先级**：缺口 2（静默失效）> 缺口 1（盲签）> 缺口 3（语义与挡位）。

---

## 六、追加：审批卡改为悬浮覆盖（2026-08-06）

**问题**：审批卡此前是会话区下方的兄弟节点，出卡时把消息整体顶上去——顶栏被挤出可视区，
上下文瞬间跳位（对比图见下方验证）。而问答卡（UserInputBanner）是占据会话区的覆盖式，
两者行为不一致。

**改动**：
- `Sources/Waisland/Views/ComposerView.swift` — 会话区分支包成 `ZStack(alignment: .bottom)`，
  审批卡作为悬浮层压在会话底部，不再参与纵向排布；内层 `VStack` 保留原 10pt 间距，
  出卡前后的会话区几何完全不变。
- `ApprovalBanner` 底色补一层纯黑（同 `IslandSurface`）再叠橙调，压住身后消息不透光，
  另加投影表达浮起；观感与此前贴底时一致。
- 刻意**不**把 `pendingApproval` 并进 `hasComposerOverlay`（`IslandViewModel.swift:247`）——
  那条路会改窗口高度公式，与「不改变大小」相悖。

**验证（2026-08-06）**：`swift build --product Waisland` 通过；`swift test` 97 项全过；
离屏快照新增 `approval` 场景（`SnapshotRenderer.swift`），改动前后逐像素比对：

- `approval`：37.9% 像素变化 = 卡从占位改为悬浮，改前顶栏被顶出画面、改后顶栏与消息均在位。
- `answering`、`composer-typed`：**0 像素差异**，证明包 ZStack 未动其它布局。
- `markdown` / `steps-processing` / `multi-session`：仅像素眼动画相位的 ~200 px 差异（包围盒
  x∈[37,64]），非布局。

已 `./build-app.sh release` 重打包，待真机手测确认。

---

## 七、缺口 1 视觉取证与两处修正（2026-08-06）

**取证**：`SnapshotRenderer` 临时加三个场景跑离屏渲染（已撤回，未入库），产出页
`docs/mockups/approval-gap1.html`（自包含，图为真实视图树渲染）。结论：改文件与要权限两类
审批在岛上是**像素级完全相同**的一张 `(an action)` 卡——用户不仅不知道要改什么，
连「这是改文件还是放权限」都分不出。

**修正 1（原文第二节说法收紧）**：文件名并非「在处理过程行里另行出现」。折叠态步骤行只显示
标题「编辑文件…」，`fileChangeSummary` 产出的文件名是步骤的 detail，要展开步骤树才可见；
审批卡改为悬浮后还会压住该行。等于用户手上一点线索都没有。

**修正 2（修法可以更省）**：不需要改协议。`emitter.begin()` 在
`tools/handlers/apply_patch.rs:415` 先于 `orchestrator.run()`（审批在 run 内部发起），
所以内核在请审批**之前**已发出 fileChange item/started，其中带完整 `changes`，且
`FileChangeItem.id == FileChangeRequestApprovalParams.itemId`。岛按 itemId 回查已到的 item
即可拿到文件名与增删行数。permissions 一类更简单，`cwd`/`reason`/`permissions` 就在 params 里。

**顺带记录**：core 的 `ApplyPatchApprovalRequestEvent` 本身带 `changes`
（`core/src/session/mod.rs:2109`），是 app-server 转 v2 params 时丢掉的
（`bespoke_event_handling.rs:509`）——若走协议侧补字段也可行，但按上条走岛侧回查改动更小。

---

## 八、缺口 1 已修复 + 审批卡留白（2026-08-06）

### 改了什么

1. **审批请求带种类与结构化正文**（`AgentBridge.swift` / `AppServerBridge.swift`）
   - `ApprovalRequest` 新增 `kind`（command / fileChange / permissions）与 `reason`。
   - 三类请求不再共用 `params["command"]`：命令类照旧读 `command`；文件改动按 `itemId`
     回查缓存的 fileChange item 明细；权限升级从 `permissions` profile 提炼。
   - 岛在 `item/started` 时把 fileChange 的 `changes` 提炼成正文存下（内核请审批前必先
     发出该 item，第七节已论证），审批到达时按 id 取用。
2. **卡片按种类换脸**（`ComposerView.swift`）：标题「WAI 想执行 / 想改文件 / 想要额外权限」、
   图标随之切换，正文下方多一行模型给出的理由。
3. **自治放行只对命令类生效**：配方模板匹配的是 shell 命令，文件/权限体裁不再进
   EvolveStore 的学习信号（否则「README.md +3 −1」这种正文会污染配方信任）。
4. **顺带修掉缺口 2 的静默失效**：权限审批的应答改回协议形状 `{permissions, scope}`
   （允许=原样回授申请的 profile，scope 为 turn；拒绝=空 profile）。不改这条的话，
   新卡会变成「写得清楚、点了没用」，比原先的空壳更误导。挡位 UI（本次/本会话）未做。
5. **会话区按实测卡高留白**：审批卡悬浮时最新一条消息被压住，现按卡高给正文
   下缩同高留白。**坑**：`safeAreaInset` 与 `.padding(.bottom,)` 都会抬高会话块的最小
   高度，把顶栏挤出窗口（与最初的「消息被顶上去」同一个病）；正解是
   `.contentMargins(.bottom, _, for: .scrollContent)`——只动滚动内容，不动布局高度。

### 验证（2026-08-06）

- `swift build --product Waisland` 通过；`swift test` **105 项全过**（新增 8 项
  `ApprovalRequestTests`：方法名→种类、文件正文含±行数与四条上限、权限 entries/旧式
  read-write 数组/空 profile 兜底、二次应答被忽略）。
- 离屏快照新增两个常驻场景 `approval-filechange` / `approval-permissions`，正文一律
  经真实解析函数产出（喂协议形状的 params），因此快照同时锁样式与解析结果。
  实拍确认：文件卡列出两个文件 `修改 ~/Project/mac-helper/README.md +1 −2` 等并显示理由；
  权限卡列出「读取 ~/Library/Logs / 联网访问」。
- 与改前逐像素比对：`answering`/`composer-typed`/`markdown`/`multi-session` 等 8 个无审批
  场景差异仅落在像素眼动画相位（包围盒 x∈[37,64]），无布局变化；`approval` 场景差异
  2.6%，全部在正文区（内容随留白上移），卡片本身未动。

### 仍未做

- 缺口 3：拒绝仍发 `cancel`（= Abort 整轮），`decline` / `acceptForSession` /
  execpolicy 修正案都还没有出口。
- 权限授予范围仍固定 turn，没有「本会话」挡位。
- MCP elicitation 的 `form` 表单与 `url` 模式仍未渲染（走命令类兜底显示 message）。
- 真机手测：已 `./build-app.sh release` 重打包，待在真实审批流上确认。

---

## 九、裁决与测试指引（2026-08-06）

### 裁决：缺口 3 的「拒绝=中止整轮」不改

用户明确：**拒绝就是要停掉当前 turn**——此刻用户已有别的想法，让模型换路继续反而是打扰。
故 `cancel → ReviewDecision::Abort` 保持原样，`decline` 不接出口。第四节的「修法」作废，
只保留其中的挡位部分（acceptForSession / execpolicy 修正案）作为未来可选项。

### 审批只在 Ask 档下存在

`AppServerBridge.swift:332` 的档位映射决定了能不能弹卡：

| 岛上档位 | approvalPolicy | 沙箱 | 会不会弹审批 |
|---|---|---|---|
| Ask | `untrusted` | read-only | **会**，非只读动作逐条问 |
| Auto | `never` | workspace-write | 不会 |
| Bypass | `never` | danger-full-access | 不会 |

rollout 实证（`~/.wai/sessions/2026/08/06/rollout-…T14-00-07-…jsonl`）：Auto 档下模型先用
`request_user_input` 自己问（弹出的是紫色问答卡，不是审批卡），随后又试
`exec_command` 带 `sandbox_permissions: require_escalated`，被策略挡住并如实回答
「当前审批策略是 Never，我无法主动弹出 ApprovalBanner」。**模型没法绕过档位造审批**。

### 各卡怎么测

1. **命令卡**：Ask 档，让它跑任意非只读命令（如 `ls ~/Downloads`）。
2. **文件卡**：Ask 档，让它写/改一个文件——read-only 沙箱 + untrusted 必走 apply_patch 审批。
3. **权限卡**：**当前跑不出来**。`request_permissions` 是 UnderDevelopment 特性、
   `default_enabled: false`（`wai/features/src/lib.rs`），要在 `~/.wai/config.toml` 加
   `[features] request_permissions_tool = true` 并重启内核才会出现。
4. **MCP 卡**：与档位无关，任何模式下 MCP 工具调用需要征询时都会弹（例如 `remember`）。

## 十、MCP 审批卡（2026-08-06）

**问题**：MCP 征询此前套用命令卡——标题「WAI 想执行」，正文是内核合成的那句英文
`Allow the waisland MCP server to run tool "remember"?` 塞在等宽块里，看不出要写什么内容。

**改动**：`ApprovalRequest` 增 `.mcp` 种类与 `subject`（标题里的工具名）。内核其实把工具名、
描述、入参都放在 elicitation 的 `_meta` 里（键定义见 `wai/protocol/src/mcp_approval_meta.rs`），
此前岛全丢了。现在：标题「WAI 想调用 remember」，正文逐行列**真实入参**
（`content：用户偏好中文回复`，最多 4 项、单值超 60 字截断），说明行取 `tool_description`；
无入参时才回落到那句原文，url 模式在末尾附目标地址。

**验证（2026-08-06）**：`swift test` 108 项全过（新增 3 项覆盖入参渲染 / 回落 + url /
原始 `tool_params` 排序截断）；新增常驻快照场景 `approval-mcp`，正文同样经真实解析函数产出，
实拍确认标题与两行入参正确。已重打包，待真机手测。

**未做**：`_meta.persist` 挡位（内核支持 `session`/`always`，即「本会话不再问 / 永久允许」，
应答形状是 `_meta: {persist: …}`）——这是 MCP 卡最值钱的后续，`remember` 这类高频工具尤其。
MCP `form` 模式带字段的表单仍未渲染（内核自建的工具审批 schema 恒为空，暂不受影响）。

---

## 十一、手测结果与 MCP 弹卡时机（2026-08-06）

**真机手测**：命令卡、文件卡在 Ask 档下验证通过（用户实测）。悬浮留白与新正文均正常。

**bypass 下 MCP 不弹——内核已经是这么做的，无需改岛**。判定在
`wai/wai-mcp/src/mcp/mod.rs:70` `mcp_permission_prompt_is_auto_approved`：
`approvalPolicy == never` **且** 权限档有全盘写权限（`DangerFullAccess`/`ExternalSandbox`，
见 `protocol.rs:1002`）时直接返回 true，`maybe_request_mcp_tool_approval` 随即
`return None`，根本不发 elicitation。三档对照：

| 档位 | policy | 沙箱 | MCP 工具调用 |
|---|---|---|---|
| Ask | untrusted | read-only | 弹 |
| Auto | never | workspace-write | **弹**（不是全盘写，短路不成立） |
| Bypass | never | danger-full-access | **不弹**（内核自动放行） |

用户此前看到的 `remember` 审批卡出自 Auto 档会话
（rollout `2026-08-06T12-02-05`，turn_context 为 never + workspace-write）。

**遗留问题（Auto 档下过度打扰的根因）**：`requires_mcp_tool_approval`
（`mcp_tool_call.rs:2117`）在工具没有 annotations 时按 `destructive_hint.unwrap_or(true)`
判定为「破坏性」。而 waisland 自家 MCP（`EventKitHTTPServer.swift:268` 起的 tools 表）
**一个 annotations 都没写**，于是连只读的 `recall` 在 Auto 档都要弹一次卡。补注解即可根治，
比在岛侧做任何过滤都干净。

---

## 十二、权限卡接通 + MCP 工具注解（2026-08-06）

### 权限卡：光开特性还不够，Auto 档必须离开 `never`

`request_permissions_tool` 是 UnderDevelopment 特性，已在 `~/.wai/config.toml` 的
`[features]` 打开（内核启动 warning 里能看到 `request_permissions_tool` 已生效，实测确认）。
但**只开它没用**：`session/mod.rs:2133` 的 `request_permissions_for_environment` 在
`AskForApproval::Never` 下直接回一个空授权，根本不问用户——而 Auto 与 Bypass 原本都是 never。

因此 Auto 档改用 **`on-request`**（`AppServerBridge.swift:332`）。为什么是它：

- `on-failure` 已被内核标记弃用（`session/session.rs:735` 会发 deprecation warning）。
- `on-request` 下普通命令仍直接跑（`exec_policy.rs:678`：Restricted 沙箱 + 非升级请求 → Allow），
  只有三类会弹卡：模型显式请求升级、危险命令（原本在 never 下是 Forbidden 直接拒）、
  以及越出可写根的 apply_patch（原本静默失败）。
- Bypass 保持 `never` + 全盘写权限，任何卡都不弹（含 MCP，见第十一节）。

代价：Auto 不再是「零弹窗」。这是用户明确要的——沙箱挡住时要有一张能授权的卡，
而不是静默失败。回退只需把 `.auto` 映射改回 `("never", "workspace-write")`。

### MCP 工具注解：让不该问的别问

内核对**没有 annotations** 的 MCP 工具按破坏性兜底，所以 waisland 自家 12 个工具
（`EventKitHTTPServer.swift`）在 Ask/Auto 档下全都要弹卡，连只读的 `recall` 也不例外。
注意判定式是 `destructiveHint.unwrap_or(true) || openWorldHint.unwrap_or(true)`——
**只标 `destructiveHint: false` 仍会弹**，必须同时标 `openWorldHint: false`。

| 分类 | 注解 | 工具 |
|---|---|---|
| 只读，不问 | `readOnlyHint: true` | `list_reminders`、`recall`、`teach_mode` |
| 写但不破坏，不问 | `destructiveHint: false` + `openWorldHint: false` | `add_reminder`、`add_event`、`remember`、`save_skill`、`note_skill_run`、`propose_skill_revision` |
| 删改既有数据 / 执行脚本，保留询问 | `destructiveHint: true` | `complete_reminders`、`delete_reminders`、`run_recipe` |

`propose_skill_revision` 归入「不问」是因为岛自己就会弹确认卡，再叠一层是重复打扰；
`run_recipe` 虽然只跑已验证配方，但仍是脚本执行面，保留询问（自治放行另有 EvolveStore 那条路）。

**验证（2026-08-06）**：`swift test` **112 项全过**，其中新增 4 项
`McpToolAnnotationsTests`——含一条「任何工具都必须登记注解」的守卫，新增工具漏标会直接失败。
`tools/tests/test_turn_permission_override.py` 的档位映射同步为 POLICIES 表。
系统提示词按项目规则过了一遍：`prompt.md` 的沙箱条改成「被沙箱挡住且有
`request_permissions` 就精确申请那一项，TCC 级授权仍只能让用户去系统设置开」。

**踩坑记录**：离屏 app-server 探针跑不通不是本次改动的问题——`config.toml` 里的 provider
仍指向已废弃的 `localhost:8317`，隔离进程会照着它连（岛自己走 -c 覆盖所以不受影响）。
探针还会往 config.toml 写 `[projects...] trust_level` 条目，用完记得清。

---

## 十三、收尾（2026-08-06）

本线结束，文档移入 `docs/done/`。

### 交付清单

| 项 | 结果 |
|---|---|
| 缺口 1：文件/权限审批卡是空壳 | **已修**。按种类分流正文：文件改动列文件名 + 增删行数（按 itemId 回查内核请审批前已发的 item），权限升级列具体权限项，均带模型给的理由 |
| 缺口 2：权限审批点允许静默不生效 | **已修**（应答改回 `{permissions, scope}`）。`scope` 固定 turn，「本会话」挡位未做 |
| 缺口 3：拒绝=中止整轮 | **裁决不改**——用户明确拒绝就是要停 turn（见第九节） |
| 审批卡遮住最新消息 | **已修**，会话区按实测卡高留白（走 `contentMargins`，见第八节的坑） |
| MCP 审批卡 | **新增**，标题带工具名、正文列真实入参（第十节） |
| 权限卡接通 | 特性已开 + Auto 档改 `on-request`，否则内核在 never 下直接回空授权（第十二节） |
| MCP 工具审批注解 | 12 个工具分类完毕，只读/安全写不再弹卡（第十二节） |

### 验证状态

- 自动化：`swift test` 112 项全过（本线新增 15 项）；离屏快照新增 4 个常驻场景
  （`approval` / `approval-filechange` / `approval-permissions` / `approval-mcp`），
  正文一律经真实解析函数产出，同时锁样式与解析结果。
- 真机手测：**命令卡、文件卡已通过**（Ask 档）。**权限卡与 MCP 卡尚未手测**——
  已重打包，待用户在 Auto 档实跑确认。

### 遗留（想做再开新线，均非本线欠账）

1. MCP `_meta.persist` 挡位：内核支持 `session`/`always`（「本会话不再问 / 永久允许」），
   应答形状 `_meta: {persist: …}`。`remember` 这类高频工具最受益。
2. 权限授予 `scope: session` 挡位（卡上加「本会话」按钮）。
3. MCP `form` 模式带字段的表单渲染、`url` 模式的可点链接。
4. exec 审批的 `acceptForSession` / execpolicy 修正案挡位（与 EvolveStore 自治线合流，别做两套）。

注：`docs/mockups/approval-gap1.html` 里指向本文的路径引用仍写作 `docs/…`（docs 追加不改的约束），
按文件名检索即可。

---

## 2026-08-13 · 两张卡都能最小化 + 问答卡永远带自定义回答（doing）

状态：**doing**（已实现并出图自检，待真机手测）。本节对应 `docs/bug-record/bug-record.md`
的「询问卡和审批卡的最小化」。

### 问题

两张卡都挡上下文：问答卡直接**占据整个会话区**（`hasComposerOverlay` 为它预留
`slashPaletteHeight`），审批卡悬浮贴底也压掉最后几行。用户反馈「看不到上下文就无法作出
最优的判断」。另外问答卡只能在模型给的预设里选，预设兜不住时无路可走。

### 做法一：收起态

两张卡的收起态都是**会话作用域**的状态，跟卡片一起过期（换卡即复位）：
`ChatSession.pendingApprovalMinimized` / `pendingUserInputMinimized`，修订卡那份纯本机，
放在 ViewModel 上。

- 卡头右上角加收起箭头；收起后变成贴底细条（图标 + 标题 + 一行摘要 + 复原箭头），整条可点复原。
- **审批卡的收起条保留「拒绝 / 允许」**：读完上下文可以直接拍板，不必先展开。
- 问答卡收起后**不再计入 `hasComposerOverlay`**，窗口高度回落到会话态，上下文露出来；
  窗口控制器那条布局输入随之改成 `CombineLatest3`（覆盖层 / 有卡 / 收起）。
- 会话区的底部让位（`bottomInset`）本来就按实测卡高走，收起后自动缩到细条高度，无需另设常量。

### 做法二：问答卡的自定义回答

有选项的问题一律在末位追加「其他（自定义回答）」，选中即就地展开输入框；提交时回传的是
用户写的那句，不是哨兵值。哨兵用私有区字符（`\u{E010}custom`），不会与模型给的 label 相撞。
自由文本题与敏感题（SecureField）路径不变。

### 验证

- 离屏快照新增三个常驻场景：`user-input`（展开态，末位可见自定义回答行）、
  `user-input-minimized`（细条贴底、上文露出）、`approval-minimized`（细条上带裁决按钮）。
- `swift test` 156 全绿（本次未新增用例：改动集中在视图层与两个布尔状态，快照是更强的证据）。
- 真机手测：待开发者打包确认。

### 遗留

手机侧的问答卡仍只镜像模型给的预设选项——「自定义回答」是桌面视图层的补齐，没有改协议。
要在手机上也能自定义，需另开一线动 Android 卡片。

**完成时间**：2026-08-13。

### 交付确认（2026-08-13）

开发者确认可交付，本文档移回 `docs/done/`。收起态与自定义回答以三个常驻离屏快照
（`user-input` / `user-input-minimized` / `approval-minimized`）与 164 项自动化用例为证据。
**完成时间**：2026-08-13。

## 2026-08-14 追加：像素窗语系改版（B 案「精灵报讯」+ C 案页脚快捷键）——doing

用户拍板换体裁：审批卡/问答卡/修订卡并入岛中岛像素语系（与 Markdown 表格 B 案同源），
询问卡去紫。设计迭代史（三案对比、真机定稿图、落选归档）见
`docs/mockups/approval-ask-pixel-cards.html`；真机快照存 `docs/UI/macOS/approval-ask-pixel-final-*.png`。

### 完成了什么

- **体裁**：精灵走到窗外当「说话人」（PixelSpriteStatic 20pt + 标题一行），正文装进灰阶像素窗
  气泡（PixelWindowShape 两阶 4px + #141416/#2E2E32，与表格同源），带像素尾巴指回精灵；
  审批卡悬浮时外套纯黑像素面板（不透光）。
- **色彩语义**：审批 = WaiInk.waiting 琥珀（等你放行），问答/修订 = WaiInk.standby 绿
  （精灵本体色，紫色全线出局）；蓝仍只留给 running 高亮；收起条改灰阶窗 + 彩色只在精灵。
- **页脚快捷键（C 案元素）**：审批卡 `⌘⏎ 允许 · ⌘. 拒绝`、问答卡 `⌘⏎ 提交`，等宽灰阶小字
  提示 + 真实绑定。审批走 IslandWindowController 的 local monitor（岛为 key 窗且展开才接，
  抢在发送/收起语义之前）；问答走提交按钮 keyboardShortcut（选择态在卡视图内）。
  **不用 Esc/裸回车**：Esc 已是「收起岛」且拒绝=中止整轮，裸回车=composer 发送。
- **代码落位**：新建 `app-desktop/Waisland/Views/DecisionCards.swift`（三卡 + 按钮组 + 容器）；
  ComposerView.swift 瘦身（651→约 340 行）；像素基元上收 `PixelArt.swift`
  （PixelWindowShape stairs 参数化、PixelDashLine/PixelDashRail、PixelRadio、PixelChevron、
  PixelSpeechTail），MarkdownTable.swift 引用不变。

### 坑

- Canvas 纵向贪婪：琥珀轨（PixelDashRail）直排 HStack 会把命令块撑满可用高，必须挂
  overlay 随内容取高。
- 半透明选中底不能直接叠在有色边框层上（HTML mockup 阶段实证），SwiftUI 侧用
  不透明窗底 + wash 分层规避。

### 验证

- `swift build --product Waisland` 通过（见 Linking）；`./build-app.sh release` 出包成功。
- SnapshotRenderer 全场景离屏快照：approval / approval-filechange / approval-permissions /
  approval-mcp / approval-minimized / user-input / user-input-minimized 全部符合定稿体裁；
  **md-tables 快照与改版前一致（PixelWindowShape 参数化零回归）**。
- 快捷键待用户真机手测（重启 app 后：审批卡 ⌘⏎/⌘.、问答卡选中后 ⌘⏎）。

**完成时间**：2026-08-14。

### 2026-08-14 微调：命令块底色

审批卡内容块纯黑底在气泡底(#141416)上压出一层落差（用户指出）→ 改为与问答卡选项行同源的
白 4% 亮底。验证：重出 SnapshotRenderer 快照（approval/filechange/mcp），归档图已刷新；
build-app.sh release 重打包。**完成时间**：2026-08-14。

### 交付确认（2026-08-14）

开发者确认收尾（命令块底色微调后拍板），本文档移回 `docs/done/`。像素窗体裁以七个
SnapshotRenderer 离屏场景 + md-tables 表格零回归快照为证据；真机图归档
`docs/UI/macOS/approval-ask-pixel-final-*.png`，迭代史 `docs/mockups/approval-ask-pixel-cards.html`。
**完成时间**：2026-08-14。

---

## 2026-08-19 追加（doing）：卡片裁决后的岛姿态

### 需求

弹卡时岛被撑开，人拍完板后岛还杵在屏幕上：**放行（允许 / 提交）时 turn 只是接着往下跑，
没有任何东西等着人看**，岛应当主动收回刘海；**拒绝 = 中止整轮**，这一轮的收尾要留给人看，
所以保持展开。

### 实现

`IslandViewModel` 新增私有 `tuckAwayAfterCardResolved()`，三个裁决入口按语义接：

| 入口 | 动作 | 岛 |
| --- | --- | --- |
| `resolveApproval(approve: true)` | 允许 | 收 |
| `resolveApproval(approve: false)` | 拒绝（中止整轮） | 不收，走既有 `.done` → 展开 + 5s 自动收起 |
| `resolveUserInput(_:)` | 问答卡提交 | 收 |
| `resolveSkillRevision(_:)` | 修订卡提交（更新/保持） | 收 |

两条不收的护栏（都在 helper 里，一处判定）：

- **还有别的卡挂着**（`pendingApproval` / `pendingUserInput` / `pendingSkillRevision` 任一非空）——
  否则会收起又被下一张卡立刻弹开。
- **输入框里有草稿**（`input` 非空）——别把人打字打断；与 `scheduleAutoCollapse` 的既有规则同源。

顺带 `cancelAutoCollapse()`：修订卡「保持」分支的 `noteSystem` 会顺手武装一个 5s 自动收起，
不清掉的话人再手动展开会被这条陈旧计时器收回去。

三个入口都在 ViewModel 层，所以岛上的按钮、收起条上的按钮、快捷键（⌘⏎/⌘.）行为一致；
**手机侧不受影响**——手机回传走 `MobileBridgeHub` 直接 `respond`，不经这三个方法。

### 验证

- 新增 `Tests/WaislandTests/DecisionCardCollapseTests.swift`（5 例）：允许收 / 拒绝不收 /
  问答提交收 / 有草稿不收 / 还有卡挂着不收。
- `swift test` 全量 216 例 0 失败；`./build-app.sh` 重打包 + 签名通过。
- 真机手测待开发者确认（重启 app 后：Ask 档跑一条要审批的命令，点允许看岛是否收回刘海）。

**完成时间**：2026-08-19。

### 交付确认（2026-08-19）

开发者确认收尾，本文档移回 `docs/done/`。收束时机维持「点完立刻收」（未加延迟）。
**完成时间**：2026-08-19。

---

## 2026-08-20 · 展开审批卡把岛撑溢出 + 命令卡没有说明行（doing）

状态：**doing**（已实现、离屏复现与验证出图，待真机手测）。用户实拍：弹审批卡时顶栏被推出屏幕、
输入框工具条被岛的圆角遮罩裁掉。

### 问题一：上下双溢出

审批卡悬浮在会话区底部（ZStack 贴底），窗口高度公式里**没有它的位置**——弹卡前后岛高恒定是
当时的设计意图。但卡比会话区高时，ZStack 的最小高度就是卡高，整棵 VStack 因此高于窗口，
SwiftUI 把它居中放置 → 顶栏与输入框同时被挤出岛外，再被外壳遮罩裁掉。

离屏实测（`fittingSize`，宽 652）：

| 量 | 值 |
| --- | --- |
| 会话态（answering 280）会话区可用高 | 189pt |
| 短命令卡（`git push origin main`） | 147pt |
| 最坏卡（命令满 5 行 + 说明 2 行） | 239pt |

即命令超过 3 行就开始溢出，长 heredoc 是常态，所以人人都撞得到。四张审批卡快照当时都按
`answeringHeight` 出图，文件卡还手工加了 40pt 才装下——溢出因此一直没被快照抓住。

### 做法：展开的审批卡计入覆盖层预留

`hasComposerOverlay` 增加「有审批卡且未收起」一项，与「/」面板、会话选择器、问答卡共用同一份
预留（`Layout.slashPaletteHeight` → 改名 `Layout.overlayHeight`，240pt，名字早已不只服务 slash）。
展开态窗口 320 → 396pt，会话区 189 → 265pt，容得下最坏的 239pt 卡。收起成细条仍不计入，
岛照旧回落到会话态高度。

副作用是好的：短命令卡上方多出的空间不是留白，而是**露出来的上下文**——正是 2026-08-13
那节「看不到上下文就无法作出最优判断」想要的东西（短卡场景可见上下文 42pt → 118pt）。

### 问题二：命令卡的说明行恒空

卡片一直有说明行（`request.reason` ← 内核 `params.reason`），但内核只在
`sandbox_permissions: require_escalated` 时才向模型要 `justification`（见 shell 工具 schema），
普通 Ask 档命令审批不带 reason，于是命令卡永远只有一条命令。文件卡/权限卡/MCP 卡不受影响
（各自有 reason 或 tool_description）。

做法：没有 reason 时退回显示 `cwd`（`工作目录 ~/…`）——「在哪儿跑」同样是裁决依据，
且内核本来就把 cwd 发过来了，零协议改动。要让模型对每条命令都给一句理由，得改内核
shell schema 的 justification 措辞，是另一条线（每次调用都涨 token，未做）。

### 验证

- 快照：新增 `approval-long`（最坏形态，回归靶子）；四张展开审批卡（`approval` /
  `approval-long` / `approval-filechange` / `approval-permissions` / `approval-mcp`）
  统一改用真实窗口高度公式，文件卡那处 +40 的手工补丁删除。
  出图存 `docs/UI/macOS/approval-overflow-before.png`（溢出实况）与
  `approval-overlay-reserve-short|long.png`（修复后）。
- 岛自检新增 3 步：审批卡展开 → 680×396、收起 → 680×156、消解 → 不变；`WAI_SELFCHECK=1` ALL PASS。
- 单测新增 2 例（展开计入预留 / 收起丢弃预留），`swift test` 229 例 0 失败。
- 真机手测待开发者确认（Ask 档跑一条多行命令，看顶栏与输入框是否完整）。

**完成时间**：2026-08-20。

### 交付确认（2026-08-20）

开发者确认收尾，本文档移回 `docs/done/`。证据 = 五张展开审批卡快照（含最坏形态
`approval-long`）、岛自检 3 步（680×396 / 回落 / 消解）、`swift test` 229 例 0 失败，
已 `./build-app.sh` 重打包签名。命令卡的说明行按「reason 优先、退回 cwd」交付；
让模型对每条命令都给 justification 需改内核 shell schema，未做。
**完成时间**：2026-08-20。
