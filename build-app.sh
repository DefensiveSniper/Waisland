#!/usr/bin/env bash
# Build the Swift package and wrap the binary into WAI.app.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${1:-release}"
# wai-app-server helper 的构建 profile,默认跟随 Swift 的 CONFIG:
#   ./build-app.sh                                     → release helper(thin-LTO + strip symbols,对外分发)
#   WAI_HELPER_PROFILE=release-fast ./build-app.sh     → 本地高速发布档(无 LTO + 并行增量,日常迭代)
#   ./build-app.sh debug                               → debug helper(带符号,debug 断言会 panic,仅调试内核用)
# 也可用 WAI_HELPER_PROFILE 单独覆盖(如 Swift debug 配 helper release-fast 的混合瘦身包)。
HELPER_PROFILE="${WAI_HELPER_PROFILE:-$CONFIG}"
# WAI_APP_OUT 可把包打到别处(试打包时不覆盖正在用的 build/WAI.app)
APP="${WAI_APP_OUT:-$ROOT/build/WAI.app}"
# 内置浏览器的 Chromium 内核,tools/fetch-cef.sh 取到这里;没取过就打一个不带浏览器内核的包
CEF_ROOT="${WAI_CEF_ROOT:-$HOME/Library/Caches/Waisland/cef/current}"
# Stable code-signing identity. Ad-hoc (cdhash-keyed) Accessibility grants are
# NOT reliably honored on macOS 26 — a stable cert keeps the TCC grant working
# across rebuilds. Override with WAISLAND_SIGN_ID=... if you use a real cert.
SIGN_ID="${WAISLAND_SIGN_ID:-Waisland Dev Signing}"
# 部署标识来自仓库根的 waisland.env(不入库,模板 waisland.env.example)。TCC 授权、
# 钥匙串条目与 UserDefaults 都按 bundle id 归属,各人用各自的值才不会互相覆盖。
[ -f "$ROOT/waisland.env" ] && . "$ROOT/waisland.env"
BUNDLE_ID="${WAISLAND_BUNDLE_ID:-com.example.waisland}"

echo "▶ swift build ($CONFIG)…"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

echo "▶ assembling app bundle…"
rm -rf "$APP"
# 改名前的旧包:同一个 bundle id 留两份,系统可能拉起旧的那个
[ -z "${WAI_APP_OUT:-}" ] && rm -rf "$ROOT/build/Waisland.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
cp "$BIN_DIR/Waisland" "$APP/Contents/MacOS/WAI"
cp "$ROOT/app-desktop/App/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleURLTypes:0:CFBundleURLName $BUNDLE_ID.url" "$APP/Contents/Info.plist"
# 发布流程用 WAI_VERSION 传入 tag 里的版本号;要在签名前写,签名后再改会破坏封签
if [ -n "${WAI_VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $WAI_VERSION" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $WAI_VERSION" "$APP/Contents/Info.plist"
fi
[ -f "$ROOT/app-desktop/Resources/AppIcon.icns" ] && cp "$ROOT/app-desktop/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# 合并后的统一 WAI 身份/基础指令 = 内核的 wai/models-manager/prompt.md(同一份已 include_str!
# 进 BASE_INSTRUCTIONS,全模型归一指向它)。这里把同一文件拷进 bundle 供岛作 model_instructions_file
# 基底(再拼 COOKBOOK/CURRENT);缺它则 AppPaths.instructionsFile() 返回 nil、岛不传覆盖,内核回退
# 到自带的同一份合并指令(优雅降级,不会自暴为 Codex)。
[ -f "$ROOT/wai/models-manager/prompt.md" ] && cp "$ROOT/wai/models-manager/prompt.md" "$APP/Contents/Resources/prompt.md"
# 8-bit status sound effects → Bundle.main/Sounds (SoundPlayer reads from here).
[ -d "$ROOT/app-desktop/Resources/Sounds" ] && cp -R "$ROOT/app-desktop/Resources/Sounds" "$APP/Contents/Resources/Sounds"
# computer-use 的 AX 唤醒内置种子名单 → Bundle.main/AXWake(AXWakeStore 启动时并入 ~/.wai/ax-wake)。
[ -d "$ROOT/app-desktop/Resources/AXWake" ] && cp -R "$ROOT/app-desktop/Resources/AXWake" "$APP/Contents/Resources/AXWake"
# 右侧面板的代码预览:随包的 highlight.js
[ -d "$ROOT/app-desktop/Resources/highlight" ] && cp -R "$ROOT/app-desktop/Resources/highlight" "$APP/Contents/Resources/highlight"
# 右侧面板的 Word、Excel 预览:随包的 docx-preview、ExcelJS 与预览页
if [ -d "$ROOT/app-desktop/Resources/office" ]; then
  rm -rf "$APP/Contents/Resources/office"
  cp -R "$ROOT/app-desktop/Resources/office" "$APP/Contents/Resources/office"
fi
# 内置主题包:随包拷入 Themes 资源目录
if [ -d "$ROOT/app-desktop/Resources/Themes" ]; then
  rm -rf "$APP/Contents/Resources/Themes"
  cp -R "$ROOT/app-desktop/Resources/Themes" "$APP/Contents/Resources/Themes"
fi
# 工程工具链(eval/evolve/skysight…,Python)源在 app-desktop/tools/ → 仍拷进 bundle 的
# Contents/Resources/tools(AppPaths.toolsRoot() 的 bundle 分支路径不变),使打包构建生效
# (否则 shipped .app 内无 pipeline/rollup 脚本,自进化静默失效)。根 tools/ 仅留开发脚本,不入包。
if [ -d "$ROOT/app-desktop/tools" ]; then
  rm -rf "$APP/Contents/Resources/tools"
  cp -R "$ROOT/app-desktop/tools" "$APP/Contents/Resources/tools"
  # omniparser 的 venv/模型不入包(重、按机器就地建/下载到 ~/.wai):只带 server.py 等脚本。
  rm -rf "$APP/Contents/Resources/tools/omniparser/.venv"
  find "$APP/Contents/Resources/tools/omniparser" \( -name '*.pt' -o -name '*.pth' \) -delete 2>/dev/null || true
  # 开发期单元测试与缓存不随包，保留各工具模块提示词与运行时脚本。
  find "$APP/Contents/Resources/tools" -name 'test_*.py' -delete 2>/dev/null || true
  find "$APP/Contents/Resources/tools" \( -name '__pycache__' -o -name '.pytest_cache' \) -type d -prune -exec rm -rf {} + 2>/dev/null || true
  if [ -d "$ROOT/app-desktop/tools/research" ] && [ ! -f "$APP/Contents/Resources/tools/research/research_board.py" ]; then
    echo "  ❌ tools/research/research_board.py missing in app bundle" >&2
    exit 1
  fi
fi

# Bundle the wai helper(s) INSIDE the app. The agent's `computer` tool calls the
# macOS Accessibility API from wai-app-server; a helper that lives outside the
# bundle and is signed separately does NOT inherit the app's TCC grant. Bundling
# + co-signing makes it part of the trusted app.
echo "▶ bundling wai helpers ($HELPER_PROFILE)…"
# debug 不带 flag，release 带 --release，自定义档（如 release-fast）带 --profile。
case "$HELPER_PROFILE" in
  debug)   CARGO_FLAG="" ;;
  release) CARGO_FLAG=" --release" ;;
  *)       CARGO_FLAG=" --profile $HELPER_PROFILE" ;;
esac
for h in wai-app-server; do
  if [ -f "$ROOT/wai/target/$HELPER_PROFILE/$h" ]; then
    cp "$ROOT/wai/target/$HELPER_PROFILE/$h" "$APP/Contents/Helpers/$h"
  else
    echo "  ⚠ wai/target/$HELPER_PROFILE/$h missing — build with: (cd wai && cargo build$CARGO_FLAG -p wai-app-server)"
  fi
done
# 外部智能体 hook 的上报程序,与 app 同一次 swift build 产出
[ -f "$BIN_DIR/wai-hook" ] && cp "$BIN_DIR/wai-hook" "$APP/Contents/Helpers/wai-hook"

# 内置浏览器:CEF 框架 + 五个 Chromium 子进程包(GPU、渲染、插件、通知各一个,名字是 Chromium 定的),
# 都在 Contents/Frameworks。语言包只留中英文(其余约 48MB)。
CEF_FW="$CEF_ROOT/Release/Chromium Embedded Framework.framework"
if [ -d "$CEF_FW" ] && [ -x "$BIN_DIR/wai-cef-helper" ]; then
  echo "▶ bundling browser engine (CEF)…"
  mkdir -p "$APP/Contents/Frameworks"
  ditto "$CEF_FW" "$APP/Contents/Frameworks/Chromium Embedded Framework.framework"
  find "$APP/Contents/Frameworks/Chromium Embedded Framework.framework/Resources" -maxdepth 1 -name '*.lproj' \
    ! -name 'en.lproj' ! -name 'zh_CN.lproj' ! -name 'zh_TW.lproj' -exec rm -rf {} +
  for suffix in "" " (GPU)" " (Renderer)" " (Plugin)" " (Alerts)"; do
    hname="WAI Helper$suffix"
    hid="$(echo "$suffix" | tr -d ' ()' | tr '[:upper:]' '[:lower:]')"
    hdir="$APP/Contents/Frameworks/$hname.app/Contents"
    mkdir -p "$hdir/MacOS"
    cp "$BIN_DIR/wai-cef-helper" "$hdir/MacOS/$hname"
    cat > "$hdir/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$hname</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID.helper${hid:+.$hid}</string>
<key>CFBundleName</key><string>$hname</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
  done
else
  echo "  ⚠ 浏览器内核没取(tools/fetch-cef.sh),这个包里的内置浏览器不能用"
fi

if security find-identity -p codesigning 2>/dev/null | grep -q "$SIGN_ID"; then
  echo "▶ codesign with '$SIGN_ID' (stable)…"
  # Sign nested helpers FIRST (with stable identifiers), then seal the bundle.
  [ -f "$APP/Contents/Helpers/wai-app-server" ] && \
    codesign --force --identifier "$BUNDLE_ID.appserver" --sign "$SIGN_ID" "$APP/Contents/Helpers/wai-app-server"
  [ -f "$APP/Contents/Helpers/wai-hook" ] && \
    codesign --force --identifier "$BUNDLE_ID.hook" --sign "$SIGN_ID" "$APP/Contents/Helpers/wai-hook"
  # 浏览器内核由内向外签:框架里的 dylib → 框架 → 各子进程包
  FW_DIR="$APP/Contents/Frameworks/Chromium Embedded Framework.framework"
  if [ -d "$FW_DIR" ]; then
    for lib in "$FW_DIR/Libraries/"*.dylib; do codesign --force --sign "$SIGN_ID" "$lib"; done
    codesign --force --sign "$SIGN_ID" "$FW_DIR"
    for h in "$APP/Contents/Frameworks/"WAI\ Helper*.app; do codesign --force --sign "$SIGN_ID" "$h"; done
  fi
  # 默认不启用硬化运行时:它会改变签名,可能令已授予的 Accessibility/Automation TCC
  # 授权失效。公证分发时设 WAISLAND_HARDENED=1 附加 --options runtime + entitlements。
  # entitlements 里不能写 XML 注释:AMFI 的解析器会直接报 syntax error、签名失败。
  if [ -n "${WAISLAND_HARDENED:-}" ]; then
    codesign --force --options runtime --entitlements "$ROOT/app-desktop/App/Waisland.entitlements" --sign "$SIGN_ID" "$APP"
  else
    codesign --force --sign "$SIGN_ID" "$APP"
  fi
  echo "   signed: $(codesign -dvvv "$APP" 2>&1 | grep -i '^Authority' | head -1)"
else
  echo "▶ ⚠ identity '$SIGN_ID' not found — falling back to ad-hoc (Accessibility grant will NOT persist)."
  echo "   Create it once with: ./tools/make-signing-cert.sh"
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
fi

echo "✅ built $APP"
