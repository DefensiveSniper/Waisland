#!/bin/bash
# 构建 WAIHarness.app:WAI 的 CEFBridge + BrowserDriver 源码,包结构照 build-app.sh(子进程包叫 WAI Helper*)。
# 用法:OUT=<输出目录> ./build-harness.sh   (CEF 默认取 ~/Library/Caches/Waisland/cef/current)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
: "${OUT:?}"
CEF_ROOT="${CEF_ROOT:-$HOME/Library/Caches/Waisland/cef/current}"
CEF_WRAPPER="${CEF_WRAPPER:-$CEF_ROOT/build/libcef_dll_wrapper}"
SIGN_ID="${SIGN_ID:-Waisland Dev Signing}"
BUNDLE_ID="com.example.waiharness"
export CEF_ROOT CEF_WRAPPER

swift build -c release --package-path "$HERE" --scratch-path "$OUT/.build" --product WAIHarness 2>&1 | grep -E "error|warning: .*BrowserDriver" || true
swift build -c release --package-path "$HERE" --scratch-path "$OUT/.build" --product CEFSpikeHelper 2>&1 | grep -E "error" || true
BIN="$OUT/.build/release"
[ -x "$BIN/WAIHarness" ] && [ -x "$BIN/CEFSpikeHelper" ] || { echo "build failed"; exit 1; }

APP="$OUT/WAIHarness.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks"
cp "$BIN/WAIHarness" "$APP/Contents/MacOS/WAIHarness"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>WAIHarness</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleName</key><string>WAIHarness</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
ditto "$CEF_ROOT/Release/Chromium Embedded Framework.framework" "$APP/Contents/Frameworks/Chromium Embedded Framework.framework"
for suffix in "" " (GPU)" " (Renderer)" " (Plugin)" " (Alerts)"; do
  hname="WAI Helper$suffix"
  hid="$(echo "$suffix" | tr -d ' ()' | tr '[:upper:]' '[:lower:]')"
  hdir="$APP/Contents/Frameworks/$hname.app/Contents"
  mkdir -p "$hdir/MacOS"
  cp "$BIN/CEFSpikeHelper" "$hdir/MacOS/$hname"
  cat > "$hdir/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$hname</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID.helper${hid:+.$hid}</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
done
FW="$APP/Contents/Frameworks/Chromium Embedded Framework.framework"
for lib in "$FW/Libraries/"*.dylib; do codesign --force --sign "$SIGN_ID" "$lib"; done
codesign --force --sign "$SIGN_ID" "$FW"
for h in "$APP/Contents/Frameworks/"WAI\ Helper*.app; do codesign --force --sign "$SIGN_ID" "$h"; done
codesign --force --sign "$SIGN_ID" "$APP"
codesign --verify --deep --strict "$APP" && echo "built + signed: $APP"
