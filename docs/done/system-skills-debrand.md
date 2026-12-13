# 内置系统 Skill 去 Codex 化（skill-installer 装错目录修复）

状态：doing

## 背景

用户在岛内让 WAI 安装 ego-browser skill，WAI 把它装到了 `~/.codex/skills/`（真 Codex CLI 的 home，wai 永远不会扫描），并对用户说「重启 Codex 后会加载这个新 Skill」。

根因链（2026-08-13 排查确认）：

1. `wai/skills/src/assets/samples/` 下 5 个内置样例 skill 原封不动继承自上游 Codex，经 `include_dir!` 编译进二进制，启动时物化到 `~/.wai/skills/.system/`。
2. `skill-installer` 的脚本用 `os.environ.get("CODEX_HOME", "~/.codex")` 解析安装目录，而 wai 内核运行时从不设置 `CODEX_HOME`（只认 `WAI_HOME`→`~/.wai`），兜底路径落到 `~/.codex/skills` 且本机恰好存在该目录，错误静默通过。
3. 「重启 Codex」话术是 SKILL.md 里白纸黑字的指令（"tell the user: Restart Codex..."），身份归一只管系统提示词，管不到 skill 正文。
4. `plugin-creator` 更严重：教模型写 `.codex-plugin/plugin.json`，而内核插件加载器只认 `.wai-plugin/`、`.claude-plugin/`（`wai/utils/plugins/src/plugin_namespace.rs`），产出的插件永远加载不了；且引用了 wai 已删除的 `codex plugin` CLI 和无对应物的 `codex://` 深链。
5. `imagegen` 的透明图后处理命令全部指向 `${CODEX_HOME:-$HOME/.codex}/skills/.system/...`，在 wai 上不存在，会直接失败。

## 完成了什么（2026-08-13）

- **skill-installer**：SKILL.md + `install-skill-from-github.py` + `list-skills.py`，`CODEX_HOME`→`WAI_HOME`、兜底 `~/.codex`→`~/.wai`、UA 改 `wai-skill-*`、结束话术改「重启 Waisland 后会加载新 Skill。」；`.system` 说明改为指向本机预装目录。
- **skill-creator**：SKILL.md + `init_skill.py` 全量 27 处 Codex 称谓→WAI，`$CODEX_HOME/skills`（含 `${CODEX_HOME:-$HOME/.codex}` 形态）→ `$WAI_HOME/skills` / `~/.wai/skills`。
- **plugin-creator**：`.codex-plugin`→`.wai-plugin`（对齐内核加载器）；cachebuster 前缀 `+codex.`→`+wai.`（内核不消费，纯脚本内约定）；摘除 `codex plugin add/list/marketplace add` CLI 流程与 `codex://` View/Share 深链段，改为「个人市场 `~/.agents/plugins/marketplace.json` 隐式发现（内核保留了该路径），改完 cachebuster 后重启 Waisland/新开会话拾取」；`installing-and-updating.md` 整体重写。
- **imagegen**：全部运行时路径 `CODEX_HOME`/`~/.codex`→`WAI_HOME`/`~/.wai`；`references/codex-network.md` 改名 `wai-network.md` 并同步 4 处引用；称谓→WAI。
- **openai-docs**：只修操作性坏点——`codex mcp add ...`（wai 无 CLI）改为在 `~/.wai/config.toml` `[mcp_servers]` 注册（与本机现有 `[mcp_servers.openaiDeveloperDocs]` 一致）、「restart Codex」→「restart Waisland」、skill 目录指引改 `~/.wai/skills/.system/openai-docs`、UA 改 `wai-openai-docs`。**保留**全部对 OpenAI Codex 产品本身的合法指涉（型号名 gpt-5.3-codex、codex-manual URL、产品地图）——这个 skill 的职责就是回答关于 OpenAI 产品（含 Codex）的问题。

## 验证

- 五个样例目录 `grep -ri codex`：skill-installer / skill-creator / plugin-creator / imagegen 全部 0 残留；openai-docs 仅剩产品指涉（刻意保留）。
- 6 个 Python 脚本 `py_compile` 通过；`fetch-codex-manual.mjs` `node --check` 通过。
- `cargo test -p wai-skills` 通过（include_dir 指纹遍历测试）。
- `cargo build --release -p wai-app-server` 重建 helper（资产编译进二进制，指纹 marker 变化后下次启动自动刷新 `~/.wai/skills/.system/`）。
- 系统提示词 `wai/models-manager/prompt.md` 已过一遍：无 skill 安装路径相关内容需同步。

## 遗留/取舍

- 未给 shell 子进程导出 `WAI_HOME`（开发者裁决只执行修改+重建两项）；脚本兜底已指向 `~/.wai`，env 缺省不再出错。
- `~/.codex/skills/ego-browser`（20:57 误装产物）未删——在真 Codex CLI 的 home 里，是否保留由开发者定。
- plugin-creator 的拾取话术假设「重启/新开会话即拾取个人市场本地插件」；插件安装态的精确语义（`plugin/install` RPC 与 store 的关系）未端到端验证。

## 交付确认（2026-08-13）

- 开发者确认交付，两项遗留裁决均为「不做」：不导出 `WAI_HOME` 到 shell 子进程（脚本兜底已指向 `~/.wai`）；不删 `~/.codex/skills/ego-browser` 误装产物。
- 状态：done，归档至 `docs/done/`。
