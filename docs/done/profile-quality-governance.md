# 「关于你」画像质量治理（去重灰区复核 + 注入选取改造）

- 状态：done
- 立项日期：2026-08-27
- 改动日期：2026-08-28

## 终态摘要

**问题**：profile.jsonl 211 条实测有效信息仅约 130 条；置信度量的是「屏幕出镜率」而非重要性；注入 8 席被最老的 0.96 并列条恒占（稳定排序按插入序破平），陈旧 Grok 占 2 席、偏好 0 席。

**根因（已实证）**：语义去重自动线 0.88 在生产同口径（value-only embedding）下**一对都不触发**——真实近义对余弦全落在 0.75–0.88。去重失灵还偷走 confirmations（mac-helper 证据散在 4 行，归拢后 8→20 次确认）。

**修复 1（已落地）**：`profile.py` 三处——
1. 增量固结加灰区：`>=0.88` 自动并（保留）；`0.75–0.88` 攒批交画像模型判「同一事实的措辞变体」（`_adjudicate_same`，失败/缺裁一律 diff 保守保留）；跨类别铁律不变。
2. `--consolidate` 存量合并命令：同类别全对判定 → union-find 聚簇 → 幸存者（remember 优先 > 确认多 > 新 > 长）+ 元数据聚合（provenance 并集、confidence 单调不降封顶 0.96、first_seen 取早、last_confirmed 取新）；「快照上裁决 → 重载后应用」压并发写窗口；与 pipeline 共用 `.lock`；被并 id 同步 `vx.delete`。
3. 线上已执行：214 → 187 条、14 簇零错并，向量库零残留零缺失。备份在 `~/.wai/evolve/backups/pre-consolidate-20260828/`。

**修复 2（已落地，cap=16 + reserve=4）**：`render.py` 选取改造——破平键 `(-eff, last_confirmed 新者先, -confirmations)` + 选中集内余弦 ≥0.80 去重（向量复用 `profile_graph.load_fact_vectors`，缺库退化为不去重）+ 偏好/沟通保底 4 席。线上实出 16 条：偏好/沟通 4 条全进、当前主线齐备、无陈旧。cap 裁决依据的离屏分层实测（合并后数据，可注入池 62 条）：
- cap=8（303 字）：全鲜活无重复，偏好/沟通 2 条；
- cap=12（+119 字）：净增益（AIProtein、飞书文档、专业领域）；
- cap=16（+184 字）：半好半冗（鸿蒙项目/ZUST 有价值；Microsoft Edge、工具清单条是残留近义）；
- cap=24（+444 字）：7 月陈旧批全数回流（Grok、智能家居、打包条），不推荐；
- **保底随 cap 缩放（reserve=cap/4）显著提升丰富度**：cap=24/reserve=6 时「沟通风格」「幻灯片来源」等行为偏好进场且总体积不涨（顶掉的是陈旧条）。

**已否证的死路**：
- 「调低自动阈值就能解决去重」——0.75–0.88 带内混着大量必须保留的相关-不同对（单工具 vs 工具清单、用什么 vs 怎么用），纯阈值无解，必须 LLM 复核。
- 「离屏借岛子进程环境拿 CPA key」不可依赖——空闲会话被掐后无子进程；本次线上合并改用离屏缓存裁决（内容未变则裁决可复用），生产命令在岛环境（env 注入）下自然可用。

**遗留**：
1. 注入 16 条里 Edge 两条并存（「Edge浏览器」/「Microsoft Edge」value-only 余弦仅 0.688，够不着灰区也够不着选中集内去重线）——embedding 盲区对，可手动 forget 一条或等原子化拆分收口。
2. 工具打包条（「常用开发工具」×6 变体）与跨类别近义对（个人博客 cont/iden）按设计不并，需另行原子化拆分。
3. 置信度「出镜率≠重要性」倒挂未动（偏好保底席位只是缓解）。
4. 重打包后首次派生 helper 会弹一次 Keychain vault 授权（cdhash 变更，已知模式）；岛进程未重启，Swift 无实质变更、bundled 工具按派生即读新文件生效。

## 过程日志

- 2026-08-27：全库质量评估（211 条统计画像 + 逐条通读 + 真实向量重复对余弦实测）；离屏测试修复 1+2：生产同链路（`run_profile_turn` → 隔离 app-server → CPA，模型 gemini-3.7-flash-high）跑 90 灰区对裁决全有效，211→184 零错并；选取三组对照（现状复现 COOKBOOK 逐条一致 / 只改选取 / 叠加合并）。产物：scratchpad offtest（verdicts.json 可复查）。
- 2026-08-28：cap 8/12/16/24 分层对照 + reserve 缩放变体（结论入摘要）。修复 1 落地：`profile.py` 加 `DEDUP_GRAY`/`_adjudicate_same`/灰区攒批/`consolidate()`/`--consolidate`（与 pipeline 同锁）；evolve 7 测试套件全绿。线上执行存量合并：备份 → 缓存裁决驱动（90/90 命中，今晨新增 3 条未成灰区对）→ 214→187 → 验证（id 唯一、fact 向量 187 恰等、零残留零缺失、recall 冒烟通过）。commit 7e323d9。
- 2026-08-28：修复 2 按 cap=16+reserve=4 落地 `render.py`（破平键/保底席/选中集内去重，向量复用 profile_graph）；4 测试套件绿；线上 187 条实出 16 条验证通过（偏好 4 条全进）；`pipeline.py --render-only` 重渲 COOKBOOK 即时生效（instructions-merged.md 由岛在会话启动时合并，无需重启）；`build-app.sh release` 重打包（Swift 走缓存 0.16s、helper 与昨日同源拷贝、稳定证书签名），bundle 内 profile.py/render.py 双修复核验在场。
- 2026-08-28：开发者确认交付，归档 done。
