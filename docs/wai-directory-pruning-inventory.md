# WAI 目录职责与删除清单

> 状态：doing
> 立项日期：2026-07-16 ｜ 改动日期：2026-10-22
> 适用项目：Waisland（仅 macOS）  
> 当前运行入口：前台和后台均使用 `wai-app-server`；后台通过
> `Sources/tools/runtime/app_server_turn.py` 启动独立的 `--session-source exec` 进程。

---

## 终态摘要

> 本区允许覆盖修改，每次修改同步「改动日期」。后续会话默认只读本区。

### 当前结论

裁剪已推进三轮。**第一轮**（批次 A–C）删旧 Exec/CLI/TUI 表面、上游服务与 Linux/Bazel/Nix
构建系统。**第二轮**（批次 D 四刀，§11–§16）删外部 agent 迁移链、aws-auth+Bedrock、
terminal-detection、install-context、传输面（remote_control + websocket + unix socket）、
IDE 客户端 RPC 面。**第三轮**（§18）删远程执行环境（Codex 云端沙箱），§22 删 otel 导出器半边。

| 指标 | 一轮前 | 三轮后 | 四轮后(§25) |
|---|---:|---:|---:|
| `wai/` 一级目录 | 97 | 76 | 少 2(`core-plugins`、`plugin`;`utils/plugins` 在二级) |
| workspace member | 83 | 76 | 73 |
| 协议方法 | 189 | 130 | 116 |

### 判据（三轮共用）

1. **是否在 `wai-app-server` 出货闭包内**——闭包外的目录才谈整删。
2. **运行时门控能否被点亮**——闭包内的休眠半边，看它的开关（env var / config key /
   provider 能力位）在本产品形态下有没有可能为真。
3. **用户真实 `~/.wai/config.toml` 有没有点亮它**——第 2 条的实证收尾。

### 已否证的死路（一条一行）

- ❌ **「出口是死的」不等于「内容没价值」**。analytics 曾据此排进删除清单，但那 5,104 行
  是内核第一手的结构化归约，是 evolve 缺的输入。判据必须落到机制，见 §14。
- ❌ **按词搜量解绑成本会高估**。同名陷阱本项目已出现四次（`track_delta`、`process/*` RPC、
  `track_singleton_source`、`rmcp::transport::auth`）。量成本必须按符号。
- ❌ **「传输面删了 ⟹ 内核不可能在别处」推论无效**。stdio 不等于同机，ssh/docker 包一层
  即远程且不需要监听。已在 §15.4 撤回。
- ❌ **共用 `CARGO_TARGET_DIR` 的 HEAD worktree 不能直接当基线**。两棵树同相对路径的包产物互相覆盖，cargo 按 mtime
  判新鲜，HEAD 构建会复用主树刚编的产物。基线前必须 touch worktree 源文件强制重编，跑完再 touch 主树，见 §22.4。
- ❌ **「本机 FS helper 与远程客户端共用整套 RPC 传输」判断有误**。helper 走的是一次性
  JSON over stdin/stdout，不经 `JsonRpcConnection`；只有 `protocol` 的类型和 `rpc` 的错误
  构造器是共用的。见 §18.3。

### 遗留问题

- **批次 D-1 剩余四项与 D-2 三项**（Guardian / Multi-agent / Review）都是「活 crate 长了个
  休眠半边」，需拆 crate 或改造内核，不适合继续挂在本清单下，按 §16.3 单独立项。
  **2026-10-22 更正(§24)**:Multi-agent 与 `ext/goal` 因主会话 + 侧聊提案翻成依赖,不再是删候选;
  D-2 的 Realtime 子系统已不存在,旧条目作废;本轮闭包实测无整删对象,余下全是收窄。
- **第三轮勘察出的候选**（证据见 §18.1）：①已收尾（A+B 十个删于 §19，C 组五个删于 §20）；
  ③21 个 `Stage::Removed` 特性开关删于 §21；②Responses-over-WebSocket **裁决为留**（它买到的是
  `previous_response_id` + 增量 items，不是握手；当前网关不支持，但离可用只差一个 provider
  键，且不与产品定位冲突）；④otel 导出器半边删于 §22（对 evolve 有用的四类数据先迁入 kernel-facts）。
- **otel 残留**：协议 `trace` 字段与 `ThreadStartParams.serviceName` 可接收不消费，见 §22.2；
  `log_preview` / `telemetry_preview` 删于 §23。
- **集成测试面在本刀之前就是红的**（HEAD 基线 84 红，见 §18.6），与本清单无关。已知一类
  根因是 `codex` 二进制早已随字母表审计删除，`cli_stream` 等夹具仍在 `cargo_bin("codex")`。

---

## 过程日志

> 本区仅支持追加，严禁修改。

## 0. 状态：清理已收尾

**批次 A–C 已完成并提交；批次 D（P3）经评估后不推进。本文档现为已完成清理的记录，
而非待办清单。**

| 批次 | 内容 | 提交 | 结果 |
|---|---|---|---|
| A | 旧 Exec/CLI/TUI 表面（含 Cloud Tasks 三件套） | `c905b7c` / `73a8d93` | 删 17 个目录，−266k 行 |
| — | 恢复通用层组件 + 清理 tui 遗留配置 | `df8f254` | 恢复 9 个组件 |
| B | P1 上游服务、样例与旧实现 | `e6a0548` | 删 13 个目录，−17k 行 |
| C | Linux vendor + 死构建系统文件（Bazel/Nix） | `b7fa8be` | 删 151 个文件 |
| D | P3 架构解耦 | — | **不推进**，见 §8 批次 D |

**指导原则（2026-07-16 明确）：不删 Waisland 内核相关内容；通用性组件保留。**
这条原则解释了两件事：批次 A 后为何恢复 9 个组件（它们与旧 CLI/TUI 表面无耦合，
是可复用的通用能力），以及批次 D 为何整批停止（P3 各项删除的第一步均为修改内核）。

## 1. 文档范围

本文覆盖：

1. `wai/` 的一级目录：原 97 个 → **现存 76 个**（72 可见 + 4 隐藏）。
   批次 A 净移除 8 个（已扣除恢复的通用层与本地模型组件），批次 B 再移除 11 个
   （`ext/skills`、`utils/readiness` 属二级目录，不计入一级计数），
   批次 C 移除 `vendor/` 与空 `scripts/`。
2. `ext/`、`memories/`、`utils/` 下承担独立 crate 职责的二级目录。
3. 每个目录的职责、删除判断、删除优先级和当前删除状态。

本文不逐项列出每个 crate 内通用的 `src/`、`tests/`、`fixtures/`、`snapshots/`、
`templates/` 等结构目录；它们应随所属 crate 一起保留或删除。

## 2. 标记说明

| 标记 | 含义 |
|---|---|
| P0 | 已被 Waisland 新架构替代，应优先成组删除。 |
| P1 | Waisland 完全未使用的上游服务、样例或旧实现，可直接删除。 |
| P2 | 平台、构建系统或生成物清理，不影响产品逻辑。 |
| P3 | 当前仍被依赖，或属于 Waisland 未来能力；必须先解耦或确认放弃功能。 |
| 保留 | 当前 `wai-app-server`、后台任务、测试或 Waisland 产品功能明确依赖。 |

“可删除”表示目录职责对当前 Waisland 产品不再成立；真正删除时仍必须在同一提交中同步
更新 `wai/Cargo.toml`、引用代码、测试和 `Cargo.lock`，不能只删除目录。

## 3. 当前结论摘要

### 3.1 P0：旧 Exec/CLI/TUI 表面 —— 已于 2026-07-15（提交 `c905b7c`）删除；通用层已恢复

以下目录已作为一个原子批次删除：

```text
exec
cli
tui
ansi-escape
message-history
cloud-tasks              # 原列 P1，实际必须同批（见下）
cloud-tasks-client
cloud-tasks-mock-client
```

`wai-exec` 已被后台 App Server JSON-RPC 运行时替代；Rust CLI/TUI 及其专属表面仍已删除。
本次恢复了 `app-server-client`、全部已删 `utils/*`、`lmstudio` 和 `ollama`：它们不进入
Waisland 当前运行闭包，但保留通用 Rust 客户端、macOS 防休眠、本地模型和通用工具能力。

**批次修正（执行时发现）**：`cloud-tasks` 三件套原被归入 P1 批次 B，但
`cloud-tasks/Cargo.toml` 对 `wai-tui` 是 **normal 依赖**（非 dev），且其唯一外部
消费者是 `wai-cli`。按原批次顺序先删 P0 会立即导致 workspace 编译失败，因此三者
已随批次 A 一同删除。它们是 `codex cloud` 子命令的终端 UI + 第一方 backend 客户端，
Waisland 不使用。

**执行时的另一处订正**：`test_codex.rs` 里 self-exe 回退的首选分支 `cargo_bin("codex")`
在本 fork 中**永不命中**——`cli` 产出的二进制名为 `wai` 而非 `codex`，因此实际生效的
一直是 `wai-exec` 分支。该回退已改指 `wai-app-server`：它与 `wai-exec` 走同一套
`arg0_dispatch_or_else`，同样支持隐藏的 `--codex-run-as-apply-patch`。

### 3.2 不得因名称相似而误删

以下仍是核心执行能力，不属于旧 `wai-exec`：

```text
exec-server
execpolicy
core/src/exec.rs
core/src/tools/runtimes
app-server/src/command_exec.rs
shell-escalation
```

`SessionSource::Exec`、`source = "exec"`、`originator = "wai_exec"` 现在是后台
App Server 会话身份，不是旧二进制依赖。

## 4. `wai/` 全部一级目录

| 目录 | 作用 | 删除判断 | 优先级 | 已删除 |
|---|---|---|---|---|
| `.cargo/` | Cargo 网络、镜像和审计配置。 | 保留；当前构建依赖。 | 保留 | 否 |
| `.config/` | `cargo-nextest` 等测试配置。 | 保留；核心测试使用。 | 保留 | 否 |
| `.github/` | GitHub Actions 工作流。 | 视 CI 是否继续使用；默认保留。 | 保留 | 否 |
| `.v8cache/` | Rusty V8 本地静态库缓存。 | 当前 `code-mode` 仍被 App Server 链接；移除 Code Mode 后再删。 | P3 | 否 |
| `agent-graph-store/` | 保存父子 Agent/线程图关系。 | 当前不在生产闭包；是否删除取决于实体图、多 Agent 和自进化规划。 | P3 | 否 |
| `agent-identity/` | Codex Agent 身份密钥、JWT 和任务授权。 | 当前由登录/第一方云链引用；移除第一方账号体系后可删。 | P3 | 否 |
| `analytics/` | Codex 产品行为分析事件和 reducer。 | 当前被 Core/App Server 引用；删除遥测链后可删。 | P3 | 否 |
| `ansi-escape/` | Rust TUI 的 ANSI 文本转换。 | Waisland 不使用 Rust TUI。 | P0 | 是（2026-07-15，提交 c905b7c） |
| `app-server/` | Waisland 前台与后台共用的 Agent 服务入口。 | 核心入口，必须保留。 | 保留 | 否 |
| `app-server-client/` | 可复用的进程内 App Server 客户端 facade。 | Waisland 当前走外部 JSON-RPC，但保留供未来 Rust 客户端复用。 | 保留 | 否（已恢复） |
| `app-server-daemon/` | SSH/远程控制场景的 App Server 守护进程。 | Waisland 直接管理子进程，不需要 daemon。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `app-server-protocol/` | App Server JSON-RPC 类型、方法和通知。 | Waisland Bridge 与后台任务直接依赖。 | 保留 | 否 |
| `app-server-test-client/` | 独立 App Server 手工测试客户端。 | Waisland 产品不使用；核心测试另有测试设施。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `app-server-transport/` | stdio、Unix Socket、WebSocket、远程控制传输。 | 当前 stdio 必须保留；未来可删除非 stdio 子模块。 | P3 | 否 |
| `apply-patch/` | 解析和执行模型补丁。 | Core 文件修改工具依赖。 | 保留 | 否 |
| `arg0/` | 隐藏 helper、Apply Patch、execve wrapper 的进程入口分发。 | 当前命令执行链依赖。 | 保留 | 否 |
| `async-utils/` | 可取消 Future 等异步通用能力。 | 当前 Core 依赖。 | 保留 | 否 |
| `aws-auth/` | AWS 凭据和 SigV4 签名。 | 仅在保留 Amazon Bedrock 时需要。 | P3 | 否 |
| `backend-client/` | Codex/ChatGPT 第一方后台客户端。 | 当前云配置、账号、记忆链仍引用；先解耦再删。 | P3 | 否 |
| `chatgpt/` | ChatGPT 第一方任务、Connector 和工作区接口。 | Waisland 本身不用，但 App Server 仍有直接依赖；先删相关 RPC。 | P3 | 否 |
| `cli/` | 完整 Codex 命令总入口。 | Waisland 不使用；仍依赖旧 `wai-exec`，应成组删除。 | P0 | 是（2026-07-15，提交 c905b7c） |
| `cloud-config/` | ChatGPT 云端托管配置下载与缓存。 | Waisland 启动时禁用 managed config；需先从 App Server 解耦。 | P3 | 否 |
| `cloud-tasks/` | Codex Cloud Tasks 终端 UI。 | Waisland 不使用。 | P1 | 是（2026-07-15，提交 c905b7c） |
| `cloud-tasks-client/` | Cloud Tasks API 客户端。 | Waisland 不使用。 | P1 | 是（2026-07-15，提交 c905b7c） |
| `cloud-tasks-mock-client/` | Cloud Tasks 测试 Mock。 | 删除 Cloud Tasks 后一起删除。 | P1 | 是（2026-07-15，提交 c905b7c） |
| `code-mode/` | 使用 V8/JavaScript 编排嵌套工具调用。 | 默认未启用，但仍静态链接；需从 Core/Tools/Features 解耦。 | P3 | 否 |
| `collaboration-mode-templates/` | Default、Plan 等协作模式模板。 | Waisland `/plan` 依赖。 | 保留 | 否 |
| `config/` | 用户、项目、权限、MCP、Plugin 等配置加载与合并。 | 核心配置系统。 | 保留 | 否 |
| `connectors/` | Connector 元数据、过滤和目录缓存。 | 当前 Core/Plugin/MCP 链使用。 | 保留 | 否 |
| `context-fragments/` | 可注入的 developer/user 上下文片段。 | Core 和扩展系统依赖。 | 保留 | 否 |
| `core/` | Thread、Turn、模型、工具、审批、Computer、Sandbox 等核心业务。 | WAI 内核主体。 | 保留 | 否 |
| `core-api/` | 面向外部 Rust 嵌入者的 Core 公共门面。 | Waisland 通过 App Server，不直接嵌入 Rust Core。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `core-plugins/` | Plugin 发现、Marketplace、安装和加载。 | Waisland 设置页使用 `plugin/installed`；保留，后续可裁剪远程 Marketplace。 | 保留 | 否 |
| `core-skills/` | Skill 加载、选择、提示注入和运行管理。 | Waisland Skill/Computer Playbook 依赖。 | 保留 | 否 |
| `docs/` | WAI 内部协议、MCP 和构建文档。 | 维护资料；按内容清理，不建议整体删除。 | 保留 | 否 |
| `evolve/` | Rust 版自进化 Episode/Recipe 数据原型。 | 当前生产运行使用 Python；是否删除取决于是否继续 Rust 下沉。 | P3 | 否 |
| `exec/` | 旧 `wai-exec` 一次性 CLI/JSONL 入口。 | 已被后台 `wai-app-server` JSON-RPC 运行时替代。 | P0 | 是（2026-07-15，提交 c905b7c） |
| `exec-server/` | 进程、PTY、文件系统和远程环境执行基础设施。 | 名称相似但仍是 Core 必需组件。 | 保留 | 否 |
| `execpolicy/` | 当前命令 allow/prompt/forbidden 策略引擎。 | Shell 审批与安全策略依赖。 | 保留 | 否 |
| `execpolicy-legacy/` | 旧版命令策略引擎。 | 新版 `execpolicy` 已替代。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `ext/` | 内置扩展集合的容器目录。 | 容器保留，按下方子目录逐项判断。 | 保留 | 否 |
| `external-agent-migration/` | 导入其他 Agent 的配置。 | Waisland 不使用，但 App Server/Hook 仍引用；先解耦。 | P3 | 否 |
| `external-agent-sessions/` | 检测和导入其他 Agent 会话。 | Waisland 只使用自身 Session；先删除相关 App Server RPC。 | P3 | 否 |
| `features/` | Feature Flag 注册和解析。 | Core 配置依赖；删除功能时同步收缩。 | 保留 | 否 |
| `feedback/` | Sentry 反馈、诊断附件和日志采集。 | Waisland 本地反馈不使用它；当前仍被 Core/Provider 引用。 | P3 | 否 |
| `file-search/` | Gitignore 感知的模糊文件搜索。 | Rollout/App Server 等路径仍引用。 | 保留 | 否 |
| `file-system/` | 本地/远程文件系统抽象和沙箱上下文。 | Exec Server、Core 工具依赖。 | 保留 | 否 |
| `file-watcher/` | 配置、Skill、Plugin 文件变化监听。 | App Server 动态刷新依赖。 | 保留 | 否 |
| `git-utils/` | Git 状态、Diff、Patch、分支和基线操作。 | Thread、文件变更和自进化工作区依赖。 | 保留 | 否 |
| `hooks/` | 会话、工具、权限和压缩生命周期 Hook。 | 当前 Plugin/Core 依赖。 | 保留 | 否 |
| `install-context/` | 判断 npm/Brew/Standalone 等安装环境并定位资源。 | 当前 `arg0`/Core 仍引用；Waisland 专用化后可简化。 | P3 | 否 |
| `keyring-store/` | 系统 Keyring 的 Rust 抽象。 | Waisland Key 由 Swift Keychain 管理；移除 Rust 登录链后可删。 | P3 | 否 |
| `lmstudio/` | LM Studio 本地模型辅助客户端。 | 保留本地模型检测、加载和拉取能力；当前 App Server 可选使用。 | P3 | 否（已恢复） |
| `login/` | ChatGPT/API Key/Device Code 登录和 Token 刷新。 | 当前 App Server 仍依赖；Waisland 使用 Swift Keychain，需先解耦。 | P3 | 否 |
| `mcp-server/` | 把 WAI 暴露为 MCP Server。 | Waisland 是 MCP Client，不需要该服务。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `memories/` | Memories 读写 crate 的容器。 | 容器保留，按下方子目录判断。 | 保留 | 否 |
| `message-history/` | Rust TUI 的全局用户输入历史。 | Waisland 使用自己的 Transcript/Session UI。 | P0 | 是（2026-07-15，提交 c905b7c） |
| `model-provider/` | Provider 运行时、认证和模型请求接入。 | Responses/Anthropic/Gemini Provider 必需。 | 保留 | 否 |
| `model-provider-info/` | Provider 注册表和内置配置。 | App Server 模型配置依赖。 | 保留 | 否 |
| `models-manager/` | 模型目录、预设、缓存和协作模式配置。 | Waisland 模型选择与提示词依赖。 | 保留 | 否 |
| `network-proxy/` | Codex 托管 HTTP/SOCKS5 权限代理。 | Waisland 未开启该 Feature，但 Config/Core 静态依赖；先解耦。 | P3 | 否 |
| `ollama/` | Ollama 模型拉取和流式客户端。 | 保留本地模型检测、拉取和 Responses 版本检查能力。 | P3 | 否（已恢复） |
| `otel/` | OpenTelemetry 日志、Trace 和 Metrics。 | 当前大量模块引用；确认只保留本地日志后再删。 | P3 | 否 |
| `plugin/` | Plugin ID、加载结果和公共模型。 | Core Plugin/Skill/MCP 依赖。 | 保留 | 否 |
| `process-hardening/` | 禁用 ptrace/core dump、清理注入变量。 | 当前未链接进 `wai-app-server` 生产闭包。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `prompts/` | 权限、Review、Goal、Compact 等提示词资产。 | Core 与 Waisland 协作模式依赖。 | 保留 | 否 |
| `protocol/` | Core/UI 通用线程、工具、权限和事件类型。 | 核心数据协议。 | 保留 | 否 |
| `realtime-webrtc/` | WebRTC 实时语音实现。 | 已不在 workspace；Waisland 使用 Swift 原生语音。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `response-debug-context/` | 模型响应错误的调试上下文。 | 当前 Core/Provider 依赖。 | 保留 | 否 |
| `responses-api-proxy/` | Responses API 调试代理。 | Waisland 产品不使用。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `rmcp-client/` | 底层 MCP Client、OAuth、stdio/HTTP 传输。 | Waisland EventKit MCP 和外部 MCP 依赖。 | 保留 | 否 |
| `rollout/` | Session JSONL 写入、读取、列表、归档和压缩。 | Waisland 会话、自进化和后台任务依赖。 | 保留 | 否 |
| `rollout-trace/` | 可选的深度执行追踪和语义还原。 | 当前 Core 链接且自进化文档使用；默认保留。 | 保留 | 否 |
| `sandboxing/` | macOS Seatbelt 和跨平台沙箱选择。 | Waisland 权限模式依赖；后续只保留 macOS 分支。 | 保留 | 否 |
| `scripts/` | WAI 仓库脚本占位目录。 | 当前为空，可删除。 | P2 | 是（2026-07-15，提交 b7fa8be） |
| `secrets/` | Secret 本地后端和输出脱敏。 | Core/模型输出安全链依赖。 | 保留 | 否 |
| `shell-command/` | Shell 检测、命令解析和危险命令判断。 | Shell Tool/审批依赖；后续移除 Windows 分支。 | 保留 | 否 |
| `shell-escalation/` | Unix execve 拦截、提权和审批协议。 | macOS 沙箱审批链依赖。 | 保留 | 否 |
| `skills/` | 将内置系统 Skill 打包并安装到 WAI_HOME。 | 系统 Skill 依赖。 | 保留 | 否 |
| `state/` | SQLite 线程元数据、日志和 Agent Job 状态。 | Session 列表、恢复和多 Agent 状态依赖。 | 保留 | 否 |
| `stdio-to-uds/` | stdio 与 Unix Domain Socket 转接。 | Waisland 直接使用 stdio，不需要独立转接器。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `target/` | Cargo 构建产物和缓存。 | 可随时清理，会自动重建；不属于源码。 | P2 | 否 |
| `terminal-detection/` | 终端类型检测和终端元数据。 | 当前 Core/App Server 仍引用；Waisland 专用化后可评估。 | P3 | 否 |
| `test-binary-support/` | 核心集成测试使用的测试二进制辅助。 | 不进生产，但保留测试时必须保留。 | 保留 | 否 |
| `thread-manager-sample/` | ThreadManager API 使用示例。 | Waisland 不直接嵌入 Rust API。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `thread-store/` | ThreadStore 接口、本地和内存实现。 | Thread 生命周期和持久化核心。 | 保留 | 否 |
| `tools/` | 模型工具定义、Schema、执行接口和转换。 | Core/Extension/MCP 工具系统依赖。 | 保留 | 否 |
| `tui/` | Rust 终端聊天 UI。 | Waisland 使用 SwiftUI；与旧 Exec 表面成组删除。 | P0 | 是（2026-07-15，提交 c905b7c） |
| `uds/` | 跨平台异步 Unix Domain Socket 封装。 | 当前 App Server Transport 引用；收缩为 stdio 后可删。 | P3 | 否 |
| `utils/` | 多个通用工具 crate 的容器。 | 容器保留，按下方子目录逐项判断。 | 保留 | 否 |
| `v8-poc/` | V8 概念验证占位 crate。 | Waisland 不使用；与正式 `code-mode` 无关。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `vendor/` | 第三方源码，目前只有 Linux Bubblewrap。 | Waisland 仅 macOS，可删除。 | P2 | 是（2026-07-15，提交 b7fa8be） |
| `wai-api/` | 类型化 Responses、Compact、Files、Images API。 | Core 模型请求必需。 | 保留 | 否 |
| `wai-backend-openapi-models/` | Codex 第一方后台 OpenAPI 模型。 | 移除 Backend/ChatGPT 云链后可删。 | P3 | 否 |
| `wai-client/` | 通用 HTTP、重试和 SSE 传输层。 | Provider/API/MCP 网络请求依赖。 | 保留 | 否 |
| `wai-experimental-api-macros/` | App Server 实验字段派生宏。 | 当前协议仍使用；收缩协议并稳定字段后可删。 | P3 | 否 |
| `wai-mcp/` | WAI 运行时 MCP 管理、工具发现和连接状态。 | Waisland EventKit MCP 和设置页依赖。 | 保留 | 否 |

## 5. `ext/` 二级目录

| 目录 | 作用 | 删除判断 | 优先级 | 已删除 |
|---|---|---|---|---|
| `ext/extension-api/` | Extension 注册表、工具和生命周期贡献接口。 | Goal、Guardian、Image、Web Search 等扩展基础。 | 保留 | 否 |
| `ext/goal/` | `thread/goal/get`、`thread/goal/set` 和 Goal 工具。 | Waisland `/goal` 明确使用。 | 保留 | 否 |
| `ext/guardian/` | Guardian 审批审查和子 Agent 上下文。 | 当前默认安全能力；确认取消 Guardian 后才能删。 | P3 | 否 |
| `ext/image-generation/` | 图片生成扩展和图像事件。 | Waisland UI 支持图片生成和渲染。 | 保留 | 否 |
| `ext/memories/` | Memory list/read/search/add note 工具扩展。 | Waisland 固定关闭 Memory 读路径；需先从 App Server 扩展注册表移除。 | P3 | 否 |
| `ext/skills/` | 将 Skill Provider 接入 Extension Registry 的另一套实现。 | 当前 `wai-app-server` 生产闭包未使用。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `ext/web-search/` | Web Search 工具和事件输出。 | Waisland UI 和 Agent 能力使用。 | 保留 | 否 |

## 6. `memories/` 二级目录

| 目录 | 作用 | 删除判断 | 优先级 | 已删除 |
|---|---|---|---|---|
| `memories/read/` | Memory 注入、Citation 和读取遥测。 | Waisland 固定 `memories.use_memories=false`；Core 解耦后可删。 | P3 | 否 |
| `memories/write/` | Rollout 抽取、Phase 1/2、文件和数据库写入。 | Waisland Memory Sensor/自进化输入依赖。 | 保留 | 否 |

## 7. `utils/` 二级目录

| 目录 | 作用 | 删除判断 | 优先级 | 已删除 |
|---|---|---|---|---|
| `utils/absolute-path/` | 强类型绝对路径。 | 多个核心 crate 依赖。 | 保留 | 否 |
| `utils/approval-presets/` | UI 无关的审批策略与权限预设。 | 保留供不同 Rust/UI/MCP 表面复用。 | 保留 | 否（已恢复） |
| `utils/cache/` | 通用缓存辅助。 | Core/模型链依赖。 | 保留 | 否 |
| `utils/cargo-bin/` | 测试中定位 Cargo/Bazel 二进制和资源。 | 大量 Core/App Server 测试使用。 | 保留 | 否 |
| `utils/cli/` | CLI 配置覆盖、Sandbox 和权限公共参数。 | 当前 App Server 启动参数仍依赖。 | 保留 | 否 |
| `utils/elapsed/` | 独立的耗时格式化工具。 | 小型通用组件，保留。 | 保留 | 否（已恢复） |
| `utils/fuzzy-match/` | Unicode 感知的通用模糊匹配算法。 | 与 TUI 解耦，保留。 | 保留 | 否（已恢复） |
| `utils/home-dir/` | 定位 `WAI_HOME`。 | Core/Config 依赖。 | 保留 | 否 |
| `utils/image/` | 图片读取、限制和格式处理。 | 多模态、Computer、Image Tool 依赖。 | 保留 | 否 |
| `utils/json-to-toml/` | JSON 到 TOML 转换。 | App Server 配置 RPC 当前依赖。 | 保留 | 否 |
| `utils/oss/` | Ollama/LM Studio OSS Provider 启动辅助。 | 保留本地模型 Provider 准备流程。 | P3 | 否（已恢复） |
| `utils/output-truncation/` | 命令和工具输出截断。 | Core Tool 依赖。 | 保留 | 否 |
| `utils/path-utils/` | PATH、环境变量和路径处理。 | Core/Provider/App Server 依赖。 | 保留 | 否 |
| `utils/plugins/` | Plugin Namespace、Mention 和 MCP Connector 辅助。 | Plugin/Skill/MCP 依赖。 | 保留 | 否 |
| `utils/pty/` | PTY、管道和进程组。 | Exec Server/命令执行依赖；后续只保留 macOS/Unix。 | 保留 | 否 |
| `utils/readiness/` | 服务就绪探测辅助。 | 当前 App Server 生产闭包未使用。 | P1 | 是（2026-07-15，提交 e6a0548） |
| `utils/rustls-provider/` | Rustls Crypto Provider 初始化。 | API、MCP 和网络请求依赖。 | 保留 | 否 |
| `utils/sandbox-summary/` | 沙箱和权限配置摘要。 | 展示层辅助但仍可被其他表面复用，保留。 | P3 | 否（已恢复） |
| `utils/sleep-inhibitor/` | macOS 原生防休眠能力。 | 平台通用组件，保留。 | 保留 | 否（已恢复） |
| `utils/stream-parser/` | 流式 Citation、隐藏标签和计划解析。 | Core/Memory/模型输出依赖。 | 保留 | 否 |
| `utils/string/` | 字符串、JSON 和截断工具。 | 多个核心 crate 依赖。 | 保留 | 否 |
| `utils/template/` | 严格文本模板渲染。 | Prompt/Memory/Model 资产依赖。 | 保留 | 否 |

## 8. 删除批次建议

### 批次 A：P0 旧表面 —— ✅ 已完成（2026-07-15，提交 `c905b7c`）

删除旧 `wai-exec`、Rust CLI/TUI、它们的专属依赖及 Cloud Tasks 三件套（原提交删除 1340 个
文件、−266k 行）。随后恢复通用层、本地模型组件和 `utils/*`，当前状态如下：

- 删除旧表面对应的 workspace member/dependency；本次恢复 9 个通用或本地模型 crate 的注册。
- 删除 `core/tests/common/test_codex_exec.rs`（无任何 suite 消费）及 `lib.rs` 的 mod 声明。
- `core/tests/common/test_codex.rs` 的 self-exe 回退改指 `wai-app-server`。
- 恢复 `app-server/src/in_process.rs` 对 `wai-app-server-client` 的关系说明。
- 重新生成 `Cargo.lock`，并移除已无 TUI 消费者的 `crossterm/ratatui` patch 残留。
- 清理 `deny.toml` 中已无对应包的 allow-git 来源、许可证 Used-by 注释和过期 advisory 路径说明。

### 批次 B：P1 上游服务 —— ✅ 已完成（2026-07-15）

删除 13 个与 Waisland 无关的完整服务、样例与旧实现（约 860K 源码）：

```text
mcp-server               # 把 WAI 暴露为 MCP Server（Waisland 是 Client）
execpolicy-legacy        # 旧版策略引擎，已被 execpolicy 替代
app-server-daemon        # SSH/远程控制守护进程
app-server-test-client   # 手工测试客户端
ext/skills               # Skill Provider 的另一套实现（core-skills 保留且仍在用）
responses-api-proxy      # Responses API 调试代理
thread-manager-sample    # ThreadManager API 示例
stdio-to-uds             # stdio↔Unix Socket 转接器
utils/readiness          # 服务就绪探测
realtime-webrtc          # WebRTC 语音（原就不在 workspace，Waisland 用 Swift 原生语音）
v8-poc                   # V8 概念验证占位
process-hardening        # 禁 ptrace/core dump
core-api                 # 外部 Rust 嵌入者的 Core 门面
```

删除前验证：13 个 crate 在 `cargo tree -p wai-app-server -e normal` 中命中数为 0；
源码层 17 个引用文件经逐个归类全部为删除组内部自引用，组外零引用。
反向依赖闭合：9 个无人依赖，另 3 条边均在组内（`core-api` ← `thread-manager-sample`、
`process-hardening` ← `responses-api-proxy`、`mcp-server` ← 其自身的 `mcp_test_support`）。

同步完成：

- Cargo.toml 移除 12 个 member + 10 个 workspace dependency + `mcp_test_support`
  member（该项住在 `mcp-server/tests/common`，无法从目录名推出，需单独删）
  + `realtime-webrtc` 的注释 member 行与 `wai-realtime-webrtc` dep 声明。
- `execpolicy-legacy`、`ext/skills`、`utils/readiness`、`thread-manager-sample`
  本就只有 member 注册、无 workspace dep 声明。
- 重新生成 `Cargo.lock`（−233 行）。
- `deny.toml` 移除失效 allow-git 源 `juberti-oai/rust-sdks.git`（realtime-webrtc 的
  livekit 来源，实测已不在 Cargo.lock 的 git 源列表）；`dzbarsky/rules_rust` 虽包名
  不同但源仍活跃，保留。`paste` 的 RUSTSEC 例外仍有效（`rmcp`/`starlark` 均在树内）。

验证：`cargo check --workspace` **0 error**；`wai-app-server`、`core_test_support`
及 9 个已恢复通用 crate 均 0 error；Python（11+2）与 `swift build` 通过。

### 批次 C：P2 macOS/构建清理 —— ✅ 已完成（2026-07-15）

本批次不删除任何 crate，只清理平台残留与死构建系统文件，内核与通用组件零触碰。

- **`vendor/`（512K，50 文件）**：Linux Bubblewrap 的 C 源码（`bubblewrap.c`、
  `bind-mount.c` 等）。它是 Linux 平台专属沙箱，macOS 无法使用；其 Rust 封装
  `bwrap` crate 已在 2026-06-13 纯 macOS 化时删除，全仓对 `vendor/` 的
  Cargo/源码/脚本引用为 0，已是彻底孤儿。
- **`BUILD.bazel` × 99 + `default.nix` + `docs/bazel.md`**：Bazel/Nix 构建声明。
  删除前确认「不使用」的实证：① 无任何入口文件（`MODULE.bazel`/`WORKSPACE`/
  `.bazelrc`/`.bazelversion` 全缺）；② 99 个 BUILD.bazel 中有 97 个 crate BUILD 文件
  首个有效语句为 `load("//:defs.bzl", …)`，而 `defs.bzl` 不存在（`*.bzl` 文件数为 0），
  这些 crate 构建声明会在加载阶段失败；
  ③ 内容引用已删除的 `//codex-rs/bwrap:bwrap` 与旧 `codex_*` crate 名；
  ④ `.github/` CI 零引用；⑤ 本机未安装 bazel/bazelisk。
- **`scripts/`**：空目录，`git ls-files` 确认仓库从无记录（git 不跟踪空目录），
  清理仅作用于本地文件系统。
- **`target/`（190G）**：Cargo 构建产物，`wai/.gitignore:1` 已排除，不入库、可重建，
  属于「不动」而非「要删」。

**保留的 Bazel 相关代码（属 P3，不在本批次范围）**：以下两处在**保留组件**内，
按「不删内核、通用组件保留」原则不动：

- `utils/cargo-bin`（测试基础设施，大量 Core/App Server 测试依赖）含真实的 Bazel
  runfiles 支持代码，并依赖 `runfiles` crate。该依赖来自 `Cargo.toml:312` 的
  `dzbarsky/rules_rust` git 源 —— 这解释了 deny.toml 里该 allow-git 条目为何必须
  保留（此前仅知「源活跃」，现查明其提供物即 `runfiles`）。Cargo 构建下
  `RUNFILES_MANIFEST_FILE` 不会被设置，代码走 `CARGO_MANIFEST_DIR` fallback 分支。
- `exec-server/src/fs_sandbox.rs` 的 `bazel_bwrap_env_key_is_allowed()`：debug 下检查
  编译期变量 `option_env!("BAZEL_PACKAGE")`（Bazel 已删故恒为 None），release 下直接
  返回 `false`，逻辑上恒等于不存在，无害。

彻底清除这两处需修改内核/测试基础设施代码并解耦 `runfiles` 依赖，超出 P2「不影响
产品逻辑」的范围，应作为独立主题评估。

### 批次 D：P3 架构解耦 —— ⏸ 不推进（2026-07-16 评估）

**结论：清理到批次 C 为止。P3 按现行原则无可删项，本批次不作为待办推进。**

现行原则（2026-07-16 明确）：**不删 Waisland 内核相关内容；通用性组件保留。**

P3 的定义本身就是「当前仍被依赖，必须先解耦或确认放弃功能」，与该原则结构性冲突。
以 `wai-app-server` 的生产依赖闭包（83 个 crate）为准做硬切分，实测结果：

| 分类 | 数量 | 处置 |
|---|---|---|
| 在生产闭包内（删除的第一步即改内核） | 23 | 不动 |
| 已恢复的通用组件（`lmstudio`/`ollama`/`utils/oss`/`utils/sandbox-summary`） | 4 | 保留 |
| 不在闭包但仍应保留（见下） | 3 | 保留 |

在闭包内的 23 项：`agent-identity`、`analytics`、`app-server-transport`、`aws-auth`、
`backend-client`、`chatgpt`、`cloud-config`、`code-mode`、`external-agent-migration`、
`external-agent-sessions`、`feedback`、`install-context`、`keyring-store`、`login`、
`network-proxy`、`otel`、`terminal-detection`、`uds`、`wai-backend-openapi-models`、
`wai-experimental-api-macros`、`ext/guardian`、`ext/memories`、`memories/read`。
文档中「先解耦再删」的措辞，实际含义即「需修改 `core` 与 `app-server` 代码」。

**三项例外及保留理由**：

- `agent-graph-store`（32K）：确无消费者，但**已在 `[workspace.metadata.cargo-shear]`
  的 `ignored` 中**——这是本仓库表达「有意保留、暂无消费者」的既定方式（与批次 A 后
  恢复的 9 个通用组件同一处境）。属多 Agent 未来能力。
- `.v8cache`（324MB）：`code-mode` 仍在生产闭包内并链接它，删除会导致 app-server
  无法编译。
- `evolve`（36K）：唯一真正的候选，但属**产品决策而非技术判断**。其 doc 注释载明：
  它是自进化闭环的内核数据层（Episode/Recipe/Preference/Entity 的 serde 模型 +
  append-only 存储），**与 `Sources/tools/evolve/` 的 Python 生产管线共用同一份
  JSON/TOML 形状、二者可互读**，设计意图为「原型先在真实数据上验证，稳定部分再下沉
  到 Rust」。是否删除取决于「自进化是否继续向 Rust 下沉」。当前建议保留（成本仅 36K，
  且是该路径的起点）。

**若未来要推进**，应以独立主题逐项立项，而非成批删除。各主题的真实范围（非单个目录）：

1. **第一方账号链**：`login` + `backend-client` + `chatgpt` + `cloud-config` +
   `agent-identity` + `wai-backend-openapi-models` 六个 crate 需一并解耦，另需处理
   app-server 的相关 RPC。
2. **遥测链**：`otel` + `analytics` + `feedback`（`otel` 被大量模块引用）。
3. **Code Mode/V8**：从 `core`/`tools`/`features` 解耦后，可连带删除 `.v8cache`
   （收益：324MB 缓存 + V8 编译时间）。
4. **Memory 读路径**：`memories/read` + `ext/memories`（Waisland 固定
   `use_memories=false`，但需先从 app-server 扩展注册表移除）。
5. **外部 Agent 迁移**：`external-agent-migration` + `external-agent-sessions`。
6. **非 stdio Transport**：`app-server-transport` 收缩 + `uds`。

建议仅在出现具体动机时启动（例如彻底切断遥测外发、或为省下 V8 编译成本而砍 Code Mode），
其收益（数百 K 源码）与代价（改动正在依赖的内核）的权衡，与批次 A–C「删除确无消费者
的组件」性质完全不同。

### 遗留的低优先清理项（不阻塞收尾）

- **根 `Cargo.toml` 的无消费者外部依赖**：实测 35 条根声明无任何成员引用，其中
  23 条为外部依赖（`ansi-to-tui`/`ratatui`/`syntect`/`crossterm`/`vt100`/`arboard`
  等 TUI/CLI 遗留）+ `allocative`/`async-io`/`zeroize`（均为传递依赖，根声明无用）。
  ⚠ **另外 7 条是批次 A 后恢复的通用组件**（`wai-app-server-client`、6 个
  `wai-utils-*`）——它们「无消费者」是恢复决策的预期结果，**不可机械删除**；若要长期
  保留，应比照 `wai-agent-graph-store` 加入 cargo-shear 的 `ignored` 白名单。
  `sentry` 是特例：`feedback/Cargo.toml` 使用 `sentry = { version = "0.46" }` 而非
  `workspace = true`，根声明确为死配置，但更宜反向收拢（让 feedback 改用 workspace 版本）。
- **保留组件内的 Bazel 残留代码**（属 P3 性质，见批次 C 说明）：`utils/cargo-bin` 的
  runfiles 支持与 `runfiles` 依赖、`exec-server/src/fs_sandbox.rs` 的
  `bazel_bwrap_env_key_is_allowed()`。

## 9. 状态维护规则

完成删除后，应把对应条目的“已删除”从“否”更新为：

```text
是（YYYY-MM-DD，提交 <hash>）
```

每个批次完成后至少执行（在 `wai/` 下）：

```bash
# 注意:cargo metadata 必须【不带】--no-deps,否则跳过依赖解析、不会更新 Cargo.lock
cargo metadata --format-version 1 > /dev/null

# 全量 check 优于只查生产闭包:能同时发现保留组件与测试设施的悬空引用
RUSTY_V8_ARCHIVE="$PWD/.v8cache/librusty_v8_release.a" cargo check --workspace

# Python 测试须 cd 进目录跑;`tools.tests` 不是 package,无法用 -m unittest 直接引用
(cd ../tools/tests && python3 -m unittest test_app_server_turn)
(cd ../tools/eval  && python3 -m unittest test_run)

(cd .. && swift build)
```

删除后还应检查（批次 A–C 的实际教训）：

- `deny.toml`：随组件消失而失效的 RUSTSEC 例外与 `allow-git` 来源。判据是拿
  `Cargo.lock` 逐包核对（`grep -c '^name = "<pkg>"$'`），**不能凭名称推断**——例如
  `dzbarsky/rules_rust` 的包名并非 `rules_rust`，它提供的是 `runfiles`（被
  `utils/cargo-bin` 使用），必须保留。
- `[workspace.metadata.cargo-shear]` 的 `ignored`：是否残留已删除的 crate。
- 住在被删目录内、但需单独摘除的 workspace member（如 `mcp_test_support` 位于
  `mcp-server/tests/common`，无法从目录名推出）。
- 注释掉的 member 行（如 `# "realtime-webrtc",`）：删目录时应一并清除，否则留下
  指向不存在路径的说明。

删除 P0 后，仓库中允许继续出现 `wai_exec` 作为后台 Session 来源标识，但不应再出现：

- `wai-exec` Cargo package。
- 旧 `wai-exec`、Rust CLI/TUI Cargo package；`wai-app-server-client` 已恢复为可复用库。
- Waisland 打包或运行脚本对 `WAI_EXEC` 的引用。
- 测试代码查找 `wai-exec` 二进制的回退逻辑。

---

## 10. 第二轮：Codex fork 臃肿面量化（2026-08-19，状态：doing）

> **状态变更**：本文档自 2026-08-19 起由「已完成记录」重开为 **doing**。
> §0 的「清理已收尾」描述的是批次 A–C 的收尾，本节起为第二轮。
>
> **命名冲突声明**：§8 里的「批次 D」指 **P3 架构解耦**（已评估不推进，结论不变）。
> 本节的 **D-1 ~ D-4** 是**另一件事**——休眠的 OpenAI 第一方云链与死协议面，
> 与 P3 架构解耦无重叠。下文出现「批次 D」一律指本节的 D-1~D-4。

本节只做**量化**，不含任何删除动作。所有数字为 2026-08-19 在 `wai/` 下实测。

### 10.1 度量口径

- LOC 统计排除 `target/`；`code` 与 `test` 的切分规则：`tests/` 目录、
  `*_tests.rs`、`tests.rs`、`test_support*` 整体计入 test，其余文件内的
  `#[cfg(test)] mod` 块按大括号配对逐块扣除。
- 「解绑成本」= 被删目标之外、引用它的**文件数**与**引用点数**，
  即删除后必须逐处摘掉的工作量。这是比 LOC 更能预测风险的指标。
- 「生产闭包」= `cargo tree -p wai-app-server -e normal`（不含 dev-dependencies）。

### 10.2 规模底账

| 指标 | 实测 |
|---|---|
| workspace members | **83**（一级可见目录 63 个；`ext/`、`utils/`、`memories/` 下另有二级 crate） |
| Rust 文件 | 1,485 |
| Rust 总行数 | **666,552** |
| ├ 生产代码 | **301,130**（45.2%） |
| └ 测试代码 | **365,422**（54.8%） |
| 生成的 JSON Schema | **55,230 行**（`app-server-protocol/schema/json/`，其中两个 `codex_app_server_protocol*.schemas.json` 合计 36,840 行；不计入上面的 Rust 行数） |
| `wai-app-server` 生产闭包 | **78 / 83** crate |

闭包外的 5 个 crate 恰好是：`agent-graph-store`、`evolve`、`utils/cargo-bin`、
`utils/sleep-inhibitor`、`test-binary-support`。前两个是**用户原生资产**（非 Codex 遗留），
后三个是构建/测试设施。**这 5 个都不是本轮删除对象。**

### 10.3 协议面

`app-server-protocol/src/protocol/common.rs` 四张宏表实测：

| 表 | 条目 |
|---|---|
| `client_request_definitions!` | 115 |
| `server_request_definitions!` | 10 |
| `server_notification_definitions!` | 63 |
| `client_notification_definitions!` | 1 |
| **协议方法总计** | **189** |

Waisland 实际使用面（`AppServerBridge.swift` 全量扫描）：

- 主动发起 request **14** 个：`initialize`、`thread/{start,resume,fork,archive,name/set,
  goal/set,goal/get,memoryMode/set,compact/start}`、`turn/{start,interrupt}`、
  `mcpServerStatus/list`、`plugin/installed`
- 主动发起 notification **1** 个：`initialized`
- 应答的 server-request **5** 个：三种 `*/requestApproval`、`item/tool/requestUserInput`、
  `mcpServer/elicitation/request`
- 消费的 notification **8** 类：`item/{started,updated,completed,agentMessage/delta}`、
  `turn/{started,completed,failed}`、`thread/tokenUsage/updated`

**28 / 189 = 14.8%**。死面 161 个。

### 10.4 休眠开关实测

| 开关 | 实测值 | 结论 |
|---|---|---|
| `AuthMode` → `uses_codex_backend()` | 运行时 `model_provider="local"` + `requires_openai_auth=false`，无 ChatGPT 登录 | **恒 false**；44 处调用点、23 个文件全部走 else 分支 |
| `ApprovalsReviewer` 默认值 | `#[default] User`（`protocol/src/config_types.rs:166`） | Guardian 自动审查**默认不触发**；岛侧零处设置该键 |
| `Feature::Apps` | `stage: Stable, default_enabled: true` | **是活的**——删 apps 链必须同时翻默认值 |
| `Feature::NetworkProxy` | `Experimental, default false` | 休眠 |
| `Feature::RealtimeConversation` | `UnderDevelopment, default false` | 休眠；岛的语音是 Swift 全本地 |
| `Feature::MultiAgentV2` / `Collab` | `false` / `true` | V1 活着但岛从未用 `spawn_agent` |
| `default_analytics_enabled` | `app-server/src/main.rs:94` 传 `false` | 休眠 |
| feature flag 总数 | **78** 个 | 分布：Removed 22 / Stable 22 / UnderDevelopment 27 / Experimental 4 / Deprecated 3 |
| 用户 `config.toml` 实际启用 | `code_mode`、`request_permissions_tool` | 2 / 78 |

### 10.5 各批次可削量与解绑成本

#### D-1：OpenAI 第一方云链

| 目标 | code | test | 外部引用文件 / 引用点 |
|---|---:|---:|---|
| `network-proxy/` | 7,113 | 4,009 | 34 / 118 |
| `analytics/` | 4,974 | 4,609 | 37 / 120 |
| apps+connectors 链¹ | 2,511 | 2,461 | 7 / 25 |
| `external-agent-migration/` + `external-agent-sessions/` | 2,376 | 1,496 | 3 / 7 |
| `agent-identity/` + `core/src/attestation.rs` | 427 | 336 | 5 / 10 |
| `terminal-detection/` | 547 | 948 | 3 / 3 |
| `install-context/` | 282 | 330 | 4 / 7 |
| `aws-auth/` | 242 | 133 | 2 / 4 |
| `wai-client` 的 `chatgpt_hosts.rs` + `chatgpt_cloudflare_cookies.rs` | 132 | 171 | 见 §10.6 |
| **D-1 合计** | **18,604** | **14,493** | — |

¹ `connectors/` + `core/src/{connectors.rs,apps/,mcp_openai_file.rs}` +
`app-server/src/request_processors/{apps_processor.rs,connectors_local.rs}` + `wai-mcp/src/codex_apps.rs`

#### D-2：休眠功能子系统（均在 `core` 内，解绑成本显著高于 D-1）

| 目标 | code | test | 外部引用文件 |
|---|---:|---:|---|
| Guardian（`core/src/guardian/` + `codex_delegate.rs` + `ext/guardian` + followup reminder） | 4,177 | 4,272 | **74** |
| Multi-agent（`core/src/agent/` + `multi_agents_spec` + `agent_jobs` + `state` 两文件） | 5,199 | 5,279 | **65** |
| Realtime 语音（`core/src/realtime_*.rs` + 14 个 RPC + `prompts/templates/realtime`） | 2,132 | 553 | **69** |
| 代码 Review（`tasks/review.rs` + `session/review.rs` + `review_format.rs` + suite） | 542 | 1,200 | **53** |
| **D-2 合计** | **12,050** | **11,304** | — |
| `rollout-trace/`（**单独决策**，见 §10.7） | 8,349 | 3,684 | 19 / 69 |

#### D-3：传输面收缩

| 目标 | code | test | 外部引用 |
|---|---:|---:|---|
| `app-server-transport/src/transport/remote_control/` | 4,617 | 6,436 | 内聚 |
| `websocket.rs` + `auth.rs` + `unix_socket*.rs` + `uds/` | 1,200 | 642 | uds: 2 / 6 |
| **D-3 合计** | **5,817** | **7,078** | — |
| 对照：`stdio.rs`（Waisland 唯一在用的传输） | **113** | 0 | — |

**D-3 附带收益**：`Cargo.toml` 的两条 `[patch.crates-io]`（`openai-oss-forks/tokio-tungstenite`
与 `openai-oss-forks/tungstenite-rs`）只为 websocket 传输存在，可一并摘掉——
这是**供应链面**的收益，不体现在 LOC 里。

#### D-4：结构性瘦身

| 目标 | 实测 |
|---|---|
| feature flag `Removed` 阶段的兼容空位 | **22 / 78** 可砍（前提：允许断兼容） |
| 协议死方法 | 161 / 189；每删一个需同步 protocol 类型 + processor + `schema/json/*.json` 三处 |
| 只服务死方法的 processor 文件 | 13 个文件，code **3,185** / test 275 |
| `config/` 企业版链（cloud/managed + requirements + exec policy） | code **2,835** / test 3,256 |
| `SessionSource` 默认变体 | `#[default] VSCode`（`protocol/src/protocol.rs:2484`）——岛的前台进程跑在这个默认值上 |

#### 合计

| 范围 | code | test | 合计 | 占总行数 |
|---|---:|---:|---:|---:|
| D-1 + D-2 + D-3 | 36,471 | 32,875 | 69,346 | 10.4% |
| 再加 `rollout-trace` | 44,820 | 36,559 | 81,379 | 12.2% |

按**生产代码**口径：D-1+D-2+D-3 削掉 36,471 / 301,130 = **12.1%**。

### 10.6 OpenAI 残留销项表

**A. 硬编码端点**

| 位置 | 内容 |
|---|---|
| `login/src/auth/manager.rs` | `https://chatgpt.com/backend-api`、`https://auth.openai.com/oauth/token` |
| `agent-identity/src/lib.rs:36` | JWT issuer `https://chatgpt.com/codex-backend/agent-identity` |
| `model-provider-info/src/lib.rs` | `CHATGPT_CODEX_BASE_URL`、内置 OpenAI/Bedrock provider、Bedrock `x-amzn-mantle-client-agent: codex` 头 |
| `analytics/src/client.rs:421` | `/codex/analytics-events/events` |
| `connectors/src/lib.rs:427` | `https://chatgpt.com/apps/{slug}/{connector_id}` |
| `core-plugins/src/startup_sync.rs:23` | `https://chatgpt.com/backend-api/plugins/export/curated` |
| `core/src/config/mod.rs:3507` | `chatgpt_base_url` 兜底 `https://chatgpt.com/backend-api/` |
| `app-server-transport/.../remote_control/protocol.rs` | `chatgpt.com` / `chatgpt-staging.com` 主机白名单 + 6 条 wham 端点 |
| `wai-client/src/chatgpt_hosts.rs`（39 行）+ `chatgpt_cloudflare_cookies.rs`（264 行） | ChatGPT 主机白名单 + Cloudflare 反爬 cookie 链，挂在通用 HTTP 客户端上 |
| `config/src/loader/layer_io.rs:19` | `/etc/codex/managed_config.toml` |

**B. 配置键 / 环境变量**：`chatgpt_base_url`（275 处 / 65 文件）、
`requires_openai_auth`（109 / 32）、`OPENAI_API_KEY`（68 / 26）、`apps_mcp_product_sku`（16 / 7）。

**C. 标识符改名债**（`--include='*.rs'`，排除 `target/`）

| 标识符 | 命中 | 文件 |
|---|---:|---:|
| `codex_home` | **6,351** | 311（其中生产代码 **1,525 处 / 141 文件**，其余在测试） |
| `CodexErr` | 544 | 77 |
| `CodexAuth` | 468 | 86 |
| `CodexResult` | 140 | 19 |
| `CodexErrorInfo` | 129 | 26 |
| `CodexThread` | 120 | 30 |
| `codex_linux_sandbox_exe` | 93 | 45 |
| `uses_codex_backend` | 44 | 23 |
| `CodexCompactionEvent` / `TurnCodexErrorFact` / `CodexSpawnArgs` / `CodexPackageLayout` / `is_allowed_chatgpt_host` | 25 / 13 / 10 / 10 / 6 | — |

全仓大小写不敏感命中：`codex` **15,107 处 / 834 文件**，`chatgpt` 2,070 / 184，
`openai` 1,892 / 342。

**D. 文档 / 构建 / 资产**

- `wai/README.md` 首行仍是 `# Codex CLI` + `developers.openai.com/codex/cli` 链接。
- `Cargo.toml:439` 的 `github.com/openai/codex/issues/1411` 注释 + 两条
  `openai-oss-forks` git patch（见 D-3）。
- `app-server-protocol/schema/json/codex_app_server_protocol{,.v2}.schemas.json` 文件名。
- 内置样例 skill `skills/src/assets/samples/openai-docs/`（10 文件 / 96 KB）——
  注意用户 `~/.wai/config.toml` 里注册了对应的 `openaiDeveloperDocs` MCP，两者要一起处理。

### 10.7 与提案的偏差（七处更正）

1. **测试占比被低估**：不是 26.5 万，实测 **36.5 万行 / 54.8%**。任何按「总行数」算的
   收益都要按 code/test 拆开看——例如 `remote_control/` 的 6,436 行测试是随删品，
   不是解绑工作量。
2. **crate 数是 83 不是 71**；生产闭包 78 个而非「除 9 个外全在」。
3. **协议方法是 189 不是 160**（宏表实测：115+10+63+1）；Waisland 用 28 个。
4. **`agent-graph-store/` 与 `evolve/` 不在 D-2**：实测二者**不在生产闭包内**，
   且属用户原生资产（既有原则：不删 Waisland 内核相关内容）。从清单移除。
5. **managed config 并未在启动时禁用**：`disable_managed_config_from_debug_env()` 整个包在
   `#[cfg(debug_assertions)]` 里，release 构建恒返回 `false`。它是**因文件不存在而休眠**
   （`/etc/codex/managed_config.toml`），不是因配置关闭——判据不同，删除时的风险也不同。
6. **`models.json` 瘦身近乎零收益**：33 个字段里只有 `available_in_plans` 与
   `prefer_websockets` 在 Rust 侧零引用，其余（含 `availability_nux` 48 处、
   `service_tiers` 59 处、`shell_type` 151 处）都被 `models-manager` 的类型消费。
   该条建议撤下。另注意 `models.json` 是 `include_str!` 编译进内核，改它必须 rebuild helper。
7. **执行顺序应按解绑成本重排**，而不是按 LOC 收益——见 §10.8。

### 10.8 建议执行顺序（按解绑成本重排）

原提案「D-1 收益最大 → network-proxy 先行」与实测相反：`network-proxy`（118 引用点 /
34 文件）和 `analytics`（120 / 37）恰恰是 D-1 里**解绑成本最高**的两个，
而 `external-agent-*`（7 / 3）、`terminal-detection`（3 / 3）、`aws-auth`（4 / 2）
是近乎零风险的。建议改为：

| 序 | 内容 | code 收益 | 解绑成本 | 说明 |
|---|---|---:|---|---|
| 1 | `external-agent-*`、`aws-auth`、`install-context`、`terminal-detection`、`agent-identity` | 3,874 | 3–5 文件/项 | 机械活；跑通验证口径、拿到第一个二进制体积基线 |
| 2 | apps+connectors 链 | 2,511 | 7 文件 / 25 点 | **必须同时把 `Feature::Apps` 默认值翻成 false**，否则整链仍是活代码 |
| 3 | D-3 传输面（remote_control + websocket + uds + 两条 git patch） | 5,817 | 内聚 | 单点最大、且带供应链收益 |
| 4 | `analytics/`（降成 no-op trait，不整删） | 4,974 | 120 点 | 调用点多但形状统一，可脚本化 |
| 5 | `network-proxy/` | 7,113 | 118 点 | D-1 里最后做 |
| 6 | D-4 的 feature flag 空位（22 个）+ 死 processor（13 文件 / 3,185 行） | 3,185+ | 中 | 协议死方法批量删要写脚本同步三处 |
| 7 | D-2：Realtime → Review → Multi-agent → Guardian | 12,050 | **53–74 文件/项** | 全在 `core` 内，扇出比 D-1 高一个量级；Guardian 最后 |
| 8 | 机械改名（`codex_home` 等）、README、schema 文件名、`SessionSource` 默认值 | 0 | 大但零风险 | 纯 rename，可全自动 |

**`rollout-trace/`（12,033 行）单独决策**：生产代码里句柄几乎全是 `::disabled()` no-op，
只有 SubAgent 子线程或显式开启才产 bundle；它同时是「蛔虫 → 自进化」叙事里的上游原料。
判据只有一条：**Rust 版 evolve 是否消费 trace bundle**。是则留，否则整门控掉。

### 10.9 验证口径（沿用 §9，新增两条）

每批次完成后仍执行 §9 的 `cargo metadata` → `cargo check --workspace` →
python unittest → `swift build`。本轮新增：

```bash
# 全量 core 测试需要加大栈,否则 SIGABRT
RUST_MIN_STACK=33554432 cargo test -p wai-core --lib
```

- 已知 4 例既存失败（config schema 夹具 `CODEX_HOME`、`realtime_prompt` 断言 Codex 身份串、
  2 例 MCP 插件策略）不要当回归。其中 `realtime_prompt` 那例（断言在
  `core/src/realtime_prompt.rs:78`）落在 D-2 的 Realtime 删除集内，会随该批次一起消失；
  另外 3 例本轮未核实，按既存失败对待。
- **每批次记录 `wai-app-server` release 二进制体积**。删除的都是被 RPC dispatcher 引用的活代码
  （不会被 LTO 剔除），所以体积应当真实下降；这是唯一无法预先测算、只能逐批实测的指标。
  基线取自现有出货件（单 helper 147 MB / release 整包 163 MB）。

**本次完成内容**：仅量化，零删除、零代码改动。产出为本节 §10.1–§10.9 的实测台账
与七处提案更正。**完成时间：2026-08-19。**

---

## 11. D-1 第 1 刀：`external-agent-migration` + `external-agent-sessions`（2026-08-19）

**用户裁决**：删。理由——「不会从 Claude Code 迁移东西」。

### 11.1 被删对象是什么

- `external-agent-migration`：把 **Claude Code 配置**搬进 wai。源硬编码 `claude`，
  读 `.mcp.json` → `[mcp_servers]` TOML（受 `settings.json` 的
  `enabledMcpjsonServers`/`disabledMcpjsonServers` 过滤）、`hooks/`、`agents/`（subagent）、
  `commands/`（斜杠命令 → skill，前缀 `source-command`）。
- `external-agent-sessions`：把 **Claude Code 历史会话**搬进 wai。扫
  `<external_agent_home>/projects/**/*.jsonl`，取最近 30 天、最多 50 条，解析成
  `RolloutItem`；用 `~/.wai/external_agent_session_imports.json` 按内容 sha256 去重。

**休眠三证**：① 岛侧零入口（`externalAgentConfig/{detect,import}` 两个 RPC 从未被调用）；
② `Feature::ExternalMigration` **零 gating 点**——声明+注册+测试俱全，但全仓无一处检查它，
RPC 是裸暴露的；③ 用户机器上无 `external_agent_session_imports.json`，该功能从未运行过。

### 11.2 实际删除面（比 §10.5 预估多一项）

预估 2,376 行，**实际 10,085 行**。差额来自 `app-server/src/config/` 整个目录——
它只为这一件事存在，其中 `external_agent_config_tests.rs` 单文件 88 KB，
§10.5 只测了两个 crate 与两个具名文件，漏掉了这个目录。

| 类别 | 内容 |
|---|---|
| crate 目录 | `external-agent-migration/`、`external-agent-sessions/` |
| app-server | 整个 `src/config/` 目录（3 文件）+ `request_processors/external_agent_config_processor{,_tests}.rs` + `tests/suite/v2/external_agent_config.rs` |
| 拆线 | `lib.rs` 的 `mod config;`、`request_processors.rs` 的 mod+pub use、`tests/suite/v2/mod.rs` 的 mod、`message_processor.rs` 的 import/字段/构造/2 个 dispatch 分支 |
| 协议 | `common.rs` 2 request + 1 notification；`v2/config.rs` 整块 146 行（7 个 `*Migration*` 子类型经核实只被待删文件引用）；`v2/tests.rs` 2 个 round-trip 测试 |
| feature | `Feature::ExternalMigration` + `FeatureSpec` + `features/src/tests.rs` 1 个测试 |
| Cargo | 2 member + 2 workspace dep + app-server 2 dep + `Cargo.lock` 重生成（−28 行） |

合计 **27 文件 / −10,085 行**（不含 schema 生成物）。残留引用扫描
（`external_agent|externalAgent|ExternalMigration|external-agent`）**零命中**。

### 11.3 schema 重生成的连带发现

schema fixture 由 `write_schema_fixtures` 生成，本次按规矩跑生成器而非手改。结果暴露两件
**与本次删除无关的既有问题**：

1. **checked-in fixture 早已陈旧**。实测：还原到 HEAD 的 schema 后
   `cargo test -p wai-app-server-protocol --test schema_fixtures` **2 个测试全 FAILED**；
   跑完生成器后 2/2 通过。即 **regen 是必需的，且修掉了 2 条既有失败**。
   陈旧内容主要是 native web_search 落地时未回写的 `sources`/`provider`/`status` 字段。
2. **聚合文件名从 `codex_app_server_protocol{,.v2}.schemas.json` 正名为 `wai_*`**——
   这正是 `tests/schema_fixtures.rs:120` 一直在找的名字。属顺带的去 Codex 化收益。
3. **代价**：`export::tests::generated_ts_optional_nullable_fields_only_in_params` 由通过转为失败。
   该测试读**磁盘上**的 `schema/typescript/`，陈旧 fixture 一直把它蒙住；regen 后它看见了
   `v2/ThreadItem.ts:104  provider?: string | null` —— `WebSearchItem.provider` 确实违反
   「`?: T | null` 只许出现在 `*Params` 类型」的约定。**这是 web_search 的类型问题，不是本次删除引入的**，
   修法是把该字段改成可空但不可选。留待用户裁决，未擅自改。

### 11.4 验证

| 项 | 结果 |
|---|---|
| `cargo metadata --format-version 1` | OK（`Cargo.lock` −28 行） |
| `cargo check --workspace` | **0 error**；我改的 4 个文件**零新增 warning** |
| `cargo check -p wai-app-server-protocol -p wai-features --all-targets` | OK |
| `cargo test -p wai-app-server-protocol --test schema_fixtures` | 2/2 通过（regen 前 0/2） |
| `cargo test -p wai-features` | 通过 |
| `python3 -m unittest test_app_server_turn` | 11/11 OK |
| `python3 -m unittest test_run` | 2/2 OK |
| `swift build` | Build complete |

**未能验证的一项**：`cargo check -p wai-app-server --all-targets` 编译失败，卡在
`app-server/tests/suite/v2/web_search.rs:178,184` 缺 `provider`/`sources`/`status` 三个字段
（同类问题另见 `protocol/src/protocol.rs:4585`）。**已证实为既有失败**：这三处文件本次未触碰，
且 `wai-protocol` 不依赖任何本次改动的 crate。因此 app-server 的集成测试二进制在本次改动前
就编不过，我的测试面改动无法在该二进制上验证。

**本次完成内容**：删除 external-agent 迁移链共 27 文件 / −10,085 行 Rust；schema 按生成器重生成。
**未 commit**，留待用户审查。**完成时间：2026-08-19。**

---

## 12. 补记：web_search 回写欠账（2026-08-19，独立于 §11 的一笔）

§11.3 把三件事记为「留待裁决」。用户裁决：**单独修成一笔干净的改动，与删除分开**。本节记录该笔。

### 12.1 根因：一个漏掉的属性

`ThreadItem::WebSearch` 的三个新字段里，`status` 有 `#[ts(optional)]` 而 **`provider` 漏了**。
serde 语义完全相同的两个字段，只有 `provider` 生成成 `provider?: string | null`，
撞上「`?: T | null` 只许出现在 `*Params` 类型」的约定。补上属性即与 `status` 对齐。

### 12.2 连带发现：整条 web_search 测试面从未跑过

补完属性后 `cargo check --workspace --all-targets` 暴露 **4 处**陈旧初始化缺
`provider`/`sources`/`status`：`protocol/src/protocol.rs`、`analytics/src/analytics_client_tests.rs`、
`app-server/tests/suite/v2/web_search.rs`（两处）。因为 `app-server` 的 `test "all"` 二进制编不过，
**`standalone_web_search_round_trips_encrypted_output` 自 web_search 落地起从未运行**。
补齐后它仍失败，逐层暴露出三层陈旧：

1. **工具改名没跟上**：测试驱动的是带命名空间的 `web.run`，而 `ext/web-search` 早已改成
   `ToolName::plain("web_search")`。改用非命名空间 helper + 顶层工具查找后才走通。
2. **占位值不是真实语义**：为编译补的 `status: None` 与实际不符——started 是 `InProgress`，
   completed 是 `provider: Some("web_search")` + `status: Some(Completed)`。
3. **持久化与实时链本就不同**：测试用同一个期望值断言实时通知和 rollout 重建项，但回放走
   legacy `WebSearchBegin/End`，载荷不含 provider/status，重建后必为空——这是
   `thread_history.rs` 里已写明并刻意接受的取舍。拆成两个期望值后通过。

### 12.3 与 §11 的关系（重要）

§11 那笔提交（`656554f`）里的 schema 生成物**已经带上了本节的修复效果**
（`ThreadItem.ts` 是 `provider?: string`），但对应的 Rust 属性没进去。
即 **`656554f` 自身自相矛盾**：其 Rust 会生成 `provider?: string | null`，与自带的 fixture 不符，
`schema_fixtures` 在该提交上会失败。本节这笔落地后 HEAD 才重新自洽。
因此本笔的内容恰好是 **4 个 Rust 文件、零 schema 改动**——实测重跑生成器后与 HEAD 的 schema 零差异。

### 12.4 验证

| 项 | 结果 |
|---|---|
| `cargo check --workspace --all-targets` | **0 error**（首次整个 workspace 含全部测试目标编得通） |
| `cargo test -p wai-app-server-protocol` | 222/222 + schema_fixtures 2/2（含此前失败的 TS 约定 lint） |
| `cargo test -p wai-protocol -p wai-features -p wai-analytics` | 227 / 48 / 71 全过 |
| `cargo test -p wai-app-server --test all standalone_web_search…` | 1/1 通过（该测试史上第一次跑过） |
| 重跑 `write_schema_fixtures` | 与 HEAD schema **零差异** |
| python 11+2 / `swift build` | 全过 |

**本次完成内容**：修 `ThreadItem::WebSearch.provider` 缺失的 `#[ts(optional)]`；补齐 4 处陈旧初始化；
把 `standalone_web_search_round_trips_encrypted_output` 从「从未运行」修成现行机制的真实回归闸。
共 4 个 Rust 文件。**未 commit**，留待用户审查。**完成时间：2026-08-19。**

---

## 12. D-1 第 2~4 刀：`aws-auth`+Bedrock / `terminal-detection` / `install-context`（2026-08-19）

**用户裁决**：三块全删。`aws-auth`——「不会走亚马逊网关」；`terminal-detection`——追问
Codex desktop 场景后确认恒为 `unknown`，并选 **(b) 路径**（把终端 token 从 UA 里整个去掉，
而非保留字面量）；`install-context`——用户指出它探测的是 **Codex 的包布局**，非 wai/Waisland 包，
纠正了 §10.5 里「退化但有用」的误判。

### 12.1 被删对象与判据

**`aws-auth` + `model-provider/src/amazon_bedrock/`**：AWS SigV4 签名 + Amazon Bedrock
模型 provider（`bedrock-mantle.us-east-1.api.aws`，带 `x-amzn-mantle-client-agent: codex` 头）。
实质是「wai 不再支持 Bedrock 作为 provider」。连带面比 LOC 大：内置 provider 注册、
`ModelProviderInfo.aws` 字段与校验、`ProviderAccount::AmazonBedrock` 协议变体、
`config_toml` 的保留 ID 与 aws 专属校验、76 处测试引用。

**`terminal-detection`**：探测所在终端模拟器（14 个变体 + tmux/zellij 复用器），产物是
UA token。**判据是实测而非推断**：dump 正在跑的 helper 进程（PID 65919）环境，`TERM*`
系列变量**一个都没有**，检测阶梯每次走到底落 `Unknown`，返回字面量 `"unknown"`——
1,495 行在算一个常量。枚举里**没有任何「桌面应用」变体**，所以 Codex desktop 同样是
`unknown`；桌面身份走的是 `originator` 字段，两条独立的 header。

**`install-context`**：探测 npm/bun/standalone 三种 **Codex** 包布局
（`codex-package.json`/`codex-path`/`codex-resources`/`standalone/`/`releases/`）。
实测 `Waisland.app` 里这类布局物**命中 0 个**，`package_layout` 恒为 `None`，
四个消费点全吃兜底：`rg_command()`→裸 `rg`、`bundled_zsh_path()`→`None`、
`path_dir`→`None`（PATH 垫片空转）、arg0 的 codex 别名 PATH 空转。

### 12.2 UA 变更（(b) 路径，端到端实测）

```
旧: wai-island/0.0.0 (Mac OS 27.0.0; arm64) unknown (wai-island; 0.1)
新: wai-island/0.0.0 (Mac OS 27.0.0; arm64) (wai-island; 0.1)
```

**(b) 的唯一真陷阱是空格**：格式串是 `"...{arch}) {}"`，后缀又自带前导空格；只删实参不
改格式串会留下双空格，且 `sanitize_user_agent` **抓不到**（`HeaderValue::from_str` 只拒绝
< 32 的字节与 127，空格完全合法）。因此连 `{}` 前的空格一起删。验证方式不是读代码——
起真 helper 做 `initialize` 握手读回 `userAgent`，确认 `)` 与 `(` 之间是单空格。

同时端掉 OTel 的 `terminal.type` 属性与 `network-proxy` 的 `terminal_type` 元数据字段
（源头没了，留一个恒为 `unknown` 的遥测属性没有意义），涉及 `SessionTelemetry::new`
12 处调用点按参数位精确摘除。

### 12.3 刀口收敛的两处判断

**保留 `ProviderCapabilities`**：删掉 bedrock 后**没有任何 provider 再 override
`capabilities()`**，三个能力位（`namespace_tools`/`image_generation`/`web_search`）恒为
`true`。但这是有协议面（`modelProvider/capabilities/read`）的扩展点，不随本刀删除。
代价是 `spec_plan_tests` 里「provider 不支持 hosted web_search」那条探针失去载体，
**该路径的覆盖已丢失**（生产逻辑本身未变，门仍挂在通用能力位上）。

**保留 shell exec 的 path-prepend seam**：`apply_package_path_prepend` 是 Codex 包专属的
生产实现，随 `install-context` 删除；但 `prepare_user_shell_exec_command_with_path_prepend`
及其测试注入的是**自己的闭包**，测的是「runtime path prepend 能穿过 snapshot 包装」这条
通用机制（zsh fork 仍在用），故改标 `#[cfg(all(unix, test))]` 保留。
`prepare_user_shell_exec_command` 的 `cfg(unix)`/`cfg(not(unix))` 两支合并成一支
（本项目已纯 macOS 化，非 unix 支本就是死的）。

### 12.4 验证

| 项 | 结果 |
|---|---|
| `cargo check --workspace` | **0 error** |
| `cargo check --workspace --all-targets` | **0 error** |
| 本次改动新增 warning | **0**（引入的 4 条已逐条清掉：`unused_mut`、arg0 与 core 测试的失效导入） |
| `cargo test` × 7 crate（protocol/features/model-provider-info/model-provider/otel/arg0/thread-store） | 全绿，422 例 |
| `cargo test -p wai-app-server-protocol --test schema_fixtures` | 2/2 |
| `python3 -m unittest test_app_server_turn` / `test_run` | 11/11、2/2 |
| `swift build` | Build complete |
| UA 端到端 | 真 helper `initialize` 握手实测，见 §12.2 |

**既有失败（均经证实非本次引入）**：

- `wai-core --lib` 4 例：`config_schema_matches_fixture`、2 例 MCP 插件策略、
  `realtime_prompt` 断言 Codex 身份串——正是既有记录的那 4 条。
- `wai-config --lib` 1 例：`windows_requirements_use_regular_toml_merge`。证据=它断言的
  `[windows] allowed_sandbox_implementations` 字段**在 HEAD 的生产代码里就不存在**，
  是剥离 Windows 支持后遗留的空测试。此前未暴露是因为 `--all-targets` 一直被
  web_search 那条编译错误挡住。

**config schema 夹具**（`config.schema.json`）**刻意未 regen**。它的 139 行 diff 是三方混合：
本次的（`external_migration` 键、`ModelProviderAwsAuthInfo` 与 `aws` 字段）、既有的
（`CODEX_HOME`→`WAI_HOME` 文案）、以及**用户工作区里尚未完成的 code-mode 改动**
（`computer_code_first`）。跑生成器会把第三类一并焊进 checked-in 夹具，这不是本刀该做的决定。
待 code-mode 落定后由用户统一 `just write-config-schema`。

### 12.5 战果

| | 数 |
|---|---|
| 删除文件 | 13（`aws-auth/` 4 + `amazon_bedrock/` 4 + `terminal-detection/` 3 + `install-context/` 2） |
| 被删文件行数 | **−3,227** |
| 触及文件 | 约 60（含拆线、测试摘除、Cargo 与 schema） |
| workspace member | 83 → **78**（本刀减 3；连同 §11 的两个，本轮累计减 5） |
| `Cargo.lock` | −596 行（AWS SDK 整条依赖树掉出） |

残留引用扫描（`bedrock|aws-auth|AwsAuthInfo|sigv4` / `terminal_detection|terminal_type|TerminalName`
/ `install_context`）**全部零命中**。

**本次完成内容**：D-1 的第 2~4 刀，三个 crate + Bedrock provider 链删除，UA 走 (b) 路径收敛。
**未 commit**，留待用户审查。**完成时间：2026-08-19。**

---

## 13. D-3 传输面收缩：remote_control + websocket + unix socket（2026-08-20）

**用户裁决**：选 (A) 全删——传输面只剩 stdio，不保留 `unix_socket`+`uds`。

### 13.1 先纠一条错

§10.5 与本轮开工前都宣称「D-3 能顺带摘掉两条 `openai-oss-forks/tungstenite` git patch，是唯一带
供应链收益的一刀」。**该说法不成立**：`tokio-tungstenite` 另有 `core`（Responses-over-WebSocket
的 LLM 线）、`exec-server`、`otel`、`wai-api`、`app-server`、`core/tests/common` 六处消费者，
patch 摘不掉。D-3 是一刀纯删代码，无供应链收益。

### 13.2 被删对象

| 块 | 是什么 |
|---|---|
| `transport/remote_control/`（14 文件） | ChatGPT 远程控制：从 chatgpt.com 配对并操控本机内核。WS 长连 3,281 行、客户端追踪 938、enroll 配对 865、分段协议 449 |
| `transport/{websocket,auth,unix_socket}.rs` | app-server 作为**守护进程监听**的两种入口（`ws://IP:PORT` / `unix://PATH`）。`auth.rs` 751 行是非 loopback WS 监听的 bearer/JWT 鉴权 |
| `uds/` crate | Unix domain socket 封装，唯一消费者是 `unix_socket.rs` |
| app-server processor + v2 协议 + state 访问层 | 7 个 `remoteControl/*` RPC、1 个通知、15 个 v2 类型、SQLite enrollment 读写 |

### 13.3 判据（四条，均为实测）

1. **岛只走 stdio**。`--listen` 默认 `stdio://`，Swift 侧从不传 `--listen` / `--remote-control`；
   `UnixSocket`/`WebSocket` 两支 acceptor 在岛的运行路径上永不执行。
2. **remote control 无条件启动但恒 disabled**。做 UA 端到端验证时握手后立刻收到的
   `{"method":"remoteControl/status/changed","params":{...,"status":"disabled"}}` 就是它；
   岛对 `remoteControl` 零引用，直接忽略。它连的是 `config.chatgpt_base_url`。
3. **7 个 RPC 全是 `#[experimental]`**，岛一个没调；`Feature::RemoteControl` 已是 `Stage::Removed`。
4. **手机线已明确否决这条路**。`docs/done/mobile-bridge-prd.md` 的 **D8（用户拍板）**：
   「§3 的方案 C 与 §1 中围绕 remote_control 的改造计划全部作废；内核零改动，手机不直连内核」。
   根因是 v1.4 实测——第二个客户端拿不到 turn 级事件与审批请求，remote_control 只换传输不改
   订阅语义。最终架构=内核 ←stdio→ 岛（唯一客户端）←出站 WS→ relay ←→ Android。

### 13.4 刀口收住的三处

- **保留 `state/migrations/0024_remote_control_enrollments.sql`**。只删 Rust 访问层
  （`state/src/runtime/remote_control.rs`，零外部消费者）。已落地的迁移不能撤——撤了老库
  对不上；留一张空表无害。
- **保留 `features/src/lib.rs` 的 `"remote_control" => continue`**。它是旧 config key 的忽略
  垫片，删了会让带该键的老 `config.toml` 报错。
- **保留 `prepare_user_shell_exec_command_with_path_prepend` 式的通用机制**不适用本刀；但
  `EXPERIMENTAL_CLIENT_METHOD_DEPENDENCY_TYPES` 收成空数组而非删除，它仍是 export 过滤链的一环。

### 13.5 连带改造

`AppServerTransport` 枚举与 `--listen`/`--ws-auth`/`--remote-control` 三个参数整体移除；
`run_main_with_transport_options` → `run_main_with_runtime_options`（少两个形参）；
`AppServerRuntimeOptions.remote_control_enabled` 移除；`app_server_tracing::request_span` 与
`MessageProcessor::process_request` 各少一个 `transport` 形参（span 的 `rpc.transport` 恒为
`"stdio"`）；`analytics_rpc_transport()` 删除，改直接给 `AppServerRpcTransport::Stdio`；
`ConnectionOrigin` 从四变体收成 `Stdio`/`InProcess`；stdio 的 client-name oneshot 通道
（只服务 remote control 的 enroll）连同 `stdio_initialize_client_name` 一并摘除。

`app-server-transport` 的依赖从 26 条收到 **9 条**（掉了 axum、jsonwebtoken、sha2、
constant_time_eq、tokio-tungstenite、wai-uds、wai-core、wai-login、wai-state 等）。

### 13.6 验证

| 项 | 结果 |
|---|---|
| `cargo check --workspace --all-targets` | **0 error** |
| 本次改动新增 warning | **0**（引入的 8 条已逐条清掉） |
| `cargo test` × 4 crate（protocol/features/transport/state） | 全绿，399 例 |
| `python3 -m unittest` ×2 / `swift build` | 11/11、2/2、Build complete |
| 端到端 `initialize` 握手 | 正常，UA 与 §12.2 一致 |

**残留扫描**（`remote_control|remotecontrol|wai_uds|AppServerTransport|websocket_acceptor|control_socket|WebsocketAuth`）
零命中（仅保留的 config-key 垫片除外）。

**一处观察到但非本次引入的行为**：stdin **立即 EOF** 时 `initialize` 响应可能丢失
（`ConnectionClosed` 抢在响应路由之前摘掉连接）。用改动前的出货 helper 做同样探针
**同样丢**，故为既有竞态。岛的真实用法是 stdin 全程保持打开，实测响应正常。

### 13.7 战果

| | 数 |
|---|---|
| 删除文件 | 25 |
| 被删文件行数 | **−14,552** |
| workspace member | 78 → **77** |
| `Cargo.lock` | −62 行 |
| schema 增量 | 8 文件（`RemoteControlStatusChangedNotification` 等 3 个生成物删除） |

**遗留待裁决**：`tools/mobile-bridge/probe-multiclient.mjs` 依赖 `--listen ws://` 起内核，
本刀后无法运行。它验证的 A1 问题已在 PRD v1.4 永久定论（第二客户端拿不到 turn 级事件），
同目录的 `fake-gateway.mjs` 不依赖传输、不受影响。
（2026-10-08 更新：`tools/mobile-bridge/` 已随移动端整体移除，此项不再待裁。）

**本次完成内容**：D-3 传输面全删，app-server 只剩 stdio 一种传输。**未 commit**，留待用户审查。
**完成时间：2026-08-20。**

---

## 14. analytics 移出删除清单（2026-08-20）

**用户裁决：不删。**「这是 evolve 做自进化输入的重要资产。」

§10.5 把 `analytics`（9,586 行）排在 D-1 的第 4 步，判据是「整条出站在
`client.rs:416` 撞 `!uses_codex_backend()`，一个事件都发不出去」。该判据**本身成立且已复核**，
但它只证明了「**当前出口**是死的」，没证明「**内容**没价值」——这是本轮清点里最该记住的一次判据误用。

实际情况：analytics 的 5,104 行生产代码是内核内部把会话事件归约成**结构化事实**的那一层
（`TurnTokenUsageFact`／`TurnResolvedConfigFact`／`TurnProfileFact`／`TurnCodexErrorFact`／
`HookRunFact`／skill 调用归一…），而 evolve 现在是在 Python 侧**从 rollout 文本反推**这些量——
恰好撞上 skysight PRD 的设计约束 **D6「禁止从散文反推」**。改造只需把 `client.rs:63-70` 消费
循环里那**一行** `send_track_events(...)` 换成本地 sink，49 个埋点调用点零改动。

后续设计与待决项另立文档：**`docs/analytics-evolve-telemetry.md`**（doing）。

### 修正数字

§10.5 与 §10.8 记的 analytics 解绑成本「120 引用点」偏大。实测：**49 个真实 `track_*` 调用点**
（app-server 23 · core 19 · core-plugins 2 · core-skills 1）+ 37 个引用 `wai_analytics` 类型的文件。
差额来自把 `track_delta`（`core/src/turn_diff_tracker.rs`）、`track_current_turn_event`
（`app-server/src/thread_state.rs`）、`track_singleton_source`（`config/src/requirements_layers/hooks.rs`）
等**同名但无关**的方法算了进去。

### 连带影响：D-1 剩余项的性质变了

本轮调研发现，D-1 剩下的四项**没有一个是「删休眠 crate」**，都是「活 crate 长了个休眠半边」：

| 候选 | 休眠半边 | 活的半边（不能碰） |
|---|---:|---|
| `network-proxy` 11,119 | MITM 代理运行时 ≈6,400（http_proxy/proxy/mitm/mitm_hook/socks5/certs/upstream） | 网络权限模型 ≈4,700——`NetworkPolicyDecision`／`NetworkDomainPermission`／`NetworkMode`／`ConfigState` 被 **protocol · config · sandboxing · core** 四个基础 crate 消费，`sandboxing` 是明令保留项 |
| `connectors` 1,461 | 云目录取数 ≈997（`lib.rs`／`directory_cache.rs`／`accessible.rs`） | `filter` 227 + `merge` 206 + `metadata` 31 **服务 plugin 系统**——`connectors_local.rs` 头注即写明「纯本地的合并逻辑(plugin apps 仍依赖)原样保留」 |
| `agent-identity` 737 | 全部 | 但它是 `login` 的 `ApiAuthMode::AgentIdentity` 枚举变体，删它要动 auth 状态机，而那台状态机同时服务活着的 API-key 与 MCP OAuth |
| `analytics` 9,586 | 出口 | **内容全部有价值**（本节） |

**结论**：D-1 的「机械删除」阶段到 §13 为止已经结束。剩余项要么是**拆 crate**（network-proxy、
connectors），要么是**改造而非删除**（analytics），性质与前四刀不同，不应继续按 §10.8 的
「解绑成本排序」推进——那个排序假设的是整删。后续每项都需要单独立项。

**本次完成内容**：把 analytics 移出删除清单并记录理由；修正其解绑成本数字；
重估 D-1 剩余四项的性质。零代码改动。**完成时间：2026-08-20。**

---

## 15. D-4 第 1 刀：IDE 客户端 RPC 面（2026-08-20）

**用户裁决**：开。范围经动手前调研收缩过一次（见 §15.2）。

### 15.1 被删对象

「把 app-server 当成一个可远程操作宿主机的后端」的四组 RPC——客户端要求内核代它
**摸文件系统 / 起长驻进程 / 在 turn 之外跑命令 / 按文件名模糊搜索**。这正是 VS Code 扩展
需要的能力集（`SessionSource` 默认变体是 `VSCode` 是同一件事的旁证）。

| 族 | 方法 | 生产代码 |
|---|---|---:|
| `fs/*` | readFile · writeFile · createDirectory · getMetadata · readDirectory · remove · copy · watch · unwatch（+`fs/changed`） | 587 |
| `process/*` | spawn · writeStdin · kill · resizePty（+`outputDelta`/`exited`） | 723 |
| `command/exec/*` | exec · write · terminate · resize（+`outputDelta`） | 1,162 |
| `fuzzyFileSearch/*` | sessionStart · sessionUpdate · sessionStop（+2 通知、+1 遗留 `FuzzyFileSearch`） | 390 |

### 15.2 调研把范围收窄了三处（都是差点误删）

1. **`marketplace/*` 踢出本刀**。原计划含它。实测 `plugins.rs` 里 marketplace 出现 **162 次**，
   且 `plugin/installed` 的响应结构直接带 `marketplaces` / `marketplace_load_errors` 字段——
   **岛正在调 `plugin/installed`**。marketplace 是插件数据模型本身，那 3 个 RPC 只是其写入 API。
2. **`file-search/` crate 保留**。它另有活消费者 `rollout/src/list.rs`（会话列表）。
   可摘的只有 RPC 包装层（`search.rs` + `fuzzy_file_search.rs`）。
3. **`file-watcher/` crate 保留**。`skills_watcher.rs` 直接用底层 `wai_file_watcher::FileWatcher`
   做 skills 热重载；而 `FsWatchManager`（`fs_watch.rs`）只被 `fs_processor` 用、零内部复用。
   边界干净：删 RPC 包装层，留 crate。

### 15.3 判据

- **岛零调用**：30 个方法一个都不在岛的 14 个 request 里；5 个通知的引用全在删除集内，无外部订阅者。
- **内核内部零消费**：`command_exec` / `fs_processor` / `search` 只被协议定义与 dispatch 引用。
  `process_exec` 看似撞上 `core/src/exec.rs`，实为**同名无关**——那是内核自己的
  `process_exec_tool_call` 工具执行路径。（本轮第三次踩到同名陷阱，前两次是 `track_delta`
  与 `process/*`↔`process_exec_tool_call`。）
- **不带走共享设施**：这四族是 `wai_core::exec::{ExecExpiration, IO_DRAIN_TIMEOUT_MS}`、
  `wai_sandboxing`、`wai_utils_pty`、`wai_exec_server::EnvironmentManager` 的**消费者**。
  逐个反查其它消费者：`ExecExpiration` 12 文件 · `ProcessHandle` 6 · `SpawnedProcess` 5 ·
  `StartedNetworkProxy` 5 · `IO_DRAIN_TIMEOUT_MS` 2 · `ExecExpirationOutcome` 1，删这四族不孤立任何一个。
- **与模型能力零关系**：模型读写文件走 `core/src/tools/handlers/{apply_patch, shell, …}`，
  在 turn 内、受沙箱与审批门控，是另一条路。

### 15.4 一条撤回的论证

开工前我曾用「D-3 已删远程/多客户端传输面 ⟹ 内核不可能在别处 ⟹ `fs/*` 无未来用途」来论证。
**该推论无效，已撤回**：stdio 不等于同机，`ssh host wai-app-server` / `docker exec -i` 都是把
stdio 接到别处的内核，且恰恰不需要监听。D-3 删的是内核**当服务端**的能力，与「内核在别处」正交。

正确的证据是另外两条：① 岛已在跨进程传主机绝对路径（实测 helper 命令行带
`model_instructions_file="~/.wai/evolve/instructions-merged.md"` 与
`mcp_servers.waisland.url="http://127.0.0.1:8731/mcp"`）——**共享文件系统与共享 loopback
已是既成架构假设**，且这两条断了 `fs/*` 也补不上；② Waisland 的产品前提就是操作本机
（computer-use 走本机 AX 与 CGEvent）。

### 15.5 连带改造

`protocol/mappers.rs` 整个文件（24 行，唯一内容是 `command/exec` 的 v1→v2 映射）与
`v1::ExecOneOffCommandParams` 一并删除；`ClientRequestSerializationScope` 摘掉
`CommandExecProcess`/`Process`/`FuzzyFileSearchSession`/`FsWatch` 四个变体，
`RequestSerializationQueueKey::from_scope()` 的 `connection_id` 形参随之失效并移除
（所有连接域变体已无）；`OutgoingMessageSender::send_server_notification_to_connection_and_wait`
（唯一消费者是被删的 processor）与其测试一并摘除；`app-server` 依赖去掉 `wai-file-search`
（零引用）、`wai-utils-pty` 从 `[dependencies]` 移入 `[dev-dependencies]`（仅测试引用）。

### 15.6 验证

| 项 | 结果 |
|---|---|
| `cargo check --workspace --all-targets` | **0 error** |
| 本次改动新增 warning | **0**（引入的 11 条已逐条清掉） |
| `cargo test -p wai-app-server --lib` | 174/174 |
| `cargo test -p wai-app-server-protocol` | 195 + 2 + schema_fixtures 2/2 |
| `python3 -m unittest` ×2 / `swift build` | 11/11、2/2、Build complete |
| 端到端 `initialize` 握手 | 正常，UA 与 §12.2 一致 |

**踩到两处测试期望**：`export.rs` 的 `generate_json_filters_experimental_fields_and_methods`
硬编码了「必须存在」的方法清单，含 `fuzzyFileSearch` 与两条 sessionUpdated/Completed 通知，
需同步摘除。**另**：`cargo test -p wai-app-server --lib` 会栈溢出 SIGABRT，须
`RUST_MIN_STACK=33554432`——与 `wai-core` 同一条既有约束，此前只记在 core 名下。

### 15.7 战果

| | 数 |
|---|---|
| 删除文件 | 15 |
| 被删文件行数 | **−7,502** |
| 协议方法 | 177 → **150**（第二轮开工时 189） |
| processor 文件 | 26 → **22** |

残留扫描（`CommandExec|FsWatch|FsRead|FsWrite|FsCopy|FsRemove|FsGetMetadata|FsCreateDirectory|
FsUnwatch|FsChanged|ProcessSpawn|ProcessKill|ProcessWriteStdin|ProcessResizePty|FuzzyFileSearch|
fs_processor|fs_watch|command_exec|process_exec_processor|fuzzy_file_search`）**零命中**。

**本次完成内容**：删除 IDE 客户端 RPC 面四族共 15 文件 / −7,502 行。**未 commit**，留待用户审查。
**完成时间：2026-08-20。**

---

## 16. 第二轮收尾（2026-08-20）

> **本节覆盖 §0**。§0 写的「清理已收尾、批次 D（P3）经评估后不推进」是**第一轮**的结论，
> 已被 §11–§15 推翻——批次 D 实际执行了四刀。append-only 不改旧文，故在此声明以本节为准。

### 16.1 四刀战果

| commit | 内容 | 文件 | 行数(含 schema 生成物) |
|---|---|---:|---:|
| `656554f` | D-1 外部 agent 迁移链（Claude Code 配置/会话导入） | 27 | +1,083 −12,142 |
| `b044273` | D-1 aws-auth+Bedrock / terminal-detection / install-context | 27 | +252 −4,906 |
| `c611326` | D-3 传输面（remote_control + websocket + unix socket + uds） | 75 | +106 −15,341 |
| `8049251` | D-4 IDE 客户端 RPC 面（fs/process/command.exec/fuzzyFileSearch） | 30 | +871 −14,476 |

**净减约 44,553 行**（其中 schema 生成物占大头，纯 Rust/Cargo 净减约 35,400 行）。

| 指标 | 第二轮开工 | 收尾 |
|---|---:|---:|
| workspace member | 83 | **77** |
| 协议方法 | 189 | **150** |
| app-server processor 文件 | 28 | **22** |

### 16.2 三条方法论教训（比行数更值钱）

1. **判据必须落到机制，不能停在「出口是死的」。** analytics 被排进删除清单，理由是整条出站
   撞 `!uses_codex_backend()`。该判据成立，但它只证明**出口**死、没证明**内容**没价值——
   那 5,104 行是内核第一手的结构化归约，恰是 evolve 缺的输入。见 §14 与
   `docs/done/analytics-evolve-telemetry.md`。
2. **同名陷阱在本轮出现四次**，每次都会把解绑成本估高或误判耦合：
   `track_delta`（turn diff tracker）≠ analytics；`process/*` RPC ≠ `core` 的
   `process_exec_tool_call`；`track_singleton_source`（config hooks）≠ analytics；
   `rmcp::transport::auth` ≠ app-server 的 WS 监听鉴权。**量解绑成本必须按符号，不能按词搜。**
3. **删除的必要条件是「谁在用」，不是「还有没有可能用」。** 我曾用「D-3 删了传输面 ⟹ 内核
   不可能在别处 ⟹ `fs/*` 无未来用途」论证，该推论无效（stdio 不等于同机，ssh/docker
   包一层即远程且不需要监听），已在 §15.4 撤回。

### 16.3 明确不再按本文档推进的部分

§10.8 的「按解绑成本排序」假设的是**整删**。§14 已查明 D-1 剩余四项没有一个是休眠 crate，
都是「活 crate 长了个休眠半边」；D-2 四项（Guardian / Multi-agent / Realtime / Review，
合计约 12,050 行）实测扇出 38–68 文件、399–752 引用点，全在 `core` 骨架里。**这些都需要
单独立项，不适合继续挂在本清单下。** 后续若开工，按项目惯例把本文档移出 `docs/done/`
并重标 doing。

**本次完成内容**：第二轮四刀全部交付并提交，声明覆盖 §0 的陈旧状态，记录三条方法论教训，
划清后续需单独立项的边界。**完成时间：2026-08-20。**

## 17. 归档记录

**2026-08-25 归档**：批次 A–C 与第二轮四刀（§16.1）均已提交，批次 D 剩余项按 §16.3 需另行立项，
本文档不再有待办项，移入 `docs/done/`。§15 结尾「未 commit，留待用户审查」一句在 `8049251`
落地后即失效，以 §16.1 的 commit 表为准。**完成时间：2026-08-25。**

---

## 18. 第三轮：远程执行环境（2026-08-31）

### 18.1 勘察：五个候选

裁剪线归档后重新扫描内核，按终态摘要的三条判据定位候选。

| # | 候选 | 规模 | 门控 | 判定 |
|---|---|---:|---|---|
| ① | D-3 遗留的三个 WebSocket 集成测试文件 | 1,397 行 / 15 测试 | — | **已实证坏**，待修 |
| ② | Responses-over-WebSocket（LLM 线） | ~4,800 行 | `provider.supports_websockets` | 门控可实证为假 |
| ③ | **远程执行环境（Codex 云端沙箱）** | ~5,100 行 | `WAI_EXEC_SERVER_URL` / `environments.toml` | **本轮执行** |
| ④ | 21 个 `Stage::Removed` 特性开关 | ~300 行 | — | 生产侧门控点全为 0 |
| ⑤ | otel 导出器半边 | 3,730 行 + 421 crate 依赖树 | `[otel] exporter` | 事件 API 是活管路 |

①的证据是跑出来的，不是推断：

```
test suite::v2::connection_handling_websocket::websocket_transport_routes_per_connection_handshake_and_responses ... FAILED
[websocket app-server stderr] error: unexpected argument '--listen' found
```

`c611326` 删掉了 `--listen`，但三个文件还挂在 `mod.rs` 上，15 个测试全部经
`spawn_websocket_server()` 起进程。其中 `connection_handling_websocket_unix.rs` 名字有误导：
它测的是 SIGINT/SIGTERM/SIGHUP 优雅退出，是 app-server 信号处理**唯一**的覆盖，应改造成走
stdio 而不是删掉。

②的门控实证：全仓只有内置 OpenAI provider 置 `supports_websockets: true`，且它同时带
`requires_openai_auth: true`；用户 config 的 provider 是 `requires_openai_auth = false`
且无该键。协议头写死 `responses_websockets=2026-02-06`，是 OpenAI 私有 beta。

### 18.2 本刀范围：产品定位裁决

用户裁决：Waisland 定位 private mac，**不允许也不需要远程环境**。

远程执行环境让 agent 的 shell/文件操作跑在另一台机器上，入口两个：`WAI_EXEC_SERVER_URL`
环境变量，或 `~/.wai/environments.toml`。两个都不存在，恒走 local。

**删**：`remote.rs` / `remote_file_system.rs` / `remote_process.rs` / `relay.rs` /
`relay_proto.rs` / `proto/`（relay protobuf）/ `client_transport.rs` / `environment_provider.rs` /
`environment_toml.rs` / `server/`（axum 监听端）/ `ExecServerClient`（远程 WS+stdio 客户端）/
`connection.rs`（JSON-RPC 传输）/ `environment/add` RPC 与 v2 类型 / Docker 化远程测试夹具。

**留**：`protocol.rs` 的类型与 `rpc.rs` 的 JSON-RPC 错误构造器（本机沙箱 FS helper 共用）、
`ReqwestHttpClient` + `HttpClient` trait（streamable-HTTP MCP 的活传输）、`LocalProcess` /
`LocalFileSystem` / `fs_helper` / `fs_sandbox` / `sandboxed_file_system` / `environment_path`。

### 18.3 一条判断错误与更正

动手前给出的边界是「`rpc.rs` / `connection.rs` 必须留，本机沙箱 FS helper 走的是同一套
RPC over stdio」。**前半对、后半错。**

实际读 `fs_helper_main.rs`：helper 从 stdin 读一次完整 JSON、写一次 JSON 到 stdout 就退出，
根本不建 `JsonRpcConnection`。共用的只有 `protocol` 的类型和 `rpc` 的四个错误构造器
（`internal_error` / `invalid_request` / `invalid_params` / `not_found`）。

所以 `connection.rs`（835 行）整删，`rpc.rs`（644 行）收成 4 个错误构造器 + 两个消息类型。
**教训：模块名相同不等于运行时共用同一条链，判据要落到实际调用而不是 import 图。**

### 18.4 连带收缩（删远程后才暴露的死重）

编译器逐层逼出来的，不是主动扩大范围：

- **`LocalProcess` 的通知旁路**：它给每个进程 spawn 一个 drain 任务，把 `exec/outputDelta`、
  `exec/exited`、`exec/closed` 三种通知序列化后丢进一个接收端已被丢弃的 channel。这条旁路
  只服务远程 server 的转发，本机的数据路径走 `ExecProcessEventLog`。删掉后每个进程少一个
  spawn 和每块输出少一次序列化。
- **`UnifiedExecProcess::ExecServer` 变体**与 `from_exec_server_started` / 输出转发任务。
- **`ExecServerEnvConfig`**（发给远程 server 的 env 策略）及其在 `ExecRequest` /
  `UnifiedExecToolRequest` 上的整条穿线。
- **7 处 `is_remote()` 判分支**全部塌成本机分支；`shell_mode_for_environment` 退化成恒等
  函数后删除。
- **`EnvironmentManager`** 从 HashMap 注册表收成单个 `Option<Arc<Environment>>`；
  `from_env` / `from_codex_home` / `create_for_tests(url)` 三个构造器合并成 `local(paths)`。
- **MCP 环境解析**：`ensure_remote_stdio_cwd` 不可达（非 `local` 的 id 永远解析不到环境），
  `resolve_server_environment` 收成先判 `is_local_environment` 再查注册表。

### 18.5 未纳入本刀的下游死重

`ToolEnvironmentMode::Multiple` 由 `from_count(turn_environments.len())` 产生，现在恒不可达，
`include_environment_id` 因此恒为 false——模型看到的工具 schema 与改动前**逐字节相同**，
`models-manager/prompt.md` 无需同步。这条 37 处、15 文件的穿线是行为等价的死重，与远程环境
删除本身是两件事，留待单独处理。

### 18.6 验证

- `cargo check --workspace --all-targets`：0 error，**零新增 warning**（残留 5 条逐条比对
  `git show HEAD` 确认在改动前即存在：`profile_has_managed_filesystem_restrictions`、
  两处 `shell_type` 字段、`exec_tests.rs` 与 `apply_patch_tests.rs` 的未用 import、
  analytics 两个测试夹具函数）。
- 单元测试全绿：`wai-core` 1833/0、`wai-exec-server` 29/0、`wai-app-server` 173/0、
  `wai-app-server-protocol` 187/0、`wai-config` 173/0、`wai-rmcp-client` 52/0、`wai-mcp` 70/0。
- `swift build --product Waisland` 通过；Swift 侧对 `environment/add`、`execServerUrl`
  零引用（岛从未调过）。
- 协议 schema 夹具重跑后无变化——`environment/add` 是 `#[experimental]`，本就不进导出面。
- **集成测试用 HEAD worktree 取基线对照**，不靠推断：`cargo test -p wai-core --test all`
  在 `41b52f5` 上就是 **84 红**，改动后 82 红；失败名字集差出来的 2 个「新增」单跑全过，
  4 个基线失败在本次消失，属并发抖动。改动最重的 `suite::unified_exec` 模块单独跑：
  基线 7 红，改动后 6 红且是基线失败集的**真子集**。零回归。
- 残留扫描：`WAI_EXEC_SERVER_URL` / `environments.toml` / `environment/add` /
  `REMOTE_ENVIRONMENT_ID` / `ExecServerClient` 在 `ref/`（上游参考副本）之外零命中。

**规模**：97 文件，+472 −18,799（commit `adc01f8`）。`exec-server` 19,234 → 4,754 行；协议方法 131 → 130；
`exec-server` 依赖 27 → 18（掉 axum / prost / tokio-tungstenite / arc-swap / toml / uuid /
tokio-util / wai-api / wai-utils-rustls-provider），dev-dep 9 → 3。

**完成时间：2026-08-31。**

---

## 19. 第三轮续：清掉守护进程模式的传输测试（2026-08-31）

### 19.1 三个文件不是同一件事

它们共用同一个 WebSocket 夹具，所以一直被当成一批，但主题分三组：

**A 组（7 个，`connection_handling_websocket.rs`）——真·传输面**：多连接握手与按连接路由、
同端口的 HTTP 健康检查、Origin 拦截（防网页打本机端口）、capability token 鉴权、HMAC 签名的
短时效 bearer、过短签名密钥的配置拒绝、无鉴权绑非 loopback 时拒绝启动。被测实现是
`app-server-transport` 的 `websocket.rs` + `auth.rs`，已随 D-3 删除。

**B 组（3 个）**：`websocket_disconnect_keeps_last_subscribed_thread_loaded_until_idle_timeout`
（断开后线程不卸载、新客户端仍能在 `thread/loaded/list` 看到）与两个
`thread_name_updated_broadcasts_*`（`thread/name/updated` 广播给两个并发客户端）。内核这些
行为还在，但**让它们可观测的拓扑没了**——stdio 下一个进程只有一个客户端，「断开」等于
stdin EOF 等于进程退出，也凑不出两个并发客户端。

**C 组（5 个，`connection_handling_websocket_unix.rs`）——信号处理，活的**。文件名有误导，
它一个 unix socket 都没测。

### 19.2 C 组为什么留：它测的路径岛每天在走

被测代码是 app-server 的 `shutdown_signal()` + `ShutdownState`：SIGINT/SIGTERM 标
`Forceable`（第二次置 `forced` 强退），SIGHUP 标 `GracefulOnly`（发多少次都只等不强退）。
收到信号时若有 assistant turn 在跑，先排空再退。

**不是理论路径**：Foundation 的 `Process.terminate()` 发的就是 SIGTERM，岛有两条调用链
不做「是否在跑」的检查——退出 app 时的 `shutdownAllSessions()`，和用户点会话 chip 上的 ×。
所以「关 app 时某个后台会话正在出字」是真实用户路径。WebSocket 在这五个测试里只是夹具：
需要一条连接握住进程、并观察客户端侧被断开。

### 19.3 本次改动

删 A 组 7 个 + B 组 3 个；C 组 5 个连同它们需要的夹具搬进新的 `graceful_shutdown.rs`，
文件自包含。原文件名 `connection_handling_websocket_unix` 指向一个已不存在的兄弟文件，
新名字按被测主题取，改造成 stdio 后不用再改；测试函数名同步从 `websocket_transport_*`
（描述夹具）改成描述断言本身（`ctrl_c_waits_for_running_turn_before_exit` 等）。

搬运时顺手把 C 组用不到的间接层拍平：`spawn_websocket_server_with_args` 的额外参数、
`connect_websocket_with_bearer` 的 bearer/origin 分支、`read_jsonrpc_message` 的通用分发，
都按单一用途收成直路。

**规模**：4 文件 +229 −1,086。验证：`cargo check -p wai-app-server --all-targets` 0 error
零新增 warning；`--lib` 173/0；`--test all -- --list` 确认 5 个信号测试在新模块下可发现；
残留扫描对两个已删文件零命中。

**注意**：这 5 个测试**目前仍是红的**——它们还在用 D-3 删掉的 `--listen` 起进程。也就是说
信号处理路径当下实际覆盖为零，这是下一步 stdio 改造要还的债，不是本次引入的。

**完成时间：2026-08-31。**

---

## 20. 第三轮收尾：守护进程模式的信号排空测试（2026-09-01）

§19 留下的 5 个信号测试（SIGINT/SIGTERM 各两例、SIGHUP 一例）测的是「收到信号时若有 turn
在跑，先排空再退」。查清后判定**对岛启动的内核零覆盖**，随本节删除。

判据是代码里的一个常量：stdio 模式下 `graceful_signal_restart_enabled` 恒为 `false`
（D-3 之前的条件就是 `!single_client_mode`），那两个 `tokio::select!` 分支的前置条件不成立，
`shutdown_signal()` 从来不会被调用——tokio 是首次 poll 才注册处理器的，**三个信号一个处理器
都没装**，全部走内核默认处置。何况岛只发 SIGTERM，SIGINT 与 SIGHUP 根本不会到达（helper 是
GUI app 的管道子进程，没有控制终端也不在任何前台进程组）。

也就是说：那套排空只服务已随 D-3 删除的守护进程模式，**不是「测试用 WebSocket 当夹具」，而是
守护进程模式本身是该行为存在的前提**。

真正管用的退出路径是关 stdin 写端，已由岛侧的 `SessionShutdownTests` 覆盖，量化数据见
`docs/island-process-reaping.md`。

**规模**：删 `graceful_shutdown.rs`（5 测试 + 夹具）与 `mod.rs` 注册；app-server 的 dev-dep
掉 `hmac` / `sha2` / `reqwest` / `tokio-tungstenite` 四个。`tokio-tungstenite` 全仓消费者
6 → 4，剩下的都在 Responses-over-WebSocket 那条线上（第三轮候选②）。

验证：`cargo check -p wai-app-server --all-targets` 0 error 零新增 warning；残留扫描零命中。

**完成时间：2026-09-01。**

---

## 21. 第三轮：21 个 `Stage::Removed` 特性开关（2026-09-01）

### 21.1 它们是什么

`Feature` 枚举里挂着 21 个 `Stage::Removed` 变体：`undo`、`js_repl`、`js_repl_tools_only`、
`search_tool`、`codex_git_commit`、`sqlite`、`apply_patch_freeform`、`use_linux_sandbox_bwrap`、
`request_rule`、`remote_models`、`tool_search`、`unavailable_dummy_tools`、`plugin_hooks`、
`skill_env_var_dependency_prompt`、`steer`、`collaboration_modes`、`image_detail_original`、
`tui_app_server`、`workspace_owner_usage_nudge`、`responses_websockets`、`responses_websockets_v2`。

上游的定义是「flag 已无用，为兼容旧 config 保留」。逐个数过生产侧门控点：**21 个全是 0**，
所有引用都是测试在开关一个没人读的位（例如 `otel.rs` 里 12 处 `.disable(GhostCommit)`、
`sqlite_state.rs` 里 8 处 `.enable(Sqlite)`）。其中 `responses_websockets*` 两个与候选②同名但
无关——WS 线由 provider 的 `supports_websockets` 门控，不读这两个 flag。

### 21.2 兼容边界：老 config 里的键怎么办

动手前查清了「删了会报错」是否成立：`FeaturesToml.entries` 是 `#[serde(flatten)]` 的
`BTreeMap<String, bool>`，**没有** `deny_unknown_fields`；未知键只会走到 `apply_map` 的
`None => warn!`。`config.schema.json` 里的 `additionalProperties: false` 是由 `FEATURES` 表生成的
夹具，加载时不校验。所以 D-3 当时那句「删了带该键的老 config.toml 会报错」保守了——真实行为
是一条告警。

为了让老 config 连告警都不出，把原来散在 `apply_map` 里的 10 个 `"x" => continue` 收成一张
`REMOVED_FEATURE_KEYS` 表（21 个键 + D-3 留下的 `remote_control`），一条 guard 臂查表。
新增测试 `removed_feature_keys_are_ignored_silently`：全表灌入后 features 等于默认、零
legacy usage、`feature_for_key` 对每个键返回 `None`。

### 21.3 连带

- `Stage::Removed` 变体本身随之删除（三个 menu 匹配臂、`emit_metrics` 的跳过、tests 里的
  `Stable | Removed`），协议侧 `ExperimentalFeatureStage::Removed` 同删，schema 夹具重生。
- `config.schema.json` −126 行（21 键 × 2 节 × 3 行），协议 schema −22 行。
- 27 个测试文件里的无效开关调用清掉。教训：按行删 `.enable(X)` 会把链式调用后面的
  `.expect(...)` 留成孤儿挂到 `ManagedFeatures` 上，且闭包空掉后要连 `.with_config(...)` 一起摘；
  这类清理必须以**语句**为单位而不是行。
- 顺手：`core/src/config/config_tests.rs` 里原本断言 `apply_patch_freeform=false` 的测试改成
  「下线键仍可加载、默认值不受影响」；`unified_exec.rs` 测试模块与 `mod_tests.rs` 各一处
  §18 遗留的未用绑定一并清掉；`Cargo.lock` 补上 §20 删 dev-dep 时漏带的 4 行。

### 21.4 验证

- `cargo check --workspace --all-targets` 0 error 零新增 warning。
- 单测全绿：`wai-features` 38/0、`wai-core --lib` 1832/1（唯一失败
  `unified_exec_pause_blocks_yield_timeout` 单跑通过，时序抖动）、`wai-app-server --lib` 173/0、
  `wai-app-server-protocol` 187/0、`wai-config` 173/0、`wai-memories-write` 27/0。
- core 集成测试动过的七个模块（sqlite_state / exec_policy / agent_jobs / prompt_caching /
  agent_websocket / compact / otel）：116 过 6 红，6 个名字全在 §18.6 基线失败集里，零新增。
- app-server 集成测试动过的三个模块（experimental_feature_list / plan_item / turn_start_zsh_fork）：
  14 过 1 红。红的是 `experimental_feature_list_marks_apps_and_plugins_disabled_by_workspace_policy`，
  它依赖 ChatGPT 登录 + backend-api 工作区策略；用 HEAD worktree 单跑同一条，**干净 HEAD 上同样红**
  （同一断言），属既有失败，同类根因是 login 的 OAuth 机器早已删除。
- 最后一次全量 warning 扫描逼出三条：`control_tests` 一个多余的 `mut`（删 `.enable(Sqlite)` 后
  不再需要）、`mod_tests` 里 §18 删远程测试后只剩定义的 `TestSpawnLifecycle`，两者随本刀清掉；
  `config_tests` 的 `derive_legacy_sandbox_policy_for_test` 在 `602e0eb^`/HEAD/工作树三个版本里
  都只剩定义，早于本轮，不动。

**规模**：27 文件，+77 −682。**完成时间：2026-09-01。**

## 22. 第三轮续：otel 导出器半边（2026-09-15）

### 22.1 删了什么

- `wai/otel` crate（32 文件，−6,445 行）：事件 API、`MetricsClient`、OTLP 导出、W3C 链路追踪传播。在岛上从未建过
  导出器（用户 config 无 `[otel]` 段），只有事件行顺带进 `logs_2.sqlite`。
- SessionTelemetry 管线：13 个 crate 的构造参数、字段与调用；约 125 处埋点里，工具调用、沙箱结果、skill 目录预算、
  记忆抽取四类先迁成 kernel-facts 事实（见 `docs/analytics-evolve-telemetry.md` 过程日志第 7 节），其余直接删。
- `core/src/otel_init.rs`、`core/src/config/otel.rs`、`[otel]` 配置段与 `config.schema.json` 定义（−190 行）、
  `runtime_metrics` 特性开关（进 `REMOVED_FEATURE_KEYS`）、项目级配置黑名单里的 `otel` 键。
- app-server：otel provider 构建、日志 / 追踪两层、请求 span 的远端父级挂接与环境 traceparent、只服务指标开关的
  `default_analytics_enabled` 启动参数；wai-client 出站请求的 `traceparent` 头注入。
- 存储与周边：rollout 压缩、sqlite 回填、状态库、MCP 连接、插件同步、goal 扩展、memories 扩展的指标埋点。
- 依赖：opentelemetry、opentelemetry-appender-tracing、opentelemetry-otlp、opentelemetry-semantic-conventions、
  opentelemetry_sdk、tracing-opentelemetry；`Cargo.lock` −219 行。

### 22.2 留下的

- 协议层 `trace` 字段（JSON-RPC 请求、`Submission`）、`W3cTraceContext`、`ThreadStartParams.serviceName`：可接收不消费。
  删字段要改协议 schema，岛与手机端本来都不发。
- `state` 的 `DbTelemetry` 空钩子、network-proxy 审计事件的 `wai_otel.network_proxy` target 名、span 上的 `otel.name` /
  `otel.kind` 字段：都是字符串，不依赖 crate。
- `ToolOutput::log_preview` 与 `core/src/tools/context.rs` 的 `telemetry_preview`：原本服务 otel 工具结果事件，现只剩测试调用；
  约 30 个实现，其中三处在并发会话正在改的 computer 工具文件里，未动。

### 22.3 验证

- `cargo check --workspace --all-targets` 0 error，warning 与 HEAD 基线同为 16 条。
- 单测：17 个 crate 1,288 过，wai-login 2 红（HEAD 同样红）；`wai-core --lib` 1,829 过 2 红，两例单跑通过（黑名单测试随
  `otel` 键下线修正；`unified_exec_pause_blocks_yield_timeout` 时序抖动，§21.4 已记）；Swift 302 过。
- 集成（强制重编的干净 HEAD 基线）：`wai-app-server` 失败名字集 42 = 42，HEAD 多出的 4 个通过项正是删掉的 4 个 otel 测试；
  `wai-core --test all` 改动过的 9 个模块 92 过 2 红（skills 预算测试读到本机真实 skill 目录、上下文窗口按 slug 回退），
  两例在 HEAD 上同样红。
- 离屏探针：release helper 接假网关跑一轮带两条 shell 调用的会话，新事实与回合事实全部落盘。
- 包：helper 142.7MB → 139.7MB，二进制里 `opentelemetry` 字符串 41 → 0。

### 22.4 教训：共用 target 的 HEAD 基线会串味

第一次对照时 HEAD worktree 与主树共用 `CARGO_TARGET_DIR`（为避开 aws-lc-sys 冷编失败）。路径包的产物名按工作区相对路径
哈希，两棵树同名 crate 写同一文件；cargo 按 mtime 判新鲜，HEAD 的旧源码直接复用了主树刚编好的产物。编 `wai-core --test all`
时 HEAD 的 `memory_usage.rs` 链到了已删 `usage` 模块的 memories-read，报错才暴露；此前那次没报错的 app-server「基线」
其实大半是新代码（通过 / 失败数与新代码几乎一致）。改为先 touch worktree 全部源文件强制重编再跑，跑完 touch 主树，
避免主树与并发会话反过来复用 HEAD 产物。另：app-server 全量套件默认栈会在 `conversation_summary` 用例栈溢出，
整个二进制中止，需 `RUST_MIN_STACK=33554432`。

**规模**：193 文件，+686 −14,539（含 otel crate −6,445），workspace member 77 → 76。**完成时间：2026-09-15。**

## 23. 第三轮续：工具输出预览（2026-09-15）

§22.2 留下的 `ToolOutput::log_preview` 与 `telemetry_preview` 经确认删除。它们给 otel 的工具结果事件截取输出摘要
（2KiB / 64 行），otel 删除后只剩测试在调。

- 删 trait 方法与 28 处实现，覆盖 `wai-tools`、`wai-core`（context、registry、多代理 v1/v2、计划、send_image、
  view_image、computer）、`ext/web-search`、`ext/image-generation`。computer 工具的三处实现在并发会话正在改的文件里，
  只摘这三个方法，其余改动不在本刀。
- 删两份截断函数与常量（`wai-tools` 私有一份、`core/src/tools/mod.rs` 一份）及 3 个截断测试；原先断言预览的测试改名为
  只验内容项转文本。`wai-tools` 的 `wai-utils-string` 依赖随之移除。

**验证**：`cargo check --workspace --all-targets` 0 error，warning 与 HEAD 基线同为 16 条；`wai-tools`、
`wai-web-search-extension`、`wai-image-generation-extension` 单测全过，`wai-core --lib` 的 tools 模块 422 项全过。

**规模**：21 文件，+1 −254（`Cargo.lock` 另 −2）。**完成时间：2026-09-15。**

## 24. 方向翻转:主会话 + 侧聊提案对清单的影响(2026-10-22)

提案见 `.agents/notes/proposed/architecture/2026-10-22-main-session-and-sidechats.md` §9。本节只记它改变了什么,
候选对象的判据状态仍以该节表格为准;执行时每刀一篇 `simplification` 笔记。

- **D-2 Multi-agent 从删候选翻成依赖**:子智能体终态自动回执(`multi_agent_v2`)是后台工作汇报进主会话的机制。
  只剩 `agent_jobs`(CSV 扇出)两件可删,且应删——与提案里的定时 job 同名易混。
- **`ext/goal` 翻成依赖**:目标面直接吃 `thread/goal/*`,不动。
- **D-2 Realtime 条目已过时**:`core` / `app-server` / `protocol` 下 `Realtime` 仅剩 1 个测试夹具引用,该子系统已不存在,
  §10.5 / §16.3 的 2,132 行不再成立。
- **仍是候选、方向不变**:Review(含 `codex_delegate` 与 Guardian 一起走)、`core-plugins` 市场(21.7k,`plugins` 关、
  用户 config 无 plugins)、connectors/apps 链、`rollout-trace`、`collaboration-mode-templates`、`ToolEnvironmentMode::Multiple`
  穿线(§18.5)。
- **`login` 只能收窄**:`CodexAuth` 64 处、`AuthManager` 26 处、`build_reqwest_client` 10 处,api-key 路径活;可删的是
  ChatGPT token / JWT 半边。
- **闭包实测**:`cargo tree -p wai-app-server -e normal` 闭包外只有 `agent-graph-store`、`evolve`、`utils/cargo-bin`、
  `utils/sleep-inhibitor`、`test-binary-support`;前三者保留(用户原生 / 刻意留),所以本轮没有整删对象,全部是收窄。

## 25. 插件子系统整删(2026-10-22)

§24 列的最大候选落地:`core-plugins` / `plugin` / `utils/plugins` 三个 crate 与全部穿线一次删净,决策与范围记在
`.agents/notes/implemented/simplification/2026-10-22-remove-plugin-subsystem.md`。

| 指标 | 删前 | 删后 |
|---|---:|---:|
| workspace member | 76 | 73 |
| 协议方法 | 130 | 116 |

- 被删对象:三个 crate、`core/src/plugins/`、两个插件工具、`wai-tools::tool_discovery`、14 个 RPC、三个 feature 开关、
  `[plugins]` / `[marketplaces]` 配置表、requirements 的 `plugins`、analytics 插件事实、hooks 插件来源、core-skills 插件技能根、
  wai-mcp 插件归属、app-server 两个 processor 与启动预热、岛的插件设置标签。
- 顺带收窄:`tool_suggest` 的可发现工具管线(目录连接器建议恒为空)、app-server 的 `queue_best_effort_refresh`。
- 保留:`Feature::ToolSuggest` 与 `[tool_suggest]` 配置键(仅 connector 类型);`$` mention 符号与连接器白名单搬家不删。
- 验证口径沿用 §9:`cargo check --workspace --all-targets` 零错误零警告;协议 schema 与 `core/config.schema.json` 均按
  生成器重生;相关 crate 单测与 `wai-app-server --lib` 全绿;`wai-core --lib` 1811/1814,余下两项既存且与本刀无关
  (代理 fake-ip 把 example.com 判成内网;`full_access_mode_skips_mcp_tool_approval_for_all_approval_modes` 在 Prompt 档挂起),
  详见本刀笔记;`swift build --product Waisland` 通过。
