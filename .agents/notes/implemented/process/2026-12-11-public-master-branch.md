# 开源分支 master 按版本发快照

Status: implemented

## Problem

仓库要开源，但 `main` 的早期提交里有开发者的用户名、邮箱和 Apple Team ID。改写全部历史会让所有
提交 id 变化，打乱多个会话并行的开发。日常开发又需要完整历史来查 `git log` 与 `git blame`。

## Decision

- `main` 是私有开发分支，保留完整历史，日常开发和提交都在这里，不推到公开仓库。
- `master` 是开源分支，起点是一个没有父提交的快照，之后每发一个版本追加一个提交。
- 发版只用 `tools/release/sync-master.sh <版本号> [说明]`：取 `main` 已提交的文件快照，用
  `git commit-tree` 接到 `master` 上，不做 merge。`main` 中间提交里出现过又删掉的内容不会进 `master`。
- 发版前脚本先扫快照：不该入库的文件、常见密钥格式、本机家目录路径，以及仓库外规则文件里的个人信息
  (默认 `~/.config/waisland/release-patterns.txt`，一行一条)。命中任何一项就停，`master` 不变。
  测试用的假密钥与证书列在 `tools/release/allowlist.txt`。
- 版本说明列出上次发版以来 `main` 的提交标题；标题命中个人信息规则时只写版本号。上次发版对应的
  `main` 提交记在本地引用 `refs/wai-release/last-source`。
- 脚本只改本地 `master`，推送由开发者确认后手动执行，公开仓库的远端只推 `master`。

## Alternatives considered

- **用 git filter-repo 改写全部历史后整体公开**：公开仓库能保留逐条提交记录。但所有提交 id 都会变，
  正在进行的会话、分支和工作树都要重建；改写漏掉一处就要再改写一遍。
- **在 master 上 merge main**：同步最省事，冲突也由 git 处理。但 merge 会把 `main` 的全部历史带进
  `master`，个人信息随之公开，等于没有分开。
- **之后改在新的单提交分支上开发，本地用 git replace 接回旧历史**：公开仓库能看到逐条提交。但现有分支、
  工作树和并行会话都在 `main` 上，迁移成本高，替换引用也只在本机有效。

## Consequences

- 公开仓库每个版本只有一个提交，看不到逐条开发记录。
- 本地开发流程不变；发版多一步脚本，敏感信息检查集中在这一步。
- 个人信息规则文件不在仓库里，换机器发版要先建好这个文件，否则脚本会提示跳过这一项。
