# 仓库布局：Sources/ → app-desktop/

状态：**doing**

## 背景

桌面端源码住在 `Sources/`，而移动端与中转已经是 `app-android/`、`relay/`。三端命名不成体系，
新人（和 agent）看根目录判断不出 `Sources/` 就是 macOS 端。本次把 `Sources/` 整体搬进 `app-desktop/`，
与另外两端对齐。

## 目录映射

搬迁后**层级深度不变**（都还是 `<repo>/<一级目录>/<子目录>`），所以所有按相对层级向上解析
repo root 的脚本（`app_server_turn.find_app_server`、`tools/eval/run.py`、`tools/session-mining/mine.py`
等）逻辑不动，只改字面量。

| 旧路径 | 新路径 |
| --- | --- |
| `Sources/Waisland/` | `app-desktop/Waisland/` |
| `Sources/Resources/` | `app-desktop/Resources/` |
| `Sources/tools/` | `app-desktop/tools/` |
| `Sources/README.md` | 已删除 |

## 同步修订的引用

- **构建/打包**：`Package.swift`（executableTarget path）、`build-app.sh`（AppIcon / Sounds / tools 三处源路径）、
  `tools/self-rebuild.sh`（源码快照目录清单）。
- **运行期开发树回退**：`AppPaths.toolsRoot()`、`AppPaths.seedDir`、`SoundPlayer` 的声音回退路径。
  bundle 分支路径不变，只有「从源码树跑」这条回退受影响。
- **开发期 Python 工具**：`tools/eval/run.py`、`tools/tests/test_app_server_turn.py`、
  `tools/session-mining/mine.py`、`tools/gen-sounds.py`、`tools/gen-android-icon.py`。
- **注释/文档字面量**：`README.md` 架构树、`app-desktop/Waisland/**` 与 `app-desktop/tools/**` 内的注释与
  README、`Tests/WaislandTests/TurnStepsTests.swift` 的 fixture 路径、
  `wai/core/src/tools/handlers/send_image.rs` 的一处对照注释。

内核系统提示词 `wai/models-manager/prompt.md` 不含仓库路径，本次无 tools/MCP/skills 变动，无需同步。

## 打包结论

bundle 内部布局**完全没变**：仍是 `Contents/Resources/tools`、`Contents/Resources/Sounds`、
`Contents/Resources/AppIcon.icns`、`Contents/Helpers/wai-app-server`。也就是说已装机的 `.app`
与 `AppPaths` 的 bundle 分支都不受这次搬迁影响，只有开发树路径变了。

## 本次未随迁（有意）

- `App/`（Info.plist / entitlements）、`Tests/` 仍在根目录：本次只按要求搬 `Sources/`。
  如果后续要把桌面端彻底收拢，这两个是下一批候选。
- `docs/done/*`、`docs/mobile-bridge-prd.md`、`docs/mockups/*` 里的 `Sources/` 字面量按
  「`docs/` 仅追加、严禁修改」原样保留。读历史文档时按 `Sources/` → `app-desktop/` 映射即可。
- `ref/` 是外部参考物，不改。

## 验证（2026-08-11）

- `swift build` 通过；`swift test` → 156 tests / 0 failures。
- `python3 -m unittest discover -s tools/tests` → 13 tests OK；
  `python3 app-desktop/tools/evolve/test_identity_gate.py` → PASS (17/17)。
- 打包：用 `build-app.sh` 的副本改写 `ROOT`/`APP` 到临时目录做等价打包（`WAI_HELPER_PROFILE=release`），
  避免删掉开发者正在运行的 `build/Waisland.app`。产物逐项核对通过：
  `Resources/AppIcon.icns`、`Resources/prompt.md`、`Resources/Sounds/done.wav`、
  `Resources/tools/evolve/pipeline.py`、`Resources/tools/evolve/seed`、`Resources/tools/skysight/rollup.py`、
  `Resources/tools/runtime/app_server_turn.py`、`Helpers/wai-app-server` 全部就位；
  剔除规则仍生效（`test_*.py` 与 `__pycache__` 残留数 0）；`omni_shim/libwai-omni.dylib`（6MB，
  在 .gitignore 内、只存在于工作区）随迁未丢；codesign 走稳定证书成功。
- `git` 识别为 197 条 rename，无内容漂移。
- 真实产物尚未重打包（避免动正在跑的岛）：开发者需自行 `./run.sh` 或 `./build-app.sh release` 出新包。

完成时间：2026-08-11

---

## 追加：`App/` 也搬进来了（2026-08-11）

开发者确认 `App/` 随迁、`Tests/` 保持在根。

| 旧路径 | 新路径 |
| --- | --- |
| `App/Info.plist` | `app-desktop/App/Info.plist` |
| `App/Waisland.entitlements` | `app-desktop/App/Waisland.entitlements` |

同步修订：`build-app.sh` 两处（Info.plist 拷贝、hardened 分支的 entitlements）、
`tools/self-rebuild.sh` 的源码快照清单（`App` 从清单删除，已被 `app-desktop` 覆盖）。
`Package.swift` 不引用 `App/`，Swift target 不受影响。

注意 `app-desktop/App/`（bundle 元数据：Info.plist / entitlements）与
`app-desktop/Waisland/App/`（Swift 的 AppDelegate / NSPanel / 窗口控制器）是两个不同的 `App/`，
这个同名早就存在，搬迁只是让它们挨得更近了。

### 顺带修掉一个既有 bug：entitlements 里的 XML 注释

验证 hardened 分支（`WAISLAND_HARDENED=1`，公证分发用）时发现它**从来就签不下来**：
`codesign` 报 `Failed to parse entitlements: AMFIUnserializeXML: syntax error near line 6`。
根因是 `Waisland.entitlements` 的 `<dict>` 里写了一段 XML 注释 —— AMFI 的 plist 解析器不吃注释。
与本次搬迁无关，是既有问题，因为平时只走默认（非 hardened）分支所以没暴露。
已删掉该注释（同样的说明 `build-app.sh` 里本来就有一份），并在 `build-app.sh` 留一行结论防复发。

### 验证（2026-08-11）

- `swift build` 通过（`App/` 不在 Swift target 内，Swift 侧无影响）。
- 打包仍用临时目录做等价打包（不动开发者正在跑的 `build/Waisland.app`），两条分支都过：
  - **hardened**：`flags=0x10000(runtime)`，四条 entitlements
    （apple-events / audio-input / calendars / reminders）全部封进签名，Authority = `Waisland Dev Signing`。
  - **默认**：`flags=0x0(none)`，`codesign --verify --deep --strict` 通过；
    `Info.plist`（`CFBundleIdentifier=com.example.waisland`）、AppIcon、prompt.md、Sounds、
    `tools/evolve/pipeline.py`、`omni_shim/libwai-omni.dylib`、`Helpers/wai-app-server` 全部就位。
- 仓库根下 `Sources/` 与 `App/` 均已消失，桌面端全部收拢在 `app-desktop/`；`Tests/` 按要求留在根。

完成时间：2026-08-11

---

## 归档（2026-08-11）

开发者确认交付：`95513fd refactor: Sources/ 与 App/ 迁入 app-desktop/` 已合并进 main
（fast-forward，213 files changed，199 renames），工作区干净，本文档移入 `docs/done/`。
临时分支 `refactor/app-desktop-layout` 已删除（与 main 同指针）。
遗留提醒：`build/Waisland.app` 仍是搬迁前的产物，下次 `./run.sh` 或 `./build-app.sh release` 自然更新。

完成时间：2026-08-11
