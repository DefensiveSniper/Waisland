#!/usr/bin/env bash
# 构建 AX 唤醒测试夹具 app。用法: build.sh [all|electron|cef|flutter]
# 产物落 out/,下载/SDK 落 ~/.cache/wai-ax-fixtures/(仓库外)。幂等:重复跑会覆盖产物、复用缓存。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/out"
BUILD="$HERE/build"
CACHE="${WAI_AX_FIXTURES_CACHE:-$HOME/.cache/wai-ax-fixtures}"

# ---- 版本钉死 ----
ELECTRON_VERSION="37.10.3"   # 同 electron/package.json
CEF_VERSION="154.0.34+g14c5a08+chromium-154.0.8037.98"
CEF_SHA1="b7e1bc1c719f1b8907b0398d8666339471a316c8"  # standard 发行包;minimal 包不含 tests/cefsimple 源码
FLUTTER_TAG="3.47.7"

mkdir -p "$OUT" "$BUILD" "$CACHE"
log() { printf '\n==> %s\n' "$*"; }

set_plist() { # set_plist <plist> <key> <string>
  /usr/libexec/PlistBuddy -c "Set :$2 $3" "$1" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :$2 string $3" "$1"
}

sign_adhoc() {
  xattr -cr "$1"
  codesign --force --deep -s - "$1"
  codesign --verify --deep --strict "$1"
}

# 断点续传下载:<url> <dest>
download() {
  local url="$1" dest="$2" i
  [[ -f "$dest" ]] && return 0
  for i in 1 2 3 4 5 6 7 8; do
    if curl -fsSL --retry 3 -C - -o "$dest.part" "$url"; then mv "$dest.part" "$dest"; return 0; fi
    echo "下载中断,续传重试 $i ..." >&2; sleep 2
  done
  echo "下载失败: $url" >&2; return 1
}

# ======================= Electron =======================
build_electron() {
  log "Electron $ELECTRON_VERSION"
  local src="$HERE/electron"
  ( cd "$src" && electron_config_cache="$CACHE/electron-cache" npm ci --no-audit --no-fund >/dev/null )
  local dist="$src/node_modules/electron/dist/Electron.app"
  [[ "$(cat "$src/node_modules/electron/dist/version")" == "$ELECTRON_VERSION" ]] || { echo "electron 版本不符" >&2; exit 1; }

  # --- 普通版:WaiWakeElectron.app(helper 保留 Electron Helper*.app 原名,Electron 优先找这个名字)---
  local app="$OUT/WaiWakeElectron.app"
  rm -rf "$app"; ditto "$dist" "$app"
  package_electron_payload "$app"
  mv "$app/Contents/MacOS/Electron" "$app/Contents/MacOS/WaiWakeElectron"
  local pl="$app/Contents/Info.plist"
  set_plist "$pl" CFBundleExecutable WaiWakeElectron
  set_plist "$pl" CFBundleName WaiWakeElectron
  set_plist "$pl" CFBundleDisplayName WaiWakeElectron
  set_plist "$pl" CFBundleIdentifier com.wai.wakefixture.electron
  sign_adhoc "$app"

  # --- 改名版:WaiWakeRenamed.app,模拟 QQ 的 QQNT.framework(框架与 helper 全改名)---
  local rn="$OUT/WaiWakeRenamed.app"
  rm -rf "$rn"; ditto "$dist" "$rn"
  package_electron_payload "$rn"
  mv "$rn/Contents/MacOS/Electron" "$rn/Contents/MacOS/WaiWakeRenamed"
  pl="$rn/Contents/Info.plist"
  set_plist "$pl" CFBundleExecutable WaiWakeRenamed
  set_plist "$pl" CFBundleName WaiWakeRenamed
  set_plist "$pl" CFBundleDisplayName WaiWakeRenamed
  set_plist "$pl" CFBundleIdentifier com.wai.wakefixture.renamed

  local fw="$rn/Contents/Frameworks"
  local OLD_LIB="@rpath/Electron Framework.framework/Electron Framework"
  local NEW_LIB="@rpath/WakeNT.framework/WakeNT"
  mv "$fw/Electron Framework.framework" "$fw/WakeNT.framework"
  local f="$fw/WakeNT.framework"
  mv "$f/Versions/A/Electron Framework" "$f/Versions/A/WakeNT"
  rm -f "$f/Electron Framework"; ln -s Versions/Current/WakeNT "$f/WakeNT"
  set_plist "$f/Versions/A/Resources/Info.plist" CFBundleExecutable WakeNT
  install_name_tool -id "$NEW_LIB" "$f/Versions/A/WakeNT" 2>/dev/null
  install_name_tool -change "$OLD_LIB" "$NEW_LIB" "$rn/Contents/MacOS/WaiWakeRenamed" 2>/dev/null
  # Electron 把框架包路径写死为 "Electron Framework.framework"(SetOverrideFrameworkBundlePath),
  # 不改会在 ElectronMain 里 SIGTRAP。等长替换成 "././././././WakeNT.framework"(多余的 ./ 只为凑长度)。
  python3 -I - "$f/Versions/A/WakeNT" <<'PY'
import sys
p = sys.argv[1]; b = open(p, 'rb').read()
old = b"Electron Framework.framework\x00"; new = b"././././././WakeNT.framework\x00"
assert len(old) == len(new)
n = b.count(old)
if n != 1: sys.exit(f"期望 1 处框架路径串,实际 {n}")
open(p, 'wb').write(b.replace(old, new))
PY

  local h base suffix newh
  for h in "$fw"/Electron\ Helper*.app; do
    base="$(basename "$h" .app)"          # Electron Helper (Renderer)
    suffix="${base#Electron Helper}"      # " (Renderer)" 或 ""
    newh="$fw/WaiWakeRenamed Helper$suffix.app"
    mv "$h" "$newh"
    mv "$newh/Contents/MacOS/$base" "$newh/Contents/MacOS/WaiWakeRenamed Helper$suffix"
    set_plist "$newh/Contents/Info.plist" CFBundleExecutable "WaiWakeRenamed Helper$suffix"
    set_plist "$newh/Contents/Info.plist" CFBundleName "WaiWakeRenamed Helper$suffix"
    set_plist "$newh/Contents/Info.plist" CFBundleDisplayName "WaiWakeRenamed Helper$suffix"
    install_name_tool -change "$OLD_LIB" "$NEW_LIB" "$newh/Contents/MacOS/WaiWakeRenamed Helper$suffix" 2>/dev/null
  done
  if grep -rl "Electron Framework.framework" "$rn/Contents/MacOS" "$fw"/*Helper*.app/Contents/MacOS >/dev/null 2>&1; then
    echo "警告:仍有二进制引用 Electron Framework.framework" >&2
    otool -L "$rn/Contents/MacOS/WaiWakeRenamed" "$fw"/*Helper*.app/Contents/MacOS/* | grep -i electron || true
  fi
  sign_adhoc "$rn"
  echo "electron ok: $app , $rn"
}

package_electron_payload() { # 放入 app 代码与共享页面,去掉默认 app
  local app="$1" res="$1/Contents/Resources"
  rm -f "$res/default_app.asar"
  mkdir -p "$res/app" "$res/shared"
  cp "$HERE/electron/package.json" "$HERE/electron/main.js" "$res/app/"
  cp "$HERE/shared/fixture.html" "$res/shared/"
}

# ======================= CEF =======================
build_cef() {
  log "CEF $CEF_VERSION (macosarm64 standard)"
  local name="cef_binary_${CEF_VERSION}_macosarm64"
  local tarball="$CACHE/cef/$name.tar.bz2"
  mkdir -p "$CACHE/cef"
  download "https://cef-builds.spotifycdn.com/${name//+/%2B}.tar.bz2" "$tarball"
  local got; got="$(shasum -a 1 "$tarball" | awk '{print $1}')"
  if [[ "$got" != "$CEF_SHA1" ]]; then echo "CEF sha1 不符: $got" >&2; rm -f "$tarball"; exit 1; fi
  local srcroot="$CACHE/cef/extract"
  if [[ ! -d "$srcroot/$name" ]]; then
    rm -rf "$srcroot"; mkdir -p "$srcroot"
    tar -xjf "$tarball" -C "$srcroot"
  fi
  # 在 build/ 里的副本上改 cefsimple 的产物名与 bundle id(源码逻辑不动)
  local work="$BUILD/cef-src"
  rm -rf "$work"; ditto "$srcroot/$name" "$work"
  local cm="$work/tests/cefsimple/CMakeLists.txt"
  sed -i '' -e 's/set(CEF_TARGET "cefsimple")/set(CEF_TARGET "WaiWakeCEF")/' \
            -e 's/set(CEF_HELPER_TARGET "cefsimple_Helper")/set(CEF_HELPER_TARGET "WaiWakeCEF_Helper")/' \
            -e 's/set(CEF_HELPER_OUTPUT_NAME "cefsimple Helper")/set(CEF_HELPER_OUTPUT_NAME "WaiWakeCEF Helper")/' "$cm"
  grep -q 'CEF_TARGET "WaiWakeCEF"' "$cm" || { echo "cefsimple CMakeLists 结构变了,改名 sed 未命中" >&2; exit 1; }
  sed -i '' 's/org\.cef\.cefsimple/com.wai.wakefixture.cef/g' "$work/tests/cefsimple/mac/Info.plist.in" "$work/tests/cefsimple/mac/helper-Info.plist.in" 2>/dev/null || true
  local bdir="$BUILD/cef-build"
  rm -rf "$bdir"; mkdir -p "$bdir"
  cmake -S "$work" -B "$bdir" -G Xcode -DPROJECT_ARCH=arm64 >/dev/null
  cmake --build "$bdir" --config Release --target WaiWakeCEF -- -quiet
  local built="$bdir/tests/cefsimple/Release/WaiWakeCEF.app"
  rm -rf "$OUT/WaiWakeCEF.app"; ditto "$built" "$OUT/WaiWakeCEF.app"
  set_plist "$OUT/WaiWakeCEF.app/Contents/Info.plist" CFBundleIdentifier com.wai.wakefixture.cef
  sign_adhoc "$OUT/WaiWakeCEF.app"
  echo "cef ok: $OUT/WaiWakeCEF.app"
}

# ======================= Flutter =======================
build_flutter() {
  log "Flutter $FLUTTER_TAG"
  local sdk="$CACHE/flutter"
  if [[ ! -x "$sdk/bin/flutter" ]]; then
    git clone --depth 1 -b "$FLUTTER_TAG" https://github.com/flutter/flutter.git "$sdk"
  fi
  [[ "$(git -C "$sdk" describe --tags --exact-match 2>/dev/null)" == "$FLUTTER_TAG" ]] || { echo "Flutter SDK 不在 $FLUTTER_TAG" >&2; exit 1; }
  export PUB_CACHE="$CACHE/pub-cache"
  local fl="$sdk/bin/flutter"
  "$fl" --disable-analytics >/dev/null 2>&1 || true
  "$fl" config --no-analytics --enable-macos-desktop >/dev/null
  # 只提交 pubspec.yaml + lib/main.dart;macOS 工程模板每次在 build/ 里现生成
  local proj="$BUILD/flutter-app"
  rm -rf "$proj"
  "$fl" create --platforms=macos --project-name wai_wake_fixture --org com.wai.wakefixture "$proj" >/dev/null
  cp "$HERE/flutter/pubspec.yaml" "$proj/pubspec.yaml"
  rm -rf "$proj/lib" "$proj/test"; cp -R "$HERE/flutter/lib" "$proj/lib"
  local xc="$proj/macos/Runner/Configs/AppInfo.xcconfig"
  sed -i '' -e 's/^PRODUCT_NAME = .*/PRODUCT_NAME = WaiWakeFlutter/' \
            -e 's/^PRODUCT_BUNDLE_IDENTIFIER = .*/PRODUCT_BUNDLE_IDENTIFIER = com.wai.wakefixture.flutter/' "$xc"
  # 窗口标题:FlutterAppDelegate 启动时会把标题改成 CFBundleName(MaterialApp.title 管不到),用自带 AppDelegate 覆盖
  cp "$HERE/flutter/macos-overrides/AppDelegate.swift" "$proj/macos/Runner/AppDelegate.swift"
  ( cd "$proj" && "$fl" pub get >/dev/null && "$fl" build macos --release )
  rm -rf "$OUT/WaiWakeFlutter.app"
  ditto "$proj/build/macos/Build/Products/Release/WaiWakeFlutter.app" "$OUT/WaiWakeFlutter.app"
  sign_adhoc "$OUT/WaiWakeFlutter.app"
  echo "flutter ok: $OUT/WaiWakeFlutter.app"
}

case "${1:-all}" in
  electron) build_electron ;;
  cef) build_cef ;;
  flutter) build_flutter ;;
  all) build_electron; build_cef; build_flutter ;;
  *) echo "用法: $0 [all|electron|cef|flutter]" >&2; exit 2 ;;
esac
