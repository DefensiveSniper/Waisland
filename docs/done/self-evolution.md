# wai 自进化系统设计 (Self-Evolution)

> 状态:设计草案 · 2026-06-10
> 目标:让 wai 从「每次重新摸索」变成「摸索一次、永久学会」——根据本机用户的使用习惯,
> 自动把挣扎→成功的轨迹固结成**经过验证的本地资产**(recipe / preference / entity / skill),
> 并通过「挣来的自主权」兑现成「问得越来越少、越来越懂你」。

---

## 0. 核心论断

1. **学习的单位是「挣扎→成功」的 diff,不是整条轨迹。** 失败的分支是负样本,它让 recipe 下次不再被同样的诱惑带偏。
2. **关键不是「记住」,是「验证后记住、并持续重验」。** 未验证的经验会腐烂、会误导;验证过的资产不会。
3. **70% 的底座已存在。** 本设计 = 复用现有 crate + 补三块缺失,而非另起炉灶。
4. **引擎编译进产品,内容留在本地。** 通用技能进核心(seed),私人/特定环境的技能本机日积月累(learned),learned 运行时覆盖 seed。
5. **「越来越懂你」有机械形态**:trusted recipe 越多 → 审批弹窗越少(earned autonomy);preference/entity 越全 → 指代消歧越准。

### 已有 vs 待建

| 能力 | 现状 | crate / 文件 |
|---|---|---|
| 轨迹捕获 | ✅ 已有 | `wai/rollout-trace`,`~/.wai/sessions/rollout-*.jsonl` |
| 轨迹解析(工具序列/快慢路/失败分类) | ✅ 已有 | `tools/eval/score.py` |
| 记忆固结泵(两阶段,Phase 2 已产 `skills/`) | ✅ 已有 | `wai/memories`(read/write),`~/.wai/memories/` |
| 产物装载(skill loader/injection/render) | ✅ 已有 | `wai/core-skills`(`SKILLS_DIR_NAME="skills"`) |
| 机检 postcondition + A/B 重放 | ✅ 已有 | `tools/eval/{tasks.jsonl,run.py,score.py}`(`verify` 字段) |
| 审批粒度钩子 | ✅ 已有 | `AppServerBridge.policy(for:)` + `handleApprovalRequest` |
| 实体关系图存储 | ✅ 已有 | `wai/agent-graph-store` |
| **recipe 产物类型**(结构化/可参数化/带 verify)+ 验证闸门 + 信任阶梯 | ⬜ 待建 | 新 `wai/evolve` |
| **本地 thumbs 信号**(👍/👎,落本地、不走 Sentry) | ⬜ 待建 | Swift `AppServerBridge` + `Views/` |
| **earned autonomy**(信任级别 → 审批粒度) | ⬜ 待建 | `AppServerBridge` + app-server |
| **preference / entity 层**(个人语义记忆) | ⬜ 待建 | `wai/evolve` + `agent-graph-store` |

> ⚠️ 注意区分:`wai/feedback` 是 **Sentry 云端 bug 上报**(分类 `good_result/bad_result/bug/safety_check`),
> **不是**本地学习信号。本设计的 👍/👎 必须新接一条本地通路,绝不复用这条云路径(违反 local-first)。

---

## 1. 闭环架构

```
                         ┌──────────────────────────────────────────────┐
                         │                  本机 (local-first)            │
  用户 turn ──► app-server agent ──► 工具调用(快路 osascript/defaults     │
     ▲                  │            · 慢路 computer/AX · MCP)            │
     │                  │                     │                          │
     │             ① 捕获 Capture       rollout-*.jsonl                  │
     │                  │                     │                          │
     │             ② 信号 Signal  ◄── 👍/👎 · approval accept/cancel     │
     │                  │            · verify PASS/FAIL · struggle 指标    │
     │                  ▼                     │                          │
     │             episodes.db ──③ 触发 Trigger(异步, turn 边界后)        │
     │                  │                     │                          │
     │             ④ 蒸馏 Distill (扩展 memories Phase 1, 对抗式自检)      │
     │                  │            └─► candidate recipe/profile/entity   │
     │                  ▼                     │                          │
     │             ⑤ 验证 Verify ──► tools/eval run.py 重放 verify        │
     │                  │            candidate → verified → trusted        │
     │                  ▼                     │                          │
     │             ⑥ 入库 Store  recipes/ · profile/ · entities/          │
     │                  │            (memories Phase 2 固结 agent 落盘)    │
     └──⑦ 检索 Retrieve ◄── turn 开始前按 app+intent 注入 top-K            │
                        │   + earned autonomy: trusted → 自动放行          │
                   ⑧ 维护 Maintain: 衰减 · 漂移再验证 · 冲突合并 · GC       │
                         └──────────────────────────────────────────────┘
```

七个阶段逐一展开。

---

## 2. ① 捕获 (Capture)

**数据源(已有,直接复用):**
- `~/.wai/sessions/rollout-*.jsonl` — 真实刘海会话流(`originator = wai-island`)。
- `wai/rollout-trace` — 「先观察后解释」的结构化轨迹(需 `CODEX_ROLLOUT_TRACE_ROOT`,可选开)。
- `tools/eval/score.py` — **已能解析**工具序列、快路(shell)vs 慢路(computer/AX)、失败原因分类、慢路往返分布。把它的解析逻辑移植/抽成 `wai/evolve` 的 episode normalizer,不要重写。

**Episode 记录(写入 `episodes.db`):**

```jsonc
// 一个 turn = 一条 episode
{
  "episode_id": "ep_...",
  "thread_id": "...", "turn_id": "...",
  "intent_raw": "把屏幕调暗一点",
  "intent_norm": "display.brightness.set",      // 归一化意图键(用于频率/检索匹配)
  "app": "System Settings",
  "steps": [
    { "tool": "shell", "path": "fast", "arg_digest": "osascript -e 'tell app ...'",
      "ok": false, "error": "execution error: ... (-1728)" },
    { "tool": "computer", "path": "slow", "arg_digest": "click(...)",
      "ok": false, "error": "AX element not found" },
    { "tool": "shell", "path": "fast", "arg_digest": "brightness 0.3",
      "ok": false, "error": "command not found: brightness" },
    { "tool": "mcp.waisland", "path": "fast", "arg_digest": "set_brightness(0.3)",
      "ok": true, "error": null }                // ← 成功分支
  ],
  "struggle": { "errors": 3, "slow_roundtrips": 1, "duration_ms": 18400, "outlier": true },
  "approvals": [ { "action": "...", "decision": "accept" } ],
  "signal": { "thumb": null, "verify": null, "self_assessed": "success" },
  "outcome": "success_unverified",
  "created_at": "2026-06-10T...", "os_build": "Darwin 25.5.0"
}
```

`arg_digest` 做**脱敏摘要**(沿用 memories 的 secret 红action),原始参数不入库或单独加密。

---

## 3. ② 信号 (Signal) — 成功是「反馈 + 自分析」合成出来的

成功信号不靠单一来源,而是分层合成。**绝不让 agent 当自己唯一的裁判**——刚挣扎完的 agent 有「宣布胜利」偏向。

**信号优先级(高→低):**

| 信号 | 来源 | 强度 | 落点 |
|---|---|---|---|
| 机检 postcondition | recipe 自带 `verify` shell → PASS/FAIL | 最强(客观) | 直接定 verified |
| 用户显式 👍/👎 | Island 回复右下角拇指按钮 | 强(高精度低召回) | `signal.thumb` |
| approval 决策 | `handleApprovalRequest` accept/cancel/修改 | 中(隐性) | `episode.approvals` |
| 无纠正 | 下一条 user 消息非纠正 | 弱(召回兜底) | 隐性 success |
| agent 自评 | 对抗式自检 prompt | 仅产 candidate | `signal.self_assessed` |

**👍/👎 按钮(Swift 侧):**
- 位置/样式:回复气泡右下角,与现有复制按钮同款;朝上/朝下两个拇指。
- 通路:`AppServerBridge` 新增 `recordFeedback(turnId:thumb:)` → 写本机 `episodes.db`。
- **明确不调用 `wai/feedback`(Sentry)。** 这是本地学习标签,不是云端 bug 上报。
- 归因坑:turn 级拇指评的是**整条回复**,落不到具体子步。处理:👎 落在**有挣扎记录**的 turn 上时,才触发「一句话收窄追问」或用 `steps[].error` 结构定位是哪一步。

**三类纠正分流(决定写哪个库):** 👎 + 后续消息经蒸馏判别:
- **procedure 错**(做法不对)→ 修/弃 recipe
- **preference 错**(做法对,默认值不对,如「我要更暗」)→ 交「关于你 / profile」大脑(模型固结)
- **entity 错**(指代解错,如「不是这个文档」)→ 写 `entities`

**演化:** 攒够 (episode → 好/坏) 标签后,训一个**本机轻量成功分类器**,让 agent 越用越少问。起步靠问,终点靠预测。

---

## 4. ③ 触发 (Trigger)

异步,在 turn 边界(`turn/completed`)之后后台跑,**不阻塞用户**。复用 `memories` 的 startup-claim/lease 机制避免并发重复。

**正向触发(按价值):**
1. **挣扎→成功(主信号):** `struggle.errors ≥ 2` 或 `slow_roundtrips ≥ N` 后成功。
2. **高频重复:** 同 `intent_norm` 跨 session ≥ K 次。
3. **显式:** 👍/👎 或用户纠正。
4. **延迟离群:** `struggle.outlier` 且成功。
5. **新域首成:** 某 `app` 下第一次成功(无 recipe 覆盖)。

`value = 频率 × 挣扎度 × 时近性`,过阈值才进蒸馏。

**反向触发(明确不学):** 一次调用就成的 trivial;结果无法验证的 turn(不铸 recipe,最多记 prose skill);已有 recipe 覆盖的意图(走再验证而非新建)。

---

## 5. ④ 蒸馏 (Distill) — 扩展 memories Phase 1

在现有 Phase 1(`rollout → raw_memory`)旁加一个 **recipe 抽取器**。Phase 1 现在产 `raw_memory`/`rollout_summary`/`rollout_slug`;新增结构化产出 `candidate_recipe`。模板挂在 `wai/memories/write/templates/memories/`(与现有 `stage_one_system.md` 并列加 `recipe_extraction.md`)。

**蒸馏 prompt 的硬要求(对抗式):**
- 剥掉失败分支,抽出**最小成功序列**。
- **参数化**:标出哪些是变量(亮度值、文件名)、哪些是常量。
- 写 `precondition` / `postcondition`,**postcondition 必须是可机检的 `verify` shell**;写不出 → 不铸 recipe,降级为 prose skill 或 preference。
- 记 `known_failures`(看到的 error + 含义)作为**负知识**。
- 自检:被要求列「我可能哪里没真正成功」的理由,而非给成功找借口。
- **可逆性分级**:`read_only` / `reversible` / `irreversible`。

**单样本不铸造(induction):** 第一次挣扎→成功**只存 candidate episode**,记「我摸到过一条路」。**第二次同类命中**才归纳参数化——两个例子才能分清什么是变量。`irreversible` 类永远人工确认。

**recipe schema (`~/.wai/evolve/recipes/<app>/<slug>.toml`):**

```toml
[meta]
slug = "display.brightness.set"
intent = "把屏幕亮度设到某个值"
app = "System Settings"
reversibility = "reversible"           # read_only | reversible | irreversible
trust = "candidate"                    # candidate | verified | trusted
created_from = ["ep_a1", "ep_b2"]      # provenance:来源 episodes,可回滚
source = "learned"                     # learned | seed
version = 3
last_verified = "2026-06-10T..."
os_build = "Darwin 25.x"               # 漂移检测基准

[run]
kind = "shell"                         # shell | jxa | applescript | mcp | tool_seq
# {{level}} 是参数;0.0–1.0
script = "osascript -e 'tell application \"System Events\" ... {{level}} ...'"

[[params]]
name = "level"; type = "float"; min = 0.0; max = 1.0

# postcondition:复用 eval 的 verify schema —— 一条 echo PASS/FAIL 的 shell
[verify]
cmd = "..."                            # 读回亮度并 grep,echo PASS/FAIL

# 负知识:别再试这些
[[anti]]
tried = "brightness CLI"; fails_with = "command not found"; note = "本机未安装,别试"
[[anti]]
tried = "System Events UI scripting"; fails_with = "AX -1719"; note = "需 AX 授权且脆"
```

**产物落盘** 复用 `memories` Phase 2 的 consolidation agent(no-approval / no-network / local-write-only)——它已经会写 `skills/`,扩展它同时写 `recipes/`、`profile`、`entities`,并保持 `~/.wai/memories/.git` 基线一致。

---

## 6. ⑤ 验证闸门 (Verify) — 复用 tools/eval

candidate recipe 的 `[verify].cmd` **就是一条 eval task**(schema 完全一致:`{id, app, prompt, verify}`)。

**验证流程:**
1. 把 candidate 的 prompt+verify append 进 `tools/eval/learned-tasks.jsonl`。
2. `run.py` 用 `wai-app-server`(注意:产品用的是 app-server,不是 exec;给 run.py 加 app-server 后端)重放 → 跑 `verify` → PASS/FAIL。
3. 仅 `read_only` + `reversible` 可自动重放;`irreversible` 永远人工确认,**不自动 trust**。

**信任阶梯:**

| 级别 | 条件 | 使用方式 |
|---|---|---|
| `candidate` | 自评成功 / 单样本 | 不裸用;仅作探索提示(shadow) |
| `verified` | `verify` PASS ≥ M 次(或 shadow 比对通过) | 优先用,但保留探索 fallback |
| `trusted` | verified + 可逆 + 用户未否决 | 无 fallback 直接用 + 自动放行审批 |

**漂移再验证(维护):** macOS 升级会移动 UI / 改 AppleScript 字典。`scheduled-tasks` 周期性重跑 trusted recipe 的 `verify`,FAIL → 降级到 candidate + 放开重新探索 → 学新路。**维护比创造更重要。**

---

## 7. ⑥⑦ 入库与检索 (Store + Retrieve)

**装载(两条路,先做 a):**
- **(a) recipe 渲染成 skill** → 走 `core-skills` 现成的 `injection.rs`/`render.rs` 注入。最省事:`SkillMetadata` + `SkillPolicy.allow_implicit_invocation=true`,放进 `skills/` 根。
- **(b) 高频 recipe 升一等 tool** → 内置 "recipe runner" 工具,按 `intent_norm` 直接执行确定性脚本,模型连想都不用想。只给**最高频、稳定**的几个晋升名额(tool schema 常驻占 context)。

**检索(turn 开始前):** 复用 `memories` read 注入点(`read/templates/memories/read_path.md` 那条通路):
- **recipe**:按 `app` + `intent_norm` **结构化精确匹配** top-K 注入(要确定性命中,别只靠模糊向量)。
- **profile(关于你) / entity**:走 **embedding 个人向量库**(模糊语义匹配)。
- **渐进披露**:index(name+description)常驻 context,body 命中才载入(`core-skills` 本就是这套)。

**目录布局(本地、私有、可加密、永不上云):**

```
~/.wai/memories/                # 已有,git-baselined
  MEMORY.md  raw_memories.md  rollout_summaries/  skills/
~/.wai/evolve/                  # 新增
  episodes.db                   # SQLite:每 turn 一条 episode + 信号
  recipes/<app>/<slug>.toml     # recipe 库(learned)
  profile.jsonl                 # 「关于你」事实(模型固结;原 preferences.jsonl 惯用值层已移除)
  entities.jsonl                # 别名/指代 → referent(+ agent-graph-store 关系图)
  index.sqlite                  # profile/entity 的 embedding 索引
  anti/<app>.toml               # 负知识
seed(出厂,编译进产品)            # app bundle / core-skills 内置 seed recipe
```

learned 运行时**覆盖** seed;升级换 seed 时**绝不 clobber** learned。

---

## 8. ⑧ 兑现:Earned Autonomy(挣来的自主权)

「相处越久越懂你」的机械形态 = **信任级别决定审批粒度**。

**现状(`AppServerBridge.swift`):** `policy(for: mode)` 在 `thread/start` 设全局 `approvalPolicy`:
- `.ask` → `untrusted`(每个非只读动作都问)
- `.auto` → `never`(全自动沙箱)
- `.bypass` → `danger-full-access`

**扩展:per-action 信任。** 在 `handleApprovalRequest` 里查本地 recipe store:
- 命中 `trusted` 且 `reversible/read_only` recipe → **自动 accept**(不弹窗)。
- `novel` / `irreversible` / 无匹配 → **仍 gate**(弹窗问)。

**体感:** trusted recipe 越积越多 → 弹窗越来越少 → 用户**亲眼感到 wai 越来越笃定**。这同时解掉 app-server 交互模式的**审批疲劳**。

**实现顺序:** 先在 **Swift 侧**做快路(`handleApprovalRequest` 查 recipe trust);后续可下沉到 **app-server 侧** approval pre-filter(更干净,但要改 Rust `app-server-protocol` 的 `CommandExecutionRequestApproval` 处理)。

---

## 9. 关于你 & 实体层(personal-semantic memory)

「了解你」的大头不是「会做事」,而是「懂你怎么要」——**这部分天生只能本地、永远进不了核心**,正好印证 seed/learned 切分。

> **偏好层(惯用值)已移除(2026-06-27)。** 早期 `prefs.py` 用确定性正则从重复参数值学「惯用值」(某配方 `{{param}}` 的默认值),触发条件苛刻、实测长期空跑(`preferences.jsonl` 为空);已被更通用的「关于你 / profile」大脑取代——模型从每次会话蒸馏自由文本事实(身份 / 偏好 / 在做的事),跨会话固结进 `profile.jsonl`,经 embedding 向量库检索。下文只保留实体层。

```jsonc
// entity / alias:指代消歧,走 embedding 向量库
{ "alias": "那个文档", "referent": "~/Work/Q2-plan.md",
  "type": "file", "confidence": 0.7, "last_confirmed": "2026-06-09" }
```

- 实体关系图复用 `wai/agent-graph-store`(已有 `types/local/store`)。
- **遗忘是 feature**:衰减 + 再确认,过期降权(用户换工作、重命名文件夹)。只增不减的向量库 = 垃圾抽屉。

---

## 10. 用户可见 & 可编辑(信任的兑现)

贴现有 8-section 卡片式 Settings,加一个「**wai 学到的关于我**」面板:
- 列出 recipe / preference / entity,**可读、可改、可删**。
- 用户手动改一条 = 比任何 👍/👎 都干净的训练标签;删一条 = 兑现 local-first 的「我能删」。
- 每条 artifact 显示 `provenance`(来源 episode)+ 版本,可回滚。
- **Kill switch**:一键停用整个 learned 层,回落到 seed(出问题时的安全阀)。

---

## 11. 冷启动 & 安全

**冷启动(决定飞轮有没有机会转):**
- **seed 库**:把 `tools/eval/tasks.jsonl` 那 24 条已验证任务**升格成出厂 recipe**,兜住 day-1 高频需求。
- **「watch me learn」**:不会的事坦诚暴露——「这个我第一次干,让我摸一下,下次就记住了」。把早期笨拙从 bug 变成**用户看着关系形成**的 feature。

**安全 / 治理(自写工具的 agent 是风险面):**
- recipe **绝不存明文密码** → 引用 Keychain;`~/.wai/evolve/` 可选 at-rest 加密。
- 可逆性分级 + `irreversible` 永不自动 trust + provenance + kill switch。
- 蒸馏/固结 agent 沿用 `memories` 的 no-network / local-write-only / no-approval 隔离。
- 负知识(`anti/`)防止重复踩同一个坑。

---

## 12. 分阶段落地(映射到真实 crate / 文件)

### Phase 0 — 度量先行 ✅ 已完成
`tools/eval` baseline(`baseline-2026-06-09.md`)。结论:瓶颈是**快路脚本错误**,撬动点 = 验证过的快路 recipe。本系统就是自动生产它们。

### Phase 1 — MVP:Verified Recipe Cookbook 🟡 骨架已建并验证(2026-06-10)
> 构建报告见 [`self-evolution-BUILDLOG.md`](self-evolution-BUILDLOG.md);真实数据发现见 [`self-evolution-FINDINGS.md`](self-evolution-FINDINGS.md)。
> 后台模型运行时与 App 内自动化现行契约见 [`background-app-server-runtime.md`](background-app-server-runtime.md)。
> 实现取舍:`episodes.db` 改为 **append-only JSONL**(workspace 无 rusqlite,且更贴 rollout-trace);存储跨 Python/Rust 互读。
- [x] crate `wai/evolve`:episode/recipe store + struggle 检测 + 触发判定(`cargo test` 10 passed,example 证两层互读)。
- [x] episode normalizer:`Sources/tools/evolve/episode.py` 复用 `score.py` 解析(真实数据 75 eps → 21 挣扎)。
- [x] struggle 检测器 + recipe 抽取器(确定性骨架)+ `recipe_extraction.md` 对抗式模板。🟡 模型精炼蒸馏(接 `memories` Phase 1)未做——当前为确定性骨架。
- [x] **自动运转(Round 3)**:`pipeline.py` 一轮固结(幂等 watermark·thumbs 归因·verified 过期再验+FAIL 降级·活跃会话保护·island-only 噪声隔离·status/log 可观测);island 启动自动后台拉起 + App 进程内 6 小时定时器 opt-in。应用退出即停止。**闭环 ①-⑧ 全部就位且自动运转。**
- [x] 验证闸门:`promote.py` recipe→`learned-tasks.jsonl`→`run.py`;**`gate.py` 直接重放闸门已实跑(4/4 PASS→verified)**。`run.py` 已迁移到隔离 app-server 后端。
- [x] 装载:`render.py` → COOKBOOK.md(env 感知)+ `AppServerBridge.effectiveInstructionsFile()` 启动时合并注入;**端到端实证:模型逐字引用 recipe、背出 anti 死路**(改走 instructions 注入而非 core-skills,Phase 1 形态)。
- [x] Swift:👍/👎 按钮(`Views/Components.swift`)+ `FeedbackLog`→本地 `feedback.jsonl`(`swift build` 通过;**走 FeedbackLog 而非 Sentry**)。
- **未做**:embedding、tool 晋升、earned autonomy、preference/entity(见 Phase 2-4)。自动再验证已做(pipeline ⑧)。
- **验收达成(2026-06-10)**:端到端实证——gate 4/4 PASS→verified;注入后模型逐字引用 recipe(`{{level}}` 占位符都在)并背出 anti 死路;闭环自动运转,无需人手。详见 [BUILDLOG](self-evolution-BUILDLOG.md)。

### Phase 2 — 信号 + 偏好 🟡 部分完成(2026-06-10 Round 3/4)
- [x] thumbs 信号消费(pipeline 归因:👎=可疑不蒸馏、👍=价值加权)。
- [x] approval 决策信号(Round 5):accept/cancel/auto → `approvals.jsonl`;cancel×2 命中配方→撤回信任;auto 计数。🟡 三类纠正分流(需模型分类)未做。
- [x] ~~preference 起步:`prefs.py` 确定性惯用值学习(≥2 次且 ≥60% 主导)→ cookbook「未明说数值时用它」。~~ **已移除(2026-06-27)**:实测长期空跑,被「关于你 / profile」大脑取代;`prefs.py` 删除,共享工具 `load_banned`/`template_regex` 迁至 `tombstone.py`/`render.py`。
- [x] entity 起步(Round 5):`entities.py` 确定性提取(路径/App ≥2 次)→ cookbook「常用实体」+ 面板可删。🟡 embedding 向量检索待网关 /v1/embeddings(已探测 404,前置条件)。
- [x] shadow-mode M 次验证(Round 5):seed 1 次 / learned 2 次 → verified;累计 3 次 → trusted;candidate 每日限 gate 一次。
- [x] 模型精炼蒸馏(Round 5):`refine.py` 经网关精炼不可靠 candidate;对抗式拒铸已实证(`RECIPE: none`)。

### Phase 3 — 兑现 + 维护 🟡 部分完成(2026-06-10 Round 3/4)
- [x] earned autonomy:`handleApprovalRequest` 命中 verified+可逆配方(全串锚定模板匹配)→ 自动放行 + 状态条;`evolve.autoApprove` 可关。
- [x] recipe 升一等 tool(Round 5):waisland MCP 动态 `run_recipe`(只列 verified,实时再生)+ `RecipeRunner` 在 **app 进程内执行**(TCC 完整,Apple-Events 类配方由此可用);`/gate` 端点 = **生产环境验证闸门**(§13.5 终解),pipeline 自动优先。实测:tools/call 真执行并恢复状态。
- [x] 周期漂移再验证(pipeline ⑧:verified 超 7 天再验,FAIL 降级;Round 5 加白名单 app + 批次静音护栏)。
- [x] Settings「学到的关于我」面板(高级分组):概览/双开关/配方列表(信任徽章·provenance·删除=tombstone 永不学回)/偏好/连招/实体列表/打开数据目录。离屏快照实证。

### Phase 4 — 组合 🟡 起步(2026-06-10 Round 5)
- [x] routine 挖掘:`routines.py` bigram(15 分钟窗,≥2 次)→ cookbook「常见连招」(提示型,不自动执行)。
- [ ] routine 自动执行(需更高自主权门槛)、prose skill 蒸馏深化(`skills.jsonl` 已接收 refine 的 SKILL 产物,渲染层未接)。

### Phase 4 — 组合
- [ ] routine / macro 学习(高频 recipe 序列凝结成工作流)。
- [ ] prose skill 蒸馏(模糊「策略型」知识)。

---

## 13. 开放风险 / 待定

1. **慢路(computer/AX)recipe 的「确定性」弱** —— UI 会动、坐标会变。结论:**快路(osascript/defaults)才适合确定性 recipe;慢路更适合 prose skill + 坐标无关策略**。与 eval baseline 发现一致。
2. **无 verify 的 irreversible 任务** —— 成功信号测不出。这类**只学 prose skill,不铸 recipe**。
3. **参数化需 ≥2 样本** —— 单样本场景的覆盖会慢;接受这个 tradeoff(宁可慢也别过拟合)。
4. **memories Phase 2 git-baseline 与新 recipe 库的事务一致性** —— 落盘要走同一个 consolidation agent,避免两套写路径打架。
5. **后台 app-server 与前台配置漂移** —— eval/固结共享同一内核二进制，但模型、权限和启动参数仍需在测试中显式对齐。
6. **核心待确认**(实现 step 0):`wai/core` 里 memories 运行时编排的确切入口模块、`SkillScope` 是否需要新增 `Learned` 变体还是复用 `User`。

---

## 14. 一句话收口

procedure(recipe)让 wai **能用**;preference + entity 的本地积累、加上 earned autonomy 把这份了解兑现成「问得越来越少」,才让 wai **是你的**。新机器上它是空白的——但每一次被蒸馏掉的 fumble 都是永久进度,系统的全部意义就是让那条弯路**只走一次**。
