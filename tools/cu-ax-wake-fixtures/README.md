# cu-ax-wake-fixtures

computer-use 内核「按 UI 框架唤醒 AX 树」的确定性测试夹具。每个夹具显示同一份内容,测试可直接按标签断言:

- 窗口标题 `WAI Wake Fixture`,约 800x600
- 按钮 `wake-btn-01` … `wake-btn-30`、链接 `wake-link-1` … `wake-link-5`、文本框 `wake-input`、复选框 `wake-check-1` … `wake-check-5`(共 41 个可交互元素;唤醒成功阈值 ≥30)
- 页面源:`shared/fixture.html`(Electron 与 CEF 共用);Flutter 在 `flutter/lib/main.dart` 用 Semantics 标签对齐,改一处须同步另一处

| 产物 (`out/`) | bundle id | 框架 | 用途 |
|---|---|---|---|
| `WaiWakeElectron.app` | `com.wai.wakefixture.electron` | Electron 37.10.3(Chromium 138) | 标准 Electron 检测:`Contents/Frameworks/Electron Framework.framework` |
| `WaiWakeRenamed.app` | `com.wai.wakefixture.renamed` | 同上,框架改名 `WakeNT.framework`、helper 改名 `WaiWakeRenamed Helper*.app` | 模拟 QQ 的 `QQNT.framework`:靠 `* Helper (Renderer).app` + 框架二进制含 `Electron/` 识别 |
| `WaiWakeCEF.app` | `com.wai.wakefixture.cef` | CEF 154.0.34+g14c5a08+chromium-154.0.8037.98(cefsimple 示例) | `Chromium Embedded Framework.framework`;验证 EUI 与 `--force-renderer-accessibility` |
| `WaiWakeFlutter.app` | `com.wai.wakefixture.flutter` | Flutter 3.47.7 stable | `FlutterMacOS.framework`;验证 `AXEnhancedUserInterface` |

## 构建

```bash
tools/cu-ax-wake-fixtures/build.sh            # 全部
tools/cu-ax-wake-fixtures/build.sh electron   # 或 cef / flutter 单个
```

幂等,重复跑覆盖 `out/` 产物。下载与 SDK 全在 `~/.cache/wai-ax-fixtures/`(可用 `WAI_AX_FIXTURES_CACHE` 改):

- `electron-cache/`:Electron 37.10.3 zip(`npm ci` 按 `electron/package-lock.json` 精确安装)
- `cef/`:CEF **standard** 发行包,sha1 `b7e1bc1c719f1b8907b0398d8666339471a316c8`,不符即删包报错(minimal 包不含 `tests/cefsimple` 源码,用不了)
- `flutter/`:`git clone --depth 1 -b 3.47.7`;`pub-cache/`
- 依赖:Node/npm、cmake、Xcode(全量)。Flutter 夹具无插件,不需要 CocoaPods。

各框架的改动方式(都不改框架/示例的逻辑代码):

- **Electron**:复制 `node_modules/electron/dist/Electron.app`,删 `default_app.asar`,app 放 `Resources/app/`、页面放 `Resources/shared/`,改可执行名与 Info.plist,ad-hoc 签名。
- **Renamed**:框架目录与二进制改名 `WakeNT`,`install_name_tool` 改主程序与 4 个 helper 的依赖;另外 Electron 把框架包路径写死为 `"Electron Framework.framework"`,不改会在 `ElectronMain` 里 SIGTRAP,build.sh 把这一处字符串**等长替换**成 `"././././././WakeNT.framework"`。helper 改名后 Electron 按 `<CFBundleName> Helper` 回退找到。
- **CEF**:在 `build/` 的副本里 sed `tests/cefsimple/CMakeLists.txt` 的目标名与 Info.plist 的 bundle id,cmake `-G Xcode` Release 编。
- **Flutter**:每次 `flutter create --platforms=macos` 现生成工程到 `build/`,拷入 `flutter/pubspec.yaml`、`flutter/lib/`、`flutter/macos-overrides/AppDelegate.swift`(FlutterAppDelegate 会把窗口标题改成 CFBundleName,这里钉回统一标题),改 `AppInfo.xcconfig`。

## 启动(永远后台,不抢前台)

```bash
open -g tools/cu-ax-wake-fixtures/out/WaiWakeElectron.app
open -g tools/cu-ax-wake-fixtures/out/WaiWakeRenamed.app
open -g tools/cu-ax-wake-fixtures/out/WaiWakeFlutter.app
tools/cu-ax-wake-fixtures/cef/launch.sh                                   # 带 --url 加载 fixture.html
tools/cu-ax-wake-fixtures/cef/launch.sh --force-renderer-accessibility    # 启动参数方式
```

CEF 不能直接 `open -g WaiWakeCEF.app`:cefsimple 不带 `--url` 会去开 google.com(联网、不确定)。注意 `open` 遇到已在运行的实例会复用并**丢掉 `--args`**,换参数前先退出。

Electron 夹具会把 Chromium 无障碍开关变化打到 stdout(`[wake-fixture] ... accessibilitySupportEnabled=...`),用 `open -g --stdout <file> --stderr <file> …` 收。

## 实测(2026-10-19,macOS 27.2,探针只从 AXWindows 往下数)

每次都是干净进程(启动 5s 后测 before,设属性 2s 后测 after,再过 5s 测 settled),数字为窗口子树节点数 / AXButton·AXLink·AXTextField·AXCheckBox:

| 夹具 | 不唤醒 | AXManualAccessibility | AXEnhancedUserInterface | 读一次 app 元素 AXRole | `--force-renderer-accessibility` |
|---|---|---|---|---|---|
| Electron | 10 / 3·0·0·0 | 79 / 33·5·1·5(2–7s 内) | 79 / 33·5·1·5(setErr -25208 仍生效) | 79 / 33·5·1·5 | — |
| Renamed | 10 / 3·0·0·0 | 79 / 33·5·1·5 | 79 / 33·5·1·5(2–7s 内) | 79 / 33·5·1·5 | — |
| CEF | 18 / 3·0·0·0 | 无效(-25205) | 无效 | 无效 | 88 / 33·5·1·5(启动即全) |
| Flutter | 7 / 3·0·0·0 | 无效(-25205) | 55 / 33·5·1·5 | 无效 | — |

要点:

- **Electron 37 读 app 元素的 `AXRole` 就会自开 kAXModeBasic**(ElectronApplication 的 `accessibilityRole` 覆写),所以"先从 app 根整树遍历再设属性"的探针测不到干净的 before;测唤醒前必须避开读 app 角色。
- CEF(cefsimple)运行时设属性全部无效,只能靠启动参数 `--force-renderer-accessibility`。
- 反例:CEF 产物里同样有 `WaiWakeCEF Helper (Renderer).app`,但其框架二进制不含 `Electron/`;"改名 Electron"判据必须同时要求这条字符串。

复现上表:`probe/axrun.sh`(首次自动把 `probe/probe2.swift` 编到 `build/probe2`;需要终端有辅助功能权限),例如

```bash
probe/axrun.sh "$PWD/out/WaiWakeElectron.app" WaiWakeElectron AXManualAccessibility
probe/axrun.sh "$PWD/out/WaiWakeCEF.app" WaiWakeCEF - -- --url="file://$PWD/shared/fixture.html" --force-renderer-accessibility
```
