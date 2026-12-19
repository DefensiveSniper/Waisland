# 内核识别的 shell 集合收敛为 zsh / bash / sh

Status: implemented

## Problem

内核把 PowerShell 与 Windows `cmd` 当作会话 shell 支持。PowerShell 一侧有：`ShellType::PowerShell`、`pwsh` 可执行文件探测、
UTF-8 输出前缀、PowerShell 快照脚本、`pwsh -Command` 形态的命令剥壳与 `apply_patch` 识别、
一个常驻 pwsh 子进程做 AST 解析的安全分类器，以及 Windows 版工具描述；`cmd` 一侧有
`ShellType::Cmd`、`cmd /c` 的参数拼装与 `apply_patch` 识别、Windows 上的兜底 shell。产品只跑在
macOS，用户 shell 是 zsh / bash / sh，这两套代码没有任何一条路径会走到。

## Decision

`ShellType` 只有 `Zsh`、`Bash`、`Sh`。`detect_shell_type` 对 `pwsh` / `powershell` / `cmd`
返回 `None`，登录 shell 不在这三种里的用户落到既有回退顺序（zsh → bash → sh）；
兜底 shell 恒为 `/bin/sh`。

随之不存在的东西：`shell-command` 的 `powershell` 模块与 `powershell_parser`、shell 快照的
PowerShell 分支、运行时的 UTF-8 前缀、`command_canonicalization` 的 PowerShell 脚本键、
`apply_patch` 的 `pwsh -Command` 与 `cmd /c` 识别、`shell_command` / `exec_command` 工具描述的
Windows 版本。`Shell::derive_exec_args` 只产出 `-lc` / `-c` 形态。

模型发出的 `pwsh -c '...'` 不再被剥壳：审批卡显示命令原样，安全分类把它当普通未知可执行文件，
按未匹配命令的既有规则走审批。

两处保留 `pwsh` 字样，它们属于威胁模型而不是 shell 支持：

- `exec_policy` 的 `BANNED_PREFIX_SUGGESTIONS`：`pwsh` / `powershell` 仍然不能被建议成放行前缀。
- `core-skills` 的脚本解释器表：仍能识别用 `pwsh` 跑的技能脚本。

`is_safe_command` 里「非 Windows 平台不得拉起看起来像 PowerShell 的路径」这条回归测试保留。

## Alternatives considered

- **保留变体、只让探测不再返回它**：最有力的理由是万一 `Shell` 被持久化，旧数据还能反序列化。
  核实后 `Shell` 只存在于内存，不进 rollout、协议或配置，保留变体只会留下一串不可达分支。
- **把两张名单里的 `pwsh` 也清掉**：最有力的理由是字样一致。不采用的原因是 `pwsh` 在 macOS 上
  装得上，去掉禁用前缀会让审批变松。

## Consequences

- `cargo check --workspace --all-targets` 零警告。
- 登录 shell 为 pwsh 的环境不再得到 PowerShell 语义的命令包装。
- `core-skills` 的远程技能模块、`rmcp-client` 的测试服务器二进制等同批清理不在本条范围，
  见 `2026-10-10-kernel-tree-matches-build.md`。
