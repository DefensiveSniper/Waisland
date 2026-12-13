# Agent Note: 删除配方车道,做法沉淀只走技能

Status: implemented

## Problem

蒸馏有两个载体:配方(通用做法,TOML,带闸门与信任阶梯,可被「挣来的自主权」自动放行)和技能(SKILL.md,
内核原生加载)。实际使用里配方没有积累:2026-10-28 盘点,`~/.wai/evolve/recipes` 只剩 2 条 8 月 24 日以前的
「未验证」候选,实战计数 `battle_passes` 为 0、自动放行 `autonomy_uses` 为 0,`approvals.jsonl` 129 条全是人工点击;
20 次蒸馏里只有 3 次产出配方。这 2 条配方却每次起内核都拼进指令,其中「定时提醒」那条教模型用后台 sleep 硬等,
和定时任务机制冲突。闸门、信任阶梯、自动放行、`run_recipe` 工具、设置面板的配方列表都在为一个空库运转。

## Decision

删除配方车道,做法只沉淀成技能:

- 蒸馏 prompt 改为 `skill_extraction.md`,只产技能(通用做法或专用流程皆可),失败分支写进「已确认的死路」一节。
  `refine.py` 只解析 SKILL.md(`parse_skill`),`distill.py` 去掉配方组装与已有配方索引。
- 删除:`gate.py`、`safety.py`、根目录 `tools/evolve/promote.py`、`store.py` 的配方读写、`render.py` 的配方手册与
  「常见连招」两节(连招两端原本都是配方,配方没了它没有展示条件;连招挖掘与面板保留)、`pipeline.py` 的
  审批信任反馈、实战计数、配方精炼、闸门维护四段、`rebuild.py` 的配方搬运。
- 岛侧删除:`RecipeRunner.swift`、`RecipePreviewSheet.swift`、`run_recipe` 工具、`/recipes` 与 `/gate` 端点、
  `AppServerBridge` 的自动放行钩子与 `evolveAutoApprove` 设置、设置面板的配方节与自动放行开关。
- 保留:用户自己的审批决定照常写 `approvals.jsonl`(任务层 `tasks.py` 在读);`~/.wai/evolve/recipes/` 里的旧文件不删,
  只是不再被读。

## Consequences

- COOKBOOK 只剩首行 profile_seq、「关于你」与常用实体;每个会话的指令里不再带那 2 条过时配方。
- 「挣来的自主权」(命中已验证配方的命令自动批准)整条消失,目前没有替代;它上线四个月从未触发过。
- 测试:`test_recipe_admission.py`、`test_silent_gate.py`、`test_fastpath.py` 删除,`test_skill_distill.py`
  接替准入与阶段计数,`test_refine_parse.py`、`test_render_atomic.py`、`test_turns.py` 改写;Swift 无测试引用配方。
- 技能车道的后续改动(草稿直接加载、用过之后会话内修订)见
  [技能用过之后在会话内修订](../architecture/2026-10-28-skill-revision-in-session.md)。
