# Agent Note: 桌面端无痕侧聊（Incognito Mode）交互与视觉隔离

Status: implemented

## Problem

在 [会话记忆开关跨管线隔离](../bug-fix/2026-12-09-memory-mode-privacy-isolation.md) 落地后，底层已支持在首轮前与会话中途切换 `memory_mode = 'disabled'`，但桌面端缺少低成本进入无痕会话的交互入口，也缺少对普通会话、无痕会话与中途关闭记忆边界的持续视觉区分：

- 新建旁聊时用户必须先手动键入 `/memories` 才能进入隐私态，入口隐蔽。
- 普通会话与无痕会话在侧边栏、顶栏、输入栏和消息气泡上完全同形，多侧聊并开时容易在无痕/普通会话间发错内容。
- 普通会话中途执行 `/memories` 关闭记忆时，只依赖系统提示文本，重启恢复 rollout 后丢失记忆边界位置。

## Decision

复用 `ChatSession.memoryEnabled`、`state_5.sqlite::threads.memory_mode` 与 rollout `session_meta.memory_mode` 作为唯一状态源，在桌面端实现「无痕石墨（Incognito Slate）」视觉语言与空态 Hero 精灵切换入口：

1. **交互入口与生命周期**：
   - 新建旁聊空态（`chat.role == .side && chat.messages.isEmpty`）将 Hero 中央精灵包装为可交互的 `HeroSpriteButtonNSView`（主会话不可点）。普通空态下保持简洁不增加常驻文案，仅在悬停精灵时通过 `WaiTooltip` 提示「点击小精灵切换无痕模式」；点击调用 `SurfaceState.toggleNewSideChatPrivacy(on:)`，在发出首条消息前可点击精灵、Hero 底部提示胶囊或输入栏「无痕模式 ×」自由往返。
   - 发出首条消息后，空态 Hero 收起，输入栏胶囊转为只读状态标识「无痕模式」（移除 `×`）；会话进行中仍保留 `/memories` 斜杠指令，关闭记忆时往对话流追加一条 `MemoryBoundaryEvent.disabled` 分界线，不回退此前已记忆的内容。
2. **Pantone「无痕石墨」色彩与视觉隔离**：
   - `IncognitoInk` 采用无色相石板灰冷银色阶：Pantone `430 C`（`#7C878E` 精灵机体与帽冠）、Pantone `428 C`（`#C1C6C8` 宽檐帽檐、冷银虚线与胶囊）、`#E2E6E8`（像素眼高光）、Pantone `Black 6 C`（`#101820` 44% 透明输入卡底），与 `WaiNSInk` 四态语义色、紫色 `计划模式`（`systemPurple`）及节日主题色系零冲突。
   - 精灵与五处持续视觉锚点：
     - **精灵**：`PixelLogoNSView.incognito = true` 使用 `IncognitoSpriteArt` 绘制 `8×10` 宽檐帽像素精灵（保留眨眼与走步帧）。
     - **背景与顶栏**：画布叠加极淡斜纹与中心微光（`IncognitoBackdropNSView`，`hitTest -> nil`）；顶栏右侧标题旁展示「无痕」冷银虚线胶囊（`IncognitoHeaderPillNSView`），底线改为冷银虚线（`DashedHairlineNSView`）。
     - **输入卡**：采用 `Black 6 C` 微沉底 + 冷银虚线圆角边框、占位词「无痕提问，不会被记住」与工具栏 `IncognitoModePillNSView`。
     - **侧边栏**：普通侧聊保持纯文字行；无痕侧聊（含已关闭历史，由 `ThreadTitleStore.disabledMemoryThreadIDs(from:)` 从 `state_5.sqlite` 批量读取）展示行首 `12×12` `IncognitoHatBadgeNSView` + 冷银虚线圆角行框。
     - **消息区**：`ChatMessage.isPrivateMessage == true` 的用户气泡渲染冷银微底 + 虚线边框并屏蔽主题角标装饰；`ChatMessage.memoryBoundary` 渲染居中虚线胶囊与左右虚线轨（关闭态文案「已关闭记忆，后续内容不再记忆」），且在 `TranscriptTime`、`TranscriptScrollView`、`UserFenceRail` 中排除出时间分隔与定位栅栏。AI Markdown 正文、代码块及审批/问答卡保持完全免打扰。
3. **Rollout 边界回放**：
   - `SessionStore.transcript(of:)` 顺序追踪 rollout 中每条 `session_meta.memory_mode`：在已有消息后发生模式翻转时重建 `MemoryBoundaryEvent` 分界线，并将关闭区间内的 `user_message` 标记 `isPrivateMessage = true`；开局即为 `disabled` 的全程无痕会话不在顶部插多余分界线。

## Alternatives considered

- **使用紫色系（如紫罗兰/暗靛）作为无痕模式主题色**：在浏览器产品中隐私模式常见紫色心智，但在 WAI 输入栏中 `计划模式`（`PlanModePillNSView`）已独占 `NSColor.systemPurple`，同栏并列会出现色相冲突，且容易与节日主题强装饰互相干扰。采用无色相「无痕石墨」冷银色阶可与计划模式、四态语义色和所有主题安全共存。
- **在普通新会话 Hero 下方常驻文字提示「点击精灵切换无痕模式」**：能提升首次发现率，但会增加每次新建普通旁聊时的视觉噪音，破坏原本克制的空态排版。改为仅在悬停精灵时给出 Tooltip 提示，切入无痕态后再展示可点击的往返提示胶囊。
- **把无痕状态额外持久化一份在客户端 `UserDefaults`**：实现直接，但与内核 `state_5.sqlite::threads.memory_mode` 及 rollout `session_meta` 双写会漂移。全部界面状态（包括已关闭侧聊行标、历史消息气泡与中途分界线）直接从 `state_5.sqlite` 与 rollout 派生，保持单一真相源。

## Consequences

- **收益**：新建旁聊单次点击即可无感切换无痕模式；普通、无痕、中途关闭记忆三种会话形态在侧边栏、顶栏、输入栏与气泡上清晰可辨且不干扰 AI 正文阅读；重启或恢复历史无痕会话后，侧边栏帽标、用户气泡样式与中途记忆分界线完整还原。
- **代价与约束**：`DesktopSessionPaneNSView` 与 `TranscriptMessageRowNSView` 在主题刷新（`.waiThemeDidChange`）时必须以 `chat.memoryEnabled` / `message.isPrivateMessage` 优先屏蔽普通主题的输入卡与气泡覆写，后续扩展主题框架槽位时需保留这一隔离不变量。详见 [声明式主题框架](../ui/2026-12-04-wai-theme-framework.md) 与 [会话记忆开关跨管线隔离](../bug-fix/2026-12-09-memory-mode-privacy-isolation.md)。
