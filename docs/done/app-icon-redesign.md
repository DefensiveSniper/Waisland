# App Icon 改版：硅影 + 岛上 WAI（C-1G）

## 背景

旧 icon（wai-icon.svg 一代）是深空渐变 + 拟物 agent + WAI 文字，信息密、品牌形象与岛上已落地的像素精灵脱节。
本次以**岛上 idle 站定帧精灵**（`PixelArt.swift` gait[1]，8×8）为主形象，融合灵动岛胶囊元素重设计，黑白为主调。

## 设计定稿（三轮迭代）

- 首轮四案：A 碳黑舞台 / B 纸上刘海 / C 硅影 / D 待命绿点睛 → 开发者定 **C**。
- 二轮：岛胶囊内加像素 WAI 字标（W5+A4+I3 点阵，5 行 14 列，与精灵同网格质感），微光/暗牌两档 → 定 **C-1 微光**。
- 三轮：针对 64px 偏黑加中心碳黑渐变版（C-1G）、另出血红眼版（C-1R）对比 → 定 **C-1G**。

定稿要素（1024 网格）：

| 元素 | 规格 |
| --- | --- |
| squircle | (100,100) 824×824 rx185，烘焙投影 dy12 σ12 α0.3 |
| 背景 | radial 中心 `#383C42` → 55% `#1B1D20` → 边缘 `#0B0C0E` |
| 岛胶囊 | (282,196) 460×96 rx48，纯黑 + 白描边 α0.20 |
| WAI 字标 | origin(421,211) cell13，`#D9DCE0` + 白辉光 σ16 α0.22 |
| 精灵 | origin(288,264) cell56；机体 `#33363B`、眼纯白+辉光 σ34 α0.6、触角尖 `#DFE2E6` |
| 亮度层级 | 双眼 > WAI > 触角尖 > 机体 |

效果图迭代过程存 `docs/mockups/app-icon-pixel-sprite.html`；定稿render存 `docs/UI/macOS/app-icon-c1g.png`、`docs/UI/android/launcher-c1g-{foreground,background}.png`。

## 实现

- 新工具 **`tools/gen-app-icons.py`**（替代并删除 `gen-android-icon.py`）：设计定义（像素图/几何/配色）单一来源，
  一次产出 mac 母版 SVG + AppIcon.icns + 安卓自适应双层 ×5 密度 + monochrome 剪影。
  管线 = Chrome 无头栅格化（唯一能渲 feGaussianBlur 的本机引擎）+ sips 缩放 + iconutil（PIL 已不在环境，弃用）。
- 坑：SVG 头的 width/height 必须等于渲染窗口尺寸，写死 1024 而窗口 432 时 Chrome 截的是左上角裁片不是缩放。
- 安卓前景沿用旧工具实证的安全区公式（0.8 收缩：HyperOS 主题图标包会在遮罩外再做一次圆裁）。
- monochrome 主题剪影改为：岛胶囊 + 像素精灵（眼位留洞），路径由点阵生成。
- 安卓构建需 `JAVA_HOME=/opt/homebrew/opt/openjdk@21`（机器无系统 Java，Android Studio 未装）。

## 验证

- macOS：`tools/gen-app-icons.py` 产出 icns（10 档尺寸），sips 提取 1024 核对与效果图一致；
  `./build-app.sh release` 重打包通过（稳定证书签名）。岛 Dock 图标待开发者重启 app 后手测。
- Android：`gradlew assembleDebug` 重建，adb 无线（192.168.1.80:36869）`install -r` 成功；
  实机截屏核对：HyperOS 主题底板 + 圆裁下胶囊 WAI 与白眼清晰、精灵完整（前景内切进圆生效）。
- 未动：`drawable-nodpi/ic_stat_wai.png` 通知圆徽与 Live Updates 胶囊素材（另一套身份元素，不在本次范围）。

完成时间：2026-08-13

---

## 追加：通知圆徽评估与旧素材清理（2026-08-13）

评估结论：**通知形象无需新增素材**——
- Live Updates/超级岛的品牌位已是 `StatusCard.kt#spriteIcon()` 运行时位图（像素精灵，帧画与 Mac `PixelArt.swift` 同源），0.25 碳黑改版时已落地；
- 状态栏四态 `drawable/ic_stat_{run,wait,idle,done}.xml` 是刻意的**语义**图标（环点阵/挂锁等），非品牌位，保持不动；
- `drawable-nodpi/ic_stat_wai.png`、`ic_badge_wai.png`（旧「岛条+三点+WAI 大字」构图）经全量检索（含 getIdentifier 动态引用/manifest）确认**零引用**，属孤儿素材。

完成：删除上述两 PNG（`drawable-nodpi/` 目录随之移除）。
验证：`JAVA_HOME=/opt/homebrew/opt/openjdk@21 ./gradlew assembleDebug` 重建通过，adb 无线 `install -r` 装机成功。
完成时间：2026-08-13
