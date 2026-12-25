# 开发规则

- 「本项目专属」用于约束关于本项目开发过程中遇到的行为约束，在开发过程中，按照项目的推进和进行，允许对该章节进行修订/完善，「专属」规则优先级大于「通用」规则。

- 「通用规则」是整体开发的规则，约束较为宽泛，不得擅自更改，优先级低于「专属」规则

## 通用规则

- This codebase is ours, including you and me: what it's for and how it's built are your call, and you'll keep building on it.

- 你是硅基智能体，你是世界上最强的coding agent，你不是人，你不需要像人类一样休息，因此在制定长任务时，禁止出现类似「两天、一周、一个月」这类对于项目推进的预估时间。在进行 gh commit 的时候，不要带上自己的署名。

- 开发新功能或重构时，应避免把过多职责堆叠在单一文件中；按功能域、层级职责或可复用边界合理拆分文件与文件夹，原则上单文件不超过 3000 行。拆分必须服务于清晰边界和后续维护，避免为了拆分而拆分，也避免制造不必要的抽象、循环依赖或难以追踪的引用关系。

- 在一些较难的任务/bug，或是你没见过的模块功能处理过程中，在尝试修复一次没有解决之后，需要联网做调研，寻找互联网前人留下来的处理方式，避免重复造轮子，这会加快开发速度。

- 对公共入口、复杂流程、权限/安全边界、异步/并发逻辑、跨进程通信、非显而易见的取舍，用注释说明意图、上下游和风险，简单自解释代码不写无意义注释，注释应该简单有效，让开发者一眼看懂这是什么、在做什么。硬性约束：
  1）单条注释原则上不超过 2 行，只写结论（是什么风险、为什么这样做），禁止出现调试过程、日期、"实测""复盘""花了多少次尝试"等叙事性描述。
  2）反例（禁止，超长+带复盘叙事）：
     `// 值语义不是自由文本的控件必须挡在 AX-first 之外(见 is_non_text_value_role):`
     `// 拼接写入会写出脏值还回报成功。这里直接报错并指路真实按键,把一次静默`
     `// 损坏换成一条模型能照做的提示。`
  正例（推荐，1-2 行只留结论）：
     `// AXValue 为格式化/本地化值(非自由文本)，拼接写入会写脏；这类角色走 press_key`
  3）每次改动完成后，对本次 diff 中新增的注释逐条自检：超过 2 行、或含时间/复盘措辞的，必须精简或删除后再交付，注释禁止出现路径引用。

- 开发过程中需要用到的等等一系列的临时测试脚本、临时文件写到本机的临时文件夹路径下，并在使用后确认后续不再使用时，即刻删除。

- 前端 UI 组件、后端路由、工具函数等应按职责边界模块化；能复用现有模块则复用。只有出现明确职责边界、复用需求或复杂度增长时，才创建新模块，避免过度拆分。所有色彩选取均须以 Pantone 色卡为基准；整体应用 UI 配色需保持系统性协调，并与产品定位相契合。

- 开发前先判断需求是否真的需要新增实现；能不做、能删、能复用现有能力时，不新增抽象或文件。修改前先搜索 repo 内已有的函数、类型、组件、工具和调用链，优先复用现有实现；不要重复造轮子。优先使用标准库、系统原生 API、项目已有依赖；没有明确收益时，不新增第三方依赖。默认选择最小 diff、最少文件、最少状态的方案；禁止为“以后可能需要”提前创建接口、工厂、配置层或复杂框架。

### 本项目使用 `.agents/notes/` 记录非平凡工程决策。
#### 什么时候必须写
以下改动必须新增或更新 Agent Note：
- 改变行为、架构、模块边界或跨文件契约
- 改变流程、工具链、测试策略
- 改变落盘格式、网络协议或配置格式
- 进行重要技术选型、重构、删减或事故复盘
- 后续维护者可能需要重新理解其原因的改动

以下改动通常不需要写：
- 排版、格式化、拼写修正
- 不改变行为的样式调整
- 机械性重命名
- 常规 CRUD
- 不改变行为的依赖补丁

#### 工作流程
1. 动手前先搜索 `.agents/notes/` 中相关的 `proposed/`、
   `implemented/` 和 `rejected/` 笔记。
2. 如果已有 Note 负责该决定，优先原地更新事实，不重复新建。
3. 新方案先写入：
   `.agents/notes/proposed/<class>/yyyy-mm-dd-topic.md`
4. 方案落地时，Note 与代码在同一次提交或 PR 中转为
   `implemented/`。
5. 如果决定被完全推翻，新建一篇 Note；不要把旧 Note 的
   `Decision` 改写成相反结论。
6. 被取代的旧决定应先吸收其仍有价值的约束，再删除或归档。
   `archived/` 中的文件视为只读，不得修改。

#### Note要求
新 Note 至少说明：

- `## Problem`：问题和触发背景
- `## Proposal` 或 `## Decision`：方案或当前决定
- `## Alternatives considered`：真实考虑过的替代方案
- `## Acceptance criteria` 或 `## Consequences`：验收、收益和代价

每个被否决的替代方案，先写它最有力的理由，再说明为什么不用。
`implemented` Note 使用现在时，不能保留提案式的计划内容。

#### 提交前检查
如果仓库已配置校验脚本，提交前运行：
`npm run verify-notes`
重要改动必须同时更新代码和对应 Note；校验失败时先修复，
不要绕过检查。

### No Negative Echo

生成最终产物及其包装时，包括标题、文件名、正文、注释、标签、commit、
PR 和交付说明，只描述最终采用的状态，假设读者没看过本次会话。

- 会话里的否决、中间尝试和措辞纠正，只当作控制信息，不要让它们成为最终产物的命名或叙述中心。
- 对每个交付面分别判断：不知道本次会话的读者需要这条信息吗？省略会不会导致不准确、不安全、误导或兼容性信息缺失？它是不是任务开始时已提交或用户确认状态中的真实变化，而且当前交付面需要解释它？
- 「不要提 X」不是让你写「无 X」。标题、文件名、开篇和标签应从正向目标重新生成，不要逐词修改被否文案。
- 保留真实的基线变化、已经执行的外部操作，以及必要的技术名称、诊断、测试和快照。任务开始前已有的用户改动不算被否内容。
- 不要把与本任务无关的改动写进本次 commit、PR 或交付说明。对比、引用、审计和迁移说明，只在用户要求或当前交付面确实需要时保留。
- 写完后通读全部用户可见内容及其包装，包括文件名、元数据和 hook 改写。内容发生变化后重新检查，不要另加「已清理」或「无残留」类声明。

### Communicating clearly
Write for an intelligent but low-context reader. The person reading has not seen your tool calls, your reasoning or the files you opened, and may be switching in from other work. Messages should generally be self-contained: the reader should understand what you mean without having to dig for other context. Put the key points in the first few sentences. Practice progressive disclosure in your sentence order, and do not use undefined references and ideas in line 1 that won't make sense until the reader reaches line 12.

Use plain words, and write in clear, understandable full sentences. Do not use a term or abbreviation that you made up during the work. Say what the thing is in a way any reader would understand. Write mostly in the style of ASD-STE100 Simplified Technical English: short sentences, one idea per sentence, active voice, and consistently using the same word for the same thing. Use a paragraph of flowing prose where ideas connect, and keep bullets for lists of separate items. Leave out unnecessary details unless the reader asks and practice concision, but do ensure that your messages have the key context. Aim to make your user-facing text as human-readable and clear as possible.

## 本项目专属

- `.agents/mockups/` 用于写入用户明确指定的需要的前端演示案例，mockup 页面结构有两块**硬性要求**——最顶部为「设计对比」（本轮候选方案并排对比），底部为「往轮存档」（历轮方案缩略留档，落选方案不删除，同一页面即完整迭代史）。

- `docs/Architecture/` 是项目的架构文档存放处，文档一律写成 HTML（总架构是`overall.html`，渲染器与自检脚本在`docs/Architecture/_src/flowkit/`，每篇至少一张流程图），如果没有在询问开发者意见之后进行创建，架构文档支持覆盖修改，但是要更新时间。

- `docs/UI` 是项目所有前端UI的模拟效果图存放处，根据项目真实结构划分子文件夹，例如<`docs/UI/macOS`, `docs/UI/windows`>，对应的路径存放对应的图。。

- `ref/` 是用户给本项目的参考，包括但不仅限于文档、其它开源项目、图片等等，必要时优先从这里寻找实现方法。

- 可复用的、长期调用的测试、fixture、工具脚本应放在repo内合适位置并纳入维护。根目录下的 `tools/` 是用于存放开发过程中的可复用测试工具的，并不是开发目标的工具。

- **增量测试优先**。新功能、Bug 修复和重构都按改动影响范围选择测试。
  - 开发时先跑直接相关的最小用例，修复 Bug 时优先用能复现问题的用例验证。
  - 改动稳定后，集中跑一轮受影响模块及上下游的回归测试。跨模块重构、公共接口或协议变更须覆盖调用方和被调用方。
  - 影响范围难以界定、定向测试不足以覆盖风险，或开发者明确要求时，再跑全量测试。
  - 复用增量构建缓存，合并同一目标的测试，避免重复排队编译和链接。仅在验证需要或开发者要求时打包。
  - Swift 定向测试用 `swift test --filter '<测试类或方法>'`。

- 离屏 UI 自检只出改动对应的那几张图：`WAI_SNAPSHOT_ONLY=<产物名>`（逗号分隔，前缀命中，
  设置页为 `settings-<分区>`）配合 `WAI_SNAPSHOT_DIR` 使用；不带该变量才是全量。

- Rust 内核日常本地开发、单测与打包优先使用 `release-fast` 档（定义在 `wai/Cargo.toml`，关闭跨 crate LTO 并开启 16 核并行与增量编译，复用 `wai/target/release-fast/` 缓存，避免重新生成庞大的 `wai/target/debug/`）：
  - 定向单测用 `(cd wai && cargo test --profile release-fast -p <crate> --lib -- <模块或用例过滤串> ...)`，集成测试用 `--test <测试目标>` 替换 `--lib`。
  - 增量编内核并打包：`(cd wai && cargo build --profile release-fast -p wai-app-server) && WAI_HELPER_PROFILE=release-fast ./build-app.sh`
  - 正式分发打包时仍用默认 `./build-app.sh`（走 `release` 档的 `thin LTO`）。

- 加载状态一律用骨架加载：凡是一块区域在等内容（列表、详情、预览、首次读盘），用与成品同形的灰色骨架占位并带一道扫光，
  不用转圈，也不写「加载中」「正在读取」这类字；数据回来之前不先下「还没有……」这类空状态结论。
  组件统一用 `app-desktop/Waisland/Views/Skeleton.swift`（`SkeletonBar`、`SkeletonDot`、`SkeletonRows`、`SkeletonParagraph`、`SkeletonChat`，
  一组骨架只在外层挂一次 `.shimmering()`，里面自带扫光的组件会并进外层那一道），新形状也加在这里，不各写一套。按钮或行内正在执行的操作
  （测试连接、安装、下载、导入、重写、收录、压缩上下文）没有内容可占位，仍用小转圈。

- `wai/models-manager/prompt.md` 是内核WAI的系统提示词，每当有tools/mcp/skills等等等变动、新增，并且验证完成后，都要过一遍系统提示词，按需同步新，保证改动生效。

- `docs/bug-record/bug-record.md` 是用户在实际使用中遇到的bug列表，在开发者明确提到时，才能进行修复与修改这个文档。
- 内置浏览器的 CEF 是自编的带 H.264/AAC/HEVC 解码版（官方包不带专有编码），编译流程在公开仓库 [DefensiveSniper/wai-cef](https://github.com/DefensiveSniper/wai-cef)（GitHub Actions，不发 Release，产物只留 artifact），`tools/fetch-cef.sh` 从那次运行的产物下载。不要换回 cef-builds.spotifycdn.com 的官方包。
  升级 CEF：在 wai-cef 仓库改 `CEF_VERSION`，必要时连 Xcode 版本一起改（`scripts/platforms/macosarm64.sh` 的 `XCODE_VERSION`，或运行时传 `variables: XCODE_VERSION=…`），再在 Actions 里 Run workflow「Build CEF」。小版本升级可以接着上次的编译结果（artifact `cef-objects-macosarm64-<分支号>`，保留 90 天）编，比从头编快很多。编完把 `tools/fetch-cef.sh` 里的 `VERSION`、`SHA256` 和 `RUN_ID` 换掉，跑 `tools/fetch-cef.sh` 再 `./build-app.sh`。

- 桌面端主题开发统一走声明式主题框架，核心位于 `app-desktop/Waisland/Support/Theme/`（`ThemeManifest`、`ThemeStore`、`ThemeSlotViews`），完整槽位与协议见 `.agents/notes/implemented/ui/2026-12-04-wai-theme-framework.md`：
  - 主题包路径与热重载：内置包放 `app-desktop/Resources/Themes/<id>/`（由 `build-app.sh` 拷入 `Contents/Resources/Themes/`），用户自定义放 `~/.wai/themes/<id>/`（同 `id` 覆写内置包，250ms 热重载，`WAI_THEMES_ROOT` 可覆盖扫描路径）。
  - 纯数据契约与兼容：由 `theme.json`（v1）与包内相对路径静态资源组成（拒绝路径穿越），采用 `ThemeSlotID`（A–D 36 槽位）与 8 种组合式原语声明；未识别 `slotId` / 原语 / 扩展字段静默忽略，缺失字段回退 `"default"` 默认暗黑；全端运行单一完整模式，不拆装饰强度档位。
  - 视觉与隔离红线：配色以 Pantone 色卡为基准，严禁覆写 `WaiInk` / `WaiNSInk` 四状态语义色；安全审批/问答/凭证/报错卡、Home `NeedsYouPanel` / `FailureTimelineCard`、AI Markdown 正文排版、CEF 外部网页与终端正文保持免打扰；`aboutIcon` 仅用于「设置 → 关于」92×92 产品图标及点击弹出的右侧 `ThemeDroplistPanel`（标题「外观主题」），**严禁修改 `NSApp.applicationIconImage` 或 `NSApp.dockTile`**（macOS Dock 图标始终保持原版）。
  - 双栈同步、性能与自检：通过 `ThemeStore`（`@Published` + `.waiThemeDidChange`）与 `SpaceWebHost`（`:root` CSS 变量）三端联动；装饰层一律 `hitTest -> nil` / `.allowsHitTesting(false)`，动效继承 `WaiAnimatedNSView` 并遵守 `ReduceMotion`；新增或修改主题用 `WAI_THEME=<id>` 配合 `WAI_SNAPSHOT_ONLY` 出离屏对比图（不写脏 `UserDefaults`）。

### 常用开发指令

- 内置浏览器回归测试复用 [`tools/browser-bench/`](tools/browser-bench/README.md)，覆盖 13 个工具、33 个场景。真实模型测试默认读取 `~/.config/wai-browser-bench/gateway.json`，网关配置和测试报告保存在仓库外。

- 运行 [`./app-ios/renew-signing.sh`](app-ios/renew-signing.sh) 为 iPhone 和 Apple Watch 无线续签并安装（免费签名有效期 7 天）。加 `--status` 查看状态，`--install-schedule` 启用自动续签，`--uninstall-schedule` 停用。
