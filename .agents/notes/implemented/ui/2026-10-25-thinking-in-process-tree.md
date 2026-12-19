# 模型的思考折叠进处理过程树

Status: implemented

## Problem

岛上从不显示模型的思考：思考条目只用来让状态栏闪一下「思考中…」，内容直接丢掉。DeepSeek / Kimi 的
`reasoning_content`、Claude 的 thinking、gpt 的推理摘要都看不到；把思考写在正文里的模型（`<think>…</think>`）
则相反，标签连同整段思考混在回复正文里。

## Decision

思考作为「思考」一行进回复底部已有的处理过程折叠树（⎿ 树，默认收起），与工具步骤按事件顺序排列：

- 行内：`思考` + 思考首行（去掉 Markdown 加粗）；悬停小窗是全文节选（32 行）；点开详情窗，分区标题
  「思考内容」，正文原样不按命令解析。
- 文字来源：原始思考优先，没有时用推理摘要；一个字都没有（只带签名或加密载荷的条目）不成行。
- 只在思考条目完成时成行，进行中仍由状态栏的「思考中…」表达。
- 实时链（`item/completed` 的 reasoning item）与 resume 链（rollout 的 `reasoning` response_item）共用
  `AppServerBridge.thinkingStep`，两条链的词形与取文规则一致。
- 正文里的 `<think>` 由内核 chat 流解析切成思考条目（见
  `.agents/notes/implemented/kernel/2026-10-25-chat-completions-wire.md`），于是同样进这棵树，正文里不再出现标签。

## Consequences

- 只有思考、没有工具调用的回复现在也有折叠入口。
- 「第 N 步」把思考算作一步。
- 验证：`swift test --filter ThinkingStepTests`；离屏 `WAI_SNAPSHOT_ONLY=steps-tree` 的树首行是思考行。
