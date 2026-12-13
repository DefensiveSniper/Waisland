#!/usr/bin/env bash
# Build, then (re)launch the island.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${1:-debug}"

"$ROOT/build-app.sh" "$CONFIG"

pkill -f "WAI.app/Contents/MacOS/WAI" 2>/dev/null || true
pkill -f "Waisland.app/Contents/MacOS/Waisland" 2>/dev/null || true   # 改名前的旧进程
sleep 0.3
open "$ROOT/build/WAI.app"
echo "✅ launched — look at the top-center of your screen. ⌘Q (while focused) to quit."
