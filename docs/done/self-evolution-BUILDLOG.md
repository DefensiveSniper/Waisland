# 自进化系统 Phase 1 — 构建报告

> 2026-06-10 夜间自主作业。纪律:只新增不破坏现有构建;能编译/能运行的当场验证;无 git 提交、无外发。

---

# Round 5 — 设计全图收口:tool 晋升 · 生产环境闸门 · 模型精炼 · 信任阶梯 · 连招 · 实体

## TL;DR(全部实测)

| 设计条目 | 实现 | 实测证据 |
|---|---|---|
| **recipe 升一等 tool(§6)** | waisland MCP 动态 `run_recipe` 工具(只列 verified,菜单随 tools/list 实时再生) | tools/list 显示 4 条 verified 菜单;tools/call 真执行 volume-set 并精确恢复音量 |
| **生产环境验证(§13.5 终解)** | `/gate` 端点:script+verify 在 **Waisland app 进程内**执行(TCC 完整);pipeline 探测到新构建 island 即优先走 app 闸门 | `/gate?slug=volume-set&level=25` → PASS,音量真变 25;`/recipes` 可观测 |
| **TCC 问题闭环** | Apple-Events 类配方在 island cookbook 中指向 `run_recipe`(app 进程内授权完整),并保留 shell 死路警告 | cookbook:「调用 run_recipe,slug=set-dark(shell 跑 osascript 会被 TCC 拦,别试)」 |
| **模型精炼蒸馏(§5)** | `refine.py`:不可靠 candidate → 对抗式 prompt → 网关精炼;字段校验,产物仍是 candidate 必须过闸 | **拒铸证据**:music.play 精炼返回 `RECIPE: none`——「click 不能证明播放了晴天,没有可机检证据」,质量闸按设计工作 |
| **信任阶梯 M 次(§6)** | seed 1 次 PASS→verified;learned 2 次;累计 3 次→**trusted**;stale FAIL→降级清零;candidate 每日限 gate 一次 | 阶梯代码+状态计数就位;4 条 verified 已记 1 次历史 PASS |
| **审批信号(§3)** | Swift 记 accept/cancel/auto → `approvals.jsonl`;pipeline:cancel×2 命中配方 → 撤回信任;auto 计数=「问得越来越少」的量化 | 构建通过;摄取逻辑随 pipeline 跑 |
| **连招挖掘(Phase 4 起步)** | `routines.py` bigram(15 分钟内先后、≥2 次)→ cookbook「常见连招」+ 面板可删 | 真实数据 0 条(数据尚薄,诚实空态) |
| **实体层(§9 起步)** | `entities.py` 确定性提取(反复出现的路径/App ≥2 次)→ cookbook「常用实体」+ 面板可删 | **学到 12 条**真实实体(路径+App) |
| **夜间安全护栏** | 自动闸门只执行白名单 app(System Settings 等);批次期间强制静音;模型精炼产物绝不直接 trusted | — |

## 关键发现

- **你的 island 正在跑且占用 8731**——所有今晚的 Swift 改动(run_recipe/gate/面板/autonomy/注入)**重启 island 后生效**;测试全程用 `WAI_EVOLVE_PORT=8732`(当时名 MH_EVOLVE_PORT,已更名)隔离,没动你的实例。
- 网关**无 /v1/embeddings**(404)→ entity 层以确定性+关键词形态落地;向量检索列为前置条件。

## 新文件(Round 5)

`Sources/tools/evolve/{refine,routines,entities}.py` · `Sources/Waisland/Support/RecipeRunner.swift` · EventKitHTTPServer 扩展(run_recipe/`/gate`/`/recipes`/`WAI_EVOLVE_PORT`/`WAI_EVOLVE_SERVER_TEST`)· pipeline 阶梯+app-gate+审批摄取+三新阶段 · 面板连招/实体区块。

## 设计全图盘点(到本轮为止)

闭环 ①捕获 ②信号(thumbs+approval)③触发 ④蒸馏(确定性+模型精炼)⑤验证(本地+**生产环境**)⑥入库(recipe/preference/routine/entity/skill 笔记)⑦检索注入(cookbook+**run_recipe 工具**)⑧维护(再验+降级+tombstone)——**八环全部就位且自动运转**。
仍属后续(明确不在本轮):embedding 向量检索(等网关端点)、语义型偏好/三类纠正分流(模型蒸馏深化)、routine 自动执行(需更高自主权门槛)、`wai/evolve` Rust 编排下沉(产品化打包阶段)。

---

# Round 4 — 「学到的关于我」面板 + Earned Autonomy + 偏好层(Phase 2-3 切片)

> **更新(2026-06-27):偏好层(惯用值 / `prefs.py`)已移除**,被更通用的「关于你 / profile」大脑(自由文本事实、模型固结)取代。本轮下文关于「偏好 / 惯用值 / `preferences.jsonl`」的条目仅作历史记录;`prefs.py` 里两个与惯用值无关的共享工具 `load_banned`(墓碑读取)、`template_regex`(配方模板匹配)已分别迁至 `tombstone.py` 与 `render.py`。详见 `self-evolution.md` §9。

## TL;DR

| 交付 | 状态 | 证据 |
|---|---|---|
| **设置 ▸ 高级 ▸ 学到的关于我**(用户点名) | ✅ 离屏快照实证 | `settings-learned.png`:概览(75 任务/摸索 21/verified 4/candidate 9)· 双开关 · 配方列表(信任徽章+删除)· 偏好列表 · 打开数据目录 |
| **删除 = 永久训练标签** | ✅ tombstone 隔离测试 | 删除→`banned.jsonl`;pipeline 蒸馏/渲染都跳过;临时根测试:先禁后学,配方不再出现 |
| **Earned autonomy(§8 兑现)** | ✅ 编译+逻辑就位 | `handleApprovalRequest`:命中 verified+可逆配方模板(全串锚定,参数只配数字,解 `-lc` 包裹)→ 自动 accept + 状态条「已按已验证配方放行」 |
| **偏好层起步(§9)** | ✅ 单测 3/3 | `prefs.py` 确定性惯用值学习:主导值(≥2 次且 ≥60%)→ `preferences.jsonl` → cookbook 渲染「未明说数值时用它」;巧合不学、无主导不学 |
| **Kill switch 贯通** | ✅ | `evolve.enabled` 关 → 不注入、不固结、不放行;`evolve.autoApprove` 单独控制放行 |

## 体验链条(本轮新增的)

- **看得见**:wai 学到的一切在设置里可读(provenance 悬停可见:来自哪些 episode、验证时间、可逆性)。
- **管得住**:删除/禁用任何一条 = 永久纠正(tombstone,绝不学回);总开关一键回到出厂行为。
- **问得越来越少**:Ask 模式下,机器验证过的操作不再弹审批——「相处越久越懂你」第一次有了机械形态。
- **懂你的默认值**:同一参数惯用值出现 ≥2 次且主导 → 写进手册「未明说数值时用它」。

## 安全边界(本轮设计决策)

- 自动放行**只**认 verified/trusted + 非 irreversible + **全命令锚定匹配**(参数槽只匹配数字)——`; rm -rf` 这类后缀不可能命中;任何新颖命令照旧弹窗。
- 设置面板的删除走 `--no-gate` 固结(不触碰系统状态)。
- 快照里 NSSwitch 显示 OFF 是已知渲染假象(见 memory),开关数据实际默认 true。

## 已知边界

- earned autonomy 的运行时行为(真实 Ask-mode 弹窗被跳过)需要 app 实跑验证——编译与匹配逻辑已就位,匹配器刻意保守。
- 偏好目前只学「数值参数惯用值」(确定性);语义型偏好(「调暗一点=30%」)属模型蒸馏阶段。

---

# Round 3 — 系统自动运转(「不针对具体 app,把整体路径做好」)

## TL;DR:闭环从「手动脚本串联」变成「自动运转的系统」

新增 `Sources/tools/evolve/pipeline.py` —— 一次调用 = 一轮完整固结,并接上两个自动触发源。
从此学习不再需要任何人手动跑:**用 island → 轨迹自动变成配方 → 配方自动过闸门 →
手册自动更新 → 下次启动自动注入。**

| 系统能力 | 实现 | 验证 |
|---|---|---|
| 幂等增量 | state.json watermark(已处理会话/feedback 偏移/已蒸馏价值)+ flock | 连跑三轮:15→0→0 新蒸馏,全零无副作用 |
| 信号消费 | 👍/👎 按 时间±6h+意图关键词 归因;👎→可疑不蒸馏,👍→价值加权 | 合成测试:信号 2/可疑 1/加权重蒸馏 1,随后清理 |
| 维护(⑧) | verified 超 7 天自动再验;FAIL 自动降级 candidate | fresh verified 全跳过(0 gated,未碰系统状态);降级路径代码就位 |
| 活跃会话保护 | mtime <10min 的 rollout 留给下一轮 | — |
| 噪声隔离 | 默认只学 originator=wai-island(exec 测试轨迹不学) | 今晚的 A/B exec 轨迹被正确跳过 |
| 可观测 | status.json + `--status` + evolve.log 审计行 | 见 log:每轮一行 captured/signals/distilled/gated/demoted |
| 自动触发① | island 启动 5s 后后台跑一轮(AppDelegate.kickoffEvolvePipeline) | `swift build` 通过;--quiet 形态实测 exit 0 |
| 自动触发② | launchd 每 6h(install-automation.sh,**opt-in 不自动装**) | 脚本就位,装/卸自助 |

## 现在的完整系统路径(通用,与具体 app 无关)

```
用户正常使用 island
   └─ rollout 自动落 ~/.wai/sessions(已有)
island 启动 / launchd 周期
   └─ pipeline.py 一轮固结:
        捕获(增量+保护) → 信号(thumbs归因) → 蒸馏(induction+thumb感知)
        → 闸门(验新+再验旧+降级) → 渲染(env感知 COOKBOOK)
bridge 启动
   └─ effectiveInstructionsFile() 自动注入 COOKBOOK
下一个 turn
   └─ wai 带着 verified 配方 + 死路知识干活(Round 2 已实证模型真的读到)
```

之后任何 app 的学习(Music、Reminders、…)都只是这条路径上**自然长出来的内容**,
不需要再动系统本身——这正是本轮的目标。

## 当前状态快照

`./pipeline.py --status`:75 episodes(挣扎→成功 21)· 13 recipes(verified 4 / candidate 9)· cookbook 13 条

## 与设计文档的对应

- 闭环 ①捕获②信号③触发④蒸馏⑤验证⑥入库⑦检索(注入形态)⑧维护:**全部就位且自动运转**。
- 仍属 Phase 2-4(刻意未做):接入 memories Phase 1 的模型蒸馏精炼、core-skills 形态装载、
  app-server 重放后端、earned autonomy、preference/entity+embedding、Settings 面板。
- 长期方向:pipeline 的 Python 形态是 dev-phase 编排器;数据层已在 `wai/evolve`(Rust),
  编排器后续可下沉进内核(挂 memories 调度),产品化时不再依赖 repo 内脚本。

---

# Round 2 — 闭环全线打通(同夜续作,「只看体验」导向)

## TL;DR:学到的东西**真的到达了模型**

| 环节 | 状态 | 证据 |
|---|---|---|
| ④验证闸门(直接重放) | ✅ **4/4 PASS,candidate→verified** | `gate.py`:真执行 script + verify,盖时间戳,系统状态快照/恢复(音量50/深色,醒来如旧) |
| ⑥装载(cookbook 渲染) | ✅ 环境感知 | `render.py`:island 版(Apple-Events 类降级为死路知识)/ terminal 版全量;垃圾做法只渲染 anti |
| ⑦注入(island) | ✅ `swift build` 通过 | `AppServerBridge.effectiveInstructionsFile()`:启动时自动合并 COOKBOOK,失败回退原文件 |
| **端到端实证(真 turn)** | ✅ **模型逐字引用 recipe** | 带 cookbook 问「音量怎么调」→ 模型答 `osascript -e 'set volume output volume {{level}}'`(连参数占位符都在,0 工具调用);对照组只能答手写指令里的固定例子 `60` |
| **负知识实证** | ✅ **模型背出死路清单** | 问「播放晴天有哪些死路」→ 模型准确列出从你真实失败轨迹自动攒的 4 条 anti |

## 新发现(影响设计的)

1. **`wai_instructions.md` 已揭示根因**:island helper 内 Apple Events 被 TCC 拦截(`-2741/-1728` 等误导报错)= 21 个挣扎 episode 的主要根因;你已手工把 Music/Reminders 解法写进指令。**指令文件就是手写 cookbook,自进化层 = 它后面机器自动生长的部分。**
2. **验证环境 ≠ 生产环境被具体证实**(设计 §13.5):本终端有 Automation TCC,helper 没有 → recipe 增加 `env` 字段(`any`/`terminal`),render 按消费环境过滤;appearance 两条在 island 版只输出死路知识,避免误导模型去撞 TCC。
3. **candidate 的「做法」可能有毒**:`computer.click(Music)` 这类胜出步注入会误导 → `script_usable()` 规则:computer.*/截断脚本只渲染 anti[]。

## Round 2 新增文件

- `Sources/tools/evolve/gate.py` — 直接重放闸门(快照/恢复、只收可逆+shell、PASS→verified+时间戳)
- `Sources/tools/evolve/render.py` — COOKBOOK 渲染(trust 措辞分级、env 过滤、上下文预算 cap20)
- `Sources/tools/evolve/seed/system-settings/{volume-set,volume-mute,set-light}.toml` — 双环境安全 seed(+set-dark 补 env 标)
- `Sources/tools/evolve/ab-live.sh` — 行为级 A/B(改真实音量)。**夜间被权限边界拦下(无沙箱 agent),留给你亲手跑**
- `Sources/Waisland/Model/AppServerBridge.swift` — `effectiveInstructionsFile()` 注入(+1 处调用点改动)

## 当前 recipe 库存

- ✅ verified ×4(volume-set/volume-mute 双环境 · set-dark/set-light 终端环境,island 内为死路知识)
- 🟡 candidate ×3(learned:Music/Chrome/Reminders —— 做法不可靠只渲 anti,负知识有效注入)

## 体验上下一步(按优先级)

1. **重启 island app** → 下一个 turn 起,wai 自动带着 verified 配方 + 死路知识干活(注入在 bridge 启动时生效)。
2. 跑 `Sources/tools/evolve/ab-live.sh` 看行为级 A/B(被权限拦的那步,1 分钟)。
3. 给 Music「搜索并播放」写一条 helper 内可用的 seed(走 `music_play_library`/computer 路径 + 可机检 verify)——那是你最痛的任务。
4. 闭环自动化:turn 完成后自动 analyze→gate→render(挂 memories 调度或 launchd)。

## TL;DR

Phase 1(Verified Recipe Cookbook)的闭环骨架**已建成并验证**,而且是拿**你真实的会话历史**跑出来的。

| 交付物 | 状态 | 验证方式 |
|---|---|---|
| Python 闭环原型 `Sources/tools/evolve/` | ✅ 跑通真实数据 | 75 episodes → 21 挣扎→成功,落 FINDINGS + recipe |
| Rust 内核 crate `wai/evolve/` | ✅ 编译 + 10 测试通过 | `cargo test -p wai-evolve` 全绿;example 读回 Python 数据 |
| Swift 👍/👎 反馈按钮 | ✅ 编译链接通过 | `swift build` complete;本地写 `feedback.jsonl`,不走 Sentry |
| 验证闸门 `promote.py` + seed 层 | ✅ 产出可重放任务 | `learned-tasks.jsonl` 格式与 run.py 对齐 |

**现有构建未被破坏**:`wai-evolve` 独立编译(已加 workspace members 并验证);Swift 仅新增文件 + 镜像现有 CopyButton;`run.py`/`score.py` 一行未改(只新增 `Sources/tools/evolve/`)。

---

## 你醒来可以立刻看的三样

```bash
# 1) 你真实历史里 wai 踩过哪些坑、能学出什么(只读)
cd Sources/tools/evolve && ./analyze.py --system-only

# 2) 自动蒸馏的 candidate recipe(含负知识 anti[])
cat ~/.wai/evolve/recipes/reminders/reminder.toml

# 3) 完整的发现报告
open docs/self-evolution-FINDINGS.md
```

---

## 真实数据发现(headline)

扫了 `~/.wai/sessions` 的 **75 个会话**,识别出 **21 个「挣扎→成功」**(≥2 次失败后摸索成功)。按挣扎度排:

| App | 痛点 | 典型 |
|---|---|---|
| **Music** | 最痛:一次「播放晴天」**失败 24 次、慢路往返 63 次** | 播放类靠脆弱的慢路 AX 成功,可靠快路 recipe 不存在 |
| **Reminders** | 一次设提醒失败 22 次,7 类错误码 | osascript 语法 / App 找不到 / TCC / -10827… 全编目成了 `anti[]` |
| System Settings / Chrome / Edge | 中等挣扎 | — |

**自动蒸馏的负知识范例**(`reminders/reminder.toml` 的 `anti[]`,从失败分支自动攒,带真实错误码):
- `osascript` → `syntax error -2740`、`变量"reminder"没有定义 -2753`、`-1728`、`-10827`
- `get_app_state` → `Accessibility permission is not granted`
- `权限/沙箱` → `operation not permitted`

这一条就是「挣扎→成功的 diff」的价值:**下次别再试这 7 种,记住哪条成了**。

**两个真实洞察**(数据驱动,非拍脑袋):
1. **快路才适合确定性 recipe,慢路只配 prose skill**——最痛的 Music 任务全靠慢路 AX 勉强成功,印证了设计 §13 的判断。
2. **verify 闸门缺燃料**:语料 24 条里只有 4 条有可机检 verify,top 挣扎(Music/Reminders)一条都没覆盖。这具体印证了 §7「成功信号是最难的依赖」——不是工具不行,是**机检校验本身还没写**。

---

## 逐件交付 + 验证

### 1. `Sources/tools/evolve/`(Python 闭环原型)
捕获→触发→蒸馏→落盘,复用 `../eval/score.py` 的 rollout 解析(格式零偏差)。
- `episode.py` 会话→episode(挣扎指标/胜出归因/失败分支)· `struggle.py` 触发判定 · `distill.py` 确定性骨架+对抗式 prompt · `store.py` 本地存储 · `analyze.py` 入口 · `promote.py` 验证闸门 · `recipe_extraction.md` 蒸馏 prompt · `seed/` 出厂 recipe。
- **验证**:`./analyze.py --emit` 在真实数据上跑通,落 `~/.wai/evolve/{episodes.jsonl, recipes/}` + `docs/self-evolution-FINDINGS.md`;所有 .py 编译通过。

### 2. `wai/evolve/`(Rust 内核 crate)
数据模型 + 本地存储 + 触发判定层(纯逻辑,可单测)。
- `model.rs`(Episode/Recipe/枚举,serde 与 Python 对齐)· `episodes.rs`(append-only JSONL,**无 rusqlite**——workspace 没有该依赖,且 JSONL 更贴 rollout-trace「先观察」哲学)· `struggle.rs`(检测器+单测)· `recipes.rs`(TOML 读写+单测)· `examples/replay.rs`。
- **验证**:`cargo test -p wai-evolve` → **10 passed**;`cargo run -p wai-evolve --example replay` → 用 Rust 读回 Python 落的 `episodes.jsonl`(75 eps / 21 挣扎,数字一致)**证明两层互读**。已加入 workspace `members`。

### 3. Swift 👍/👎(`Sources/Waisland/`)
- `Support/FeedbackLog.swift`(新):追加本地 `~/.wai/evolve/feedback.jsonl`,**明确不调用 `wai-feedback`(Sentry)**。
- `Views/Components.swift`:`MessageRow` 的 gutter 里、复制按钮旁加 `FeedbackButtons`(镜像 `CopyButton` 样式,assistant 回复完成后显示);`ResponseArea` 把前一条用户消息当 intent 传入。
- **验证**:`swift build` → **Build complete**。运行时点击需 app 在跑才能看(编译已验证)。

### 4. 验证闸门 `promote.py` + `seed/`
- `promote.py`:扫 recipe → 有 verify 的(自带,或按 (app,关键词) **借自语料**)→ 写 `learned-tasks.jsonl`(run.py 直接吃);`--bump` 把 PASS 的升 trust。
- `seed/system-settings/set-dark.toml`:完整可验证 recipe 范例(真 script + 语料 verify),落地「seed/learned 两层」。
- **验证**:`./promote.py` → `gate-ready 1 · 待补 3`,产出合法 `learned-tasks.jsonl`。

---

## 自主做的关键决策(及原因)

1. **复用 `score.py` 而非重写**:格式零偏差、DRY。
2. **Rust 用 JSONL 不用 SQLite**:workspace 无 rusqlite;append-only 更贴 rollout-trace。
3. **参数化只动浮点**(亮度 0.3):整数会撞 shell 内部(`$1`/`2>`),宁可少动留给模型精炼。
4. **一会话 = 一 episode**(MVP):island 真实数据多数会话≈一个任务。
5. **同 intent 只留最高价值的**:induction 雏形,别让弱样本覆盖强样本。
6. **thumbs 走本地 `FeedbackLog`**:绝不复用 Sentry 的 `wai-feedback`(违 local-first)。
7. **建 seed 层 + 一条范例**:让验证闸门端到端可跑,并具体化冷启动方案。

---

## 还剩什么(Phase 2-4,未做)

- **模型精炼蒸馏**:`distill.refine_with_model` 接口已留,需本地网关跑 `wai-exec`(夜间无可靠网关,故默认确定性骨架)。
- **`run.py` app-server 后端**:当前是 exec;产品是 app-server,验证环境要对齐(§13 风险 5)。
- **把 `wai/evolve` 接进内核**:捕获挂 app-server 事件流、蒸馏挂 `memories` Phase 1、检索挂 read 注入点——目前是离线原型,尚未进实时 loop。
- **earned autonomy**:`AppServerBridge.handleApprovalRequest` 查 trust 自动放行(Phase 3)。
- **preference/entity + embedding 向量库**、**自动再验证(scheduled)**、**Settings「学到的关于我」面板**。

---

## 怎么自己验(全部命令)

```bash
# Python 闭环
cd Sources/tools/evolve && ./analyze.py --system-only        # 发现报告
./analyze.py --emit --md ../../docs/self-evolution-FINDINGS.md
./promote.py                                          # 验证闸门 → learned-tasks.jsonl

# Rust 内核
cd ../../wai && cargo test -p wai-evolve              # 10 passed
cargo run -p wai-evolve --example replay              # Rust 读回 Python 数据

# Swift
cd .. && swift build                                  # Build complete
```

---

## 2026-07-12 · turn-v2 固结重构

### 根因

旧实现把一个 rollout 会话整体压成一个 episode，并用会话第一条用户消息匹配整场会话的
最后成功命令。真实数据中 164 个旧 episode 实际包含 439 条用户消息，导致后续任务不进入
配方/连招/实体，且产生「你好 → 读取 Python 文件」这类错误归因。

### 修复

- 新增 `turns.py`，严格按 `task_started` / `task_complete` 拆分任务轮次；环境注入、未完成轮次、
  无工具调用的纯聊天不进入学习。
- `episode.py` 升级为 schema v2，`episode_id` 直接绑定真实 `turn_id`，意图/失败/胜出步骤只取本轮。
- `pipeline.py` 用 `processed_turns + rollout_versions` 增量捕获：同一 rollout 追加新任务时重读，
  旧 turn 按 ID 去重，不再把 session 路径永久封死。
- 新增 `rebuild.py`：保留 `banned.jsonl`、feedback、approvals 和 profile，原子替换旧的 episodes、
  learned recipes、routines、entities、state；旧派生数据移出运行路径进入时间戳备份。
- 实体仍只记录路径/App，但存储层不再硬截断到 12/8 条；全部达到阈值的实体按真实任务触发频次排序，
  COOKBOOK 的 top-10 因此优先包含高频 App 使用习惯。

### 真实迁移结果

- episode：164 个会话级 → **298 个 turn-v2 任务级**，ID/turn_id 均唯一。
- 完成轮次 watermark：**487**；rollout 文件版本：**1383**；紧接着再跑捕获为 0。
- learned recipes：**17**；错误的 `frontmost.q440ee0 / intent="你好"` 已消失。
- 连招：**3** 条。
- 实体：**24** 条，其中 App 9 条、路径 15 条；Edge 25、Music 21、Chrome 11、WeChat 10 次。
- Remote Embedding 在线，向量库现有 fact 71 + entity 24。
- 修复版 App 启动自动 pipeline：`captured=0`、`distilled=0`、闸门 4/4 PASS，证明迁移后幂等。

### 验证

- `test_turn_v2.py`：多轮边界、环境消息过滤、rollout 追加、turn 去重、App 全量频次，3/3。
- `test_runtime_clients.py`：打包 helper、Remote Embedding 请求头、memories query-only，4/4。
- `test_identity_gate.py`：身份数据流边界，17/17。
- `swift build -c debug` 与 `build-app.sh debug` 均通过，App 使用稳定签名重新打包。

## 2026-07-12 · turn-v2 迁移保真审查与修复(v1 内容完整性验证)

多智能体审查(25 条候选全存活)对照 v1 备份实测,发现首版迁移**不完整保留** v1 内容,已全部修复并在本机重放:

### 实测丢失面(对照 backups/session-v1-20260711T180244Z)

- **按设计正确丢弃**:12 个 `wai_exec/wai/w` 测试轨迹会话(v1 误学的噪声);会话级错误归因的
  recipe(如 `music.open-app / intent="打开chrome"`)。墓碑实测全部仍匹配(banned 只有
  entity#/fact#/routine#,key 不依赖 recipe slug)→ 无「删了又学回」发生。
- **意外丢失(已修)**:① `gate_passes` 信任阶梯计数 99→0(seed 配方 trusted 资格清零);
  ② `refine_attempted` 精炼水位 18 键→0(会对没救的样本重烧模型调用);③ `profile_seen`
  全量标记 298 条,历史轮 2..N 的用户原话(turn-v2 才解锁的画像原料)被永久封印;
  ④ `_install_stage` 删 COOKBOOK/status 后不重建 → 到下轮 pipeline 成功前 bridge 零注入(失忆窗口)。
- **设计取舍(保持现状,记录在案)**:无 `task_complete` 的被打断轮次(实测 24 会话,含 17 个
  music.play)不进入学习——v1 靠 10 分钟静默启发式把用户放弃也当成功学,是脏数据源;
  该意图均有其他完成轮支撑。纯聊天轮(无 calls)同理排除。

### 修复

- `rebuild.py`:`gate_passes`/`refine_attempted` 原样带过(治理/信任数据不可从 rollout 再生);
  v1→v2 时 `profile_seen` 忠实映射为「已消费会话的首轮」(v1 大脑只读过每会话第一句话),
  轮 2..N 留给 profile 增量固结;v2 重放时水位原样保留;装载后立即重渲染 COOKBOOK/status;
  recipes 目录换入改为「挪 .old → 换入 → 删」,中途崩溃可恢复;collect_turn_data 补 turn_id 去重。
- `pipeline.py`:schema 过期不再裸 raise(island 拉起时 stdout/stderr 全被丢弃=静默死亡),
  改为在已持有的 .lock 内自动执行 rebuild(lock=False 复用)并写 evolve.log,升级零人工。
- `render.py`:常用实体按类型分窗(路径 6 + App 4)——App 频次天然碾压路径,纯频次 top-10 会把
  「我的下载目录」类解析锚点全部挤出。
- `EventKitHTTPServer.swift`:runEvolveScript 复用 `AppPaths.toolEnvironment()`(删逐字重复的内联配方)。

### 本机重放结果

以 v1 备份 state(并入现状更新的 sensor/skysight 水位)+ v1 episodes 账本为 previous 重跑 rebuild:
episodes 308(含迁移后新轮次)、recipes 18、gate_passes 99×4 恢复、refine 水位 18 键恢复、
profile_seen=126(仅首轮)→ **182 条历史轮原料解封给大脑**(每轮消费≤50,一次模型调用,
有语义去重+置信封顶防回声);COOKBOOK 实体段路径 6 + App 4。备份链完整保留
(session-v1-20260711T180244Z 原始 v1 + session-v1-20260712T050437Z 重放前现场)。

### 验证

- `test_turn_v2.py` 新增 RebuildMigrationTests:信任状态带过 + v1 profile 水位首轮映射 +
  v2 重放不重置水位;9/9 通过(连同 test_runtime_clients),test_identity_gate 17/17。
- 升级自愈端到端:临时 root 放 schema-1 state → `pipeline.py --quiet` 自动 rebuild(5s)→
  同轮继续跑完,`captured=0` 证明无双重计数,COOKBOOK/status 齐全,evolve.log 两行迁移记录。
- `swift build --product Waisland` 通过(EventKitHTTPServer 改动)。**尚未重打包**:bundle 内
  仍是旧版 tools,升级自愈路径要随下次 build-app.sh 发布(本机 state 已是 v2,不受影响)。

## 2026-07-12 · 遗留清单清账(状态卫生 / 去重 / abandoned 负知识 / 可观测性)

- **状态卫生**:`load_state` 对账发现无 turn_id 的会话级 v1 行 → `StaleStateError` 走自动
  rebuild(堵死「手删 state.json 双重计数」边角);`capture` 修剪 `rollout_versions` 中已
  删除文件的水位(state.json 不再无限膨胀)。
- **去重**:response_item 解析(用户原话过滤/函数调用挂账/输出评分)收敛为 `score.py` 的
  `user_text_from_item / call_from_item / settle_call_output` 三个共享函数,eval 与 evolve
  同一套账;rollout 发现/版本收敛为 `turns.rollout_paths / rollout_version`,rebuild 不再
  伸手 pipeline 私有函数。
- **abandoned 负知识窄通道**:rollout 静置超过 24h(`ABANDON_AFTER_S`,给 thread/resume 留余地)
  视为会话已死,其未完成轮 → `outcome="abandoned"` 的 episode:贡献意图频次/实体/画像原料/
  failed_branches,`winning=None` 永不蒸馏,routines.mine 显式排除;活会话的未完成轮悬置
  (不落版本水位,下轮重扫)。capture 与 rebuild 同一套规则。本机重放:+41 条 abandoned
  (含 17 个 music.play 打断轮),episodes 351。
- **注入过滤决策**:全机 3262 条真实用户消息以 `<` / `# ` 开头的为 0,而注入标记集半开放
  (environment_context/turn_aborted/skill/user_instructions/…)——保留粗前缀过滤,依据写进
  `score.user_text_from_item` docstring(唯一事实源)。
- **墓碑决策**:不加关键词模糊兜底(music.play 与 google-chrome.play 并存实证会误伤),
  精确 slug 匹配语义与 slug 漂移的迁移责任写进 `tombstone.py` 模块注释。
- **可观测性**:island 拉起 pipeline 的 stderr 从 nullDevice 改为追加 `~/.wai/evolve/
  launcher-stderr.log`(1MB 截断),auto-rebuild 之前的 import/语法错不再静默。
- **画像积压消化**:重放 rebuild 后连跑 4 轮 pipeline,351/351 episode 全部消化,
  「关于你」2 → **17 条事实**(工具习惯/项目上下文/ZUST 身份关联,全部源自用户原话)。
- 测试 11/11(新增 abandoned 悬置→定性、StaleStateError 闸门),identity gate 17/17,
  `swift build --product Waisland` 通过,`build-app.sh debug` 重打包(debug helper 含
  grok namespace 修复)。

## 2026-07-12 · 静默闸门(无人值守验证不再改动系统状态)

- 语义:每条 gate-ready 配方先跑只读 verify 探测当前状态,**系统本就满足后置条件才真执行**
  ——执行=把状态写成它已经是的值(pre-verify 与执行用同一组 example 参数,PASS ⇒ 幂等写同值),
  零可感变化;不匹配则 `skipped_silent` 跳过,不计 FAIL、不降级,等状态自然对上再验。
- 删除批次静音(已无可听变化需要掩盖);快照/恢复保留作脚本 bug 兜底(restore 写同值,同样静默)。
- 取舍:参数/开关型配方(volume-set、常年深色机器上的 set-light)可能长期轮空,保持既有信任档、
  腐烂检测暂停——「不动用户系统」换来的有意代价。人工 ./gate.py 与显式 /gate 不受影响(用户显式
  触发的真验证保持原语义)。
- 真机烟测:深色+静音环境下 gated=2 passed=2(set-dark/volume-mute 经 island /gate 幂等执行,
  promoted_trusted=2),skipped_silent=2(set-light/volume-set),验证前后音量/静音/外观零变化。
- 测试:新增 test_silent_gate.py(状态不匹配不执行不计失败 / 匹配才执行走信任阶梯),13/13 全过。
- 意义:launchd 常驻(install-automation.sh,每 6h)现在可以无顾虑安装——完整 pipeline 无人值守
  跑也不会再有任何系统状态抖动。

## 2026-07-12 · 「每 6 小时后台固结」开关入面板

> 历史实现，已被 2026-07-13 的“单 app-server + App 内自动化”替代。

- 设置 ▸ 学到的关于我 ▸ 开关区新增 Toggle,默认关闭(真相源=~/Library/LaunchAgents/
  com.wai.evolve.plist 是否存在,不走 UserDefaults——命令行 install-automation.sh 装/卸后
  UI 不漂移,onAppear 回读);开=装 launchd(每 6h+登录即跑,静默闸门),关=卸载;
  开关动作直接复用 install-automation.sh(EvolveStore.setAutomation),失败时开关按真值弹回。

## 2026-07-12 · 信任晋升改为实战信号驱动(方案 B)

终审发现静默闸门使晋升退化为同义反复(pre-verify PASS 才执行 ⇒ post-verify 必然 PASS,
rc=0 的腐烂脚本照样爬信任阶梯;本机烟测中 set-dark/volume-mute 即以此晋升 trusted,并把
trust 写进了 repo 的 seed TOML——已回退)。用户拍板走方案 B:

- **晋升唯一证据 = 实战使用**(`ingest_battle_passes`):成功结局(clean/struggle_success)
  且非可疑的新 episode 里,成功步骤命令命中配方模板 → 计一次实战 PASS(每 episode 每 slug
  至多一次);seed 1 次/learned 2 次→verified,累计 3 次→trusted。watermark=battle_seen;
  rebuild 后水位清零 → 下轮从全史自动重算(实战证据可从 episodes 确定性再生,无需迁移带过)。
- **静默闸门只维护不晋升**:PASS 仅刷新 last_verified + 清 fails;FAIL 记账,但只有
  app-gate(island 进程内生产 TCC 环境)的 stale FAIL 才降级——本地回退(终端/launchd)
  授权被拒与真腐烂不可区分,打折结论不动信任档(终审#4 一并修复)。
- **证据作废的对称性**:refine 改写脚本 → battle/gate 计数清零重挣;cancel×2 撤回信任 →
  同样作废;app-gate 腐烂降级 → 同样作废。降级(cancel×2)与晋升(实战成功)自此同源对称。
- 本机首轮引导:全史 352 episode 重算出 17 次实战 PASS,music.play(7 次)与
  google-chrome.open-app(5 次)晋升 trusted——恰为真实高频使用的两条;seed 零改动。
- 测试:test_silent_gate.py 重写为 6 例(闸门不晋升/本地 FAIL 不降级/app-gate FAIL 降级并
  作废实战证据/实战计数晋升/可疑与 abandoned 不计/水位防重复),17/17 全过。
- 遗留语义说明:autonomyMatch 免审批的准入(verified+可逆)不变,变的是 verified 的挣法。

## 2026-07-12 · 加固批次(主开关权威 + 8 项终审小修)+ 版本叙事清理

> 历史实现，其中 LaunchAgent/WAI_EXEC 部分已被 2026-07-13 架构替代。

- **主开关权威**:「启用自进化」关闭 → UI 联动卸载 launchd 定时固结(onChange),
  启动时兜底(kickoffEvolvePipeline 的 guard 分支发现主开关关而定时器还装着 → 后台卸载)
  ——「关闭后不再后台学习」自此对所有触发源成立。
- install-automation.sh:plist 烘入 EnvironmentVariables(WAI_EXEC 有则带 + no_proxy),
  launchd 域 refine/profile 不再因找不到 wai-exec/走代理而静默跳过;launchctl load 失败
  回滚删 plist(文件存在=开关真相源,不留假 ON)。
- EvolveStore.setAutomation:有界等待(5s 超时终止),launchctl 卡死不再拖住主线程;
  LearnedSettingsTab 加 automationSyncing 屏蔽程序性赋值(onAppear 回读/失败弹回不再
  误触发装卸)。
- 闸门:参数含非数字的配方跳过时计入 skipped_unsafe(腐烂检测停摆至少可观测);
  全轮空(没真执行过)不再回写快照,批次间隙用户手动改的音量/外观不会被覆盖。
- AppPaths.toolStderrHandle 改 O_APPEND 打开:多拉起点并发写日志由内核原子追加,不再互踩。
- wai-evolve(Rust 休眠双胞胎)Outcome 补 Abandoned 变体:磁盘已有 41 条 abandoned 行,
  原枚举会让 load_all 首行失败全盘报错;cargo check+test 10/10 过。
- **版本叙事清理**:代码内 v1/v2/turn-v2 等版本迭代说法全部改为语义描述(会话级/轮级/
  旧账本),版本演进叙事只留在 docs;test_turn_v2.py 更名 test_turns.py,
  _map_v1_profile_seen 更名 _map_legacy_profile_seen,rebuild 备份目录前缀改
  legacy-session-(既有备份目录不动);STATE_SCHEMA/schema 数字保留——那是数据格式,不是叙事。
- 测试 17/17;本机 plist 已重装为新形态(EnvironmentVariables 烘入)。

## 2026-07-12 · 迁移普适洞收口(复活通道 / 墓碑换算 / 精炼保留 / 水位文本对齐)

- **复活通道**:state 新增 abandoned_turns 记录被定性「放弃」的轮;同一轮后来补上完成
  标记(典型:机器睡眠 mtime 停走,唤醒瞬间 pipeline 抢先定性,任务随后恢复完成)→
  完成版按 episode_id **原地替换**旧行(store.replace_episodes,临时文件+原子换入):
  负知识撤销、成功路径入账、battle_seen 放行让实战信号重计。capture 与 rebuild 内
  扫描(跨 rollout 副本)同一套约定。
- **墓碑迁移换算**:旧会话级 recipe 墓碑在 rebuild 迁移时按「同会话 + 同关键词」双条件
  映射为轮级墓碑并追加 banned.jsonl(带 migrated_from 溯源;旧墓碑保留)——「永不学回」
  跨归因语义成立,且不误杀同会话的无关意图。仅 legacy 迁移触发,重放不重复换算。
- **精炼成果保留**:rebuild 写配方时,同 slug 的旧文件存在则整体保留(shutil.copy2 进
  stage)——精炼出的 script/verify/anti 与信任档是模型调用/实战挣来的累积态,从 rollout
  再生不出来;顺带治愈「refine_attempted≥2 + verify 空」把配方永久夹死的组合。
- **画像水位文本对齐**:_map_legacy_profile_seen 改为 intent_raw 与旧账本 first_prompt
  **逐字相等**才标已读(每会话至多一条)——「首轮 episode」近似会在会话以纯聊天开头时
  错标第 2 轮致原话永久丢失;对不上宁可不标(语义去重兜底)。
- 测试 21/21(新增复活、墓碑换算、精炼保留、水位对齐四组;墓碑 fixture 注意:「打开音乐」
  的关键词是 play 非 open-app,_KEYWORDS 里 play 正则含「音乐」且序在前)。

## 2026-07-13 · 单 app-server + App 内自动化及终审修复

- App 不再打包 `wai-exec`;前台继续使用长驻 `wai-app-server`,后台工具通过
  `Sources/tools/runtime/app_server_turn.py` 每轮启动独立 `--session-source exec` 进程。
  Swift→Python 路径契约由 `WAI_EXEC` 改为 `WAI_APP_SERVER`。
- evolve 6 小时自动化从 LaunchAgent 迁入 App Timer；删除 `install-automation.sh`。
  旧 plist 只在新开关从未保存时迁移一次，之后只能清理，不能覆盖用户选择。
- `EvolvePipelineRunner` 用 generation 协调排队、spawn、注册与 stop，关闭应用/总闸时
  不再在 `Process.run()` 竞态窗口漏出孤儿进程。
- 用户删除配方/画像/连招/实体后改走 `pipeline.py --render-only`：不受学习总闸影响、
  不 capture/蒸馏/调模型，并阻塞等待现有 pipeline 锁后重建，保证删除最终覆盖旧快照。
- `COOKBOOK.md` 两个写入口统一为同目录临时文件 + fsync + `os.replace`；SIGTERM 不能把
  正式文件截成空文件。
- app-server 运行时恢复旧 headless 宽容契约：failed Turn 保留完整 `item/completed`
  文本但记录失败状态；非 JSON stdout 跳过并进入诊断；spawn/close/timeout 收敛为结果，
  stderr 不再静默丢失。
- eval 的 `--bin` 强校验为可执行普通文件，单任务 timeout 可配置，失败显示 `✗` 并最终
  返回非零；协议日志更名 `.appserver.jsonl`，诊断另存 `.appserver.stderr.log`。
- 现行架构与协议详见 `docs/background-app-server-runtime.md`。

---

## 2026-08-07 · evolve skill 车道打通(doing)

承接设计文档 `docs/done/self-evolution.md` Phase 4 未竟项:
「prose skill 蒸馏深化(`skills.jsonl` 已接收 refine 的 SKILL 产物,渲染层未接)」。

### 现状盘点(改动前实测)

evolve 消费了 438 个 rollout / 1045 turn → 677 episode(挣扎→成功 57 条),产出 39 条
recipe(38 candidate / 0 verified / 1 trusted),**skill 产出为 0**。三层原因叠加:

| 层 | 事实 |
|---|---|
| 解析 | `refine.py:_field` 只认双引号单行标量,模型对多行 `script`/`verify` 一律用 `'''…'''` → 取空 → `parse_refined` 返回 None → 97 次 refine 全记 `parse-fail` |
| 路由 | skill 分支要求模型自愿输出 `SKILL:` 前缀且回答不含代码块,而 prompt 的默认吸引子就是产 toml → 该分支从未触发 |
| 落盘 | `_append_skill` 写 `~/.wai/evolve/skills.jsonl` 而非 `~/.wai/skills/`,且渲染层未接 |

更硬的事实:39 条 candidate 过 `safety.validate_script` 只有 **1 条**通过(28 条含 shell
控制符、7 条可执行不在 `ALLOWED_EXEC`、2 条含高危命令、1 条无法解析)。**recipe 车道的
安全模型结构性地容不下 97% 的真实会话工作**,skill 不是补充而是主出口。

### 完成了什么

**① 删除墓碑机制(两套 banned)**

删 `Sources/tools/evolve/tombstone.py`;清理 `pipeline.py`、`render.py`、`profile.py`、
`rebuild.py`(含 `_migrate_tombstones` 迁移)、`routines.py`、`entities.py`、`vindex.py`、
`skysight/skill_store.py` 的调用面;Swift 侧移除 `EvolveStore.appendTombstone` /
`SkillStore.appendTombstone` / 两处 `loadBanned`;删 `~/.wai/evolve/banned.jsonl` 与
`~/.wai/skills/banned.jsonl`。`routines.mine()` / `entities.extract()` 的 `banned` 形参一并去掉。

删除后「永不学回」由既有 watermark 承担,实测覆盖情况:

| 学习线 | 抑制机制 | 删除后是否复活 |
|---|---|---|
| recipe | `pipeline.py` `distilled[slug] >= value` 价值水位 | 否(除非出现更高价值的同意图 episode) |
| playbook skill | `record_distill.py` 按单个 `recording_dir` 一次性触发,无后台重扫 | 否 |
| evolve skill | `refine_attempted` + `distilled` 双水位 | 否 |
| profile fact | `profile_seen` 按 thread_id 抑制 | **会**(新会话再次提到同一事实时重新学回) |

已知功能损失:seed 配方无法「只禁用不删除」。`Sources/tools/evolve/seed/` 当前为空、
39 条配方全部 `source = "learned"`,故今日零影响。

**② 修 `_field` 支持 TOML 多行字面量**

补 `'''…'''` / `"""…"""` 与单引号单行三种形式,多行优先。

**③ `parse_refined` 改为安全闸驱动的路由**

不再一律丢弃。过 `validate_script` 白名单(单条已知命令)+ verify 含 PASS/FAIL 才铸
recipe;多命令 / 可执行不在白名单 / 写不出 verify 一律降级为 skill,降级原因写进 skill
正文首行。降级后删除对应 candidate 配方文件——该配方已确认不可执行,留着只会继续注入
误导模型。**路由由机器判定,不再依赖模型自愿降级。**

后续修复一处顺序 bug:`RECIPE: none` 的检查原本在最前,而模型真实行为是「先声明
`RECIPE: none`,紧接着给出完整 skill」,导致该 skill 被当作「什么都没学到」丢弃。改为
先收 skill,收不到才认 `none`。

**④ 蒸馏契约改按 Agent Skills 规范**

重写 `recipe_extraction.md`:把 recipe 的四条硬门槛(单条命令 / 可执行在白名单 /
可机检 verify / 数值参数化)**前置告知模型**,白名单由 `distill.build_extraction_prompt`
从 `safety.ALLOWED_EXEC` 动态注入(不在 markdown 写死,避免两处漂移)。skill 分支输出
`NAME` / `DESCRIPTION` / ```markdown``` 正文三段,并明确 `DESCRIPTION` 写触发条件与
「不负责」边界而非目标复述。

**纠正:skill-creator 无需从 codex fork。** `wai/skills/src/assets/samples/skill-creator/`
与 `ref/codex/codex-rs/skills/src/assets/samples/skill-creator/` 逐字节一致(`diff -rq`
无输出),内核启动经 `install_system_skills()` 落到 `~/.wai/skills/.system/skill-creator/`
(marker 指纹去重),`core-skills/src/loader.rs:331-334` 将其注册为无条件搜索根
(`SkillScope::System`)。盘上 2026-06-10 即已存在,是活的可 mention skill。

### 验证

- `Sources/tools/evolve` 全量测试:unittest 27 例 OK;脚本式 `test_identity_gate.py`
  17/17 PASS、`test_vindex_streams.py` 6 checks ALL PASS。两个脚本式测试在
  `unittest discover` 下报 error 属既有现象(模块级 `sys.exit`),改动前后一致。
- `swift build --product Waisland` 通过。
- `_field` 修复用 2026-08-07 真实 rollout 回灌复验:`script`/`cmd` 由 `''` 变为完整多行内容。
- 路由顺序修复用 `music.play` 真实回答复验:由 `none` 变为 `skill`(`apple-music-play-song`)。

**真实分流比(抽样 10 条 / 共 37 条可精炼,489s,模型 claude-opus-5)**

| 结果 | 表面 | 修 bug 后 |
|---|---|---|
| skill | 7 (70%) | **8 (80%)** |
| none | 2 | 1 (10%) |
| turn-fail | 1 (10%) | 1 (10%) |
| recipe | **0** | **0** |

唯一保留的 `none` 是正确拒绝——模型自检指出「胜出步骤只有 `computer.click(Microsoft
Edge)`,没有任何证据表明签到按钮被点击,无法区分签到成功与今天已签过」。`turn-fail`
为偶发(`output_tokens=2` 空回答),非系统性。

配方数 39 → 32(7 条降级为 skill 后删除)。产出落 `~/.wai/evolve/skills.jsonl`,
**尚未进 `~/.wai/skills/`**。

产出质量:`intent_norm` 蜕化问题在 skill 线自然解除——垃圾 slug `frontmost.open-app`
产出 `drissionpage-browser-connect-fail`,`frontmost.users` 产出
`pdf-chinese-text-edit-pymupdf`,名称由模型生成,与原 slug 无关且准确。死路清单记录到
API 参数级(如 `page.insert_font(..., fontfile_index=N)` 该参数不存在)与根因级(如
Reminders 的 Apple Events 被 TCC 拦,换 JXA / `application id` / System Events 全部同样失败)。

### 裁决

**recipe 车道维持现状。** `ALLOWED_EXEC` 的 14 个二进制覆盖的是系统开关类操作,与本机
真实工作面(git / ssh / lark-cli / Python 脚本 / 浏览器 AX)不相交。不放宽白名单(「单条
命令 + 无控制符」的更硬约束仍在,多步流程照样出不来,收益有限而攻击面变大),也不砍掉
learned recipe(要动 `collect_distilled_recipes` 主干)。learned 侧默认全走 skill,剩余
32 条 candidate 随 refine 逐轮转化,自然清空。

### 待办(下一步)

- [ ] 落盘接 `skill_store.write_draft` → `~/.wai/skills/.drafts/<slug>/`,`event_count`
      映射用 episode 的 `len(failed_branches) + 成功步数`
- [ ] 三类 skill 分类:frontmatter `metadata.origin` ∈ 缺省(传统) / `wai-playbook` /
      `wai-evolve`。已验证 `loader.rs:50` 的 `SkillFrontmatterMetadata` 无
      `deny_unknown_fields`,且 skill-creator 的 `quick_validate.py:41` 顶层白名单含
      `metadata`,该标记完全合规
- [ ] Swift 侧 `SkillStore.swift` 的 `isComputerPlaybook: Bool` 换成三值 `origin` 枚举
      ——现判据是「有无 meta.json」,evolve skill 进来后会被误标为 Computer Playbook
- [ ] 死路清单拆进 `references/dead-ends.md`,SKILL.md 只留索引(渐进式披露)
- [ ] `short-description` 现为 `description[:60]` 暴力截断(`skill_store.py:84`),
      产出从词中间切断;应由模型单独给或不写该可选字段
- [ ] 机检闸门:`quick_validate.py` 依赖 pyyaml,本机三个 python 均无。按其 6 条规则
      写内置校验,顺带校验 `origin` 取值,不新增第三方依赖
- [ ] 成效判据:同 `intent_norm` 注入 skill 后不再进 struggle → `promote(to="verified")`;
      仍 struggle 或用户 👎 → 标 `needs_refine`。复用既有 `is_struggle_success` 与水位,
      零新埋点(`skill_score.py` 现有的 computer-events 弱归因对 shell/工具类 skill 失效)

---

## 2026-08-07 · skill 落盘链路 + 全量精炼(doing)

承接同日上一节。上一节打通了「配方铸不成 → 判定为 skill」的路由,本节把产物真正落进
`~/.wai/skills/`,并跑完全量精炼。

### 完成了什么

**① 落盘接 `skill_store.write_draft`**

`refine._append_skill` 不再写中间态 `~/.wai/evolve/skills.jsonl`,直接落
`~/.wai/skills/.drafts/<slug>/`,与 `/teach` 录制线共用同一套存储与信任阶梯:

```
.drafts/<slug>/
  SKILL.md                  # frontmatter + 何时使用/步骤/验证 + 死路索引行
  meta.json                 # origin/status/confidence/event_count/exec
  references/dead-ends.md   # 实测死路清单(渐进式披露)
```

- `event_count` = `len(failed_branches)` + 胜出步,语义对齐录制线的「事件数」,直接喂
  `auto_adopt_ok` 的 `MIN_EVENTS_FOR_AUTO = 4`
- `confidence`:evidence ≥6 → high,3–5 → medium,<3 → low
- **只落草稿不晋升**。草稿目录 loader 不扫,采纳与否交给面板或后续成效判据

**② 三类 skill 分类**

`SKILL.md` frontmatter 加 `metadata.origin`,取值 `wai-playbook`(/teach 录制)/
`wai-evolve`(会话蒸馏),**传统第三方 skill 不标注**(缺省即传统)。`record_distill.py`
与 `teach.py` 已标 playbook。

Swift 侧 `LearnedSkill.isComputerPlaybook: Bool` 换成 `SkillOrigin` 三值枚举,判据由
「有无 meta.json」改为读 `metadata.origin`(meta.json 优先,回退读 frontmatter)。调用点
跟进:`/` 面板把 evolve skill 与第三方同列(都是 prose skill,只有录制产物是 playbook),
Computer Playbook 设置页只认 `.playbook`。

**③ 内置 SKILL.md 校验**

`skill_store.validate_skill_md()` 复刻 `.system/skill-creator/scripts/quick_validate.py`
的规则(顶层键白名单 / name kebab-case ≤64 / description 无尖括号且 ≤1024 / 正文非空),
额外校验 `origin` 取值。上游脚本依赖 pyyaml,本机三个 python 均无该包,故用同一套判据的
正则实现,不为一次校验引入第三方依赖。**落盘前门控,不合规抛 ValueError,不写半成品。**

**④ 两处隐患(本轮发现并修复)**

- **slug 冲突会删掉用户装的第三方 skill。** `write_draft` 原本无条件 `rmtree` 同名已采纳
  目录,蒸馏出的 name 若撞上第三方(如 `web-perf`)等于把人家的删了。改为来源不一致即
  拒绝写入。实测:第三方目录完好,调用方收到 `slug 冲突(web-perf):已存在来源为
  第三方安装 的同名 skill,拒绝覆盖`。
- **旧 playbook skill 会被误分类。** `check-in-bohe-public-service` 与
  `send-wechat-message` 是 origin 键引入之前写的,`meta.json` 无该字段 → 会被判成
  第三方安装,从 Computer Playbook 页消失。补回退:有 meta.json 但无 origin ⇒ playbook
  (即旧判据本身)。

**⑤ `short-description` 与死路拆分**

`render_skill_md` 的 `short` 改为可选参数,不传就不写——原实现是 `description[:60]`
暴力截断,产出从词中间断开。内核 `loader.rs:652` 本就按 `Option` 处理。
死路清单经 `_split_dead_ends` 拆进 `references/dead-ends.md`,SKILL.md 只留一行索引。

**⑥ UI 可见性**

evolve skill 落盘后在界面上无处可见(自进化面板只有配方/画像,扩展页只列第三方,
Playbook 页只列录制)。「学到的关于我」新增「技能 — 从历史会话蒸馏」段,带
采纳/停用/删除,复用既有 `CappedScrollList` 模式;`SkillStore.loadEvolved()` 供数据。

### 验证

**全量精炼(37 条可精炼 candidate,1721s,claude-opus-5)**

| 结果 | 条数 | 占比 |
|---|---|---|
| skill | **29** | 78% |
| none | 7 | 18% |
| turn-fail | 1 | 2% |
| recipe | **0** | 0% |

账目自洽:配方 39 → 10(29 条降级后删除);剩余 10 = 7 条 `none` + 1 条 turn-fail +
2 条本就不进精炼(`google-chrome.open-app` 已 trusted、`google-chrome.profile` 脚本与
verify 齐备)。

- 29 条草稿**全部通过 `validate_skill_md`**;23 条带 `references/dead-ends.md`
- confidence 分布:high 3 / medium 17 / low 9(均未自动晋升,全部待人工采纳)
- `swift build --product Waisland` 通过
- evolve 27 例 unittest OK;`test_identity_gate` 17/17;`test_vindex_streams` 6 checks ALL PASS
- skysight 四模块 import 通过

产出名称由模型生成,与蜕化的 `intent_norm` 完全脱钩,例如 `frontmost.open-app` →
`drissionpage-headless-connect-failure`、`frontmost.users` → `pdf-chinese-text-edit-pymupdf`、
`frontmost.azure` → `azure-vps-key-install`。

`recipe = 0` 与上一节的裁决一致:learned 侧默认全走 skill,recipe 车道留给 seed。

### 待办(下一步)

- [ ] 成效判据闭环:同 `intent_norm` 注入 skill 后不再进 struggle → `promote(to="verified")`;
      仍 struggle 或用户 👎 → 标 `needs_refine`。复用既有 `is_struggle_success` 与水位,零新埋点
- [ ] UI 段落需重新打包重启后由开发者手测
- [ ] 29 条草稿待人工审阅采纳;近义 slug(`find-local-skills` / `find-local-skill-by-topic`)
      可考虑合并

---

## 2026-08-07 · skill 成效判据闭环(doing)

补上信任阶梯的最后一环:采纳之后凭什么升 verified、凭什么标 needs_refine。

### 完成了什么

**判据:同意图是否还在挣扎。**

skill 是 prose 注入,事件流里没有 skill_id,精确归因做不到——`skill_score.py` 现有的
computer-events 弱归因只对 computer-use 类有效,对 evolve 产的 shell/工具类知识完全失效。
但 evolve 手里有一个别处没有的信号:**这条 skill 的目的就是让下次不再摸索,那就直接测
这个**。零新埋点,复用既有 `episodes.jsonl` 与 `is_struggle_success` 的语义。

`pipeline.score_evolve_skills(state, episodes)`:

- 取样窗口从 `meta.promoted_at`(采纳时刻)起算 —— 否则会拿采纳前的旧数据倒推因果
- 可判样本 = 同 `intent_norm` 且 outcome ∈ {`struggle_success`, `struggle_fail`}(还在挣扎)
  ∪ {`clean_success`, `minor`}(顺了);`abandoned` 语义含混,两边都不算
- 少于 `SKILL_MIN_SAMPLES = 2` 条不下结论
- 全部顺 → `promote(to="verified")`;有任一挣扎、或任一样本在 `suspect_episodes`
  (用户 👎)→ 只标 `needs_refine` **不降级**(撤回注入是重动作,留给人)
- 只判 `origin == wai-evolve` 的;录制线的 skill 仍走 `skill_score.py` 的执行成效

`intent_norm` 落进 `meta.intent`(新草稿);origin 键之前落盘的按
`source = "evolve:<episode_id>"` 回查 episode 兜底。

状态输出新增 `skills` 计数(草稿/已采纳/verified),`status.json` 与 `print_status` 同步。

**顺手修的健壮性问题**:`skill_store._append_index` 原用硬下标读 `meta["title"]` 等字段,
meta 来自旧版本或人工编辑时缺一个展示字段就 KeyError,会拖垮整轮 pipeline。改为全 `.get`。

### 验证

新增 `Sources/tools/evolve/test_skill_score.py`,7 例全过,锁死语义:

| 用例 | 断言 |
|---|---|
| 采纳后不再挣扎 | 升 verified |
| 采纳后仍挣扎 | 标 needs_refine,**status 保持 adopted 不降级** |
| 样本顺利但用户 👎 | 一票否决 → needs_refine |
| 采纳前的挣扎 | 不计入(因果不倒置),且样本不足不下结论 |
| 其它 intent 的挣扎 | 不计入 |
| meta 无 intent | 按 source 回查 episode 成功取样 |
| origin 为 playbook | 不由本判据处理 |

- Python 全量:34 例 unittest OK;`test_identity_gate` 17/17;`test_vindex_streams` 6 checks ALL PASS
- `swift build --product Waisland` 通过
- **真实 pipeline 端到端跑通**(`--no-refine --no-profile`,11.4s):

```
  recipes      : 10(✅trusted 1 · ✅verified 0 · 🟡candidate 9)
  skills       : 草稿 29 · 已采纳 0 · ✅verified 0(会话蒸馏,采纳后由内核原生加载)
```

29 条草稿全部停在 draft —— 草稿目录 loader 不扫,**当前没有任何蒸馏产物被注入会话**,
等人工采纳后成效判据才开始取样。

### 待办

- [ ] 重新打包重启,由开发者手测「学到的关于我」新增的「技能」段(采纳/停用/删除)
- [ ] 29 条草稿待人工审阅采纳;近义 slug(`find-local-skills` / `find-local-skill-by-topic`)
      可考虑合并

---

## 2026-08-07 · 近义 skill 合并 + intent 多值支持(doing)

### 完成了什么

**合并 `find-local-skill-by-topic` → `find-local-skills`。**

两条来自不同 episode 却治同一件事(前者源自「检索润色简历的 skill」`frontmost.skill`,
后者源自「检索制作 ppt 的 skills」`frontmost.ppt`)。合并要点:

- 步骤取并集并去重(三个 skill 目录一次列完、中英文关键词 `rg`、`head` 确认真对口、
  报 slug+路径+边界、最后才 `skill-installer`)
- `references/dead-ends.md` 取两份并集,按「定位错路 / 命令写法 / 安装环节」分组,共 8 条
- 「已知结论」合并三条可直接引用的定位事实(`frontend-slides` / `lark-slides` / `LLMInternSkill`)
- `event_count` 3 + 4 = 7,confidence 随之 medium → high;`merged_from` 记两个源 episode

**`meta.intent` 支持多值。** 合并后的 skill 覆盖多个 `intent_norm`,而成效判据按 intent
取样——只认单值会让另一半意图的挣扎完全看不见,把「其中一个还在挣扎」误判成「全顺」
进而错误升 verified。`pipeline._skill_intent` 改为 `_skill_intents`,返回集合,字符串与
列表都收,回查 episode 的兜底不变。

### 验证

- 新增用例 `test_merged_skill_samples_every_intent`:`intent = [ppt, skill]`,ppt 顺、
  skill 仍挣扎 → 断言 `needs_refine=1, verified=0`(只看其一会误判成 verified)
- Python 全量 35 例 unittest OK
- 合并后的 SKILL.md 过 `validate_skill_md`
- 草稿数 29 → 28,`pipeline._skill_counts()` 读数一致
- `swift build --product Waisland` 通过

### 待办

- [ ] 由开发者重新打包重启,手测「学到的关于我」新增的「技能」段(采纳/停用/删除)
- [ ] 28 条草稿待人工审阅采纳;采纳后成效判据开始取样

---

## 2026-08-07 · skill 管理 UI(查看 / 三类分区 / 翻页)(doing)

### 完成了什么

**① 「学到的关于我」技能列表补「查看」按钮。** 原先只有采纳/停用/删除,看不到正文就要
决定是否注入,判断没有依据。状态角标同步支持 `verified`(原先只有 已采纳/草稿 两态)。

**② 「扩展 ▸ Skills」改为三类分区 + 翻页。** 分区判据即 `metadata.origin`:

| 分区 | 数据源 | 行内操作 |
|---|---|---|
| 导入技能 | `SkillStore.loadImported()`(无 origin) | 查看 / 删除 |
| 蒸馏技能 | `SkillStore.loadEvolved()` | 查看 / 采纳·停用 / 删除 |
| Computer Playbook | `SkillStore.loadPlaybooks()` | 查看 / 采纳·停用 / 删除 |

每页 5 条。Section 标题固定为「技能库 · ~/.wai/skills/」——分段选择器本身已写着当前
分类,标题再重复一次是噪声。

**③ 两个共享组件(`Views/Components/`)**

- `SkillPreviewSheet` —— 由 `ExtensionsSettingsTab` 里的私有 `ImportedSkillPreviewSheet`
  提升而来,三类 skill 与两个面板共用;加了来源角标、goal 摘要与「在访达中显示」
- `PagedList` —— 翻页列表。与 `CappedScrollList`(定高滚动)的分工:条目多且要逐条操作
  (采纳/删除)时用翻页,滚动会让操作目标一直移动;纯浏览用滚动。数据缩短后页码自动
  夹回有效区间,删完当前页最后一条不会停在空页

`SkillStore` 相应补 `loadPlaybooks()`,`loadEvolved`/`loadPlaybooks` 收敛为同一个
`loadDistilled(origin:)`;`ComputerPlaybookSettingsSection` 改用 `loadPlaybooks()`。

### 验证

- `swift build --product Waisland` 通过;Python 全量 35 例 unittest OK
- 离屏快照(`WAI_SNAPSHOT_DIR`)出图:三段选择器、5 条一页、页脚
  「第 1/7 页 · 共 32 条」+ 上一页/下一页 均正确渲染
- 单文件行数 ExtensionsSettingsTab 460 / LearnedSettingsTab 519,均在宪法 1000 行内

**生产环境独立验证(非计划内,但结论有力):** 开发者于本机 14:33 重新打包,岛在
14:38(`2026-08-07T06:38:16Z`)按自身调度跑了一轮 pipeline,用**真实 Provider 与钥匙串
凭据**把又一条 candidate 精炼成 skill,产出 `check-in-chy-public-service-edge` —— 目录
结构、`origin: wai-evolve`、`references/dead-ends.md` 齐备,过 `validate_skill_md`。
这条不是测试夹具产的,是整条链路在生产条件下自己跑出来的。

其 description 还自发写出了与既有 skill 的分工边界:「不负责 Any Router / 薄荷公益站、
不负责 WAI 专用 Chrome Profile 流程(那走 check-in-bohe-public-service)」。

因此当前读数:配方 10 → **9**,evolve skill 草稿 28 → **29**。

### 待办

- [ ] UI 改动需再打一次包(14:33 那版 Swift 二进制早于本节改动),重启后手测
      「查看」弹窗与三分区翻页
- [ ] 29 条草稿待人工审阅采纳

---

## 2026-08-07 · 蒸馏模型独立设置(doing)

### 起因

确认「skill 是哪个模型蒸的」时查出一条隐性耦合:`refine_recipe` 走 `run_turn` →
`WAI_EVOLVE_REFINE_*` 前缀,该前缀由 `ToolModelEnvironment.applyConversation` 从
`SettingsKeys.model`(**对话模型**)注入 —— 用的不是后台摘要模型。生产数据佐证:今天
37 次 refine 的 rollout 里 `model_context_window = 950000`(claude 档),而记忆固结那些
turn 是 258400,确系两个不同模型。

问题在于 `IslandViewModel.applyPosture` 有个双写:在**岛上**临时切会话模型时,除了改当前
会话也会回写 `SettingsKeys.model`(「新会话模板」语义)。于是把某个会话切到便宜模型
调试,后台蒸馏会**静默跟着降级**,而蒸馏恰恰是最吃推理的一环。

### 完成了什么

设置 ▸ 模型 新增第三块 Provider「蒸馏模型」,复用既有 `ProviderBlock`,与另两块并列:

| 键 | 说明 |
|---|---|
| `distill.baseURL` / `distill.model` / `distill.wireApi` / `distill.anthropicBeta` | UserDefaults |
| `distill.apiKey` | 钥匙串(`ProviderSecret.distillApiKey`) |

`applyConversation` 更名 `applyDistill`,语义:**整块要么全用要么全不用**。填了
`distill.baseURL` 就按蒸馏那套走(模型/协议/Key 全取蒸馏那份),否则整块回落到对话模型
(= 本功能上线前的行为)。不做逐字段混搭 —— 半套配置会拼出 Key 与端点不匹配的 Provider,
失败还很难查。

Python 侧零改动:前缀仍是 `WAI_EVOLVE_REFINE_*`。

### 验证

新增 `Tests/WaislandTests/ToolModelEnvironmentTests.swift`,4 例锁死路由:

| 用例 | 断言 |
|---|---|
| 未配置蒸馏 Provider | 整块回落对话模型(保持原行为) |
| 填了蒸馏 Base URL | 整块覆盖,不受对话模型/会话切换影响 |
| 只填 Base URL 不填模型 | 走蒸馏端点 + 该 Provider 默认模型,**不回捡对话模型名**(那个名字多半在另一网关上不存在) |
| 只填模型不填 Base URL | 视为未配置,仍回落对话模型(拒绝混搭) |

为可测试性,`applyDistill` 增加 `defaults:` 参数(缺省 `.standard`),与既有
`EvolveAutomationScheduler.migrateLegacyPreference(in:)` 同一注入风格。

- **`swift test` 全量 117 例通过**。顺带修了 `SlashCommandTests`:它构造 `LearnedSkill`
  时仍用已被 `SkillOrigin` 枚举取代的 `isComputerPlaybook: Bool`,改为传 `origin`。
  (此前几轮只跑了 `swift build` 没跑 `swift test`,漏到现在。)
- 离屏快照确认设置 ▸ 模型 页渲染正常(第三块在 564pt 窗口折叠线以下,需滚动查看)

### 待办

- [ ] 重新打包重启后手测:模型页第三块、「查看」弹窗、扩展页三分区翻页
- [ ] 29 条草稿待人工审阅采纳

---

## 2026-08-07 · 蒸馏/摘要模型 effort · 查看弹窗失效修复 · Skills 面板返工(doing)

### 完成了什么

**① 蒸馏模型 footer 改为**「自进化把「摸索成功」的轨迹蒸馏成配方与技能时所用的模型，
推荐强推理模型」。

**② 蒸馏模型与后台摘要模型各加推理强度下拉。** `ProviderBlock` 增 `effortKey: String?`
可选参数(不传即不显示——对话模型的 effort 在岛上按会话选,设置页不重复)。档位随模型变
(`EffortCatalog.options(for:)`);换模型后旧档位非法时自动落回「默认」,不留坏值;模型为空
(用 Provider 默认模型)时禁用该下拉——档位无从校验,发一个网关会 400 的值更糟。

链路:`SettingsKeys.distillEffort` / `skysightEffort` → `ToolModelConfiguration.effort` →
环境变量 `<PREFIX>_EFFORT` → `refine._provider_runtime` 转成 `-c model_reasoning_effort=…`
(内核 `wai/core/src/config/mod.rs:892` 支持该键)。**Provider 未配置时也照发** —— effort 是
模型级设置,与 Provider 是否独立无关。实测三种情形:

```
带 Provider : ['model_reasoning_effort="xhigh"'] | model=claude-opus-5
无 Provider : ['model_reasoning_effort="xhigh"'] | provider=None
无 effort   : []
```

**③ 「查看」按钮重复开关后失效 —— 两个原因叠加,均已修**

- **同一视图上叠了三个 `.sheet` 修饰符**(`LearnedSettingsTab` 的记忆图谱 / 每日回顾 /
  技能预览)。SwiftUI 在同一层级只可靠支持一个 sheet 出口,关掉其中一个之后另一个会再也
  弹不出来。三处合并为一个 `LearnedSheet` 枚举驱动的单一出口。
- **关闭回调里同步 `refresh()`**。查看不改任何状态,却在每次 dismiss 时重建整个列表
  (全新的 `LearnedSkill` 实例),让 `.sheet(item:)` 绑定的 identity 在关闭动画未结束时抖动。
  两个面板均改为关闭只置 nil。

**④ Skills 面板返工**

- 删掉「技能库 · ~/.wai/skills/」标题(分段选择器已写着当前分类,重复即噪声)
- 分段按钮三等分铺满卡片宽度:Form 行会给隐藏标签留位,把 Picker 挤得右侧留白(见反馈
  截图),故包一层 HStack 并显式 `.frame(maxWidth: .infinity)`
- 卡片外右下角加「打开数据目录」
- **导入技能也加启用/停用**。停用 = 移出根目录到 `.drafts/`(loader 只扫根目录),
  内容保留。`loadImported()` 相应改为同时扫两处,否则停用后条目会从列表消失

**⑤ 三个分区的 footer** 改为带真实路径:导入的 skills · `<root>/` ‖ 从历史会话蒸馏。
草稿不被加载,采纳后才注入 · `<root>/` ‖ 由 /teach 录制演示蒸馏 · `<root>/`

### 连带修复的两处判据

- **停用导入技能会把它错分成 Playbook。** 停用要写 `meta.json` 记状态,而扫描侧的回退
  判据是「有 meta.json 但无 origin ⇒ 旧 playbook」。`updateMetaStatus` 改为在 origin 缺失时
  写入该 skill 的真实 origin(导入的写 `installed`)。
- **导入技能的启用态判错。** 它们没有 meta.json,`status` 回退到 `"draft"` → 被显示成
  未采纳。改为按**位置**回退:在根目录即 `adopted`(与 `usable()` 的判据一致)。

### 验证

- `swift test` 全量 **117 例通过**;Python 35 例 unittest OK
- 离屏快照确认:三段等分无留白、每行「查看/停用/删除」、页脚
  「导入的 skills · ~/.wai/skills/」+ 右下角「打开数据目录」

### 待办

- [ ] 打包重启后手测:模型页两处 effort 下拉、查看弹窗反复开关、导入技能启用/停用往返
- [ ] 29 条草稿待人工审阅采纳

---

## 2026-08-07 · 分段控件铺满 + footer 文案(doing)

### 完成了什么

**① 三段控件各占 1/3 铺满卡片宽度。** 原生 `.pickerStyle(.segmented)` 做不到:它底层是
`NSSegmentedControl`,SwiftUI 未暴露 `segmentDistribution = .fillEqually`。实测两条路都无效
——套 `.frame(maxWidth: .infinity)`、以及用 `GeometryReader` 喂确定宽度,渲染出来都是同一个
固有宽度居中的结果(左右留白 63/58pt 对称即证据)。故新增 `Views/Components/SegmentedBar`
自绘:HStack + 每段 `.frame(maxWidth: .infinity)`,选中段填 accentColor,外层圆角轨道。
配 `-6` 负边距抵掉 Form 行内缩,与下方列表左右对齐。

**② 三个分区 footer 定稿:**

| 分区 | 文案 |
|---|---|
| 导入技能 | 存储于 ~/.wai/skills/ |
| 蒸馏技能 | 存储于 ~/.wai/skills/。从历史会话蒸馏的技能。 |
| Computer Playbook | 存储于 ~/.wai/skills/。由 /teach 录制演示蒸馏的技能。 |

### 验证

- 离屏快照:分段控件横跨 472→1441,与列表行左右对齐,两侧无短缺
- `swift test` 全量 117 例通过
- 单文件行数 ExtensionsSettingsTab 461 / SegmentedBar 41,均在宪法 1000 行内

### 待办

- [ ] 打包重启后手测:模型页两处 effort 下拉、查看弹窗反复开关、导入技能启用/停用往返
- [ ] 29 条草稿待人工审阅采纳

---

## 2026-08-07 · 会话列表改翻页(doing)

### 完成了什么

设置 ▸ 会话的两个分组(岛 / 后台)由「滚动懒加载」改为翻页,复用 `PagedList`。

- **每页 9 条**。父盒子原本刚好容纳 10 行,翻页条占掉一行位置,故取 9(用户确认)
- 删掉整套懒加载机制:`islandDisplayLimit` / `backgroundDisplayLimit` / `pageSize` /
  `loadMoreIfNeeded()` / `hasMore` / 底部 spinner。页码由 `PagedList` 内部 `@State` 持有,
  两个分组的视图身份本就按 scope 用 `.id()` 拆开,切分组时页码自然归零,不会串页
- footer 改为「存储于 ~/.wai/sessions/。」,右下角(列表盒子外)加「打开数据目录」
- 行内 `.padding(.horizontal, 20)` 上提到 `PagedList` 外层,让**行与翻页条同缩进**;
  分隔线 leading 相应由 80 改 60(减掉上提的那 20),视觉位置不变

### 验证

- `swift build` / `swift test` 全量 117 例通过
- 单文件 415 行(原 462),在宪法 1000 行内
- 离屏快照确认 footer 文案与「打开数据目录」渲染正确

**列表本体未能出图**:会话扫描是 `Task.detached` 异步,离屏窗口的 `onAppear` 在
`RunLoop.run(until:)` 里排不进来,把等待从 0.7s 拉到 3s 仍是 loading 态。为出图改生产代码
不划算,已还原。翻页组件本身在「扩展 ▸ Skills」已出图验过(同一 `PagedList`,仅 perPage
不同),此处待真机手测。

### 待办

- [ ] 打包重启后手测:会话翻页(每页 9 条、切「岛/后台」页码归零)、模型页两处 effort
      下拉、查看弹窗反复开关、导入技能启用/停用往返
- [ ] 29 条草稿待人工审阅采纳

---

## 2026-08-07 · 自进化面板全面翻页 + 会话扫描提速(doing)

开发者已完成上一批 UI 的真机手测,全部通过。本节是后续调整。

### 完成了什么

**① 「学到的关于我」六个列表全部改翻页**(复用 `PagedList`),每页条数按块定:

| 块 | 每页 | 数据目录 |
|---|---|---|
| 关于你 | 5 | `~/.wai/evolve` |
| 配方 | 5 | `~/.wai/evolve/recipes` |
| 技能 | 5 | `~/.wai/skills` |
| 连招 | 5 | `~/.wai/evolve` |
| 实体 | 6 | `~/.wai/evolve` |
| 每日回顾 | 10 | `~/.wai/skysight/daily` |

每块页脚统一走新的 `dataDirFooter(_:_:)`:左侧说明(空串则省略)+ 右下角「打开数据目录」。
`DailyEntry` 顺带把写死在 `scan()` 里的目录提成 `static var directory` 供页脚复用。

**② 「关于你」与「配方」互换位置** —— 画像块前置。

**③ 页脚文案:** 配方删除原文案(墓碑设定已移除,「不会再学回」不再成立);关于你改
「高置信会注入每次会话」(同样删掉墓碑措辞);技能改「配方铸不成的知识落成 skill。」。

**④ 会话扫描提速。** 先量再改:本机 939 个 rollout,合计头部 85 MB,**纯 IO 只要 0.05s**
—— 瓶颈根本不在读盘,而在把这 85 MB 整体 `String(data:)` 再 `split` 成 Substring。三处改动:

- `parseSummary` 改为**按 16 KB 分块读、逐行解析、拿齐即停**,不再一次性取 256 KB 后
  全量解码。上限仍是 256 KB。EOF 前的残留缓冲当作最后一行处理(末行可能无换行符)
- `parseDate` 原来**每个文件新建一次 `ISO8601DateFormatter`**(939 次),改为两档缓存;
  `ByteCountFormatter.string(fromByteCount:countStyle:)` 这个静态便利方法内部同样每次
  新建,一并缓存
- `condense` 先截断到 200 字再做整串替换 —— 结果最多 60 字,而首条消息可能是几十 KB 的粘贴

**实测(真机 939 个会话,取三轮)**:`1.58s → 0.83~0.97s`,约 1.7×。

### 验证

新增 `Tests/WaislandTests/SessionStoreScanTests.swift`,6 例锁定分块解析与原「读满再 split」
语义等价:

| 用例 | 断言 |
|---|---|
| 首行取 meta / 后续取 model+title | id/originator/model/title 全对 |
| 末行无换行符 | 仍被解析(分块读的 EOF 边界) |
| 字段跨过 16 KB 块边界 | 继续读下一块,不丢标题 |
| 无 session_meta | 整条丢弃 |
| thread store 正式名 | 覆盖首条消息预览 |
| 排序 | 按 lastActivityAt 倒序 |

写这批用例时撞出一个**测试自身的错误认知**:两份 rollout 若 meta 时间戳相同,
`lastActivityAt = max(meta 时间, mtime)` 会双双取到那个(未来的)meta 时间而并列,
退化成按 id 倒序 —— 排序用例必须用不同时间戳才测到真实信号。

- `swift test` 全量 **123 例通过**

### 未做:真正的「翻页时才加载」

会话列表仍是一次性全量扫描。原因:排序键(最近活动时间)与分组(岛/后台,取自文件内
`originator`)都需要**逐文件**信息,跳过任何文件都会让排序或页签计数出错。要做到只解析
当前页,得把 `SessionSummary` 拆成两阶段(先 id/originator/时间,再按页补 model/title),
代价是模型与 UI 都要改、且行内容会有可见的填充延迟。当前 0.83s 已在后台线程完成、有
spinner 兜底,故先止步于此;若真机仍觉慢再上两阶段。

### 待办

- [ ] 打包重启后手测:六块翻页与各自「打开数据目录」、关于你/配方新顺序
- [ ] 29 条草稿待人工审阅采纳

---

## 2026-08-10 · 会话列表两阶段加载(doing)

上一轮把全量扫描从 1.58s 压到 0.83s 后,开发者反馈「仍会有转圈加载等待」。本轮做两阶段。

### 先量上界,再定路线

| 项 | 耗时(936 份 rollout) |
|---|---|
| 枚举 + stat | 0.005s |
| 仅打开 + 读 4 KB | 0.119s |
| 全量深扫(现状) | 1.324s |

排序键(最近活动时间)与分组键(originator)都只在 **session_meta 首行**,所以浅扫的
理论下界就在 0.12s 量级 —— 那 1.3s 里绝大部分是为看不见的行读到「首条 user_message」付的。

### 完成了什么

`parseSummary` 加 `deep` 开关,拆出两条路径:

- `listMeta()` —— 浅扫,只读首行 meta,拿 id/originator/时间。够排序、分组与页签计数
- `enrich(_:)` —— 深读单份头部,补模型与标题预览;`SessionSummary.enriched` 标记状态
- `PagedList` 新增 `onVisible:` 回调(首次出现与翻页各触发一次),会话页据此**只给当前
  页那 9 行**补齐,一次 state 更新

浅扫不再拼副标题:两次 `Formatter.string` 乘以全量文件全是为看不见的行付账,`enrich`
本就会重算。

### 两个被实测推翻的直觉

- **「浅扫只要首行,分块调小到 4 KB 更快」——错,反而从 0.40s 劣化到 0.71s。**
  实测 `session_meta` 单行中位 **24.7 KB**(嵌了配置),880 份里 779 份超过 16 KB;块越小
  每份要的 `read` 次数越多。反向调整才对:**首块取 40 KB**(覆盖实测 max 36.4 KB),把
  绝大多数文件从两次 read 降到一次 —— 浅扫 0.40s → **0.30s**,深扫也顺带 0.91s → 0.80s。
- **「有文件没有 meta,会白读满 256 KB」——错。** 逐份核对:880 份全部首行即
  `session_meta`,无一例外。

### 结果

| 阶段 | 耗时 |
|---|---|
| 开发者当前构建(优化前) | 1.58s |
| 上一轮(分块 + formatter 缓存) | 0.83s |
| **本轮浅扫** | **0.30s** |
| 当前页补齐 9 条 | 0.028s |

首屏从 1.58s 降到 0.30s(约 5×),补齐在 30ms 内完成,肉眼应无填充过程。

### 验证

`SessionStoreScanTests` 增至 10 例,新增 4 例锁两阶段语义:

| 用例 | 断言 |
|---|---|
| 浅扫结果 | 有 id/originator(可排序分组),model/subtitle 留空,`enriched=false` |
| enrich 后 | model/title/subtitle 与一次性深扫**逐字段相等** |
| 重复 enrich | 原样返回,不重复读盘 |
| 浅扫与深扫的顺序 | 必须一致 —— 否则补齐时行会跳动 |

- `swift test` 全量 **127 例通过**

### 剩余成本

0.30s 里的大头是 880 份 × 25 KB ≈ 22 MB 的 `session_meta` JSON 解析。要再压只能对这行做
定向字段抠取(不走 JSONSerialization),但那是拿格式稳定性换速度,不值。

### 待办

- [ ] 打包重启后手测:会话页首屏是否还有可感转圈、翻页时标题/模型是否有可见填充
- [ ] 29 条草稿待人工审阅采纳

---

## 2026-08-10 · 交付清单(done)

evolve skill 车道从「产出恒为 0」到端到端跑通并落盘,连同配套的三类 skill 管理 UI 与
两处性能优化,本线收尾。真机手测全部通过。

### 交付内容

| # | 内容 |
|---|---|
| 1 | **删除墓碑机制**(两套 `banned.jsonl`)。删除语义改为「删了就删了,重新蒸馏才回来」,由既有 `distilled` / `profile_seen` / `refine_attempted` 水位承担抑制 |
| 2 | **修 `refine._field`**:只认双引号单行标量,模型对多行 script/verify 一律用 `'''…'''` → 97 次 refine 全废在这一个正则上 |
| 3 | **路由改由安全闸判定**:过 `validate_script` 白名单 + 有 PASS/FAIL 才铸 recipe,否则降级 skill。不再依赖模型自愿输出 `SKILL:` |
| 4 | **蒸馏契约按 Agent Skills 规范**,白名单从 `safety.ALLOWED_EXEC` 动态注入。纠正:skill-creator 内核已内置(`wai/skills/src/assets/samples/`),无需从 codex fork |
| 5 | **落盘复用 `skill_store.write_draft`** → `~/.wai/skills/.drafts/<slug>/`,含 `references/dead-ends.md`(渐进式披露) |
| 6 | **三类 skill 分类** `metadata.origin`:缺省(传统)/ `wai-playbook` / `wai-evolve`;Swift 侧 `SkillOrigin` 三值枚举 |
| 7 | **内置 SKILL.md 校验**,复刻 skill-creator 的 `quick_validate.py` 规则,不引 pyyaml |
| 8 | **成效判据闭环**:采纳后同 intent 不再 struggle → 升 verified;仍 struggle 或被 👎 → 标 needs_refine。零新埋点 |
| 9 | **蒸馏模型独立设置**(设置 ▸ 模型第三块)+ 蒸馏/摘要模型各加 effort 下拉 |
| 10 | **skill 管理 UI**:扩展页三分区翻页、学到的关于我六块翻页 + 各自「打开数据目录」、`SkillPreviewSheet` 查看 |
| 11 | **会话扫描两阶段**:1.58s → 0.30s |

### 最终验证(2026-08-10)

- `swift build --product Waisland` 通过;`swift test` **127 例全通过**
- Python evolve **35 例 unittest 通过**;`test_identity_gate` 17/17;`test_vindex_streams` 6 checks ALL PASS;skysight 四模块 import 通过
- 真机手测:模型页两处 effort、查看弹窗反复开关、导入技能启用/停用往返、三分区翻页、
  会话翻页 —— 开发者确认全部通过
- **生产环境自证**:岛按自身调度跑 pipeline,用真实 Provider 把 candidate 精炼成
  `check-in-chy-public-service-edge`,目录结构/origin/references 齐备且过校验

### 数据现状

- 全量精炼 37 条可精炼 candidate:**skill 29 / none 7 / turn-fail 1 / recipe 0**
- 配方 39 → 9;evolve skill 草稿 **29 条**(其中 `find-local-skills` 由两条近义合并而来)
- 29 条草稿**全部停在 `.drafts/`**,loader 不扫 —— 当前没有任何蒸馏产物被注入会话

### 未做 / 已裁决

- **recipe 车道维持现状**:`ALLOWED_EXEC` 的 14 个二进制覆盖系统开关类操作,与本机真实
  工作面(git/ssh/lark-cli/Python/浏览器 AX)不相交,learned 侧默认全走 skill
- **会话扫描不再深挖**:剩余 0.30s 的大头是 22 MB `session_meta` JSON 解析,再压需对该行
  做定向字段抠取,拿格式稳定性换速度,不值

### 遗留(交给开发者)

- 29 条草稿待人工审阅采纳。**采纳等于把内容注入每次会话**,且其中数条含本机具体事实
  (VPS IP、项目路径、代理端口),建议用「查看」逐条过目后再决定
- 采纳后成效判据才开始取样,需同意图再出现 ≥2 次方下结论

## 追加:蒸馏 prompt 动态引用 skill-creator 规范段(2026-08-14)

**背景**:核查「蒸馏是否调用标准 skill-creator」——结论是没有调用,`recipe_extraction.md`
把规范内联抄写(NAME 格式/DESCRIPTION 触发条件写法),另有一句「参考 .system/skill-creator」
的死文字(23 个 refine turn rollout 实证 0 次工具调用,模型从未读过该文件)。产物虽 16/16
合规,但内联规则与内核 skill-creator 存在双源漂移隐患:内核升级规范时蒸馏侧不会跟进。

**完成**:
- `recipe_extraction.md`:删除死引用,挖 `{DESC_SPEC}` 占位符;蒸馏专属的正反例保留作兜底
- `distill.py` 新增 `_desc_spec()`:按标题正则(`^#{2,6}\s*Frontmatter\s*$`)从
  `~/.wai/skills/.system/skill-creator/SKILL.md` 截取 description 官方规范段(截断 2000 字符)
  拼进 prompt;文件缺失/标题改名返回空串优雅降级,蒸馏不因此断
- 同批交付:设置页蒸馏技能副标题曾显示用户原话(`SkillStore` 优先取 meta.goal 的展示层
  取值),`LearnedSkill.goal` 拆成 `subtitle`(frontmatter description 优先)+`sourceGoal`
  (原话仅在 SkillPreviewSheet 作「来源指令」溯源);内核注入自始只用 description,模型不受影响

**验证**(2026-08-14):
- 真实构建 prompt 断言规范段已拼入(`primary triggering mechanism` 等原文命中)、占位符无残留
- 两条降级路径(文件不存在/标题缺失)均返回空串,prompt 仍完整
- evolve 五个测试脚本(turns/silent_gate/skill_score/identity_gate/render_atomic)全 PASS
- `swift build --product Waisland` 通过,`build-app.sh` 重打包,bundle 内两份文件均已同步

## 追加:skill 蒸馏正文截断修复——产物对齐 skill-creator 标准(2026-08-17)

**背景**:用户发现 `.drafts/` 里 wai-evolve 来源的 9 份 skill 草稿全是半成品——步骤只有
第一步开头,且全部断在「正文第一个 ```bash 围栏该出现的位置」(前几步只用行内反引号的
能多活几步,如 azure-vps-key-install 撑到第 4 步)。根因三层:①蒸馏 prompt 要求正文包进
```markdown 块,而操作手册类正文必然内嵌代码围栏,包裹约定与嵌套围栏天生冲突;
②`refine._parse_skill_block` 用非贪婪 `(.*?)``` 提取,撞上正文里第一个 ``` 就收口,
后半全部静默丢弃;③落盘只校验「正文非空」,半份正文照常过闸。旁证:唯一完整的
send-wechat-message 来自 rec-* 录制车道,不走这条解析。另发现次要 bug:模型把 frontmatter
写进正文块时未剥离,write_draft 再套一层,落成双 frontmatter(ssh-frp 那份)。

**完成**(用户裁决:产出必须严格按标准 skill-creator 流程):
- `recipe_extraction.md`:skill 分支改为输出**一份完整标准 SKILL.md 全文**,以哨兵行
  `<<<SKILL.md`/`SKILL.md>>>` 定界(传输层定界与 markdown 语法正交,正文围栏随便写);
  硬性要求逐条对齐 skill-creator 官方规范——frontmatter 只含 name/description、
  「何时使用」只进 description(正文禁写该段,body 触发后才加载)、祈使句、围栏必须闭合
- `refine.py`:解析层重写。`_extract_skill_md` 哨兵优先,模型不守约时退回 ```markdown
  块但改**贪婪**匹配吃到最后一个 ```;`_split_frontmatter` 剥掉正文自带 frontmatter
  (render_skill_md 统一重渲染,双 frontmatter 根治);`_body_complete` 完整性闸——
  围栏成对(奇数=截断)+「步骤/验证」两段齐全,残正文宁可 parse-fail 不落盘;
  name/description 取值链 frontmatter→NAME:/DESCRIPTION: 行→fallback;
  `_downgrade_body` 段名「做法」→「步骤」与新约定统一
- 新增 `test_refine_parse.py` 8 例:嵌套围栏存活/截断拒收/奇数围栏拒收/缺验证段拒收/
  frontmatter 剥离/旧格式贪婪兜底/降级 fallback 补位/空输入
- 一次性重蒸:9 份半成品的源 episode 全在 episodes.jsonl,以岛同构 env
  (WAI_EVOLVE_REFINE_*,claude-opus-4-6-thinking/anthropic/high)逐条重跑
  build_extraction_prompt→run_turn→parse_refined→_append_skill

**验证**(2026-08-17):
- test_refine_parse.py 8/8 PASS;evolve 全套既有测试(identity_gate 17/17、profile_graph、
  render_atomic、runtime_clients、silent_gate、skill_score、turns、vindex_streams)零回归
- 端到端首条:ssh-frp-tunnel-diagnose-ai504 截断版 23 行 → 重蒸 52 行,单份 frontmatter、
  description 完整承载触发+边界、3 步全闭合围栏、验证段带 PASS/FAIL、死路段自动拆
  references/dead-ends.md(渐进式披露生效)
- 全量重蒸结果(9 条源 episode):**7 条产出完整草稿**(46–124 行,机检全过:围栏成对+
  步骤/验证段齐+单 frontmatter)——check-in-chy-public-service-edge /
  diagnose-remote-server-connectivity / diagnose-ssh-frp-tunnel-198-51-100-7 /
  grok-reg-protocol-cpa-dual-export / grok-reg-proxy-chain-setup /
  ssh-remote-mihomo-proxy-test / vps-hotmail-register-cli;**2 条模型对抗自检合法拒蒸**
  (azure-vps-key-install:胜出步骤 ssh-keygen -e 导出的是公钥、cc-switch:胜出步骤只是
  诊断复现非修复)——拒绝沉淀有毒轨迹正是对抗式自检的设计意图
- 顺手修:模型把 `RECIPE: none` 写成行内代码/加粗时被行首正则漏认、误记 parse-fail;
  `parse_refined` 容忍两侧包裹符,测试补第 9 例(9/9 PASS)
- 9 份旧半成品草稿目录已删(UI 按目录扫描,jsonl 仅审计,删目录即从「学习成果」页消失);
  临时 key 文件与一次性重蒸脚本用毕即删
