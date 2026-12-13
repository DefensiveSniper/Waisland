#!/bin/bash
# 干净进程上测一次唤醒:axrun.sh <app 路径> <localizedName> <方法...|-> [-- 启动参数...]
# 方法 = 布尔 AX 属性名(AXManualAccessibility / AXEnhancedUserInterface)或 ROLE(读一次 app 元素 AXRole);- 表示不唤醒。
# 流程:open -g → 5s 后 before → 施加方法 2s 后 after → 再 5s settled → 按 pid 退出。
HERE="$(cd "$(dirname "$0")" && pwd)"; P="$HERE/../build/probe2"
[[ -x "$P" && "$P" -nt "$HERE/probe2.swift" ]] || { mkdir -p "$HERE/../build"; swiftc -O -o "$P" "$HERE/probe2.swift" || exit 1; }
app="$1"; name="$2"; shift 2; methods=(); while [ $# -gt 0 ] && [ "$1" != "--" ]; do [ "$1" != "-" ] && methods+=("$1"); shift; done; [ "$1" = "--" ] && shift
pat="$app/Contents/MacOS/"
if pgrep -f "$pat" >/dev/null; then echo "STILL RUNNING"; exit 1; fi
if [ $# -gt 0 ]; then open -g -a "$app" --args "$@"; else open -g "$app"; fi
sleep 5
"$P" "$name" "${methods[@]}"; sleep 5; "$P" "$name" | sed 's/before/settled+7s/'
exe=$(basename "$app" .app); pid=$(pgrep -f "${pat}${exe}( |$)" | head -1); echo "(quit pid $pid)"; kill $pid; sleep 3
pgrep -f "$pat" >/dev/null && { echo "(helpers left, killing)"; pkill -f "$pat"; sleep 1; }
true
