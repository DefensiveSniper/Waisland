# 内核源码树与实际编译、装载面对齐

Status: implemented

## Problem

`wai/` 里曾有一批文件和声明不参与任何编译或装载：模块树之外的源文件、没有 `include_str!`
指向的模板、对应测试已不存在的快照、路径指向 `codex-rs/` 的脚本与 CI 配置、无成员引用的
依赖声明，以及全工作区零调用的函数与只写不读的字段。它们不影响产物，但会出现在搜索结果和
依赖审计里，让人误以为相关能力仍然存在。

## Decision

源码树只保留参与编译、装载或被调用的内容。判据分两级：

- **构建不可见**：编译器与 `include_*!` 都读不到，移除前后产物等价。
- **构建可见但零引用**：参与编译，全工作区无调用方，以 `cargo check --workspace --all-targets` 佐证。

按此判据移除的范围：

| 对象 | 判据 |
|---|---|
| `utils/pty/src/win/`（Windows ConPTY 后端，4 文件 835 行） | `lib.rs` 没有 `mod win` |
| `core/templates/`（9 个提示词模板 226 行） | `core` 没有 `build.rs`，全工作区没有指向它的 `include_str!` / `include_dir!`；在用模板位于 `prompts/templates/` |
| `core/tests/suite/snapshots/` 中 8 个 `compact_remote__*realtime*`、`realtime_conversation__*` 快照 | 对应测试函数名在全工作区不存在 |
| `config/scripts/generate-proto.sh`、`.github/workflows/cargo-audit.yml` | 路径写死 `codex-rs/`；子目录下的 `.github` 不被 GitHub 读取 |
| 根 `Cargo.toml` `[workspace.dependencies]` 的 29 条声明 | 无成员引用 |
| 13 个 crate 清单里的 25 条依赖（`login` 7 条，其余各 1–3 条） | crate 源码零引用；`Cargo.lock` 只减少 25 条依赖边，没有包离开构建 |
| `exec_policy::profile_has_managed_filesystem_restrictions` 及其 3 个单测 | 只被这 3 个单测调用 |
| `computer` 的 `pid_of_app`、`cg_window_fallback` 两个包装函数 | 只被真机测试调用；测试改为直接调用 `pick_app_pid(&app_pid_candidates(..))` 与 `cg_window_fallback_rated` |
| `shell_type` 传递链：`ShellRequest`、`RunExecLikeArgs`、`UnifiedExecRequest`、`ExecCommandRequest`、`ResolvedCommand` 上的同名字段 | 末端只写不读 |
| `core/src/config/edit.rs` 的 15 个 TUI / Windows 沙箱 / notice 配置写入器 | 全工作区零调用 |
| `core/src/lib.rs`、`rollout/src/list.rs` 的 5 个 `#[deprecated]` 类型别名 | 全工作区零引用 |

| `core/tests/suite/cli_stream.rs` 的 8 个测试、`live_cli.rs` | 依赖工作区里不存在的 `codex` / `codex-rs` 二进制，断言前即 panic；不依赖二进制的 git 信息测试独立为 `git_info.rs` |
| `rmcp-client/src/bin/rmcp_test_server.rs` | 没有测试请求这个二进制 |
| 非协议 crate 里 55 个 `pub` 函数、8 个常量与类型 | 连测试都不引用 |
| `core-skills/src/remote.rs`、`collaboration-mode-templates` 的 `execute.md` / `pair_programming.md`、`models-manager` 的 `model_presets` | 入口函数或常量零引用后整个模块无人使用 |

`config/examples/generate-proto.rs` 保留，重新生成 proto 用 `cargo run -p wai-config --example generate-proto`。
`ConfigEdit` 的枚举变体保留，持久化引擎与既有测试仍在使用。

扩展 API 的 `approval_review` / `approval_review_contributor` / `turn_input_contributor` /
`separate_developer` 与 `rmcp-client` 的 `new_in_process_client` 保留：它们是审批评审挂载点和
MCP 进程内传输的入口，属于暂无消费者的通用机制。`wai-api` 的 `probe_handshake` 随
Responses-over-WebSocket 一并保留。`GuardianReviewSessionManager::trunk_rollout_path` 标为 `#[cfg(test)]`。

## 裁剪边界

判断一个 crate 是否可移除，需要核对出货二进制的 normal/build 依赖、测试与示例的 dev 依赖、协议导出和跨语言调用。修改成员时同步核对工作区依赖、锁文件和配置 Schema。共用构建目录比较两个工作树时，要先确认产物对应的源码版本。

- 单文件读取和分层配置共用 `wai_config::parse_mcp_servers` 解析 MCP 服务。配置来源和分层规则仍由调用方决定。
- 实时审查事件共用 `wai_core::review_format::render_review_output_text` 生成展示文本。历史事件回放保留协议层的转换规则。
- app-server 的 v2 测试在套件内共用模拟提供商配置和内存线程存储清理逻辑，存储标识按测试隔离。
- 独立库的范围见[内核抽取与编译范围](2026-12-15-memory-extraction-and-kernel-scope.md)。test-binary-support、utils/cargo-bin 由测试使用。Responses WebSocket 是内核能力，桌面提供商的线程开关单独管理。
- WAI 的模型身份来自用户选定的提供商。保留网关鉴权和协议错误的处理边界，避免引入独立云账户登录、反馈上传或默认遥测出口。analytics 的本地事实由学习管线消费。
- 内置技能的安装目录与扫描目录必须使用同一个 WAI 数据根。验证安装要看 WAI 实际能否发现技能，在其他工具的主目录写入成功不足以证明安装完成。

## Alternatives considered

- **保持现状**：最有力的理由是零风险，且与上游的 diff 更小。不采用的原因是 fork 已深度分叉，
  Windows 与 TUI 面已整体移除，这些残留只增加阅读与审计成本。
- **只读测试的函数改标 `#[cfg(test)]`**：最有力的理由是保留现成的断言。不采用的原因是被测对象
  在生产路径上没有调用方，断言守护的行为并不存在。
- **用 `cargo-shear` / `cargo-machete` 清依赖**：最有力的理由是比文本扫描准确。本机未安装；
  文本扫描加 `cargo check --all-targets` 已达到同等确定性，不新增工具依赖。
- **连同全工作区只出现一次的约 110 个 `pub` 声明一起清**：最有力的理由是收益最大。不采用的原因是
  协议类型有 schema 导出面，且暂无消费者的通用能力属于有意保留。

## Consequences

- `cargo check --workspace` 零警告；`--all-targets` 通过。
- `[workspace.dependencies]` 里的 `wai-app-server` 以及 `openssl-sys`、`icu_provider` 属于有意保留。
- 已落地的 SQL 迁移与旧配置键的忽略垫片不在此范围。
