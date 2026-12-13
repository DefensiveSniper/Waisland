#!/bin/zsh
# self-rebuild.sh — wai 自我扩展的最后一公里:改完 Waisland/wai 源码后,
# 重建产物并重启 app。供 wai(经用户确认)或用户本人调用。
#
#   ./tools/self-rebuild.sh              # Swift 改动:备份 → build-app.sh → 重启
#   ./tools/self-rebuild.sh --with-rust  # 也重编 wai-app-server(Rust 改动时)
#   ./tools/self-rebuild.sh --no-restart # 只构建,不重启(让用户自己挑时机)
#
# 设计要点(docs/done/self-evolution.md「自我扩展」层):
#   - 本项目无 git:每次重建前把 Swift 源码快照到 ~/.wai/evolve/self-mod-backups/<ts>/,
#     这是宿主代码被 agent 修改时的回滚网。
#   - 重启阶段脱离父进程(nohup):调用方(wai 的 shell)死了也能完成。
#   - app 重启 = 当前对话结束 —— wai 调用前必须先告知用户。
set -euo pipefail
ROOT="$(cd "$(dirname "${0:A}")/.." && pwd)"
TS="$(date +%Y%m%d-%H%M%S)"
BK="$HOME/.wai/evolve/self-mod-backups/$TS"
LOG="/tmp/wai-self-rebuild.log"

WITH_RUST=0; RESTART=1
for a in "$@"; do
  case "$a" in
    --with-rust)  WITH_RUST=1 ;;
    --no-restart) RESTART=0 ;;
  esac
done

echo "▶ 源码快照 → $BK" | tee "$LOG"
mkdir -p "$BK"
for d in app-desktop Package.swift build-app.sh; do
  [ -e "$ROOT/$d" ] && cp -R "$ROOT/$d" "$BK/" 2>/dev/null || true
done

if [ "$WITH_RUST" = 1 ]; then
  echo "▶ cargo build (wai-app-server)…" | tee -a "$LOG"
  ( cd "$ROOT/wai" && cargo build -p wai-app-server ) >> "$LOG" 2>&1
fi

echo "▶ build-app.sh…" | tee -a "$LOG"
( cd "$ROOT" && ./build-app.sh ) >> "$LOG" 2>&1
echo "✅ 产物已重建:$ROOT/build/WAI.app(日志 $LOG)" | tee -a "$LOG"

if [ "$RESTART" = 1 ]; then
  echo "▶ 重启 WAI(脱离本进程执行)…" | tee -a "$LOG"
  nohup /bin/zsh -c "
    pkill -x WAI 2>/dev/null
    pkill -x Waisland 2>/dev/null
    sleep 1.5
    open '$ROOT/build/WAI.app'
    echo \"[\$(date +%H:%M:%S)] WAI 已重启\" >> '$LOG'
  " >/dev/null 2>&1 &
  echo "  已触发:约 2 秒后新实例起来。当前对话/进程随旧实例结束。"
else
  echo "  跳过重启(--no-restart)。手动:pkill -x WAI && open $ROOT/build/WAI.app"
fi
