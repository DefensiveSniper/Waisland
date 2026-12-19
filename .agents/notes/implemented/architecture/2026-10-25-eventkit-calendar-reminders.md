# Agent Note: 日历与提醒事项全部走 EventKit

Status: implemented

## Problem

岛内 `waisland` MCP 的日历与提醒工具只覆盖了一小块:`add_reminder`(标题 / 到期 / 备注)、`list_reminders`(最多 50 条未完成、无 id、无筛选)、
`add_event`(单次日程)。其余能力——读日历、改删日程、重复规则、指定列表或日历、优先级、提醒时间、已完成提醒——都写在工具描述里交给 `computer`
去操作「日历」「提醒事项」App;内核还为提醒事项 App 带了一份界面操作手册。结果是读日历这类高频动作每次都要开 App、读 AX 树,慢且不稳。

## Decision

**日历与提醒事项的增删改查全部经 EventKit 在 Waisland 进程内完成,工具面不再指向任何界面操作。**

### 工具面(10 个,定义在 `EventKitTools`)

| 工具 | 作用 | 审批注解 |
|---|---|---|
| `list_calendars` | 全部日历与提醒列表:名称、id、是否可写、默认项 | 只读 |
| `list_events` | 按区间 / 日历 / 关键词查日程,默认今天起 7 天,最多 4 年 | 只读 |
| `add_event` | 新建日程:全天、地点、备注、链接、提醒、重复、目标日历 | 安全写入 |
| `update_event` / `delete_event` | 按 `event_id` 改 / 删,重复日程用 `occurrence` + `span` | 询问 |
| `list_reminders` | 按状态 / 列表 / 到期 / 完成时间 / 关键词查提醒 | 只读 |
| `add_reminder` | 新建提醒:到期、列表、优先级、备注、链接、提醒、重复 | 安全写入 |
| `update_reminder` | 按 `reminder_id` 改任意字段,含标记完成 / 取消完成 | 询问 |
| `complete_reminders` / `delete_reminders` | 优先按 `ids`,兼容按标题精确匹配 | 询问 |

EventKit 本身做不到的(邀请参与者、提醒的标签 / 旗标 / 子任务),描述里要求模型如实告诉用户不支持,也不用定时脚本模拟。
内核的提醒事项 App 操作手册随之删除,系统提示词改为「日历与提醒只用这组工具」。

### 契约

- **id**:日程与提醒都用 `calendarItemIdentifier`。重复日程各次共用同一 id,`list_events` 逐次展开,用该次 `start` 作 `occurrence` 定位。
  重复日程不带 `occurrence` 的改删一律拒绝,除非明确 `span=all`(取第一次配 `futureEvents` 即整个系列),防止误改第一次。
- **时间**:输入接受完整 ISO8601、本地 `YYYY-MM-DDThh:mm`、`YYYY-MM-DD`。只写日期即全天日程 / 只有日期的提醒;区间终点只写日期时包含当天。
  格式错一律报错,不静默忽略。输出用本地时间串,全天日程的 `end` 是含末日的日期;日期分量自带时区时按它换算。
- **提醒时间**:日程的 `alarms` 是开始前分钟数;提醒的 `alarms` 换算成相对到期的绝对时刻。带具体时间的到期默认准点提醒;
  改到期时,落在旧到期时刻的默认提醒跟着挪。
- **重复提醒完成**:EventKit 另存一条已完成副本,原 id 顺延到下一次;回执里写明顺延到哪天。
- **输出**:查询类回 JSON(键名下划线、固定排序、空字段省略、备注截断);写类回一句话 + 换行 + 该项 JSON。
- **授权**:`add_event` 不指定日历时「仅添加」档即可;其余日历操作需要完全访问,「仅添加」时报错并指明去系统设置改档。
  设置 ▸ 权限 面板把日历的「仅添加」显示为未授权。
- **兜底入口**:GET `/reminder` `/reminders` `/reminder/complete` `/reminder/delete` `/event` `/events` 与 `waisland://` URL scheme
  走同一套参数解析(`ToolArgs`)。

### 文件

`EventKitService`(actor,串行化 `EKEventStore` 访问,授权与日历解析)、`+Events`、`+Reminders`、`EventKitCodec`(参数解析、DTO、
重复规则 / 优先级 / 提醒编解码)、`EventKitTools`（参数定义、审批注解与分发）。每个工具在定义旁标明审批类别，HTTP 清单与调用入口使用同一组定义。

## Alternatives considered

独立注解表便于集中查看哪些操作需要审批，但同一个工具要在两处按名称登记。日历与提醒工具把注解放在各自的定义里，测试逐项核对读写类别。

## Consequences

- 读日历从开 App 读 AX 树变成一次本地查询;改删、重复、列表、优先级都不再需要界面操作。
- 工具从 5 个增到 10 个,每轮多出相应的 schema 体积。
- 无法通过 EventKit 完成的几项从此不再有界面兜底,由模型告知用户。
- 验证:`swift test --filter "EventKitCodecTests|McpToolAnnotationsTests"` 覆盖参数解析与工具面;
  `tools/eventkit-mcp-smoke.py` 对真实数据跑只读核对与 2030 年测试项的增改查删往返(可配无界面实例,不动正在用的岛)。

## 系统授权与工具边界

系统能力由有相应签名和权限的 GUI 进程发起。展示权限时区分系统授权状态与本次操作需要的访问范围，日历仅写授权不能证明可查询。通知权限在有应用身份时异步查询。只读、添加与修改删除分别声明审批语义，入口限定具体操作和参数。
