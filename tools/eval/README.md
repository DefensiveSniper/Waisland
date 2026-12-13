# WAI 系统级 App 指令调度 — 测量闭环

目标：让 wai 处理设置/日历/备忘录/提醒这类系统 App 时**又快又稳**。
方法：先测后优化。这个目录是把"实际体验"变成**可对比数据**的闭环。

```
真实使用(刘海)  ─┐
                 ├─►  rollout-*.jsonl  ──►  score.py  ──►  记分卡(md)
语料(run.py)    ─┘     (~/.wai/sessions)      分析器
     ▲
     └─ 注入层(--inject)：prompt.md + COOKBOOK.md + CURRENT.md   ──►  --ablate 出配对对照
```

## 三个文件

| 文件 | 作用 |
|---|---|
| `score.py`  | **中心件**（实际住在 `app-desktop/tools/eval/`，因为 `session-mining/mine.py` 也 import 它）。解析 rollout 会话流 → 调度记分卡：工具序列 / 慢路(computer/AX) vs 快路(shell) / 失败原因分类 / 慢路往返分布 / 系统App聚焦 / 最该优化的任务。 |
| `tasks.jsonl` | 语料：24 条真实一句话需求，覆盖 设置/日历/备忘录/提醒/音乐(回归)。`mutate` 标记会改系统状态的任务。 |
| `run.py` | 把语料喂给隔离的 `wai-app-server` turn，定位每条产生的 rollout，可选跑 verify，再调 score.py。用于**加配方前后的可控 A/B**，以及**自进化注入层的消融对照**。 |

## 怎么用

```bash
# score.py 住在 app-desktop/tools/eval/，本目录下用别名跑：
alias score=../../app-desktop/tools/eval/score.py

# 1) 看存量真实会话的基线（无需跑任何东西，立刻出数）
score --md baseline.md
score --real-only --system-only --per-task   # 只看刘海真实会话里触达系统App的
score --worst 15                              # 慢路往返最多 = 最该优化的任务

# 2) 跑语料建可复跑基线（只读任务，安全）
./run.py --label baseline
./run.py --mutate --only cal,note,rem              # 含写操作，按需

# 3) 改完 app_instructions 配方 / 提示后，复跑同一套语料，比 delta
./run.py --mutate --label with-recipes
#   再把两次 runs/<...>/scorecard.md 对比

# 4) 自进化到底有没有用？——一条命令跑两臂并出配对对照
export WAI_LOCAL_API_KEY=…            # 网关鉴权用；Key 在钥匙串，本工具不读
./run.py --mutate --ablate            # A: 不注入  vs  B: COOKBOOK + CURRENT
./run.py --mutate --ablate --inject cookbook   # 只消融自进化配方这一层
./run.py --inject none --label clean  # 单臂：只跑基底 prompt.md
```

## 两个数据源，各管一段（重要）

- **刘海真实会话**（`originator = wai-island`）：慢路/AX 行为、真实任务分布的最佳来源。`score.py` 默认就读它。
- **语料 `run.py`**：从终端 headless 跑独立 `wai-app-server`。强项是量**快路**（osascript/defaults）加配方前后的差异，
  以及**注入层的消融对照**（`--inject` / `--ablate`）。provider 默认跟随岛的设置（`--provider config` 可退回 config.toml）。
  ⚠️ 慢路 computer/AX 需要把 **Accessibility + Screen Recording** 授权给跑 wai-app-server 的进程（通常是你的终端）；
  headless 跑未必有，故 AX 任务在语料里可能失败——这是环境限制，不代表 wai 本身的慢路坏了。慢路看真实会话。

## 记分卡怎么读

- **慢路占比**：computer/AX 调用 / 总调用。高 = 该用配方把常见操作收敛成快路或固定步骤。
- **失败原因分类**：按 macOS/AppleScript 错误码归因（比按命令分类的失败率可信，因为 shell 常是多步复合命令）。
  - `AppleScript语法 / 对象取不到 / App找不到` = 模型**现写脚本写崩**的量级 → **验证过的快路配方**可直接消除。
  - `TCC/权限/AX录屏` = 授权问题 → 引导用户授权，不是写配方能解的。
- **慢路往返分布**：每会话 computer 调用次数。长尾(16+) = 模型在 AX 树里反复试探，最该优化。

## 已得结论（2026-06-09 基线，101 会话 / 916 调用）

1. 慢路 computer/AX 占 **55%**，但实际成功率 ~91%——**不是会失败，是贵**（中位 4 轮、长尾到 63 轮往返）。
2. 快路 shell 失败 **56%**，其中 **131 次是硬脚本错误**（语法91 + 对象21 + App找不到14 + UI5）；**TCC 授权失败 0 例**。
3. 因果链：**快路现写脚本写崩 → 掉进慢路 AX → 空转几十轮**。例：「播放晴天」63 轮往返、30 次失败。
4. JXA `Application('Music')` 在本机直接 -2700，模型反复撞同一堵墙。

**头号杠杆 = 给模型验证过的快路命令**（把 `app_instructions` 配方做到 osascript/shell 上，而不只是 AX 点击序列），
优先补：**System Settings / Calendar / Notes / Reminders**（当前无配方），并修 Apple Music 的快路 thrash。
配方机制入口：`wai/core/src/tools/handlers/computer.rs` 的 `app_instructions()` + `app_instructions/*.md`（仅在走 computer 工具时触发）。

**已落地（2026-06-09）：** 验证过的快路 osascript 写进了 `Resources/wai_instructions.md` 的「System apps — verified fast paths」一节（在"选工具之前"就引导走快路）。

**三份提示文件别搞混：**
- `Resources/wai_instructions.md` —— **刘海 app 实际加载这份**（AppServerBridge/WaiAgentBridge）。改它即改产品，下次会话生效、无需重编译；本目录基线就是针对它跑的。
- `wai/models-manager/prompt.md` —— app-server 内核烧录的基础指令，岛和 `run.py` 都以它为基底。
  岛经 `model_instructions_file` 在其后叠加 `~/.wai/evolve/COOKBOOK.md` + `~/.wai/evolve/skysight/CURRENT.md`
  （AppServerBridge.effectiveInstructionsFile）。`run.py` **已复刻同一拼接**并默认开启，故对 evolve
  学到的配方也构成有效 A/B；用 `--inject none` 关掉即得对照臂。
- `~/.wai/wai_instructions.md` —— 无代码读取的装机残留，忽略。

**runner 契约：**
- 单任务默认超时 240 秒，可用 `--timeout` 调整；失败任务显示 `✗` 并使 runner 最终返回非零。
- 协议事件写 `<id>.appserver.jsonl`，stderr/非 JSON 诊断写 `<id>.appserver.stderr.log`。
- 每次 run 落 `instructions.md`（本轮真实下发的合并指令）与 `instructions.manifest.json`
  （各层的字节数与 sha）。**两臂比较前先核基底 sha 是否一致**——不一致说明 prompt.md 中途改过，
  差异不能归因于注入层，`--ablate` 的对照表会自曝作废。
- 合并产物只落 run 目录，绝不写 `~/.wai/evolve/instructions-merged.md`（那是岛正在用的活文件）。
- provider 默认读岛的 UserDefaults（base_url / model / wire_api）；**API Key 只认环境变量
  `WAI_LOCAL_API_KEY`**，它在钥匙串里，本工具不读。网关返 401/403 时立即中止本臂，不空转整套语料。

**消融怎么读：**
`--ablate` 出 `runs/<stamp>-ablate/ablation.md`，含汇总表、**配对分析**（逐题比方向 + 符号检验 p）
和逐任务明细。看配对而非总量相减：总量会被少数长尾任务主导，配对才看得出普遍性。
报告末尾给出该样本量下的置信区间——语料 24 条，只能筛方向，小差异需多次复跑。

→ 验证刘海改动的正路：用刘海跑系统App任务后 `./score.py --real-only --since 2026-06-09`，看 AppleScript 错误数与慢路往返是否下降。
