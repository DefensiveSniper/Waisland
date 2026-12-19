# 自进化记忆的写入、目录与摘要投递

Status: implemented

## Problem

画像和知识库都消费会话抽取结果。若内核同时生成长期记忆，用户偏好会有两份来源，压缩后也难以确定增量同步的起点。

## Decision

- 后台内核执行 [Phase 1 抽取](2026-11-19-main-rotation-and-background-phase1.md)。画像经 `profile.py` 的 `commit()` 更新，知识库由合并回合写入，技能由蒸馏和会话内修订维护。线程私有笔记走 [会话记忆工具](2026-10-26-shared-memory-sync-and-sidechat-memory.md)。
- 桌面端设置 `memories.startup_pipeline=false`，将 `memories.root` 指向 `~/.wai/evolve/memory`。`MemorySummary` 根据画像和被动感知开关写入 `sections.json`，`memory_summary.py` 渲染 `memory_summary.md`。新线程和压缩后由内核读取摘要，画像快照序号决定后续 `memory_update` 的起点。科研会话关闭个人摘要注入。
- `DataLayout.migrateAtLaunch()` 在启动后台进程前迁移 wiki、skills、skills_disabled、sidechats 和 skysight。存在夹具路径覆盖或后台工具在运行时跳过。新旧目录冲突时保留原目录并提示，迁移使用同卷独占改名，全部成功后写入 `evolve/.layout`。
- Swift 的 `DataLayout.directory`、内核的 `learned_data_dir` 与 Python 的 `learned_paths.py` 按同一规则定位数据。标记存在或只有新目录时读新位置，其余情况读旧位置。

## Alternatives considered

由桌面端直接拼接画像可以复用已有提示词入口，但内核压缩后无法沿同一入口重建快照。统一摘要让初始上下文与压缩后的上下文共用读取协议。

## Consequences

目录迁移只覆盖列出的学习数据。内核状态库保留原位，旧 `~/.wai/memories` 的处置需用户单独确认。画像与被动感知均关闭时停止摘要注入。
