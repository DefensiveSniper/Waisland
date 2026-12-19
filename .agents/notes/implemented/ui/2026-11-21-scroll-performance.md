# 主窗口会话区的滚动性能

Status: implemented

## Problem

- 用户反馈 120Hz 屏上滑动掉帧。会话区用懒加载列表，行滚出视口就被丢弃，滚回来要重建文字视图、排版和代码按钮，一次 15 到 25ms，超过一帧的 8.3ms。

## Decision

- **AppKit 滚动宿主与按视口挂载**：会话记录由原生 AppKit `NSScrollView` + 翻转文档视图托管，桌面最新一页常驻挂载，更早消息与悬浮岛按视口 ±900pt 挂载、±1500pt 摘下，并与滚动悬停/光标区抑制配合。详见[会话记录迁移至 AppKit 滚动容器](../architecture/2026-11-26-appkit-transcript-scroll.md)。
- **工具步骤按视口挂载**：行常驻后，步骤的 `NSHostingView` 只挂在视口附近（进入 900pt、离开 1500pt），摘下时保留对象和状态，`sizingOptions = []`。文字视图要画到未挂载的步骤时补挂。
- **文字尺寸记忆**：`MarkdownLayoutManager.layoutRevision` 没变、宽度没变就直接返回上次高度；`PlainSelectableText` 按宽度记住尺寸。
- **光标区**：看不见的文字视图不计算光标区。
- **探针**：`WAI_PERF=scroll`，代码在 `Support/PerfProbe+Scroll.swift`。比较版本看主线程每帧指令数，`WAI_PERF_TRANSCRIPT` 钉死同一份会话。

## Consequences

用最大的真实会话（572 条）对比优化前后，三轮中位数：

| 场景 | 主线程每帧指令 p99 | 最重一帧 |
|---|---|---|
| 会话区中速 | 83.5M → 38.4M | 364M → 43M |
| 会话区快速 | 95.6M → 35.6M | 288M → 38M |

- 流式输出平均开销持平，有内容更新的帧多约 8% 到 10% 指令；六轮都是 120fps，没有掉帧。
- 知识库持平。
- 首页没有变化。机器空闲时优化前后都能跑满 120fps，普通帧约 115M 指令，负载高时容易超预算。
- 这组数字来自合成滚轮事件和 App 内探针，真实触控板的上屏帧没有验证。
