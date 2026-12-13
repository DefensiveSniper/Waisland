# Agent Note: 自主科研工作流先遣版（/research 专属工作区、会话级 Board 与分层文献管道）

Status: implemented

## Problem

在 WAI 中开展端到端自主科研（借鉴 ScientistTwo 的局限挖掘 → 创新提案 → 先小后大验证范式），与普通对话式辅助存在四处结构性错配：

1. **输入起点不同**：真实科研从「一个垂直科研方向」出发，需要检索、筛选并获取几十篇分散在开放源与付费墙后的文献，而非单篇已准备好的开源论文；免费直下、科研通异步求助、本机自传三种渠道混合并存，异步求助不能阻塞主流程。
2. **上下文与沉淀缺口**：将数十篇论文全文直接喂给单个 Agent 会引发上下文溢出与注意力稀释；同时，每次课题读过的论文若只留在单次会话里，无法跨课题复用到 `~/.wai/wiki/`，科研通积分与精读算力会被反复消耗。
3. **交互形态不匹配**：传统气泡聊天面板不适合承载并发子 Agent 流水线、文献漏斗状态、候选方案排行与子集对比实验；用户需要的是打开即可看清「阶段进度、在跑角色、决策依据、实验记分」的专属科研工作台。
4. **多 Agent 协作与复盘缺失**：科研过程横跨多个子 Agent 与后台异步任务，负结果、Critic 裁决与修改轨迹一旦散落于各子会话 rollout 中，便无法复盘；每个科研会话需要绑定一块独立于 `Spaces` 的持久化复盘 Board。

## Decision

WAI 提供以 `/research <垂直科研方向>` 启动的自主科研工作流，端到端自动覆盖 **Stage 0（分层文献获取与并行精读）→ Stage 1（局限深挖、方案提案与查新排序）→ Stage 2a/2b（子集基线复现与小验证闭环）**，交付「进入深度实验的 Go/No-Go 结论 + 可复现子集代码分支 + 沉淀到 Wiki 的结构化论文库 + 可回放复盘的科研 Board」。

核心设计决策：

- **独立工作区与会话级右侧详情**：引入 `SessionRole.research`（`lane = "research"`）；`/research` 提交后创建独立科研会话，中栏挂载纯 AppKit 科研工作区（`ResearchWorkspaceNSView`），成员详情与文件预览统一挂载在会话隔离的右侧面板（`RightPanelTab.Kind.researchMember(runID:memberID:)` 与 `RightPanelModel.Scope.research(runID)`），与 `Spaces` 完全解耦；左侧栏保持「主会话」(`mainRow`) 置顶，科研会话分组位于其下。
- **蒸馏模型默认档与个人记忆双层隔离**：新建与恢复的科研会话默认采用用户配置的「蒸馏模型」（`ModelPosture.distillTemplate`，未配置时回退默认对话模型）；同时在 Swift 桥接层（`memoryEnabled = false`、`AppServerBridge` 在 `lane == "research"` 关闭 `features.memories` / `memories.use_memories` / `memories.generate_memories` 并注入科研专职角色 `AppServerBridge.researchRole`）与 Rust 内核层（`wai/ext/memories` 对 `island_lane == Some("research")` 屏蔽 `memory_summary.md`、记忆工具与 `memories_root` 挂载）双层隔离个人日常记忆。
- **人工门控按使用演进（Design by using）**：首期不预埋固定的人工审批卡点，端到端自动推进三阶段直至小验证；中栏底部保留轻量输入条，支持用户随时插话或拖入本机 PDF。特权操作权限完全遵循会话既有权限档（`Auto` / `Ask`）。
- **文献分层 + Map-Reduce + 单文件双层 Wiki**：按 `L0 Wiki 复用 → L1 开放源直下 → L2 科研通后台异步求助 → L3 本机自传` 分层获取；通过粗筛 + 并发单篇精读（Map）+ 精读卡矩阵综合（Reduce）避免上下文溢出；论文精读以「YAML 元数据 Frontmatter + 5 段固定 Markdown」单文件沉淀至 `~/.wai/wiki/sources/paper-<slug>.md`。
- **科研通异步走零 token 后台进程，禁用 `jobs_add`**：`research` 通道直接剔除 `island_jobs` 工具集，杜绝创建定时任务；科研通轮询复用 `exec_command(background: true)` 与 `<exec_report>` 唤醒链路，由纯 Python 后台进程 `research_ablesci_watch.py` 轮询并在到件校验后退出唤醒所属科研会话。

## 数据与落盘契约

### 1. 课题独立运行目录

每个科研会话拥有独立目录 `~/.wai/research/<run-id>/`（`<run-id>` 形如 `20261209-ts-rag-a3f1`，测试与快照支持 `WAI_RESEARCH_ROOT` 覆盖），作为该会话的唯一真相源。`AppServerBridge` 与 `SharedAppServerDaemon` 将 `AppPaths.researchRoot` 纳入 `sandbox_workspace_write.writable_roots` 与 `learnedEnvironment`：

```text
~/.wai/research/<run-id>/
├── .board.lock                  # Python 与 Swift 共用的 flock(LOCK_EX) 互斥锁文件
├── board.json                   # 当前状态快照（schema_version = 1），供中栏与右栏消费
├── session.json                 # 桌面端会话元数据（thread_id / custom_title / archived），供重启恢复
├── events.jsonl                 # 只追加事件账本（唯一复盘时序源）
├── inbox/                       # 用户拖入的 L3 本机文献入口
├── 00_literature/
│   ├── candidates.json          # 粗筛前/后元数据清单与获取状态机
│   ├── ablesci_pending.json     # 科研通在途求助表（assist_id/paper_id/title/doi/state）
│   ├── raw/                     # 课题原始 PDF/HTML 与 .extracted.md（同步 sha1 去重入 Wiki raw/）
│   ├── papers_matrix.json       # 从 Wiki 论文页派生的机读对比矩阵缓存（非真相源）
│   └── synthesis.md             # 方向方法谱系、共性瓶颈与锁定基线理由
├── 01_ideation/
│   ├── limitations.json         # 三段式局限列表与 Verifier 审核轮次记录
│   ├── ideas/
│   │   ├── idea-01.md           # Overview + 局限映射 + 数学公式 + 核心参考代码
│   │   └── ...
│   └── novelty_ranking.json     # 联网查新参考论文与新颖度打分排序
└── 02_subset_validation/
    ├── workspace/               # 克隆并复现的基线仓库（按 git branch 隔离 baseline / idea-xx）
    ├── baseline_report.json     # 本地子集复现命令、环境与实测基线指标
    ├── trials/
    │   └── idea-01/
    │       ├── round-0.json     # 子集跑分、日志路径、Critic 裁决与组件归因诊断
    │       └── round-1.json     # Engineer 改法对照表（finding → redesign）与复跑结果
    ├── spec_audit.json          # 规范防作弊审计（评估脚本/指标未篡改证明）
    └── go_nogo_report.md        # 首期验收交付：进入深度实验的决策结论与复现命令
```

### 2. `board.json` 与 `events.jsonl` 契约及跨进程锁

`board.json` 由 `app-desktop/tools/research/research_board.py`（支持 `init`、`set-stage`、`upsert-worker`、`upsert-paper`、`append-event`、`set-baseline`、`set-ideas`、`set-validation`、`status`）在 `.board.lock` 排他锁保护下，通过同目录临时文件 + `fsync` + `os.replace` 原子更新；Swift 侧 `ResearchRunStore` 对 `createRun` 与 `appendEvent` 采用同一 `.board.lock` 的 `flock(fd, LOCK_EX)` + `fsync`，保证 Python 与 Swift 并发写入下事件序号单调递增且不写脏。写入端 `set-baseline`、`set-ideas`、`set-validation` 通过 `_sanitize_metrics` 清洗所有 `metrics` / `baseline_metrics` / `best_metrics` 为纯数值映射（`branch`/`commit` 提升至对应元数据或摘要字段），`go` / `go_to_full_experiment` 统一归一化为 Go 决策，并在课题进入 `completed` 终态时自动将剩余非终态 `active_workers` 收敛为 `done`（保留显式 `failed`）；读取端 `ResearchBoardSnapshot` 使用容错解码（`decodeLossyMetrics` / `decodeLossyArray`）兼容异构键值与可选段，确保 `reload()` 在任意合法增量下持续刷新。

```json
{
  "schema_version": 1,
  "run_id": "20261209-ts-rag-a3f1",
  "direction": "Zero-shot Time Series Forecasting with Retrieval Augmentation",
  "status": "running",
  "current_stage": "stage_0_literature",
  "started_at": "2026-12-09T14:00:00+08:00",
  "updated_at": "2026-12-09T14:18:22+08:00",
  "stages": {
    "stage_0": { "state": "running", "summary": "已精读 14/20 篇，科研通在途 3 篇", "started_at": "2026-12-09T14:00:00+08:00", "updated_at": "2026-12-09T14:18:22+08:00" },
    "stage_1": { "state": "pending", "summary": "", "started_at": null, "updated_at": null },
    "stage_2": { "state": "pending", "summary": "", "started_at": null, "updated_at": null }
  },
  "active_workers": [
    { "id": "reader-07", "role": "PaperReader", "stage": "stage_0", "target": "TS-RAG (2025)", "state": "working", "detail": "", "doc_ref": "wiki/sources/paper-ts-rag-2025.md", "started_at": "2026-12-09T14:12:00+08:00", "updated_at": "2026-12-09T14:18:22+08:00" },
    { "id": "ablesci-watch", "role": "AbleSciWatcher", "stage": "stage_0", "target": "3 篇在途求助", "state": "background", "detail": "", "doc_ref": "00_literature/ablesci_pending.json", "started_at": "2026-12-09T14:06:00+08:00", "updated_at": "2026-12-09T14:18:22+08:00" }
  ],
  "literature_stats": { "discovered": 68, "shortlisted": 20, "wiki_hit": 4, "oa_done": 11, "ablesci_pending": 3, "user_upload": 2, "cards_ready": 14 },
  "literature_items": [],
  "selected_baseline": null,
  "ideas_summary": [],
  "validation_summary": null
}
```

`events.jsonl` 每行一条不可变事件（`O_APPEND` + `fsync`），字段为：
`{ "ts", "seq", "stage", "actor", "kind", "title", "detail", "verdict", "artifacts": ["relative/path"] }`。
`kind` 涵盖：`run_initialized`、`stage_changed`、`worker_spawned`、`worker_finished`、`paper_acquired`、`ablesci_published`、`ablesci_verified`、`ablesci_accepted`、`wiki_indexed`、`limitation_verified`、`idea_ranked`、`baseline_reproduced`、`critic_verdict`、`engineer_refined`、`spec_audited`、`user_steered`、`coordinator_reply`、`turn_failed`、`turn_interrupted`、`run_completed`。

### 3. Wiki 论文留档：单文件双层结构（兼容既有 LLM Wiki）

`app-desktop/tools/research/research_wiki.py`（`write-card`、`lookup`、`build-matrix`）复用 `wk_common`、`wk_nav` 与 `wk_run.submit`，每篇精读论文在 Wiki `wiki/sources/paper-<slug>.md` 以**单一 Markdown 文件**作为唯一真相源，不在 Wiki 目录内写入任何旁路 JSON（`build-matrix` 强制拒绝目标落在 Wiki 根目录内）：

- **上半身（YAML Frontmatter，可机读索引层）**：保留现有 `title / kind / summary / aliases / keywords / questions / sources / provenance / updated`，扩展科研字段 `paper_id`（`doi:...` / `arxiv:...` / `local:...`）、`year`、`venue`、`authors`、`code_url`、`datasets`、`metrics`、`assumptions`、`limitation_tags`、`raw_pdf`、`extracted_md`、`reading_schema_version: 1`。
- **下半身（固定 5 段 Markdown，语义精读层）**：
  1. `## Core Problem & Thesis`
  2. `## Method & Key Formulations`
  3. `## Experimental Setup & Baselines`
  4. `## Methodological Limitations`（严格按 ScientistTwo 三段式：`Methodological Flaw` / `Why it limits the method` / `Opportunity for Improvement`）
  5. `## Open Questions & Code Notes`
- **入库与矩阵派生**：原始 PDF/HTML 按 sha1 去重归档至 `~/.wai/wiki/raw/`（与 `wk_ingest.py` 共用 `raw_index.json`），同步生成 `.extracted.md`；`write-card` 写入标准论文页并刷新索引（支持 `--submit` 同步投递 Wiki 队列），更新 `board.json` 时保留原有 `L2`/`L3` 渠道标记不被覆盖；课题级 `00_literature/papers_matrix.json` 由 `build-matrix` 从 Wiki 论文页实时派生。

## 分层文献管道与科研通后台回流

### 1. 四级文献获取漏斗

`app-desktop/tools/research/research_literature.py`（`search`、`acquire`、`register-ablesci`、`ingest-ablesci`、`ingest-upload`）实现统一状态机 `discovered → shortlisted → acquiring / waiting_ablesci → verified_ok / verify_failed → archived_raw → card_extracted → indexed_wiki`：

| 层级 | 渠道 | 实现规则 |
|---|---|---|
| **L0** | 本地 `~/.wai/wiki/` | 下载前优先按规范化 `doi` / `arxiv_id` / `paper_id` / `title` 命中既有精读页，命中即标记 `indexed_wiki`，零下载与零重复精读 |
| **L1** | 开放学术源 | 聚合 OpenAlex / arXiv / Semantic Scholar 元数据并去重；直下优先 arXiv HTML（公式保真），回退 arXiv PDF 与 OA PDF（校验 `%PDF-` 魔数拒绝付费墙假页面），入 `00_literature/raw/` 与 Wiki `raw/` |
| **L2** | 科研通（AbleSci） | 仅核心付费论文入队 `ablesci_pending.json`（单课题硬上限默认 5 篇）；主控经 MCP `ablesci_assist_publish` 发单后调用 `register-ablesci` 记为 `waiting`，主流程不等待；采纳后经 `ingest-ablesci` 就地抽取并保留 `L2` 渠道 |
| **L3** | 用户自主上传 | 拖入工作区或放入 `<run-dir>/inbox/` 后经 `ingest-upload` 按 sha1 去重，优先复用 `wk_extract.py` 并回退 `pdftotext` 抽取文本，同步入 Wiki `raw/` 并触发增量补读 |

`acquire` 采用「加锁快照 → 无锁网络 I/O → 加锁重载合并」模式，写回 `candidates.json`、`ablesci_pending.json` 与 `board.json` 时保护并发 watcher 写下的状态跃迁（`waiting_ablesci`、`verified_ok`、`verify_failed` 等）不被回退。

### 2. 科研通异步后台任务协议（禁用 `jobs_add`）

- 发出 `ablesci_assist_publish` 并登记 `assist_id` 后，主控调用 `exec_command(background: true, description: "监听科研通文献应助")` 启动 `app-desktop/tools/research/research_ablesci_watch.py --run-dir <dir> --interval 180`。
- Watcher 仅允许调用 `ablesci_mcp.py` 的只读/下载/校验三工具白名单（`assist_status`、`assist_download`、`assist_verify`），严禁调用采纳或驳回：
  1. 按间隔轮询 `ablesci_pending.json` 中的 `waiting` 项；
  2. 命中 `confirm` 时立即下载到 `00_literature/raw/` 并校验文件完整度与标题门槛；
  3. 无论 `verified_ok`、`verify_failed`、`closed`、`rejected` 或连续 3 次 `unknown`，均在 `.board.lock` 下原子更新 `ablesci_pending.json`、`board.json` 与 `events.jsonl`（校验失败绝不自动驳回，防扣积分）；
  4. 只要本轮出现 ≥ 1 篇状态跃迁，立即向 stdout 输出结构化 JSON 摘要并退出，由 `<exec_report>` 机制唤醒所属科研会话；
  5. 主控收到唤醒后对 `verified_ok` 经 MCP 调用 `ablesci_assist_accept`（严格遵循当前会话 `Auto`/`Ask` 权限档）→ 运行 `research_literature.py ingest-ablesci` 就地抽取 → 派发 1 个 `PaperReader` 入 Wiki → 重建 `papers_matrix.json`；若仍有 `waiting` 项，再以 `background: true` 续挂 watcher。

## 三阶段编排与角色契约

编排提示词位于 `app-desktop/tools/research/prompts/`（`coordinator.md`、`stage0_readers.md`、`stage1_ideation.md`、`stage2_subset.md`），经 `build-app.sh` 随工具脚本打包至 `Contents/Resources/tools/research/`（剔除 `test_*.py` 与缓存目录）。所有子角色经 `multi_agent_v2`（`spawn_agent` / `wait_agent` / `close_agent`）派发，严禁单线程堆入全部全文：

- **内核 `multi_agent_v2` 并发与跨模型投递保障**：Rust 内核默认子智能体并发上限提升至 **20**（`DEFAULT_MULTI_AGENT_V2_MAX_CONCURRENT_THREADS_PER_SESSION = 21`、`DEFAULT_AGENT_MAX_THREADS = Some(20)`、`DEFAULT_AGENT_MAX_DEPTH = 3`），并在 `close_agent` 清理已失活条目时释放槽位（`release_spawned_thread`）。`Prompt::get_formatted_input()` 与 `wai-api` 适配器将所有子智能体通信封包（`InterAgentCommunication` 与历史 `ResponseItem::AgentMessage`）统一转换为明文 `role: "user"` 文本，覆盖 OpenAI Responses、Chat Completions（含 Gemini）与 Anthropic Messages；邮箱抢占逻辑通过 `has_deliverable_mailbox_items` 遵守 `MailboxDeliveryPhase::NextTurn` 延后规则并排除合成的 `CHAT_EXTRA_CONTENT_MARKER` 推理项，避免中断 `wait_agent` 工具调用导致空转。
- **提示词同步与隔离纪律**：主控在每次 `spawn_agent` 前必须先执行 `research_board.py upsert-worker --state working`，完成后立即标记 `done` / `failed`；子任务首行统一申明自主科研专职角色并忽略无关个人助手记忆；等待子智能体时调用 `wait_agent` 或正常结束回合，禁止循环输出空等文案。

| 阶段 | 子角色 | 输入边界 | 输出与裁决规则 | 迭代硬上限 |
|---|---|---|---|---|
| **Stage 0 文献与收敛** | `LiteratureScout` → `PaperReader × N`（Map）→ `SurveySynthesizer`（Reduce） | Scout 仅看元数据；每个 Reader 仅读 1 篇 `.extracted.md`；Synthesizer 仅读 `papers_matrix.json` | 筛出 Top 15–25 篇入 Wiki；写入方向综述页；锁定 1 篇可跑开源强基线（及第 2 名回退候选） | 内核上限 20 并发（推荐每批 6–8 路并行精读）；单课题精读 ≤ 25 篇；L2 求助 ≤ 5 篇 |
| **Stage 1 局限与创新** | `LimitationExtractor` ↔ `LimitationVerifier`；`IdeaGenerator` → `NoveltyChecker` | 锁定基线全文 + 精读矩阵；查新器调 `web_search` 对照 2–3 篇相关论文 | 输出三段式 `limitations.json`；生成 3–5 份含公式与参考代码的 `idea-XX.md`；输出降序 `novelty_ranking.json` | 局限审核 ≤ 4 轮；候选提案 3–5 份 |
| **Stage 2a/2b 子集小验证** | `BaselineCoder` → `SubsetCoder` → `SubsetCritic` ↔ `SubsetEngineer` → `SpecAuditor` | 克隆基线仓 + `baseline` / `idea-xx` 隔离分支 + 单条可复现子集评测命令 | 先锁死本地基线分（1 轮排障失败自动回退基线 #2）；Critic 输出 `Good / Engineer / Bad` 与组件诊断；`SpecAuditor` 审计 `git diff` 确认评测脚本与指标零篡改；交付 `go_nogo_report.md` | 每个 Idea 的 Engineer 精修 ≤ 2 轮；2 轮未达 `Good` 强制剪枝为 `Bad` 且保留负结果资产 |

## 桌面端界面与交互边界

全量采用纯 AppKit 实现（`FlippedNSView` + `Combine` 订阅，零 `NSHostingView` 夹心层），并遵循 [会话区与右侧面板全量迁移至 AppKit](../architecture/2026-12-03-appkit-session-and-right-panel.md) 与 [声明式主题框架](../ui/2026-12-04-wai-theme-framework.md)：

1. **会话模型与入口**
   - `ResearchRun.swift` 定义完整值类型、`ResearchRunPaths`、`ResearchRunStore`（基于 `FolderWatcher` 的 300ms FSEvents 防抖监听、`.board.lock` 锁、`createRun`、`ingestLocalPDF`、`markTurnInterrupted`、`canvasGraph` 投影）与 `ResearchPromptBuilder`。
   - `ChatSession` 增加 `SessionRole.research`、`researchRunID` 与 `researchStore`，默认关闭 `memoryEnabled` 并采用 `ModelPosture.distillTemplate` 蒸馏模型档（未配置时回退默认对话模型）；同时将 `researchStore.$board` 变更转发至 `objectWillChange`，驱动侧栏阶段短标签（`S0 / S1 / S2 / GO`）与 `SessionDotState` 实时刷新；桌面端启动时调用 `SessionCenter.restoreResearchSessions()` 扫描 `~/.wai/research/` 恢复未归档课题为休眠会话（读取 `session.json` 续接 `thread_id`/`custom_title`，浏览零进程开销，发言时按需唤醒 `thread/resume`，关闭时标记 `archived: true`）。
   - **运行态真实投影、终态收敛与中断持久化**：`ResearchRunStore` 的 `members(isBusy:isDormant:hasBackgroundExec:)`、`memberDetail(for:isBusy:isDormant:hasBackgroundExec:)` 与 `canvasGraph(isBusy:isDormant:hasBackgroundExec:)` 结合实时会话状态（`chat.$isBusy` / `chat.$isDormant` / `chat.$backgroundCommands`）推导展示态；空闲、休眠或中断课题将主控与非终态 worker 降级为 `waiting`，`completed` / `failed` 终态课题自动收敛非失败成员与阶段为 `done`、停掉画布 30fps 与 30s 计时器、`hasActiveBackgroundWorkers` 返回 `false`，侧栏展示绿色 `GO` 标签与平静状态点。当科研回合被取消、出错或异常断流且无后台任务时，`SessionCenter` 调用 `markTurnInterrupted` 在 `.board.lock` 下将 `board.status` 原子更新为 `paused`、把陈旧 `working` 成员降级为 `waiting` 并追加 `turn_interrupted` 事件。
   - `SlashCommandSpec` 注册 `/research`（支持无参直进与 `/research <方向>`）；提交无参 `/research` 直接创建并进入科研工作区等待与主控讨论定题（首条消息自动补填方向并注入主控上下文），带方向提交则立刻派发引用 `coordinator.md` 的开场指令。
   - `DesktopSidebar.swift` 保证「主会话」(`mainRow`) 始终置顶不变；专属「科研」分区严格排布在 `mainRow` 与工单之下、侧聊之上。
2. **中栏三标签工作区与右栏统一详情（R4-A）**
   - 当 `selectedChat.role == .research` 时，`DesktopRootView` 在中栏挂载 `ResearchWorkspaceNSView` 替代普通气泡流，并按会话同步 `RightPanelModel.Scope.research(runID)`。
   - 中栏顶栏左侧提供三个下划线标签页（`Overview` ｜ `Board` ｜ `Members`），右侧展示课题标题、已运行计时与右栏开关；底部保留轻量输入条、工作区级 PDF 拖拽入 `inbox/` 与原生 `DesktopApprovalCardNSView` / `DesktopAskCardNSView` / `CredentialCardNSView` 承载能力；加载占位统一使用 `WaiSkeletonParagraphView`。
   - **`Overview`**：上方为 `ResearchLiveCanvasNSView`（复用 `HomeInk` `#2B2B2D` 节点、`PixelLogoNSView` 主控精灵、虚线分组框、流动 `#418FDE` 贝塞尔连线、2px 扫光与 `#FFA300` 虚线呼吸 `ablesci-watch` 后台节点，遵守 `ReduceMotion`）；下方为 `ResearchStageCardsNSView` 三个可折叠阶段卡片（默认全收起，仅当前活跃阶段或 `completed` 终态下的 Stage 03 展开；Stage 03 仅展示通过 `ResearchIdeaSummary.hasSubsetValidation` 筛选的实际子集实验项，基线与实验指标经 `ResearchMetricsFormatter` 过滤训练配置项后呈现核心评测指标）。
   - **`Board` / `Members`**：`ResearchBoardAndMembersNSView` 分别呈现线性 `@mention` 协作消息板与全宽成员名册表。
   - **右侧面板**：`ResearchMemberDetailNSView`（实现 `RightPanelTabContentLifecycle`）挂载于 `RightPanelView` 的 `.researchMember(runID:memberID:)` 标签；点击画布节点、成员行、消息引用或阶段卡内的论文/提案/报告，均在当前科研会话隔离的右侧面板中打开对应成员详情或 `.file` 预览标签，互不干扰且不进入 `Spaces`。
3. **配色与主题隔离**
   - 科研强调色采用 `ResearchInk` 定义的 Pantone 松石青色阶：321 C（`#008C95`）、318 C（`#88DBDF`）、323 C（`#005F61`）、7534 C（`#D4CFC7`），严守 `WaiNSInk` 四态语义色与审批/报错卡免打扰红线。

## 关联既有笔记审计

- [LLM Wiki 知识支柱](../architecture/2026-10-14-llm-wiki-knowledge-pillar.md)：复用 `raw/` 去重抽取、`wiki/sources/` 与 `wiki/topics/` 路径规则、`wk_nav`、`wk_search` 与 `wk_run.submit`，仅在论文页 frontmatter 与正文约定双层模板，不改动单写者队列不变量。
- [会话区与右侧面板全量迁移至 AppKit](../architecture/2026-12-03-appkit-session-and-right-panel.md)：新建 `ResearchWorkspaceNSView`、`ResearchLiveCanvasNSView`、`ResearchStageCardsNSView`、`ResearchBoardAndMembersNSView` 与 `ResearchMemberDetailNSView` 遵循纯 AppKit 视图边界、`FlippedNSView` 与生命周期清理规范。
- [后台命令唤醒机制](../../proposed/feature/2026-12-02-background-exec-wake.md)：科研通异步轮询直接建立在 `exec_command(background: true)` 与 `<exec_report>` 唤醒契约之上，无独立定时任务路径。
- [空间（Spaces）](./2026-11-27-spaces.md)：划清边界——`Spaces` 承载用户常驻小网页，科研详情与文件预览归属单科研会话的 `RightPanelModel.Scope.research(runID)`，两者完全解耦。
- [声明式主题框架](../ui/2026-12-04-wai-theme-framework.md)：遵守四态语义色不可覆写、安全审批卡免打扰与 `ReduceMotion` 规范。

## Alternatives considered

1. **复用普通气泡聊天页 + `Spaces` 作为科研 Board**
   - 最强理由：开发成本最低，零新增 AppKit 视图，利用现有 `space_create` 与 `FSEvents` 即可出图。
   - 放弃原因：普通气泡流在高并发多 Agent 科研下信噪比极低，关键裁决与文献状态会被冗长工具调用淹没；且将每个科研任务塞进全局 `Spaces` 列表会污染用户常驻小网页入口，无法与单个科研会话建立「切会话即切专属详情、点论文即右侧开预览」的原生联动。
2. **Wiki 论文留档采用「Markdown + 旁路独立 `.schema.json`」双文件**
   - 最强理由：JSON 字段校验严格、脚本读取无需解析 YAML Frontmatter 与 Markdown 标题。
   - 放弃原因：违背现有 `wk_gate.py` 仅允许 `wiki/{projects,topics,sources}/*.md` 的路径白名单，且双文件极易出现人工编辑或 Wiki 合并后的内容漂移；采用「单文件 YAML Frontmatter + 固定 5 段 Markdown + 课题侧派生 `papers_matrix.json`」兼得单一真相源、可读性与可机读筛选。
3. **使用定时任务 `jobs_add` 轮询科研通应助状态**
   - 最强理由：复用现有 `AbleSciTools.swift` 工具描述里的既定套路，无需写新的后台 watcher 脚本。
   - 放弃原因：每轮定时任务都会新建独立短命 `job` 会话并触发模型推理，空等期间持续浪费 token，且会污染全局定时任务列表、难以将回流结果精准上下文地注入原科研会话；纯 Python 后台命令零 token 轮询并通过 `<exec_report>` 精准唤醒所属科研会话，架构更干净。
4. **把多篇文献全文直接喂给单个 Limitation / Idea Agent（不做 Map-Reduce）**
   - 最强理由：跨论文推理一步到位，无需编排并行 Reader 与设计精读卡模板。
   - 放弃原因：15–30 篇学术论文全文轻松超过 200k–400k tokens，既容易触发上下文压缩丢失公式细节，也会因信息过载导致局限挖掘流于泛泛；Map-Reduce 拆成单篇精读 + 精读卡矩阵综合，并保留按需回查 `raw/*.extracted.md` 的钻取通道，同时自然产出了可长期复用的 Wiki 论文资产。
5. **首期在文献筛选、基线锁定、提案选择前预埋多道人工确认卡点**
   - 最强理由：可提前拦截方向偏差，降低无效编码与实验算力消耗。
   - 放弃原因：当前处于先遣版探索阶段，过早固化卡点会打断自动流转并增加未验证的交互复杂度；先按 design by using 跑通无人值守全链路、保留随时可插话的底部输入条，待真实跑完数个课题后，再依据实际失败高频点精准补卡点。

## Consequences

### 收益

- **跨课题资产复用**：每次课题沉淀的双层 Wiki 论文页与去重 `raw/` 资产直接服务后续课题的 L0 零成本命中，并自动接入既有 `wk_nav` 与 `wk_search` 索引。
- **高信噪比科研工作台**：纯 AppKit 的 `Overview / Board / Members` 三标签与会话隔离右栏让并发子智能体拓扑、阶段收敛进度、Critic 裁决与论文/报告预览一屏可见，同时完全不污染「主会话」置顶顺序与 `Spaces`。
- **并发与权限安全**：Python 与 Swift 共用 `.board.lock` 排他锁 + 原子写盘；`research` 通道剔除 `island_jobs`；`research_ablesci_watch.py` 工具白名单杜绝违规自动驳回与绕过 `Ask/Auto` 权限卡。

### 代价与缓解边界

- **开源基线环境不可复现风险**：部分顶会论文存在老旧依赖或缺失轻量数据；`stage0_readers.md` 将仓库健康度、依赖清晰度与轻量公开子集设为基线打分硬权重，`stage2_subset.md` 支持 `BaselineCoder` 在 1 轮排障失败后自动回退至候选基线 #2。
- **科研通积分预算与重启恢复**：L2 求助受单课题硬上限（默认 5 篇）约束，且发单与采纳严格走当前会话 MCP 权限档；`ablesci_pending.json` 持久化在课题目录，重开科研会话检查仍有 `waiting` 项时可幂等续挂后台 watcher。
- **单文件双层模板维护成本**：论文页需同时满足 frontmatter 字段与 5 段标题约定；`research_wiki.py` 在写盘前强制校验必填字段与三段式局限结构，并保留课题侧只读派生的 `papers_matrix.json`。
- **系统提示词零膨胀**：内核全局提示词 `wai/models-manager/prompt.md` 保持不变，科研编排契约仅在 `/research` 会话启动时按需注入 `coordinator.md`，不影响常规主会话与侧聊的上下文预算。

### 验证结果

- **Python 科研引擎**：`python3 -m unittest app-desktop/tools/research/test_research.py -v` 通过 **18/18** 项单测（覆盖原子写盘与并发事件序号、指标清洗与终态 worker 收敛、Go 决策归一化、双层 Wiki 卡片解析/查重/矩阵派生、L0/L1/L2/L3 漏斗与 L2 上限、L2 就地抽取保渠道、并发 watcher 状态合并、校验失败绝不自动驳回及提示词契约）。
- **Swift 模型与 AppKit UI**：`ResearchWorkflowTests` **14/14**、`ResearchWorkspaceUITests` **6/6** 及关联回归套件（**69/69**）全部通过（覆盖 `/research` 解析、蒸馏模型默认档、个人记忆隔离、休眠恢复、`.board.lock` 锁、`$board` 侧栏转发、异构指标容错解码、终态收敛与 `GO` 标签、Stage 03 `hasSubsetValidation` 过滤、`mainRow` 置顶几何断言与零 `NSHostingView` 检查）。
- **Rust 内核（`--profile release-fast`）**：`wai-protocol` **188/188**、`wai-api` **104/104**、`wai-memories-extension` **14/14**、`wai-core` 集成套件（`pending_input`、`subagent_notifications`、`hierarchical_agents`、`agent_jobs`、`collaboration_instructions`）**35/35** 全部通过，`cargo build --profile release-fast -p wai-app-server` 构建通过。
- **离屏快照与打包校验**：`WAI_SNAPSHOT_ONLY=research` 生成并核查 `research-overview`、`research-board`、`research-members` 3 张快照（无裁剪重叠、主会话置顶、R4-A 还原准确）；`build-app.sh` 已接入 `tools/research/` 打包与产物断言。
