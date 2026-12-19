# 离屏快照按名过滤

Status: implemented

## Problem

`WAI_SNAPSHOT_DIR` 一跑就是全量四十余张图、约 56 秒，每张都要起离屏窗口再跑 0.4–0.7s
runloop。改一处 UI 只需要看那一处，全量代价与等待都是白付的。

## Decision

`WAI_SNAPSHOT_ONLY` 按产物名过滤（逗号分隔，前缀也算命中）：

```
WAI_SNAPSHOT_ONLY=settings-shortcuts WAI_SNAPSHOT_DIR=/tmp/s ./.build/debug/Waisland
WAI_SNAPSHOT_ONLY=pill,md-table      WAI_SNAPSHOT_DIR=/tmp/s ./.build/debug/Waisland
```

名字即产物文件名去扩展；设置页为 `settings-<分区 rawValue>`，`settings` 出全部设置页。
留空仍是全量。闸门落在五个 capture 助手的入口（`capture` / `captureView` / `captureGIF` /
`captureSprite` / `captureSettings`），未命中整张跳过，不起窗口也不跑 runloop。收尾那行
日志带上本次范围，避免把过滤过的产出误当全量。

## Alternatives considered

- **按分区拆成多个入口环境变量**（如 `WAI_SNAPSHOT_SETTINGS_ONLY`）：语义更窄，但每加一类
  产物就要加一个变量；名字过滤对全部产物一视同仁。
- **调用方自己挑要渲染的条目**（把 `snapshot()` 拆成可选步骤）：控制最细，但要重排整段
  编排代码，且每次新增产物都得同步登记表。

## Consequences

- 单页出图从 ~56s 降到 ~4s；日常 UI 自检默认只出改动对应的那几张。
- 过滤只影响渲染范围，图本身的窗口样式、尺寸与真实窗口仍同源。
- README/文档用图等需要全量时，不带该变量即可。
