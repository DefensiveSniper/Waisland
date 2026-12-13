#!/bin/bash
# 构建 CEF 内嵌试验的 .app:swift build → 装进框架与五个 helper 包 → 由内向外逐个签名。
# 用法:CEF_ROOT=<解压的发行包> CEF_WRAPPER=<libcef_dll_wrapper.a 所在目录> OUT=<输出目录> ./build.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
: "${CEF_ROOT:?}" "${CEF_WRAPPER:?}" "${OUT:?}"
SIGN_ID="${SIGN_ID:-Waisland Dev Signing}"
BUNDLE_ID="com.example.cefspike"
NAME="CEFSpike"

export CEF_ROOT CEF_WRAPPER
swift build -c release --package-path "$HERE" --scratch-path "$OUT/.build" 2>&1 | grep -vE "^\[[0-9]+/[0-9]+\]" || true
BIN="$OUT/.build/release"
[ -x "$BIN/$NAME" ] && [ -x "$BIN/${NAME}Helper" ] || { echo "build failed"; exit 1; }

APP="$OUT/$NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$BIN/$NAME" "$APP/Contents/MacOS/$NAME"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$NAME</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>NSPrincipalClass</key><string>CEFSpikeApplication</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
ditto "$CEF_ROOT/Release/Chromium Embedded Framework.framework" "$APP/Contents/Frameworks/Chromium Embedded Framework.framework"

helper() {   # $1 = 后缀(空、" (GPU)" …) $2 = bundle id 后缀
  local hname="$NAME Helper$1"
  local dir="$APP/Contents/Frameworks/$hname.app/Contents"
  mkdir -p "$dir/MacOS"
  cp "$BIN/${NAME}Helper" "$dir/MacOS/$hname"
  cat > "$dir/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$hname</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID.helper$2</string>
<key>CFBundleName</key><string>$hname</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
}
helper "" ""
helper " (GPU)" ".gpu"
helper " (Renderer)" ".renderer"
helper " (Plugin)" ".plugin"
helper " (Alerts)" ".alerts"

# 由内向外签名:框架里的 dylib → 框架 → 各 helper → 主程序
FW="$APP/Contents/Frameworks/Chromium Embedded Framework.framework"
for lib in "$FW/Libraries/"*.dylib; do codesign --force --sign "$SIGN_ID" "$lib"; done
codesign --force --sign "$SIGN_ID" "$FW"
for h in "$APP/Contents/Frameworks/"*Helper*.app; do codesign --force --sign "$SIGN_ID" "$h"; done
codesign --force --sign "$SIGN_ID" "$APP"
codesign --verify --deep --strict "$APP" && echo "signed: $SIGN_ID"
echo "cdhash: $(codesign -dvvv "$APP" 2>&1 | grep '^CDHash=' | cut -d= -f2)"
du -sh "$APP"
