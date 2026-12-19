# Agent Note: 共享记忆的增量同步与线程独立记忆

Status: implemented

## Problem

同一进程中的根线程各自持有上下文快照。跨会话写入需要明确来源、顺序和可追溯的更新历史，同时应将仅与当前任务有关的工作笔记留在线程内。

## Decision

### 1. 岛内工具认得调用方

内核用线程配置中的角色、线程 ID 和收尾来源识别画像与会话记忆的调用方。需要桌面状态的查阅经 `island/tool/call` 转交对应会话的桥。知识库 MCP 通过每会话的地址区分来源。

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

- **快照序号**。从 memory_summary.md 的序号建立每个线程的同步基线。恢复时优先使用历史里已经注入的序号，关闭摘要注入的线程不参与增量同步。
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

画像增量按线程独立推进。

### 4. 按线程保存会话记忆

每条线程一个目录 `~/.wai/evolve/sidechats/<线程 id>/`:`memory.json` 是真相源,`memory.md` 是渲染出来给人看的视图。

```json
{"thread": "01a…", "title": "会话管理", "updated_at": "2026-10-26T15:50:00+08:00",
 "notes": [{"text": "…", "at": "…"}], "conclusions": [{"text": "…", "at": "…"}],
 "alignment": {"synced": ["[决定] 侧聊归档:…"], "local": ["…"], "open": ["…"], "at": "…"},
 "wrapped_turns": 6}
```

侧聊、科研会话和工单 bot 通过以下工具读写本线程的记忆。内核从调用上下文取线程 ID，拒绝空 ID。科研会话恢复后沿用原线程，标题相同的不同课题各自保存。个人摘要与自动抽取开关独立于这些工具。

- `session_memory_note`:对话中随手记工作笔记、结论(追加)。
- `session_memory_organize`:收尾整理时整份替换笔记与结论,并写对齐总结。
- `session_memory_read`:读自己的会话记忆(恢复工作、压缩之后用)。

Rust 的 `IslandSessionMemory` 负责追加与整理，统一处理条目清洗、数量上限和并发写入。桌面端的 `SidechatMemoryStore` 读取同一格式，收尾成功后更新 `wrapped_turns` 并同步渲染 Markdown。

对齐总结记录这次写进共享记忆的条目、只留在本会话的内容、还没定的事。
主会话的 `read_sidechat` 只读对话原文,不读会话记忆。

### 5. 对话间隙的后台整理

收尾整理的身份、并发与写入边界见[临时分身](2026-12-01-sidechat-wrapup-fork.md)。

### 6. read_sidechat 上限

默认读最近 20 条,一次最多 40 条;单条截到 3000 字,一次总共不超过 12000 字。读哪一段由模型用 `start` / `limit` 决定,
头部写明总条数与翻页参数。

## Alternatives considered

直接同步整份画像便于恢复最新状态，但会重复占用上下文。按序号发送合并后的变化能保留最新值，并通过来源排除本线程已有的信息。

## Consequences

启用画像同步的线程在下一次开始新轮时接收变化。验证时覆盖跨线程写入、同线程写入、压缩、恢复和插话，检查增量在用户输入之前以开发者消息出现。会话记忆整理保留整理开始后新增的笔记。

## 参考

- [主会话 + 侧聊](2026-10-22-main-session-and-sidechats.md):侧聊的生命周期、主会话读侧聊原文的两个工具。
- [知识库](2026-10-14-llm-wiki-knowledge-pillar.md):`wiki/you/` 是画像的只读视图,`person` 类渲染成人物关系页。
- 内核附加上下文:`wai/core/src/state/additional_context.rs`(按 key 值去重)、`wai/context-fragments/src/additional_context.rs`
  (1000 token 中间截断)、记忆抽取丢弃 developer 消息见 `wai/memories/write/src/phase1.rs`。
