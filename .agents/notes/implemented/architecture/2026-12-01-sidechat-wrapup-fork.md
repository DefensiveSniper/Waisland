# Agent Note: 侧聊收尾整理改在后台 fork 里跑

Status: implemented

取代 2026-10-26-shared-memory-sync-and-sidechat-memory.md §5 的执行方式。

## Problem

收尾整理原先是侧聊自己线程里的一轮静默通知:整理期间侧聊是忙的,用户发的消息要排队;通知与工具调用留在侧聊的
上下文里;界面静默靠模型只回 `NO_REPLY`,回了别的就露出来;出错或被停也照样推进整理水位。

## Decision

整理任务由来源线程持有取消标记。删除侧聊时等待在途整理结束，再处理记录文件。完成时重新检查线程、用户轮数和活跃状态，只有仍有效的结果才推进整理水位。

- **执行**:通过[共享守护进程](2026-12-08-shared-app-server-daemon.md)对侧聊调用 `thread/fork`,`ephemeral: true`。临时线程不写会话文件，持久化列表、搜索和 Phase 1 抽取都看不到。配置当场从侧聊的桥拷走,侧聊随后休眠、关闭都不影响。一次跑一条。
- **身份**:线程配置 `island_wrapup` 传递原线程 ID、标题和起始时间。岛内工具的调用方是原侧聊;
  `remember` 的 lane 记 `wrapup`,`ProfileHistory.coalesce` 不把它当「本会话自己写的」跳过,原侧聊下一轮能收到。
- **缓存**:请求身份(`prompt_cache_key`、session-id、thread-id 头)用原侧聊的线程 id;客户端工具表延续原侧聊的顺序，派发时限制可用能力。由服务端直接执行的托管搜索和生图在装配时移除，启用这些工具时请求前缀可能变化。
- **工具**:只放行 exec、wait、remember、recall、memory_history、session_memory_*;审批与提问一律当场回绝。
- **并发**:原侧聊可以同时聊。`organize` 保留 `since` 之后记下的笔记;创建分身期间用户又起了一轮的作废重来。
- **水位**:这一轮正常结束才推进,不看回复内容。失败 30 分钟后再试,单次上限 10 分钟。删除侧聊时停掉。
- **旧记录**:侧聊线程里留着的整理轮,重建时不管回了什么都不上屏。

## Alternatives considered

在原侧聊直接整理能沿用全部上下文，但会占用用户的对话轮次并把整理过程写进历史。

## Consequences

假网关录请求,比对侧聊最后一次请求与分身第一次请求:chat / responses / anthropic 三种协议下历史前缀、工具表(含顺序)、
缓存键与会话头一致。anthropic 协议的 `is_error` 不进 rollout,历史里有失败的工具调用时,从那一条起接不上缓存
(`thread/resume` 同样如此)。
