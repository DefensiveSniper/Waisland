# Agent Note: 侧聊收尾整理改在后台 fork 里跑

Status: implemented

取代 2026-10-26-shared-memory-sync-and-sidechat-memory.md §5 的执行方式。

## Problem

收尾整理原先是侧聊自己线程里的一轮静默通知:整理期间侧聊是忙的,用户发的消息要排队;通知与工具调用留在侧聊的
上下文里;界面静默靠模型只回 `NO_REPLY`,回了别的就露出来;出错或被停也照样推进整理水位。

## Decision

- **执行**:另起一个内核进程(`AppServerBridge.wrapupFork`),`thread/fork` 侧聊的线程,`ephemeral: true`。不写会话文件、
  不进线程表,列表、搜索、Phase 1 抽取都看不到。配置当场从侧聊的桥拷走,侧聊随后休眠、关闭都不影响。一次跑一条。
- **身份**:进程带 `WAI_ISLAND_WRAPUP_OF / _TITLE / _SINCE`,内核读成 `WRAPUP_FORK`。岛内工具的调用方是原侧聊;
  `remember` 的 lane 记 `wrapup`,`ProfileHistory.coalesce` 不把它当「本会话自己写的」跳过,原侧聊下一轮能收到。
- **缓存**:请求身份(`prompt_cache_key`、session-id、thread-id 头)用原侧聊的线程 id;工具表必须与原侧聊逐字一致
  (ephemeral 线程默认没有 goal 三件套,分身里补上),限制只在派发时做,不改工具表。
- **工具**:只放行 exec、wait、remember、recall、memory_history、session_memory_*;审批与提问一律当场回绝。
- **并发**:原侧聊可以同时聊。`organize` 保留 `_SINCE` 之后记下的笔记;起进程期间用户又起了一轮的作废重来。
- **水位**:这一轮正常结束才推进,不看回复内容。失败 30 分钟后再试,单次上限 10 分钟。删除侧聊时停掉。
- **旧记录**:侧聊线程里留着的整理轮,重建时不管回了什么都不上屏。

## 核对方法

假网关录请求,比对侧聊最后一次请求与分身第一次请求:chat / responses / anthropic 三种协议下历史前缀、工具表(含顺序)、
缓存键与会话头一致。anthropic 协议的 `is_error` 不进 rollout,历史里有失败的工具调用时,从那一条起接不上缓存
(`thread/resume` 同样如此)。
