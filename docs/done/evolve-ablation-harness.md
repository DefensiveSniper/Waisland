# 自进化注入层的消融闭环：让 COOKBOOK 变成可测量的变量

> 状态：done
> 立项日期：2026-08-23
> 改动日期：2026-08-24
>
> 关联：`docs/analytics-evolve-telemetry.md`（内核结构化事实喂 evolve 的另一条线）、
> `docs/done/self-evolution-BUILDLOG.md`（evolve 闭环本体）、`tools/eval/README.md`（工具用法）。

## 1. 一句话

岛把 `COOKBOOK.md` + `CURRENT.md` 注入模型上下文，但 `tools/eval/run.py` 从来不带这层——
于是自进化体系最主要的输出通道**无法被消融、也就无法被证明有用**。本次给 run.py 补上与岛
逐字节一致的注入拼接，并把它变成可开关的对照维度。

## 2. 缺口

评估体系原有三层，注入层恰好落在覆盖之外：

| 对象 | 谁在验 | 状态 |
|---|---|---|
| 单条 recipe 的确定性 | `evolve/gate.py` 直接重放 script + verify | ✅ 闭环 |
| 单个 skill 的成效 | `skysight/skill_score.py` 弱归因 ok 率 | ⚠️ 归因弱 |
| **整个 COOKBOOK 注入是否让 agent 变好** | **无** | ❌ 测不了 |

旧 README 自己写明了这条限制：*「`run.py` 不带这层 —— 所以对 evolve 学到的配方它不构成有效
A/B」*。而「每个主要特性都应可独立关闭、定期跑消融验证实际贡献」正是评估体系对**特性债务**
（曾有效但已过时的特性）的唯一防线。注入层不可消融，就没人能回答「自进化到底有没有用」。

## 3. 做了什么

**注入层。** 复刻岛的合并逻辑（基底指令 + `\n\n` + 每个启用层，顺序与岛一致），经
`-c model_instructions_file` 下发。新增 `--inject all|none|cookbook|skysight`（可逗号组合），
默认 `all` 即与岛等价。

**产物落在 run 目录。** 合并结果写 `<run>/instructions.md`，**绝不写岛正在使用的活文件**——
覆写它会污染用户当前会话。同时落 `instructions.manifest.json`：各层路径、字节数、内容 sha。

**消融对照。** `--ablate` 一次跑两臂（A=不注入，B=当前 `--inject`）并出 `ablation.md`：
- 汇总表（完成数 / 工具调用总数 / 慢路往返 / 失败调用 / verify PASS）
- **配对分析**：逐题比方向 + 双侧符号检验 p。总量相减会被少数长尾任务主导，配对才看得出普遍性
- 样本量下的置信区间提示：语料 24 条只能筛方向
- **基底 sha 不一致时报告自曝作废**——prompt.md 中途改过，差异就不能归因于注入层

**跳过的任务不进配对。** 未跑的 mutating 任务若混进来，会被当成「零调用完美完成」而伪造增益。

## 4. 附带修掉的两处既存问题

**provider 死配置。** run.py 此前不传 provider，吃 `~/.wai/config.toml` 里的装机残留（旧本地
端点早已迁走）→ 每轮必然 `stream disconnected`。改为跟随岛的 UserDefaults 读取
base_url / model / wire_api（含 gemini 的 `/v1beta` 路由规则），`--provider config` 可退回旧行为。
**API Key 只认环境变量 `WAI_LOCAL_API_KEY`**：它在钥匙串里，本工具不读也不该读。
网关返 401/403 时立即中止本臂——一臂 24 轮、对照 48 轮，不中止就是几十分钟纯空转。

**README 死路径。** `score.py` 在仓库改版时移到了 `app-desktop/tools/eval/`（因为
`session-mining/mine.py` 也 import 它），但 README 仍按同目录给命令。已改为别名形式并标注实际位置。

## 5. 验证（2026-08-23）

1. **拼接与岛逐字节一致**：用当前真实的 COOKBOOK/CURRENT 复刻合并，与岛实际产出的
   `instructions-merged.md` 比对——36,449 B、sha 完全相同。
2. **端到端真机确认注入生效**：跑通一条真实任务，从 COOKBOOK 取独有探针串，在本轮 rollout
   中命中——证明 `-c model_instructions_file` 被内核接受且内容进入了模型上下文。
3. **单元测试 11 项全绿**（`tools/eval/test_run.py`）：覆盖 `--inject` 各拼写、拼接顺序与分隔符、
   空层不注入、产物不落岛的活文件、override 确实下发、符号检验、配对分析、基底不一致作废、
   跳过任务不进配对。
4. **鉴权快速中止已实测**：无 Key 时首条即中止，剩余任务不再空转。
5. **provider 解析实测**：解析结果与岛设置一致（正确网关 + 正确协议 + 正确模型）。

## 6. 当前限制

- **样本量**：语料 24 条、其中 18 条 mutating。不加 `--mutate` 只剩 6 条。单轮对照只能筛方向，
  小差异需多次复跑或扩语料。
- **鉴权**：跑之前需 `export WAI_LOCAL_API_KEY=…`，否则首条即 401 中止。
- **慢路仍受环境限制**：headless 跑未必有 Accessibility/Screen Recording 授权，AX 任务可能失败；
  慢路行为仍以刘海真实会话为准。
- **effort 未透传**：岛的 effort 走 turn/start 的 reasoning.effort，不在启动参数里，本 runner 未覆盖。

## 7. 变更记录

**2026-08-23 建档并交付**：给 `tools/eval/run.py` 补注入层（`--inject`）与消融对照（`--ablate`），
复刻岛的合并逻辑并经真机验证逐字节一致；附带修复 provider 死配置（跟随岛设置 + Key 走环境变量
+ 鉴权失败快速中止）与 README 的 `score.py` 死路径；新增 9 项单测（合计 11 项全绿）。
**验证**：见 §5 五条，均为本机实测。
