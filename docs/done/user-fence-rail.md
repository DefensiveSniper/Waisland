# 用户消息定位栅栏（UserFenceRail）

2026-07-20。展开岛会话区右侧的用户消息定位刻度：每条用户消息一个右对齐短横，当前位置最长最亮、上下阶梯衰减；hover 弹出该消息预览，点击瞬时跳转到对应消息。

## 文件

- `Sources/Waisland/Views/Transcript/UserFenceRail.swift` — 栅栏视图、`FenceGeometryStore`、`TranscriptScrollMetrics`、`resolveCurrentID` 解析逻辑
- `Sources/Waisland/Views/Transcript/ResponseArea.swift` — 接线：滚动几何跟踪、行级 minY 上报、跳转

## 判定语义（scrollspy）

当前刻度 = **顶边 minY 越过会话框顶部（focusY = offsetY + 12pt 容差）的最后一条用户消息**；阅读它的长回复期间刻度保持不动。贴底/不可滚动时强制最后一条；滚到最前（首条已实测且在线下）取第一条；视口附近无可判定样本时维持上一次的值（滞回）。

## 三条不变量（改动前必读）

1. **只用本帧存活行的实测样本，永不跨帧缓存 minY。** LazyVStack 快速滑动中实例化新行会整体平移内容坐标系，旧缓存与新 offset 混用产生错序比较——这是最初「刻度不规则跳动」的根因。行被回收时必须在 `onDisappear` 移除样本（`onGeometryChange` 没有偏好树那种自动收缩）。
2. **滚动路径上零 @State 写入。** 逐帧几何（offset、行 minY）只写进 `FenceGeometryStore` 普通属性（不发通知）；在滚动几何回调里就地 `resolveCurrentID`，只有结果变化才写 `currentID`。
3. **`currentID` 仅由 UserFenceRail 观察。** `FenceGeometryStore` 是 ObservableObject 但 ResponseArea 用普通 `@State` 持有**不订阅**；快速甩动连续跨越消息边界时只重算 18×168pt 的栅栏，会话区 body 全程不动。曾经每次跨界全量重算 ResponseArea（重建 fenceItems + 重 diff 整棵树）是快速滑动卡顿的主因。

## 其他性能取舍

- 点击跳转 `scrollTo` **刻意不加动画**：动画滚动逐帧路过并实例化沿途所有懒加载行（每条跑 Markdown 布局），长距离必卡；瞬时定位只在目标区域布局一次。锚点用 `.top` 配合 focusY 容差，落位后点亮的就是点击的那条。
- 行级测量用 `onGeometryChange` 直写 store，不用 GeometryReader + PreferenceKey（避免逐帧偏好树归并）。
- `trackBottomPin` 已并入 `trackScrollMetrics`：单个 `onScrollGeometryChange` 同时驱动刻度与贴底跟随，贴底判定复用 `isNearBottom`（阈值 -80 与原先一致）；macOS 14 走 `TranscriptContentMinYKey` 偏好反推 offset（发射器用 `#unavailable(macOS 15.0)` 门控，macOS 15 不空发），贴底跟随在 macOS 14 一如既往不支持。
- 预览文案只取前 256 字符做空白折叠（无正则），预览上限 48 字符。

## 已知边界

- 长会话滚动的基线掉帧（LazyVStack 行实例化 + Markdown 布局）先于本功能存在，不在本功能治理范围；栅栏自身滚动开销已趋近于零。
- 无动画 `scrollTo` 在懒容器上可能因估算落位有 1–2pt 偏差，focusY 的 12pt 容差覆盖；极端偏差下刻度会在下一次几何回调自行纠正。
