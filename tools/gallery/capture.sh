#!/usr/bin/env bash
# 出 README 图集(动图与截图),数据全是虚构的。需要 ffmpeg
# 家目录与各数据根都指到空的临时目录,出图不读本机记忆、知识库、空间与偏好设置
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SHOTS="$WORK/shots"
EMPTY="$WORK/home"
mkdir -p "$SHOTS" "$EMPTY"

swift build --package-path "$ROOT" --product Waisland
BIN="$(swift build --package-path "$ROOT" --show-bin-path)/Waisland"

export CFFIXED_USER_HOME="$EMPTY" WAI_HOME="$EMPTY" WAI_EVOLVE_ROOT="$EMPTY/evolve" WAI_SKILLS_ROOT="$EMPTY/skills" \
  WAI_SKYSIGHT_ROOT="$EMPTY/skysight" WAI_WIKI_ROOT="$EMPTY/wiki" WAI_SPACES_ROOT="$EMPTY/spaces" \
  WAI_SNAPSHOT_DIR="$SHOTS"
WAI_SNAPSHOT_ONLY=gallery-island,gallery-home,gallery-review,memory-graph,gallery-session,gallery-mention,gallery-docs,gallery-marquee "$BIN"

# 内置浏览器要真的 Chromium:借已打好的包里的内核拼一个临时 .app,资料目录和钥匙串都用临时的
# 网页由本地小站提供;没打过包就跳过这张
CEF="$ROOT/build/WAI.app/Contents/Frameworks"
if [[ -d "$CEF/Chromium Embedded Framework.framework" ]]; then
  APP="$WORK/Gallery.app"
  mkdir -p "$APP/Contents/MacOS"
  cp "$BIN" "$APP/Contents/MacOS/Waisland"
  cp -cR "$CEF" "$APP/Contents/Frameworks"
  cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.waisland.gallery</string>
<key>CFBundleExecutable</key><string>Waisland</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
  codesign -s - --force "$APP/Contents/MacOS/Waisland" 2>/dev/null
  PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$ROOT/tools/gallery/site" >/dev/null 2>&1 &
  SITE_PID=$!
  trap 'kill "$SITE_PID" 2>/dev/null; wait "$SITE_PID" 2>/dev/null; rm -rf "$WORK"' EXIT
  sleep 1
  WAI_SNAPSHOT_BROWSER=1 WAI_BROWSER_ROOT="$EMPTY/browser" WAI_GALLERY_SITE="http://localhost:$PORT" \
    WAISLAND_PROJECT_ROOT="$ROOT" WAI_SNAPSHOT_ONLY=gallery-browser "$APP/Contents/MacOS/Waisland"
  sips -Z 1600 "$SHOTS/gallery-browser.png" --out "$ROOT/media/panel-browser.png" >/dev/null
else
  echo "没有 build/WAI.app 里的浏览器内核,跳过内置浏览器那张" >&2
fi

# 帧按 frames.txt 里记下的实际时长拼接。不带透明、用有序抖动,编码器才能只写每帧变化的那一块
gif() {
  local frames="$SHOTS/$1" width="$2" out="$ROOT/media/$3"
  ffmpeg -v error -y -f concat -safe 0 -i "$frames/frames.txt" -fps_mode vfr \
    -vf "scale=$width:-1:flags=lanczos,format=rgb24,split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle" \
    "$out"
}
gif gallery-island-collapsed 1520 island-collapsed.gif
gif gallery-island-expanded 1520 island-expanded.gif
gif gallery-review 1400 daily-recall.gif
gif gallery-home 1180 desktop-home.gif
gif gallery-marquee 1120 panel-marquee.gif

sips -Z 1600 "$SHOTS/memory-graph.png" --out "$ROOT/media/memory-graph.png" >/dev/null
sips -Z 1600 "$SHOTS/gallery-session.png" --out "$ROOT/media/desktop-session.png" >/dev/null
cp "$SHOTS/gallery-mention.png" "$ROOT/media/desktop-mention.png"
# Word 与 Excel 两张预览并排,中间留 24pt 缝
ffmpeg -v error -y -i "$SHOTS/gallery-docs-word.png" -i "$SHOTS/gallery-docs-excel.png" \
  -filter_complex "[0]pad=iw+48:ih:0:0:color=black@0[a];[a][1]hstack,format=rgba" "$ROOT/media/panel-documents.png"
ls -lh "$ROOT/media"
