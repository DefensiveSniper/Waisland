#!/bin/bash
# 一键起 OmniParser 视觉兜底 sidecar(首次会建 venv + 装依赖 + 拉权重)。
set -e
cd "$(dirname "$0")"
PY311="$(command -v python3.11 || echo /opt/homebrew/bin/python3.11)"
[ -d .venv ] || "$PY311" -m venv .venv
source .venv/bin/activate
python -c "import ultralytics" 2>/dev/null || pip install -q -r requirements.txt
exec python server.py
