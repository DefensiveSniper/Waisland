#!/usr/bin/env bash
# 后台启动 CEF 夹具并加载共享页面(cefsimple 不带 --url 会去开 google.com,联网且不确定)。
# 额外参数原样透传,例如: cef/launch.sh --force-renderer-accessibility
HERE="$(cd "$(dirname "$0")/.." && pwd)"
exec open -g -a "$HERE/out/WaiWakeCEF.app" --args --url="file://$HERE/shared/fixture.html" "$@"
