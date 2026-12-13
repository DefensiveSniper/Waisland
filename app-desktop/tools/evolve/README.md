# app-desktop/tools/evolve — wai 的学习管线

从真实会话里学两样东西:**「关于你」画像**(注入给每个会话)和**技能**(挣扎后成功的做法,
由内核原生加载)。架构全文见 [`docs/Architecture/memory-and-evolve.html`](../../../docs/Architecture/memory-and-evolve.html),
全局信息流见 [`docs/Architecture/information-flow.html`](../../../docs/Architecture/information-flow.html)。

2026-10-28 起做法沉淀只有技能一条车道:配方库、闸门、信任阶梯与「挣来的自主权」已删除;
技能草稿直接放在 `~/.wai/evolve/skills/<slug>/` 被加载,用过之后由岛在同一会话里发起修订轮当场改,
后台不再改技能。

## 自动运转

```
./pipeline.py                # 一次调用 = 一轮完整固结(幂等、flock、增量)
./pipeline.py --status       # 看状态:episodes / 挣扎 / 技能 / 画像 / 上轮动作
./pipeline.py --render-only  # 只重建 COOKBOOK,不学习、不调模型(面板删画像条目后调用)
```

一轮固结 = 捕获新增完整 turn(turn_id 去重;纯聊天轮也进 `turns.jsonl`)→ 摄取 👍/👎 → 摄取内核事实
(`kernel-facts.jsonl`)→ 重算任务层 `tasks.jsonl` → 技能蒸馏(挣扎后成功、价值够的回合,每轮最多 2 条交模型)→
技能成效打分 → 连招与实体 → 画像固结 → 向量索引 → 渲染 COOKBOOK → 知识库维护 → 写 `status.json` + `evolve.log`。

**触发源**:① island 启动 5s 后后台跑一轮;② 设置里打开自动化后每 6 小时一轮(默认关)。应用退出即停止。

## 文件

| 文件 | 作用 |
|---|---|
| `pipeline.py` | 自动运转器(上面那段)。state.json 水位 / status.json 可观测 / evolve.log 审计。 |
| `turns.py` | rollout 协议解析:按真实 task 边界把会话拆成 TurnTrace。 |
| `episode.py` | TurnTrace → episode(意图、挣扎指标、胜出步骤、失败分支)。 |
| `tasks.py` | 任务层:同线程相邻回合按纠正/延续/追问合并成任务;知识库从这里蒸馏提案。 |
| `struggle.py` | 蒸馏触发判定:`is_struggle_success` + `value = 频率 × 挣扎度`。 |
| `distill.py` | 蒸馏准入(`worth_distilling`)与对抗式 prompt 组装。 |
| `skill_extraction.md` | 对抗式蒸馏 prompt:只产技能(通用做法或专用流程),死路写进「已确认的死路」。 |
| `refine.py` | 后台模型回合(蒸馏模型 / 后台摘要模型)与技能蒸馏落盘(`skill_store.write_draft`)。 |
| `profile.py` | 「关于你」画像:唯一写入口 `commit()`、更新历史 `profile-history.jsonl`、remember/forget/history。 |
| `sensor.py` | 读内核记忆抽取的 raw_memory(画像固结的会话摘要层)。 |
| `render.py` | 渲染 `~/.wai/evolve/COOKBOOK.md`:首行 profile_seq + 「关于你」+ 常用实体。 |
| `vindex.py` / `recall.py` / `embed.py` | 向量库、按需召回、embedding 客户端。 |
| `routines.py` / `entities.py` | 连招挖掘(只进面板)与常用实体(进 COOKBOOK)。 |
| `profile_graph.py` | 记忆图谱用的事实相似度(只读)。 |
| `rebuild.py` | 从原始 rollout 重建轮级派生数据;保留蒸馏水位、内核事实与画像。 |
| `store.py` | episodes / turns 的追加与按 id 原地替换。 |

技能的存储与状态在 `../skysight/skill_store.py`(草稿、采纳、验证、`.history` 旧版、停用区 `.drafts/`);
会话内修订的触发在岛侧 `IslandViewModel+SkillRevision.swift`,写回走岛内工具 `skill_revise` → `teach.py revise`。

## 测试

```bash
for t in test_*.py; do python3 "$t"; done
python3 ../skysight/test_skill_store.py
```

仓库根的 `tools/evolve/analyze.py` 是手动的发现报告(扫 `~/.wai/sessions`,出「挣扎→成功」清单)。
