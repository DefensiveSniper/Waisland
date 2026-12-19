# Agent Note: 技能草稿直接加载,用过之后在会话内修订

Status: implemented

## Problem

技能车道有两个卡点。其一,蒸馏出的草稿放在 `~/.wai/skills/.drafts/`,内核 loader 跳过点开头的目录,
草稿要在设置里手动采纳才会被加载;2026-10-28 有 17 条草稿一直停在那里,从没被用过。其二,把实际走通的路径
写回技能的「快速路径」(`fastpath.py`,见 [技能快速路径](2026-10-20-skill-fastpath-from-success-trace.md))
跑在后台学习管线里,要从会话记录重建轨迹、再起一个模型回合;日志里它的候选数一直是 0,一次也没写回过。
执行中发现更优路径的另一条路(`propose_skill_revision` 弹确认卡)也要用户点「更新」才生效。

## Decision

**草稿直接加载。** 草稿与已采纳的技能同放 `~/.wai/skills/<slug>/`,状态只写在 `meta.json`
(draft / adopted / verified),位置只决定加载与否:根目录加载,`.drafts/` 改作停用区(设置里「停用」挪进去并标
`disabled`)。岛启动时 `SkillStore.migrateDrafts()` 把停用区里没被停用的 WAI 草稿迁回根目录(Python 侧
`skill_store.migrate_drafts` 同一规则);第三方技能在停用区就是被停用的,不动。采纳与降级只改状态。重蒸馏或修订
覆盖前,旧 SKILL.md 存进 `<slug>/.history/SKILL.v<N>.md`(文件名不叫 SKILL.md,不会被加载)。只有 WAI 自己产的技能
(`metadata.origin` 为 wai-evolve 或 wai-playbook)能被覆盖或修订,第三方与系统技能只读。

**用过之后在同一会话里当场修订。** 内核在技能被点名注入或被读取时往 `~/.wai/skills/runs.jsonl` 记
`{slug, thread, turn}`(turn 与岛收到的 turn id 一致)。一轮正常结束后,岛按 thread + turn 查这一轮用过的 WAI 技能
(`IslandViewModel.usedWaiSkills`),有就在同一线程跑一轮静默 `<island_notice kind="skill_revise" body="hidden">`:同一个助手刚走完这条路,
对照着决定改不改;要改就调岛内工具 `skill_revise(slug, body, reason)`(后端 `teach.py revise` →
`skill_store.revise_in_place`,保持状态、版本加一、旧版进 `.history`),不改或任务还没做完就静默结束。

触发条件:这一轮不是岛自己的静默轮(通知、收尾整理、修订本身都是静默轮,不会自我触发)、没有报错、会话仍空闲且没有更高优先级的内部工作
(有就先发用户的,不插修订轮)。此外通过 `SessionCenter.skillsNeedingRevision` 按技能状态与步骤结果过滤:
本轮存在失败步骤时,用到的全部 WAI 技能都触发修订;本轮零失败步骤时,仅对草稿期技能(`SkillStore.isWaiDraft`,非 `adopted`/`verified`)触发修订,
成熟技能顺跑不再每轮空检。第三方技能不花这笔。

删除:`fastpath.py` 与其测试(后台快速路径)、`propose_skill_revision` 工具与确认卡(`pendingSkillRevision` 及卡片视图)。
`note_skill_run` 保留(skill_score 用它做时间窗归因)。

## Consequences

- 新蒸馏的技能下一次起内核就能用上;每次用过之后在上下文最全的时候被修订,不再依赖后台重建轨迹。
- 修订在下一轮生效(内核在回合开始时重读技能)。
- 首次启动会把现有 17 条 WAI 草稿迁进根目录,它们的 description 从此常驻每个会话的技能清单;其中有几对近似重复
  (如 `ssh-aliyun-disk-check` 与 `check-aliyun-server-disk-usage`),没有自动合并。
- `score_evolve_skills` / `skill_score.py` 仍只给已采纳的技能打分;草稿靠会话内修订迭代,不打分。
- 测试:Swift `SkillRevisionTests`(本轮用过的 WAI 技能识别、修订轮紧随其后且隐藏正文不留气泡、迁移跳过停用与第三方、
  停用与启用往返),Python `skysight/test_skill_store.py`(草稿落根目录、第三方不覆盖、覆盖与修订留历史、状态只改 meta、迁移规则)。
- 相关:[删除配方车道](../simplification/2026-10-28-remove-recipe-lane.md)。
