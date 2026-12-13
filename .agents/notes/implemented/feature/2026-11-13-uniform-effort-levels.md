# Agent Note: 推理强度统一六档，选什么下发什么

Status: implemented

## Problem

推理强度原来按模型给档位：App 里的 `EffortCatalog` 按模型 id 硬编码每个模型可选哪几档、默认哪一档；
内核再按模型目录（`supported_reasoning_levels`、`default_reasoning_level`）把请求的档位钳到支持的档位里，
没选时还用模型默认档补上。两层映射叠在一起，用户在输入框里选的档位不一定是真正发出去的档位；换模型时
档位被重置；没有「不指定」这一档。

## Decision

所有模型同一套档位：**default、low、medium、high、xhigh、max**。default 表示不下发推理强度，由上游用
模型自己的默认深度；其余五档选哪档就原样下发哪档，App 和内核都不再按模型映射、钳制或补默认档。

- **App（`Support/SettingsStore.swift` 的 `EffortCatalog`）**：只剩 `levels` 五档和 `defaultLabel`。
  会话姿态里存空串表示 default；`isValid` 只认这五档，`effective` 把其余值一律视为 default。
  换模型时保留本会话选的档位。设置页「按用途选模型」的强度下拉同样是 default 加五档。
- **输入框**：effort 胶囊点开是一条分段胶囊（`Views/EffortSegmentView.swift`），六段等宽，default 与
  后五段之间一条竖线，每段有悬停底。点哪段选哪段；按住拖动时选中块跟手，松手吸附到最近一档，浮层随即
  收起；左右方向键移一档。浮层 `EffortPopover` 是自己的玻璃面板：居中弹在胶囊上方 6pt（放不下才朝下），
  外框圆角 = 档位条圆角 + 6pt 留白，两层同心；自己接管箭头光标；点外面、Esc、应用切走或宿主窗口
  变动时收起，再点胶囊也是收起。岛和桌面共用。
- **内核**：
  - `TurnContext::with_model` 原样沿用当前档位，不再按新模型的支持档位钳制；
  - `effective_reasoning_effort` 直接返回所选档位；
  - Responses：选了档就带 `reasoning.effort`，模型目录没登记推理能力也照发；思考摘要仍只对登记了
    摘要能力的模型请求；
  - Chat Completions：选了档就带 `reasoning_effort`；
  - Anthropic：选了档才开 adaptive thinking；
  - 子智能体继承父会话的档位，default 照样不下发。

## Consequences

- **收益**：输入框显示的档位就是发出去的档位；所有模型操作一致；default 让不支持推理参数的模型也能直接用。
- **代价**：
  - 给非推理模型或上限较低的模型选了具体档位，上游可能直接拒绝（如 gpt-4o 走 chat 端点会 400），
    或者思考过久超时（grok、glm、deepseek 选 high 以上曾撞满网关 125 秒上限）。这时改选 default
    或更低的档位。
  - Claude 走 Anthropic 协议时，default 不开思考。
- **离屏图**：`effort-segment` 在仿输入框的窗口里弹出真实浮层，出停在 high 与悬停 low 两张图（玻璃底
  离屏画不出，用同圆角底色代替），并打印浮层与胶囊的中心、间距，以及模拟拖到最左松手后的选择结果。

## Verification

- `swift test` 全量 490 项通过。
- `cargo test -p wai-core --lib`（turn_context、turn_metadata、multi_agents、client 相关）98 项通过；
  `turn_context_with_model_updates_model_fields` 断言换模型后档位原样沿用。
