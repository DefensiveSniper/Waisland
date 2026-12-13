# Agent Note: 共享记忆的增量同步与侧聊会话记忆

Status: implemented

## Problem

主会话和侧聊共享同一份画像(`~/.wai/evolve/profile.jsonl`),但「共享并维护同一份记忆」现在只成立一半:

- 注入的「关于你」是**进程启动那一刻**拼进指令文件的快照。主会话进程常年不重启,别的车道写进画像的新内容
  它看不到,只能碰运气 `recall`。
- 写入不留来源:`remember` 的 provenance 是字面量 `"remember"`,分不清是主会话还是哪条侧聊写的;所有会话
  共用一个岛内 MCP 地址,岛不知道调用方是谁。
- 不留历史:同一个 key 原地覆盖,旧值丢失,查不到一条记忆被哪次写入改过;时间只到天。
- 「决定」不在画像里(只能进知识库),人物关系没有任何落点。
- 压缩前记忆轮只给主会话跑;侧聊聊完的内容没有人整理,侧聊自己也没有会话级的记忆。
- `read_sidechat` 单次最多 100 条、30000 字,读一次就可能撑爆主会话上下文。

## Decision

### 1. 岛内工具认得调用方

每个会话的 bridge 把岛内 MCP 地址设成 `http://127.0.0.1:<port>/mcp/s/<会话 UUID>`(`ChatSession.id`)。
岛的 HTTP 服务按路径里的 UUID 在 `chatSessions` 与「收尾中」的会话里找到调用方,得到线程 id、车道(`main` / `side`)
与标题,交给工具处理函数。主会话进程里的子智能体共用父会话的 MCP 连接,算主会话。老地址 `/mcp` 保留,
调用方为空(后台自动化轮走它)。

### 2. 画像:类别、来源、时间与更新历史

**类别**:`identity / preference / communication / context / tool` 之外加两类,`remember` 可写除 `identity` 外的全部:

- `decision`:用户拍板、跨聊天都适用的取舍与原因(项目细节仍进知识库)。
- `person`:用户身边的人。key = 称呼,value = 与用户的关系、身份、和哪些事有关。

**事实**(`profile.jsonl`,一行一条)在原字段上加 `updated_at`(ISO 8601,精确到秒,带时区)和 `rev`(最后一次内容
事件的序号)。`remember` 把调用方线程 id 记进 `provenance`,不再写字面量 `"remember"`。老数据没有这两个字段,读方按缺省处理。

**历史**(`~/.wai/evolve/profile-history.jsonl`,只追加):每次内容变化一行。

```json
{"seq": 12, "ts": "2026-10-26T15:42:07+08:00", "op": "update",
 "id": "pf_…", "category": "decision", "key": "侧聊归档", "value": "不要侧聊归档功能",
 "prev": {"key": "侧聊归档", "value": "侧聊归档时给主会话一条摘要"}, "prev_seq": 7,
 "source": "remember", "thread": "01a…", "lane": "side", "title": "侧聊标题"}
```

- `op` 只有 `add / update / delete`。只算内容变化(key、value);置信度、确认次数、`last_confirmed` 的变动不记。
  category 参与 id 计算,改类别 = 删旧条 + 加新条。
- `source`:`remember`(模型写)、`distill`(后台固结)、`consolidate`(存量合并,`delete` 行带 `merged_into`)、`panel`(用户在设置里删)。
- `prev_seq` 指向同一条事实的上一次事件,顺着它能查到一条记忆被哪次写入改过。

**唯一写入口**:`profile.py` 的 `commit()` 在 `profile.lock`(fcntl)里完成「读当前画像 → 应用改动 → 写回 → 追加历史」。
固结和存量合并在锁外跑模型,把结果记成操作,进锁后应用到**重新读出的**画像上,不再覆盖期间别人写入的内容。
设置页删除改走 `profile.py --forget <id> --source panel`(后台进程,完成后刷新列表),Swift 不再直接删行。

**查询**:`profile.py --history <id 或 key>`,以及岛内只读工具 `memory_history`。

**删除不留墓碑**:删除就是删行加一条 `delete` 事件;后台固结以后再学到同样的内容,照常加回来。

### 3. 增量同步

「即时」的含义:一个会话**下一次开始思考时**(下一轮 `turn/start`),一定先看到自己快照之后共享记忆的全部变化。
不为同步单独起模型轮。

- **快照序号**:`render.py` 渲染 COOKBOOK 时在「关于你」块里写一行 `<!-- profile_seq: N -->`。bridge 启动拼指令文件时
  读出 N,记为本进程的 `baseSeq`,`syncedSeq` 从 N 起。没注入画像(学习总闸关)的进程不做同步。
- **每轮**:取历史里 `seq > syncedSeq` 的事件,按事实 id 合并:范围内先加后删的抵消;连续修改只出一行「旧值 → 新值」;
  最后一次修改出自本会话自己线程的跳过。有变化就放进 `turn/start` 的 `additionalContext`:
  key `memory_update`、kind `application`。内核把它作为一条开发者消息 `<memory_update>…</memory_update>` 放在本轮
  用户输入之前。`turn/start` 被受理后 `syncedSeq` 前移。
- **为什么是开发者消息**:内核记忆抽取丢弃 developer 角色消息,evolve 只读 `role == user` 的消息,
  同步内容不会被当成用户原话再学一遍(否则每个会话都会「确认」一次,置信度被回声推高)。
- **压缩后**:压缩会丢掉历史里的开发者消息,指令里的快照还是旧的。压缩完成即把 `syncedSeq` 退回 `baseSeq`,下一轮
  重发快照以来的全部变化。正文带同步轮次号,保证与压缩前发过的文字不同,不被内核按值去重吞掉。
- **插话**:`turn/steer` 不能带附加上下文,插话随在飞的那一轮走,变化等下一次 `turn/start`。
- **格式**:内核对这类内容的上限是 1000 token,超出从中间截断。岛自己控量:最多 12 行,值截到 80 字,
  多出来的写一行「另有 N 条变化,用 recall 查」。

```text
共享记忆在你的快照之后有这些变化,以此为准(覆盖指令里「关于你」的旧内容)。同步 #3。
+ [决定] 侧聊归档:不要侧聊归档功能(侧聊「会话管理」写入,10-26 15:42)
~ [偏好] 语言偏好:默认中文 → 中文回复,代码注释也用中文(主会话写入,10-26 15:40)
- [工具] 常用浏览器:Edge(用户在设置里删除,10-26 15:41)
```

同步对岛上所有会话生效,侧聊进程同样长寿。

### 4. 侧聊会话记忆

每条侧聊一个目录 `~/.wai/sidechats/<线程 id>/`:`memory.json` 是真相源,`memory.md` 是渲染出来给人看的视图。

```json
{"thread": "01a…", "title": "会话管理", "updated_at": "2026-10-26T15:50:00+08:00",
 "notes": [{"text": "…", "at": "…"}], "conclusions": [{"text": "…", "at": "…"}],
 "alignment": {"synced": ["[决定] 侧聊归档:…"], "local": ["…"], "open": ["…"], "at": "…"},
 "wrapped_turns": 6}
```

内容由侧聊自己写,schema 由岛定死,三个工具都只作用于调用方自己的侧聊(主会话调用会被拒):

- `session_memory_note`:对话中随手记工作笔记、结论(追加)。
- `session_memory_organize`:收尾整理时整份替换笔记与结论,并写对齐总结。
- `session_memory_read`:读自己的会话记忆(恢复工作、压缩之后用)。

对齐总结 = 会话记忆里的一节:这次写进共享记忆的条目、只留在本侧聊的内容、还没定的事。
主会话的 `read_sidechat` 只读对话原文,不读会话记忆。

### 5. 对话间隙的后台整理

> 执行方式 2026-12-01 已改为后台 fork,见 2026-12-01-sidechat-wrapup-fork.md;触发条件与要做的事不变。

同一个助手在侧聊自己的线程里跑一轮静默整理(`<island_notice kind="sidechat_wrapup">`,回 `NO_REPLY` 收尾,界面不出现)。

- **触发**:这条侧聊自上次整理以来有新的用户轮,并且满足其一:空闲满 5 分钟且不在用户眼前(不是前台侧聊,或岛没展开);
  即将休眠;被用户关闭。
- **要做的三件事**:按 schema 用 `session_memory_organize` 整理会话记忆;把跨聊天适用的事实、偏好、决定用 `remember`
  写进共享记忆;提到的人用 `remember` 写成 `person` 类(更新人物关系页);对齐总结写在 organize 里。
- **人物关系页**:`person` 类画像经 `wk_you.py` 渲染成 `wiki/you/person.md`(与其他类别同样是只读视图)。
- **收尾后的去向**:休眠路径整理完立刻休眠;关闭路径先把 chip 撤下,会话留在「收尾中」列表里继续跑完整理再关进程。
  退出 App 时不整理。
- 已整理到第几轮记在会话上,并写进 `memory.json` 的 `wrapped_turns`。

### 6. read_sidechat 上限

默认读最近 20 条,一次最多 40 条;单条截到 3000 字,一次总共不超过 12000 字。读哪一段由模型用 `start` / `limit` 决定,
头部写明总条数与翻页参数。

### 7. 改动面

| 位置 | 改了什么 |
|---|---|
| `Model/EventKitHTTPServer.swift` | `/mcp/s/<key>` 路由与调用方解析;`remember` 带来源;新工具 `memory_history`、`session_memory_*` |
| `Model/AppServerBridge.swift` | 会话 key 进 MCP 地址;解析快照序号;`turn/start` 带 `memory_update`;压缩后退回快照 |
| `Support/ProfileHistory.swift`(新) | 读历史、按 id 合并、渲染同步正文 |
| `Support/SidechatMemoryStore.swift`(新) | 会话记忆的 json 真相源与 md 视图 |
| `Model/IslandViewModel+SidechatMemory.swift`(新) | 会话记忆工具、收尾触发与收尾中列表 |
| `Model/IslandViewModel+Sessions.swift` | `reapIdleSessions` 先整理再休眠;`closeSession` 交给收尾;退出时收尾中的进程一并关;导入时接上整理水位 |
| `Model/IslandViewModel.swift` | 回合流异常结束时也执行本轮回调,不挂到下一轮 |
| `Model/IslandViewModel+SidechatTools.swift` | 读取上限收紧 |
| `Support/EvolveStore.swift` | 设置页删除改走 `profile.py --forget --source panel` |
| `Views/LearnedSettingsTab.swift` · `Views/MemoryGraph/*` | 新类别的名称、颜色、图标 |
| `tools/evolve/profile.py` | 类别、`commit()`、历史、`--history`、`--forget --source`、`--seq` |
| `tools/evolve/render.py` · `tools/evolve/pipeline.py` | 快照序号;新类别标签 |
| `tools/wiki/wk_you.py` | 新类别的视图页 |
| `wai/models-manager/prompt.md` | `memory_update`、新类别、会话记忆与收尾轮的用法 |

内核不改。

## Consequences

- 任何会话写进共享记忆的内容,其他会话下一次开始思考时就能看到,不额外花模型调用;同步内容不进用户消息,
  不会被记忆管线或 evolve 当成用户原话再学一遍。
- 画像有了完整改动链,`memory_history` 能回答「什么时候记的、谁改的、之前是什么」。设置页删除也进历史。
- 历史只从这次上线起记;此前的 347 条事实没有 `rev` / `updated_at`,它们的第一条事件 `prev_seq` 为空。
- 后台固结只产出原有五类,`decision` / `person` 只经 `remember` 写入(对话中或侧聊收尾整理)。
- 侧聊有了自己的会话记忆与对齐总结;聊完的内容由同一个助手在对话间隙整理进共享记忆与人物关系页。
  退出 App 时不整理,当时没整理完的侧聊内容就留在对话记录里,下次导入不回头补。
- 验证:Swift 384 个测试全过(新增 `ProfileHistoryTests`、`SidechatMemoryTests`,`MultiSessionTests` 的休眠用例
  改为先标记已整理,整理路径由 `SidechatMemoryTests` 覆盖);evolve 新增 `test_profile_history.py` 18 项全过,
  其余脚本除早已失败的 `test_fastpath.py` 外全过;用打包后的内核实跑 `turn/start` 带 `additionalContext`,
  会话记录里 `<memory_update>` 以 developer 消息出现在用户消息之前。真机对话(跨会话同步、收尾整理轮的模型行为)待用户手测。

## 参考

- [主会话 + 侧聊](2026-10-22-main-session-and-sidechats.md):侧聊的生命周期、主会话读侧聊原文的两个工具。
- [知识库](2026-10-14-llm-wiki-knowledge-pillar.md):`wiki/you/` 是画像的只读视图,`person` 类渲染成人物关系页。
- 内核附加上下文:`wai/core/src/state/additional_context.rs`(按 key 值去重)、`wai/context-fragments/src/additional_context.rs`
  (1000 token 中间截断)、记忆抽取丢弃 developer 消息见 `wai/memories/write/src/phase1.rs`。
