#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out="${1:?pass a temporary build directory}"
configuration="${2:-debug}"
app="$out/BrowserBench.app/Contents"
src="$out/desktop"
mkdir -p "$src/app-desktop" "$app/MacOS" "$app/Resources"
cp Package.swift Package.resolved "$src/"
cp -Rp app-desktop/Waisland "$src/app-desktop/"
cp tools/browser-bench/main.swift "$src/app-desktop/Waisland/main.swift"
for path in Tests app-ios app-desktop/{CEFBridge,CEFHelper,WaiHook}; do
  ln -sfn "$PWD/$path" "$src/$path"
done
swift build -c "$configuration" --package-path "$src" --product Waisland --disable-automatic-resolution
bin=$(swift build -c "$configuration" --package-path "$src" --show-bin-path)
cp "$bin/Waisland" "$app/MacOS/BrowserBench"
if [ ! -d "$app/Frameworks" ]; then
  ditto build/WAI.app/Contents/Frameworks "$app/Frameworks"
fi
ln -sfn "$PWD/app-desktop/tools" "$app/Resources/tools"
cat > "$app/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.wai.BrowserBench</string>
<key>CFBundleExecutable</key><string>BrowserBench</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$out/BrowserBench.app"
