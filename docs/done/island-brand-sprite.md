# 岛两翼品牌精灵（像素小机）

> 状态：done
> 立项日期：2026-08-13 ｜ 改动日期：2026-08-13

## 背景

收束态两翼原本是 `PixelLogo`（5×5 菱形火花）与 `PixelEye`（7×5 杏仁眼）：纯几何、无角色感，
且与会话点各用一套颜色。目标是把两翼换成有品牌人格的像素精灵，并统一岛上的语义配色。

参考实现（Vibe Island 1.0.44）逆向结论，仅作技法参考、造型不抄：
SwiftUI `Canvas` 逐格 `ctx.fill(Path(CGRect))` 画像素，`cell = min(w/13, h/8)` 居中，
每格内缩 0.15 防接缝，`Timer.publish(every: 0.15)` 驱动 `phase % 8` 换帧，主/副两色由帧内一个 bit 切换。

## 造型

角色取自 `app-desktop/Resources/wai-icon.svg` 里的 agent：圆顶壳 + 面罩双眼 + 两根触角。

- **左翼 `PixelLogo`**：8×8 网格 @20pt（cell 2.5pt = 视网膜 5px 整数，不糊）。
  两帧步态——触角尖内/外、足分/并；机体走状态色 0.5 档，眼与触角尖走 1.0 档。
- **右翼 `PixelEye`**：同一角色的面罩特写，11×6 @22×12pt（cell 2pt = 4px）。
  眼窝 2×2 实心（1 格间隙的旧稿在真机上读不出「眼」，已废）。睁大 / 半阖 / 闭合三相。

## 语义色（`WaiInk`）

与 Android `Theme.kt` 的 `Wai` 表同源，Pantone 取色，岛上只此四色：

| 状态 | 色 | Pantone |
| --- | --- | --- |
| running 在跑 | `#418FDE` | 279 C |
| waiting 等确认 | `#FFA300` | 137 C |
| unreadDone 完成未读 | `#26D07C` | 7479 C |
| idle 空闲 | `#97999B` | Cool Gray 7 C |

`SessionStrip` 的会话点原来自带一套近似色，已改为共用 `WaiInk`——一个状态一个颜色。

## 节奏与功耗

岛是常驻进程，`TimelineView` 空转是恒定后台开销，故按状态分档：

- running 12fps（步态 0.22s 换帧、护目镜每 1.5s 眯一拍、每 3.4s 眨一次）
- waiting / idle 6fps（慢闪 1.1s 周期 / 每 3.2s 眨一次）
- unreadDone `paused: true` 完全停表

改版前 `PixelLogo` 静息即恒定 10fps，此版空闲降到 6fps，是净下降。

慢闪压的是**整体亮度**（机体与高亮同时乘 0.5）：只压高亮档会让眼比机体还暗，读成两个空洞。

## 验证

- `swift build --product Waisland` 通过（`--target` 不重链，会跑到旧二进制）。
- `WAI_SNAPSHOT_DIR=… ./.build/debug/Waisland` 出图，`SnapshotRenderer` 新增收束态四状态夹具
  （`pill-idle/running/waiting/done`），成品存 `docs/UI/macOS/collapsed-pill-*.png`。
  快照抓的是随机一帧，只核对造型/配色/尺寸；节奏须真机手测。
- 待办：重打包 release 后真机确认步态与眨眼的观感。

完成时间：2026-08-13（造型、配色、快照夹具已落地；真机节奏待确认）

---

## 追加：右翼改为品牌字母 W（2026-08-13）

面罩双眼作废，右翼改成 **W 字形**（开发者定稿）：

- 13 列 × 8 行 @26×16pt（cell 2pt = 视网膜 4px）。中峰在 col6，左右严格镜像，
  外臂斜率 3/7（每 7 行内收 3 格）——这是在 13 格宽度里唯一能同时收敛出两个底点
  和一个中峰的整数斜率，改宽度就得重算，别手抖调格子。
- **两条外臂的中段（r2–r3）各向内加粗一格并点亮成眼**。眨眼不换帧，把高亮档降到
  机体色即可，所以这个图只有一张。

## 追加：静默色改绿 #21C45E（2026-08-13）

`WaiInk.idle` → `WaiInk.standby = #21C45E`，左右两翼的静默态同时变绿（待命灯语义）。

与 `done`（7479 C #26D07C）是两个相近的绿，靠**亮度**分而不是色相：
静默压在 0.34/0.7 档，完成未读走 0.5/1.0 满档且静止不动。

会话点列另设 `WaiInk.mute`（Cool Gray 7 C）：点只有色相一个维度，
空闲点若也是绿会和「完成未读」撞死。

验证：`swift build --product Waisland` 通过；快照重出，`docs/UI/macOS/collapsed-pill-*.png` 已覆盖为 W 版。

## 追加：左翼精灵单体效果图（2026-08-13）

`SnapshotRenderer.captureSprite` 导出左翼小机的四状态单体图到 `docs/UI/macOS/left-sprite-*.png`，
放大到 cell 20pt（真机 2.5pt 的 8 倍），像素格可数、便于核对造型与配色。

坑：`PixelLogo` 带 `.drawingGroup()`，`ImageRenderer` 取不到那层离屏合成的内容，
必须借离屏无边框 `NSPanel` 走 `cacheDisplay`——与整岛快照同一条路径。

抓到的是随机一相：本轮 running/waiting 落在步态帧 A（触角内收、足外撇），
idle/done 落在帧 B（触角外张、足并拢），四张正好把两帧都覆盖到了。

同时可见 `standby #21C45E`（0.34/0.7 档）与 `done #26D07C`（0.5/1.0 档）并排的亮度差，
两个绿分得开。
