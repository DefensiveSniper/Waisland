# 内核记忆

## 逐线程抽取

桌面端让前台内核设置 `memories.startup_pipeline=false`。独立的后台内核从根会话触发 Phase 1。启动要求启用 `features.memories` 和 `memories.startup_pipeline`，会话持久化且状态库可用。

启动任务先清理过期结果，再按线程来源、记忆模式、闲置时间和上次成功水位认领作业。抽取前过滤指令及注入内容、脱敏并截断。非空结果按线程写入 `memories_1.sqlite` 的 `stage1_outputs`。空结果移除该线程的旧输出。两种成功结果都推进该线程的作业水位。画像与知识库各自消费抽取结果。

## 读取与保留

- 启用 `features.memories` 和 `memories.use_memories` 时，读扩展从 `memories.root` 读取 `memory_summary.md`。桌面端使用 evolve 生成的摘要。画像查询和写入由岛内工具提供。
- 引用反馈按来源记录使用次数和最近使用时间。过期清理仅处理 `selected_for_phase2 = 0` 的行，以最近使用时间或源更新时间计算期限。更新抽取结果保留历史选择标记。
- 历史全局作业保持休眠。显式 `memory/reset` 清空抽取结果、记忆作业及默认记忆目录内容。线程删除和污染处理按所属线程清理。

## 验证

在 Rust 工作区执行 `cargo test --profile release-fast -p wai-state -p wai-memories-write -p wai-memories-read -p wai-memories-extension --lib`。重置行为由 `wai-app-server` 的 `memory_reset` 集成测试覆盖。
