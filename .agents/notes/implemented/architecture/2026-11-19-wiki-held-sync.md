# 首页「等你处理」里的投稿与主会话同步

## Problem

- Claude 网页版投了一篇「新建 colab-api-mcp-endpoint」，被注入闸暂扣，首页「等你处理」里列着。
- 之后主会话自己投了同一页并纳入。用户问「这条是不是不需要了」时，主会话答「已经没有投稿在等你处理」，但首页那条还在。
- 实际上首页是对的。暂扣的文件在 Google Drive 的 `inbox/held` 里：Drive 可用时，整个收件箱都在 Drive。主会话答错有三个原因：
  - 收到的通知不带投稿编号，它把暂扣那条当成了自己投的那篇；
  - 它去本机 `~/.wai/wiki/inbox` 找，那里是空的；
  - `wiki_status` 的描述说「等用户确认的留在分支上」，被注入闸扣下的投稿根本没有分支。
- 首页那条只认自己的「先放着」「收录」两个按钮，主会话没有办法替用户处理它，也没有「不收录」。

## Decision

- **主会话看得到真实状态**：
  - 等你确认的通知行写明「等用户在首页『等你处理』里确认」，并带投稿编号。
  - `wiki_status`（`wk_run.py history`）对还暂扣着的投稿多写两件事：暂扣之后这页又被哪几条投稿改过并纳入；现在等用户在首页决定。
  - 工具描述改正：命中注入闸或要删页的投稿暂扣在收件箱里，不在本机 inbox 目录，也不一定有分支；只能按投稿编号查，不要去文件系统里找。
- **主会话能替用户撤下**：
  - 内核新增 `wiki_withdraw(id, reason)`，属于 `island_memory` 一组，调用的是 `wk_run.py reject --reason`。
  - 只在主会话和侧聊里能用，工单 bot、定时任务与后台轮会被拒：撤下要用户在场明说不要。理由记进处理记录。
  - 收录只能用户自己点。被注入闸扣下的内容不能由模型放行。
- **首页那条跟着变**：
  - `WikiEventFeed` 盯着 `state/events.jsonl`。不管哪个进程写了事件（内核的 `wiki_withdraw`、终端里跑的 `wk_run.py`），写停 0.4 秒后，「等你处理」、时间线与设置页马上重读。
  - 这一下只发重读的通知，不推进水位、不起通知轮。否则一份外部投稿的入队与纳入会被拆成两批，主会话收到两轮通知。
  - 事件流截短时会换成新文件，这时改盯新文件。
- **卡上说清楚**：
  - 投稿行三个按钮：先放着、不收录、收录。不收录与先放着一样碎成粒子，但投稿会记成「用户没有批准」并移出暂扣。
  - `held` 输出带 `later`，即暂扣之后改过这页的投稿方。不空时，行尾补一句「这页后来已被别的投稿改过」。

## Consequences

- 内核改了工具清单，打包要带 release 内核：先跑 `cargo build --release -p wai-app-server`，再跑 `tools/self-rebuild.sh`。
- 架构文档同步了以下几篇，信息流页面按原链接重新发布为第 18 版：
  - `knowledge-wiki.html`：通知轮、首页按钮、五个工具、事件监听；
  - `information-flow.html`；
  - `overall.html`；
  - `memory-and-evolve.html`：由 `_src/memory-doc/build.py` 生成，`tools.main.json` 手补了 `wiki_withdraw` 与新的 `wiki_status` 描述。
- UImarket 的「等你处理」复刻加了「不收录」和那句提示，`home-exit*`、`home-cards` 等真机图已重出。
- 现在暂扣的那条（`colab-api-mcp-endpoint-20261118-01`）仍在等用户决定，没有替用户处理。
