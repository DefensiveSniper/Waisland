# 技能快速路径:把跑通的回合写回成一次 exec 的脚本

Status: implemented

> 2026-10-28 起被 [技能用过之后在会话内修订](2026-10-28-skill-revision-in-session.md) 取代:后台快速路径(`fastpath.py`)已删除,
> 写回改在用过技能的那个会话里当场做。下文是当时的决定与理由,留作参考。

## Problem

skill 车道只打分、不学习。`runs.jsonl` 记录每轮在跑哪条技能,`skill_score`/`score_evolve_skills`
据此升 verified 或标 needs_refine,但没有任何环节把成功回合实际走通的操作写回技能。技能停留在
teach 蒸馏出的散文,每次都由模型一步一往返重新摸索。2026-10-20 网易云点歌两轮(周杰伦/许嵩)
都读了 `search-artist-play-all-songs`,仍各花 15/23 轮(158s/360s),工具实耗只有 6s/22s。
散文里还写着「按截图定位、不使用 element_index」,与实测走通的 AX 路径相反;回合中途的回写
全凭模型自觉,写回的仍是散文,还保留了这条错误指引。

## Decision

- 新增 `app-desktop/tools/evolve/fastpath.py`,挂在 pipeline 的 `score_evolve_skills` 之后
  (`--no-refine` 时跳过)。每轮最多 1 次模型调用,按 turn 记账于 `state.fastpath`。
- 候选:`runs.jsonl` 中挂了**自产且已采纳**技能(origin ∈ wai-playbook/wai-evolve)的回合;
  `ep_<turn>` 的 outcome ∈ {clean_success, minor, struggle_success} 且未被 👎。episode 还没
  入账就等(3 天后作废);技能文件比该回合新则判 older-version 跳过(那轮跑的是旧版本)。
- 需要动手:needs_refine / 没有快速路径 / 这轮没走快速路径 / 走了但超过 4 轮。
  「走了」= exec 输入里出现脚本首行标记 `// fastpath:<slug>`。
- 抽取:按 turn_id 切 rollout,收 computer 与 exec 调用;从此前的观察(树行与 elements JSON)
  把 element_index 解析回「角色 标签」,空容器补上子孙文字(卡片=空 Group ⟨含 =歌手：X⟩)。
- 产物:`<<<FASTPATH`(`## 快速路径` + 唯一的 js 块)、`<<<FACTS`(`## 已验证的界面事实`)、
  `DROP:` 逐字删除的矛盾行。哨兵定界与内容语法正交(沿用 evolve skill 车道的教训)。
- 完整性闸:围栏成对、恰好一个 js 块、首行标记、有 computer 调用与 JSON 输出、不写死
  element_index、不用坐标点击、每处 find_elements 之前三行内先 get_app_state(该动作只搜缓存)、
  node 在就做语法检查。被拒的原因带进下一次重试的 prompt,同一回合最多 2 次。
- 防空转:合并后与原文完全相同就不回写(否则成效分清零,技能永远挣不回 verified);
  app-server 不可用或超时/空回不计入重试次数。
- 回写:旧版存 `<slug>/.history/SKILL.v<N>.md`(不叫 SKILL.md,loader 不会误加载),再走
  `revise_in_place`(版本 +1,成效分清零,verified 回落 adopted 重挣)。`revise_in_place` 顺带修了
  回写时丢 `metadata.origin`、拿 title 冲掉 description 的问题(teach 的「更新技能」卡片同受益)。
- 内核:code mode 里没截图的 `get_app_state` 正文从 `result` 改放 `tree`,与 output_schema 一致
  (`ActionResult::State.image_url` 改为 `Option`,直调面无截图时仍是纯文本,逐字不变;batch 同修)。

## 学习效果的判定

将同一任务的受阻分支与最终成功路径配对。工具调用成功只说明某一步执行成功，不能替代任务验收。轨迹缺少可核实的完成依据时保留为候选。比较注入效果时固定模型、任务、输入和评判口径，只切换待评估的上下文，分别观察成功率、调用数与消耗。

## Alternatives considered

- **复活 recipe 车道**:用户已裁决 learned 全走 skill 车道,不重开。
- **让模型重写整份 SKILL.md**:改动面不可控,容易丢人工内容;改为快速路径整段替换 + 事实段替换
  + 逐字 DROP,其余散文原样保留。
- **回写成草稿等人工采纳**:与「使用技能的是 WAI,沉淀不该推给用户」相悖;改为原地修订 + 历史
  版本可回滚 + 成效分清零重挣。
- **靠 `wait condition=element_exists` 轮询**:实测在网易云上会 `live AX observation exceeded its
  deadline`,脚本统一用 get_app_state + find_elements 轮询。

## Verification

- `test_fastpath.py` 16 例(夹具=周杰伦那轮的 rollout,去图并裁剪大树),evolve 其余测试无回归。
- 真实模型回放:子代理充当蒸馏模型,喂许嵩那轮轨迹 + 改造前的散文版技能。第一版产物因轮询前
  不刷新缓存被闸门拦下(据此补了 API 说明与闸门),第二版因坐标兜底被拦,第三版通过;
  删掉了两条矛盾行,脚本阶段与手写版一致,在 node 桩子上跑通(含第一次回车被吃掉的分支)。
- 未做:真机执行脚本;岛内蒸馏模型(钥匙串里的 Key)实测。
