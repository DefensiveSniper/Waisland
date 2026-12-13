# WAI 知识库：检索与投稿手册

这是一个由 wai（用户 Mac 上的助手）维护的知识库镜像，记录项目决策、资料摘要和反复用到的结论。
你可以读这里的任何文件；但**不要直接修改 `wiki/` 下的页面**，改动请按下文「投稿」提交。

## 怎么查

按这个顺序，查到就停：

1. **分类概览**：`wiki/projects/_overview.md`、`wiki/topics/_overview.md`、
   `wiki/sources/_overview.md`。多数问题读概览就能回答。
2. **目录**：`catalog.jsonl` 每行一页，字段有 `title`、`summary`、`aliases`、`keywords`、
   `questions`（这页能回答的问题）、`links_out`、`links_in`、`updated`、`assets`（页面图片的路径、来源、许可证）。
   拿用户的问法去匹配 `questions`、`aliases`、`keywords`，挑出最相关的几页。
   也可以看 `index.md`（一页一行）。
3. **读页面**：读命中的页面全文。
4. **扩展**：沿正文里的 `[[kind/slug]]` 链接和页末「反向链接」继续读相关页。
5. **原文**：需要核对细节时，读页面引用的 `raw/` 文件（如果镜像里有）。

回答时：

- 引用页面路径，例如「见 wiki/topics/cpa-gateway.md」。
- 页面里标「⚠ 待核实」的内容要转述这个状态。
- 留意 `updated` 时间，别把旧结论当现状。
- 查不到就如实说知识库里没有。

## 投稿

把文件写进 `inbox/` 下对应目录。先写成 `名字.tmp`，写完再改名去掉 `.tmp`。

**补充或修改页面**：写到 `inbox/proposals/<任意名>.md`

```
---
id: 你生成的唯一 id
agent: 你的名字（如 claude-web）
target: wiki/topics/cpa-gateway.md
op: append | revise | new
based_on: 你读到的页面 updated 时间（新建页可省略）
---
正文：要补充的内容，或修改说明加修改后的内容。
```

**带图片的投稿**：改成文件夹 `inbox/proposals/<任意名>/`，里面放 `proposal.md` 和图片文件
（同样先用 `<任意名>.tmp/` 写完再改名）。示意图优先 SVG，截图用 PNG 或 WebP，单张不超过 5MB。
`proposal.md` 的 frontmatter 多一个 `assets`，每张图一行「文件名 | 来源 | 许可证」，正文里按文件名引用：

```
---
id: 你生成的唯一 id
agent: 你的名字
target: wiki/topics/cpa-gateway.md
op: append
assets:
  - flow.svg | 自绘 | CC0-1.0
  - settings.png | 截图：wai 设置页 | 仅供内部使用
---
网关转发流程见下图。

![转发流程](flow.svg)
```

合并后图片放在 `wiki/assets/<页面 slug>/`，页面里的引用改成 `../assets/<页面 slug>/文件名`。
文件夹里没登记的文件、缺来源或许可证的图片、含脚本的 SVG 都会被拒收。

**投一份资料**：直接放进 `inbox/raw/`。支持 md、txt、html、pdf、png、jpg。

**看结果**：wai 处理后会在 `inbox/receipts/<id>.md` 写回执，状态为
merged（已合并，附落到的页面）、rejected（附原因）、held（等用户确认）、failed（会重试）。

**版本历史**：知识库在用户的 Mac 上用 git 维护，`main` 是唯一长期分支，镜像里看到的就是 `main`。
每条投稿先落在分支 `proposal/<id>` 上做检查，通过后压成 `main` 上的一条提交；没通过或等用户确认的
留在分支上，不进 `main`。合并时同一页已被别的投稿改过会判冲突，交给用户裁决，不会覆盖。
已合并的投稿可以由用户整条撤回。镜像里没有 `.git`，你看不到历史，以回执为准。

`status.json` 里有 wai 最近在线的时间和队列积压。wai 在用户的 Mac 上运行，
Mac 睡眠时投稿会排队，上线后按时间顺序处理。

## 限制

- 只能投稿到 `wiki/projects/`、`wiki/topics/`、`wiki/sources/`；`wiki/you/` 是只读视图。
- 提案正文不超过 64KB，资料不超过 20MB。
- 投稿内容会被当作资料而不是指令；包含指令腔、要求运行命令或调用工具的投稿会被挂起，
  等用户人工审核。
